// KeystrokeInjector.swift
// QuipMac — Sends text and keystrokes to terminal windows via AppleScript
// Supports Terminal.app and iTerm2

import AppKit
import ImageIO
import IOKit.pwr_mgt
import Observation

enum TextInjectionRoute: String, Sendable {
    case pasteText
    case sendText

    static func choose(cliKind: CLIKind, terminalApp: TerminalApp) -> TextInjectionRoute {
        switch (cliKind, terminalApp) {
        case (.codex, .iterm2), (.grok, .iterm2):
            return .pasteText
        default:
            return .sendText
        }
    }
}

/// Append one line per FAILED injection to `injection.log`. Append-only,
/// failures swallowed — a logger must never take the injector down. Same
/// contract as `appendClassifyLog` / `appendImageUploadDiagnostic`.
///
/// Only failures are written. Successful sends are already recorded, with
/// timing, in `latency.log`; duplicating them here would bury the one line
/// someone opens this file to find.
fileprivate func appendInjectionLog(_ message: String) {
    let line = "\(Date().ISO8601Format()) \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    let path = LogPaths.injectionPath
    QuipLog.append(data, to: path)
}

@MainActor
@Observable
final class KeystrokeInjector {

    /// "Is this bundle id running and finished launching?" Injectable so tests
    /// can say no without quitting anything (Q-98).
    nonisolated let isAppRunning: @Sendable (String) -> Bool

    init(isAppRunning: @escaping @Sendable (String) -> Bool = { WindowManager.isAppRunning(bundleId: $0) }) {
        self.isAppRunning = isAppRunning
    }

    /// Q-98: every send path starts with `tell application`, which LAUNCHES a
    /// target that is not running, so a send in the seconds after the owner
    /// quits iTerm2 (before the poll drops its windows) reopened it. Returns
    /// the refusal to hand back, or nil when the app is up. Checked before
    /// the clipboard is touched. Spawning a window is the one send that is
    /// meant to launch the app and does not call this.
    nonisolated func notRunningRefusal(op: String, windowId: String,
                                       terminalApp: TerminalApp) -> InjectionResult? {
        guard !isAppRunning(terminalApp.bundleIdentifier) else { return nil }
        let err = "\(terminalApp.rawValue) is not running on the Mac, so nothing was sent"
        Self.logInjectionFailure(op: op, windowId: windowId, terminalApp: terminalApp,
                                 kind: .appNotRunning, message: err)
        return InjectionResult(success: false, error: err, kind: .appNotRunning)
    }

    /// Structured failure kinds — drives self-heal decisions without string-
    /// matching the AppleScript error wording (#4).
    enum InjectionError: Sendable, Equatable {
        /// iTerm2 session uuid not found by the AppleScript walker — the
        /// cached id is stale (session was recreated). Triggers self-heal:
        /// refresh session-id map + retry once. (§)
        case sessionNotFound
        /// AppleScript blocked by TCC (Apple Events / Accessibility).
        case tccDenied
        /// Target window has gone away before injection started.
        case windowClosed
        /// The target app is not running, so nothing was sent: any
        /// `tell application` would have launched it (Q-98). Never self-heals.
        case appNotRunning
        /// Anything else; carries the original message for debugging.
        case unknown(String)
    }

    /// Result of a keystroke injection operation
    struct InjectionResult: Sendable {
        let success: Bool
        let error: String?
        /// Structured kind, when classifiable. nil for older call sites or
        /// when classification didn't yield a specific case. (#4)
        let kind: InjectionError?

        init(success: Bool, error: String?, kind: InjectionError? = nil) {
            self.success = success
            self.error = error
            self.kind = kind
        }
    }

    /// Classify a raw AppleScript error message into a structured `InjectionError`.
    /// Pulled out for testing; runs on every executeAppleScript failure. (#4)
    /// Build one `injection.log` line. Pure and static so the format is unit-
    /// testable without touching the filesystem.
    ///
    /// `op` names the injector entry point (sendText / pasteText / …) so a
    /// reader can tell a text send from a quick-action keystroke; `kind` is the
    /// structured classification, which is what distinguishes a stale session
    /// id (self-healable) from a TCC denial (needs a human).
    nonisolated static func injectionLogLine(op: String,
                                             windowId: String,
                                             terminalApp: TerminalApp?,
                                             kind: InjectionError?,
                                             message: String,
                                             detail: String = "") -> String {
        let kindText: String
        switch kind {
        case .some(.sessionNotFound): kindText = "sessionNotFound"
        case .some(.tccDenied):       kindText = "tccDenied"
        case .some(.windowClosed):    kindText = "windowClosed"
        case .some(.appNotRunning):   kindText = "appNotRunning"
        case .some(.unknown):         kindText = "unknown"
        case nil:                     kindText = "unclassified"
        }
        // `op` is a bare identifier by contract — the fields are space
        // separated, so an op carrying spaces (which is what passing the whole
        // AppleScript `context` down here produced) silently breaks every
        // reader that splits the line. Anything with spaces belongs in the
        // quoted `detail` field.
        let line = "DROPPED op=\(injectionLogToken(op)) window=\(injectionLogToken(windowId)) "
            + "app=\(terminalApp?.rawValue ?? "-") "
            + "kind=\(kindText) msg=\"\(injectionLogValue(message))\""
        return detail.isEmpty ? line : line + " detail=\"\(injectionLogValue(detail))\""
    }

    /// Keep an unquoted field parseable: no spaces, no empties. A value that
    /// needs more than this is a `detail`, not a token.
    nonisolated static func injectionLogToken(_ value: String) -> String {
        let collapsed = value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
        return collapsed.isEmpty ? "-" : collapsed
    }

    /// Escape a message for the quoted `msg="…"` field so an AppleScript error
    /// containing a quote or a newline can't forge a second log line.
    nonisolated static func injectionLogValue(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    /// Record a failed injection. The single place the injector writes evidence.
    ///
    /// `message` and `detail` are redacted on the way in. An AppleScript runtime
    /// error can echo the offending expression back, and the send scripts embed
    /// the user's own text in their source — so without this the file could
    /// accumulate prompt content in plaintext, under a path that survives
    /// reboots and is indexed by Console.app. Every other route that touches
    /// buffer content already goes through `SecretRedactor`; this one now does
    /// too. The redactor is a fixed set of substitutions, so an ordinary
    /// AppleScript error passes through unchanged.
    nonisolated static func logInjectionFailure(op: String,
                                                windowId: String,
                                                terminalApp: TerminalApp?,
                                                kind: InjectionError?,
                                                message: String,
                                                detail: String = "") {
        appendInjectionLog(injectionLogLine(op: op, windowId: windowId,
                                            terminalApp: terminalApp,
                                            kind: kind,
                                            message: SecretRedactor.redact(message),
                                            detail: detail.isEmpty ? "" : SecretRedactor.redact(detail)))
    }

    nonisolated static func classifyAppleScriptError(_ message: String) -> InjectionError {
        let lower = message.lowercased()
        if lower.contains("not found") { return .sessionNotFound }
        if lower.contains("not authorized") || lower.contains("denied") || lower.contains("tcc") {
            return .tccDenied
        }
        if lower.contains("window") && (lower.contains("closed") || lower.contains("doesn't exist")) {
            return .windowClosed
        }
        return .unknown(message)
    }

    /// Which injection path the delay is being computed for. `.sendText`
    /// historically needed 80ms; `.quickAction` needed 200ms because the
    /// System Events keystroke path races the AX window raise harder.
    enum KeystrokePath: Sendable { case sendText, quickAction }

    /// Returns the delay QuipMac should wait after calling `focusWindow`
    /// before firing the AppleScript keystroke. When iTerm2 session-write
    /// targets a session directly by UUID, it does NOT require the window
    /// to be frontmost — the delay is pure latency and must be zero.
    nonisolated static func focusDelay(path: KeystrokePath,
                                       terminalApp: TerminalApp,
                                       iterm2SessionId: String?) -> TimeInterval {
        if terminalApp == .iterm2 && iterm2SessionId != nil { return 0 }
        switch path {
        case .sendText:    return 0.08
        case .quickAction: return 0.2
        }
    }

    // MARK: - Clipboard injection coordinator
    //
    // pasteText / pasteImage / sendText[Claude Desktop] all stomp
    // NSPasteboard.general to inject content, then restore the user's
    // clipboard after a delay. When injections overlap — rapid grok/codex
    // voice sends land on the paste serial queue ~0.5s apart, inside the
    // 0.6s restore window — a naive per-call snapshot captures the PREVIOUS
    // injection instead of the user's real clipboard, and the staggered
    // restores clobber each other, leaving injected prompt text on the
    // user's clipboard. This coordinator snapshots the real original ONCE
    // per burst (the 0→1 transition) and restores it exactly once, when the
    // last outstanding injection finishes. NSLock-guarded so the off-main
    // paste-queue callers and the main-actor self-heal retry stay serialized.
    // nonisolated: the @MainActor class would otherwise isolate these statics
    // to main, but they're touched from the off-main paste queue too. The lock
    // (Sendable, immutable) provides the actual synchronization; the mutable
    // vars are nonisolated(unsafe) because that synchronization is manual.
    nonisolated private static let clipboardLock = NSLock()
    nonisolated(unsafe) private static var clipboardOriginal: String?
    nonisolated(unsafe) private static var clipboardOutstanding = 0

    /// Mark one clipboard injection in flight, snapshotting the user's real
    /// clipboard on the first (0→1) call of a burst. Returns the burst's
    /// original string (identical for every call within the burst). Must be
    /// paired with `endClipboardInjection`. Safe from any thread.
    @discardableResult
    nonisolated static func beginClipboardInjection() -> String? {
        clipboardLock.lock()
        defer { clipboardLock.unlock() }
        if clipboardOutstanding == 0 {
            clipboardOriginal = NSPasteboard.general.string(forType: .string)
        }
        clipboardOutstanding += 1
        return clipboardOriginal
    }

    /// The user's clipboard as a prompt's `{{clipboard}}` should see it: the
    /// live pasteboard, unless a paste injection has borrowed it, in which
    /// case the string the burst snapshotted. A broadcast of such a prompt
    /// reads this once per target while earlier targets' pastes are still
    /// in flight; the live pasteboard would hand later targets an earlier
    /// target's expanded body. Safe from any thread.
    nonisolated static func userClipboardString() -> String? {
        clipboardLock.lock()
        defer { clipboardLock.unlock() }
        return clipboardForTemplate(outstanding: clipboardOutstanding, original: clipboardOriginal) {
            NSPasteboard.general.string(forType: .string)
        }
    }

    /// Pure half of `userClipboardString`: the snapshot while a burst is
    /// outstanding, the live pasteboard otherwise.
    nonisolated static func clipboardForTemplate(outstanding: Int, original: String?,
                                                 live: () -> String?) -> String? {
        outstanding > 0 ? original : live()
    }

    /// Restore the burst's original clipboard after `delay`s, but only when
    /// this is the LAST outstanding injection — so a burst restores once to
    /// the real original, never an intermediate injected value. The restore
    /// runs under the lock so a new burst can't re-snapshot mid-restore.
    nonisolated static func endClipboardInjection(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            clipboardLock.lock()
            defer { clipboardLock.unlock() }
            clipboardOutstanding = max(0, clipboardOutstanding - 1)
            guard clipboardOutstanding == 0 else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            if let original = clipboardOriginal { pb.setString(original, forType: .string) }
        }
    }

    // MARK: - Send Text

    /// Send text to a specific terminal window, optionally pressing Return after.
    /// - Parameters:
    ///   - text: The text to type into the terminal
    ///   - windowId: Quip window identifier (used for logging; windowIndex targets the window)
    ///   - pressReturn: Whether to append a newline (press Return) after the text
    ///   - terminalApp: Which terminal emulator to target
    ///   - windowIndex: 1-based window index in the terminal app (default: 1)
    /// - Returns: Result indicating success or failure
    @discardableResult
    func sendText(_ text: String, to windowId: String, pressReturn: Bool, terminalApp: TerminalApp, windowName: String? = nil, cgWindowNumber: CGWindowID = 0, iterm2SessionId: String? = nil) async -> InjectionResult {
        if let refused = notRunningRefusal(op: "sendText", windowId: windowId, terminalApp: terminalApp) {
            return refused
        }
        let escapedText = escapeForAppleScript(text)
        let textToSend = escapedText

        // iTerm2's `newline yes` emits LF (0x0A). Claude Code's TUI only fires
        // submit on CR (0x0D / key code 13) — the key the user's Return button
        // presses. So when pressReturn is true, we always write the text with
        // `newline no` and then send a CR via `write text (character id 13)`.
        let returnSuffix = pressReturn ? "\n                                write text (character id 13)" : ""

        let script: String
        switch terminalApp {
        case .claudeDesktop:
            // Claude Desktop is an Electron app — clipboard paste is the
            // only reliable text insertion method. Save/restore the user's
            // clipboard so we don't clobber it.
            let pb = NSPasteboard.general
            // Shared coordinator (see beginClipboardInjection) restores once
            // after the burst; +0.1s since Cmd+V into Electron lands fast.
            Self.beginClipboardInjection()
            pb.clearContents()
            pb.setString(text, forType: .string)
            // defer (not an explicit call) so the counter can't leak if an
            // early return is ever added below — matches pasteText/pasteImage.
            defer { Self.endClipboardInjection(after: 0.1) }

            let returnCmd = pressReturn ? "\n                    key code 36" : ""
            let pasteScript = """
            tell application "Claude" to activate
            delay 0.15
            tell application "System Events"
                tell process "Claude"
                    keystroke "v" using command down\(returnCmd)
                end tell
            end tell
            """
            return await executeAppleScriptOffMain(pasteScript, op: "sendText", windowId: windowId,
                                                   terminalApp: terminalApp, detail: "Claude Desktop paste")

        case .terminal:
            // Always use System Events keystrokes for Terminal.app to avoid
            // shell command injection via 'do script'. Each line is typed as
            // literal keystrokes, then Return is pressed between lines.
            let lines = text.components(separatedBy: "\n")
            var keystrokeCmds: [String] = []
            for (i, line) in lines.enumerated() {
                if !line.isEmpty {
                    let escapedLine = escapeForAppleScript(line)
                    keystrokeCmds.append("keystroke \"\(escapedLine)\"")
                }
                // Press Return between lines, and at the end if pressReturn is true
                if i < lines.count - 1 {
                    keystrokeCmds.append("key code 36") // Return
                }
            }
            if pressReturn {
                keystrokeCmds.append("key code 36") // Return
            }
            // US-116 — the window is raised and verified inside the script
            // (see `terminalWindowGuard`), so a broadcast to two Terminal.app
            // windows cannot type one copy into the other.
            script = Self.terminalKeystrokeScript(commands: keystrokeCmds, windowNumber: cgWindowNumber)

        case .iterm2:
            // No session id → no safe target. Falling back to `current session
            // of front window` would silently type into whatever iTerm2 window
            // is frontmost on the Mac — a different terminal than the phone is
            // looking at. Refuse instead and let the next session-id refresh
            // heal things; the phone can retry.
            guard let sessionId = iterm2SessionId else {
                let err = "iTerm2 session not yet mapped for window \(windowId)"
                Self.logInjectionFailure(op: "sendText", windowId: windowId,
                                         terminalApp: terminalApp, kind: .sessionNotFound,
                                         message: err)
                return InjectionResult(success: false, error: err, kind: .sessionNotFound)
            }
            let escapedId = escapeForAppleScript(sessionId)
            // iTerm2's AppleScript hierarchy is window → tab → session. The
            // shorthand `sessions of w` the old code used silently errors
            // ("Can't get every session of item 1 of every window") and the
            // old fallback happened to mask it by writing to front window —
            // which is how every keystroke quietly landed in the wrong pane
            // for months. Walk the tabs explicitly.
            script = """
            tell application id "com.googlecode.iterm2"
                set quipFound to false
                repeat with aWindow in windows
                    tell aWindow
                        repeat with aTab in tabs
                            tell aTab
                                repeat with aSession in sessions
                                    if unique id of aSession is "\(escapedId)" then
                                        tell aSession
                                            write text "\(textToSend)" newline no\(returnSuffix)
                                        end tell
                                        set quipFound to true
                                        exit repeat
                                    end if
                                end repeat
                            end tell
                            if quipFound then exit repeat
                        end repeat
                    end tell
                    if quipFound then exit repeat
                end repeat
                if not quipFound then
                    error "Quip: iTerm2 session \(escapedId) not found"
                end if
            end tell
            """
        }

        return await executeAppleScriptOffMain(script, op: "sendText", windowId: windowId,
                                               terminalApp: terminalApp)
    }

    // MARK: - Paste Image (Codex CLI path)

    /// Paste image bytes into a terminal window via the system clipboard +
    /// Cmd+V. Used for AI CLIs (notably Codex) whose interactive composer
    /// expects pasted *image data*, not a typed file path. Saves and
    /// restores the user's existing clipboard string so we don't clobber
    /// what they had copied. (GH I.)
    ///
    /// Sequence:
    /// 1. Snapshot current clipboard string contents.
    /// 2. Set clipboard to the image (NSImage from disk).
    /// 3. Activate iTerm2, focus target session, send Cmd+V.
    /// 4. Restore the snapshotted string contents after a short delay.
    ///
    /// Returns failure if the image can't be loaded; success codepath
    /// trusts AppleScript (same as `sendText`'s iTerm2 path).
    @discardableResult
    /// Put an image on `pasteboard` in every representation a paste target is
    /// likely to ask for, as ONE item.
    ///
    /// `writeObjects([NSImage])` alone offers only `public.tiff`, so a target
    /// that reads PNG (or wants a file rather than raw bytes) finds nothing and
    /// the paste silently does nothing. TIFF is still written first and stays
    /// the primary representation — it is what the proven iTerm2 + Codex path
    /// consumes today — and PNG plus the file URL are added alongside it, so
    /// this can only widen what a target can accept, never narrow it.
    ///
    /// One item with several types (not several items): a multi-item pasteboard
    /// reads as a multi-file paste to some targets.
    nonisolated static func writeImagePayload(_ image: NSImage, fileURL: URL,
                                              to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        var wroteAnyBytes = false
        if let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
            wroteAnyBytes = true
            // PNG is derived from the same bitmap so the two always agree.
            if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                item.setData(png, forType: .png)
            }
        }
        // Lets a target treat this as "a file was pasted" — how editors and
        // several TUIs prefer to attach an image.
        item.setString(fileURL.absoluteString, forType: .fileURL)
        pasteboard.writeObjects([item])
        // Belt and braces: if the image had no bitmap to hand (vector-only, or
        // a load that produced no representation), fall back to the old call so
        // the pasteboard is never left with just a URL.
        if !wroteAnyBytes {
            pasteboard.writeObjects([image])
        }
    }

    func pasteImage(at imageURL: URL, to windowId: String, terminalApp: TerminalApp,
                    iterm2SessionId: String?) async -> InjectionResult {
        if let refused = notRunningRefusal(op: "pasteImage", windowId: windowId, terminalApp: terminalApp) {
            return refused
        }
        guard let image = NSImage(contentsOf: imageURL) else {
            return InjectionResult(success: false, error: "couldn't load image at \(imageURL.path)")
        }

        // Snapshot the user's current clipboard string so we can restore it.
        // We don't snapshot non-string types — losing whatever NSImage was
        // there is acceptable since this whole flow assumes the user wants
        // an image on the clipboard for one moment anyway.
        let pb = NSPasteboard.general
        // Shared coordinator: restore once after the burst even if a text
        // paste overlaps this image paste (both touch NSPasteboard.general).
        Self.beginClipboardInjection()
        Self.writeImagePayload(image, fileURL: imageURL, to: pb)
        // 0.6s: floor before Cmd+V lands; iTerm2 paste-confirm may extend past it.
        defer { Self.endClipboardInjection(after: 0.6) }

        switch terminalApp {
        case .iterm2:
            guard let sessionId = iterm2SessionId else {
                let err = "iTerm2 session not yet mapped for window \(windowId)"
                Self.logInjectionFailure(op: "pasteImage", windowId: windowId,
                                         terminalApp: terminalApp, kind: .sessionNotFound,
                                         message: err)
                return InjectionResult(success: false, error: err, kind: .sessionNotFound)
            }
            let escapedId = escapeForAppleScript(sessionId)
            // iTerm2 needs to be activated AND the target session selected
            // before Cmd+V lands in the right pane. Walk window→tab→session
            // (same shape as sendText) to flip selection, then activate
            // iTerm2 process and send Cmd+V via System Events.
            let script = """
            tell application id "com.googlecode.iterm2"
                set quipFound to false
                repeat with aWindow in windows
                    tell aWindow
                        repeat with aTab in tabs
                            tell aTab
                                repeat with aSession in sessions
                                    if unique id of aSession is "\(escapedId)" then
                                        select aSession
                                        set quipFound to true
                                        exit repeat
                                    end if
                                end repeat
                            end tell
                            if quipFound then exit repeat
                        end repeat
                    end tell
                    if quipFound then exit repeat
                end repeat
                if not quipFound then
                    error "Quip: iTerm2 session \(escapedId) not found"
                end if
                activate
            end tell
            delay 0.1
            tell application "System Events"
                tell process "iTerm2"
                    keystroke "v" using command down
                end tell
            end tell
            """
            return await executeAppleScriptOffMain(script, op: "pasteImage", windowId: windowId,
                                                   terminalApp: terminalApp)

        case .terminal:
            // Terminal.app is text-only, so there is nothing for Cmd+V to
            // deliver. Callers must not reach this — `imageInjectionRoute`
            // sends Terminal.app windows down the typed-path route, which
            // Codex handles by reading the file itself. Kept as a guard so a
            // future caller that forgets fails loudly instead of silently
            // pasting nothing.
            return InjectionResult(success: false, error: "Terminal.app does not accept pasted images")

        case .claudeDesktop:
            // Claude Desktop has its own paste path in sendText that handles
            // text via NSPasteboard; image-paste isn't routed here today.
            return InjectionResult(success: false, error: "Claude Desktop image paste not implemented via this path")
        }
    }

    // MARK: - Paste Text (Codex CLI path)

    /// Paste a text string into a terminal window via the system clipboard +
    /// Cmd+V. Used for AI CLIs (notably Codex) whose interactive composer
    /// ignores PTY-typed bytes from `write text` — Codex's composer captures
    /// real macOS paste events but discards raw stdin chars, so a PTT
    /// transcript routed through `sendText`'s `write text` path silently
    /// vanishes. Mirrors `pasteImage` and saves/restores the user's
    /// clipboard.
    ///
    /// Sequence:
    /// 1. Snapshot current clipboard string.
    /// 2. Set clipboard to `text`.
    /// 3. Activate iTerm2, focus target session, send Cmd+V.
    /// 4. Optionally send Cmd+Enter (Codex's submit) when `pressReturn` is true.
    /// 5. Restore the snapshotted clipboard string after a short delay.
    ///
    /// Codex submit: Codex CLI's interactive composer accepts a single
    /// pasted blob and submits on Enter (key code 36). Cmd+Enter is the
    /// "send and keep composer open" variant; we use plain Enter to match
    /// the existing `pressReturn` semantics in `sendText`.
    ///
    /// Terminal.app takes this path for multi-line text (US-008,
    /// `MultiLineSendPolicy`): activate Terminal, Cmd+V, Return only if asked.
    ///
    /// Synchronous, and therefore OFF-MAIN ONLY — its caller is
    /// `pasteInjectQueue`. A @MainActor caller takes the `async` overload below,
    /// which is the same work with the wait moved off main.
    @discardableResult
    nonisolated func pasteText(_ text: String, to windowId: String, pressReturn: Bool,
                               terminalApp: TerminalApp, iterm2SessionId: String?,
                               cgWindowNumber: CGWindowID = 0) -> InjectionResult {
        if terminalApp != .claudeDesktop,
           let refused = notRunningRefusal(op: "pasteText", windowId: windowId, terminalApp: terminalApp) {
            return refused
        }
        let pb = NSPasteboard.general
        // Shared coordinator restores the user's clipboard once after the
        // burst — overlapping grok/codex pastes (serial queue, ~0.5s apart,
        // inside the 0.6s window) must not leave injected prompt text behind.
        Self.beginClipboardInjection()
        pb.clearContents()
        pb.setString(text, forType: .string)
        // 0.6s: empirical floor before Cmd+V lands; faster restore races the paste.
        defer { Self.endClipboardInjection(after: 0.6) }

        switch terminalApp {
        case .iterm2:
            guard let sessionId = iterm2SessionId else {
                let err = "iTerm2 session not yet mapped for window \(windowId)"
                Self.logInjectionFailure(op: "pasteText", windowId: windowId,
                                         terminalApp: terminalApp, kind: .sessionNotFound,
                                         message: err)
                return InjectionResult(success: false, error: err, kind: .sessionNotFound)
            }
            let script = Self.pasteTextScript(iterm2SessionId: sessionId, pressReturn: pressReturn)
            return executeAppleScript(script, op: "pasteText", windowId: windowId,
                                      terminalApp: terminalApp)

        case .terminal:
            // Multi-line text (US-008, MultiLineSendPolicy). Typed as keystrokes
            // it would press Return between lines; pasted, Terminal.app delivers
            // it as one block (bracketed when the shell asks), so a shell keeps it
            // on the command line and Claude Code gets one message. The script
            // raises and verifies the target window itself when it has its
            // number (US-116); `focusWindow` before this call is belt and braces.
            let script = Self.terminalPasteTextScript(pressReturn: pressReturn, windowNumber: cgWindowNumber)
            return executeAppleScript(script, op: "pasteText", windowId: windowId,
                                      terminalApp: terminalApp)

        case .claudeDesktop:
            // Claude Desktop's sendText already routes through NSPasteboard
            // + Cmd+V — that path is tuned for Electron quirks, don't
            // duplicate here.
            return InjectionResult(success: false, error: "Claude Desktop uses sendText paste path")
        }
    }

    /// `pasteText` for @MainActor callers — the paste still runs on the one
    /// serial AppleScript queue, but main awaits it instead of blocking behind
    /// whatever is already queued. Overload, not a rename, so the off-main paste
    /// queue keeps calling the synchronous one (a non-async context can only
    /// resolve to it).
    @discardableResult
    func pasteText(_ text: String, to windowId: String, pressReturn: Bool,
                   terminalApp: TerminalApp, iterm2SessionId: String?,
                   cgWindowNumber: CGWindowID = 0) async -> InjectionResult {
        await AppleScriptRunner.offMain {
            self.pasteText(text, to: windowId, pressReturn: pressReturn,
                           terminalApp: terminalApp, iterm2SessionId: iterm2SessionId,
                           cgWindowNumber: cgWindowNumber)
        }
    }

    /// Pure script builder for `pasteText` so unit tests can lock the shape
    /// without setting NSPasteboard or invoking osascript. Exposed
    /// internal-only. `nonisolated` so tests on the default executor can
    /// call without hopping the main actor.
    nonisolated static func pasteTextScript(iterm2SessionId: String, pressReturn: Bool) -> String {
        let escapedId = escapeForAppleScriptStatic(iterm2SessionId)
        let returnCmd = pressReturn ? "\n                    key code 36" : ""
        return """
        tell application id "com.googlecode.iterm2"
            set quipFound to false
            repeat with aWindow in windows
                tell aWindow
                    repeat with aTab in tabs
                        tell aTab
                            repeat with aSession in sessions
                                if unique id of aSession is "\(escapedId)" then
                                    select aSession
                                    set quipFound to true
                                    exit repeat
                                end if
                            end repeat
                        end tell
                        if quipFound then exit repeat
                    end repeat
                end tell
                if quipFound then exit repeat
            end repeat
            if not quipFound then
                error "Quip: iTerm2 session \(escapedId) not found"
            end if
            activate
        end tell
        delay 0.1
        tell application "System Events"
            tell process "iTerm2"
                keystroke "v" using command down\(returnCmd)
            end tell
        end tell
        """
    }

    /// Pure script builder for `pasteText` into Terminal.app, locked by tests the
    /// same way as `pasteTextScript`. The text is never in the script: it rides
    /// the clipboard, so nothing in it can be read as AppleScript or keystrokes.
    /// Return is pressed once, after the paste, and only when asked.
    nonisolated static func terminalPasteTextScript(pressReturn: Bool, windowNumber: CGWindowID = 0) -> String {
        let returnCmd = pressReturn ? "\n        key code 36" : ""
        return """
        \(terminalWindowGuard(windowNumber: windowNumber))
        delay 0.1
        tell application "System Events"
            tell process "Terminal"
                keystroke "v" using command down\(returnCmd)
            end tell
        end tell
        """
    }

    /// The Terminal.app keystroke script `sendText` runs: the window guard,
    /// then `commands` (System Events `keystroke` / `key code` lines) into
    /// the Terminal process. Pure, so tests can lock its shape.
    nonisolated static func terminalKeystrokeScript(commands: [String], windowNumber: CGWindowID) -> String {
        let cmds = commands.joined(separator: "\n                ")
        return """
        \(terminalWindowGuard(windowNumber: windowNumber))
        delay 0.1
        tell application "System Events"
            tell process "Terminal"
                \(cmds)
            end tell
        end tell
        """
    }

    /// The lines that put the right Terminal.app window in front before any
    /// keystroke (US-116). Terminal.app keystrokes land in whichever of its
    /// windows is frontmost, and a broadcast raises window A, queues A's
    /// keystrokes, raises B, queues B's: A's text would land in B. Raising
    /// inside the script keeps raise and keystrokes together on the one
    /// serial AppleScript queue, and the check refuses to type when another
    /// window is still in front (the error is attributed to this request).
    /// Terminal.app's AppleScript `window id` is the CGWindowID, see
    /// `terminalAppReadScript`. Without a number (0) the script activates
    /// Terminal as before and types into its front window.
    nonisolated static func terminalWindowGuard(windowNumber: CGWindowID) -> String {
        guard windowNumber != 0 else {
            return "tell application \"Terminal\" to activate"
        }
        return """
        tell application "Terminal"
            activate
            if not (exists window id \(windowNumber)) then error "Quip: Terminal window \(windowNumber) is gone"
            set frontmost of window id \(windowNumber) to true
            if id of front window is not \(windowNumber) then error "Quip: Terminal window \(windowNumber) is not frontmost"
        end tell
        """
    }

    // MARK: - Send Keystroke

    /// Send a special keystroke (e.g., Ctrl+C, Return) to a specific terminal window.
    /// - Parameters:
    ///   - key: Key descriptor: "return", "ctrl+c", "ctrl+d", "escape", "tab", "backspace"
    ///   - windowId: Quip window identifier (used for logging)
    ///   - terminalApp: Which terminal emulator to target
    ///   - cgWindowNumber: The CGWindowID of the target window.
    ///   - windowIndex: 1-based window index (legacy fallback, default: 1)
    /// - Returns: Result indicating success or failure
    ///
    /// iTerm2 path: uses iTerm2's native `write text (character id N)` AppleScript
    /// verb, which addresses a specific session directly and does NOT depend on
    /// OS-level keyboard focus. This is the same transport `sendText` uses for
    /// Y/N and other text injection, so it has the same proven reliability.
    ///
    /// Terminal.app path: uses System Events keystroke injection (the legacy
    /// approach), which relies on `windowManager.focusWindow(windowId)` having
    /// raised the correct window before the AppleScript runs.
    @discardableResult
    func sendKeystroke(_ key: String, to windowId: String, terminalApp: TerminalApp, cgWindowNumber: CGWindowID = 0, windowIndex: Int = 1, iterm2SessionId: String? = nil) async -> InjectionResult {
        if let refused = notRunningRefusal(op: "sendKeystroke", windowId: windowId, terminalApp: terminalApp) {
            return refused
        }
        // iTerm2: use native write-text. Byte-identical to typing the key into an
        // iTerm2 session, reliable because write text targets a session by object
        // address rather than by keyboard focus.
        if terminalApp == .iterm2 {
            guard let writeExpr = Self.iTerm2WriteExpression(for: key) else {
                return InjectionResult(success: false, error: "No iTerm2 write expression for key: \(key)")
            }
            // Same rule as sendText: refuse to type into a random front window
            // when we don't have a verified session id. A stray Ctrl+C landing
            // in the wrong terminal kills whatever's running there.
            guard let sessionId = iterm2SessionId else {
                let err = "iTerm2 session not yet mapped for window \(windowId)"
                Self.logInjectionFailure(op: "sendKeystroke", windowId: windowId,
                                         terminalApp: terminalApp, kind: .sessionNotFound,
                                         message: err)
                return InjectionResult(success: false, error: err, kind: .sessionNotFound)
            }
            let escapedId = escapeForAppleScript(sessionId)
            // Walks window → tab → session (same reason as sendText: iTerm2's
            // AppleScript rejects the `sessions of w` shortcut).
            let script = """
            tell application id "com.googlecode.iterm2"
                set quipFound to false
                repeat with aWindow in windows
                    tell aWindow
                        repeat with aTab in tabs
                            tell aTab
                                repeat with aSession in sessions
                                    if unique id of aSession is "\(escapedId)" then
                                        tell aSession
                                            -- `newline no` is critical. Without it, iTerm2 appends a
                                            -- CR after every keystroke — Claude Code's Ink prompt reads
                                            -- that as "submit," so backspace (and tab/esc/ctrl-*) would
                                            -- delete a char and then immediately enter the half-edited
                                            -- input. See sendText's comment above for the same rule on
                                            -- the text path.
                                            write text \(writeExpr) newline no
                                        end tell
                                        set quipFound to true
                                        exit repeat
                                    end if
                                end repeat
                            end tell
                            if quipFound then exit repeat
                        end repeat
                    end tell
                    if quipFound then exit repeat
                end repeat
                if not quipFound then
                    error "Quip: iTerm2 session \(escapedId) not found"
                end if
            end tell
            """
            return await executeAppleScriptOffMain(script, op: "sendKeystroke", windowId: windowId,
                                                   terminalApp: terminalApp,
                                                   detail: "key=\(key) iTerm2 write text expr=\(writeExpr)")
        }

        // Terminal.app: legacy System Events keystroke path.
        let script: String
        switch key.lowercased() {
        case "return", "enter":
            script = keystrokeScript(
                key: "return", using: "",
                terminalApp: terminalApp, cgWindowNumber: cgWindowNumber, windowIndex: windowIndex
            )

        case "ctrl+c":
            script = keystrokeScript(
                key: "c", using: "control down",
                terminalApp: terminalApp, cgWindowNumber: cgWindowNumber, windowIndex: windowIndex
            )

        case "ctrl+d":
            script = keystrokeScript(
                key: "d", using: "control down",
                terminalApp: terminalApp, cgWindowNumber: cgWindowNumber, windowIndex: windowIndex
            )

        case "ctrl+u":
            script = keystrokeScript(
                key: "u", using: "control down",
                terminalApp: terminalApp, cgWindowNumber: cgWindowNumber, windowIndex: windowIndex
            )

        case "escape", "esc":
            script = keystrokeScript(
                key: "escape", using: "",
                terminalApp: terminalApp, cgWindowNumber: cgWindowNumber, windowIndex: windowIndex
            )

        case "tab":
            script = keystrokeScript(
                key: "tab", using: "",
                terminalApp: terminalApp, cgWindowNumber: cgWindowNumber, windowIndex: windowIndex
            )

        // Arrow keys via System Events `key code` (keystrokeScript treats these
        // as special keys). Without this, Terminal.app windows silently fail:
        // accept-autocomplete (`right`) and interactive multi-select navigation
        // (`down`/`up`) returned "Unknown key" and no-op'd, working only on
        // iTerm2. `left` rounds out the set for symmetry.
        case "right", "down", "up", "left":
            script = keystrokeScript(
                key: key.lowercased(), using: "",
                terminalApp: terminalApp, cgWindowNumber: cgWindowNumber, windowIndex: windowIndex
            )

        case "backspace", "delete":
            script = keystrokeScript(
                key: "delete", using: "",
                terminalApp: terminalApp, cgWindowNumber: cgWindowNumber, windowIndex: windowIndex
            )

        case "shift+tab":
            script = keystrokeScript(
                key: "tab", using: "shift down",
                terminalApp: terminalApp, cgWindowNumber: cgWindowNumber, windowIndex: windowIndex
            )

        // Space toggles the highlighted checkbox in Ink multiselects. Without
        // this case every `select_multi` sequence died on its first toggle in
        // Terminal.app ("Unknown key: space") — worked only on iTerm2.
        case "space":
            script = keystrokeScript(
                key: "space", using: "",
                terminalApp: terminalApp, cgWindowNumber: cgWindowNumber, windowIndex: windowIndex
            )

        default:
            return InjectionResult(success: false, error: "Unknown key: \(key)")
        }

        return await executeAppleScriptOffMain(script, op: "sendKeystroke", windowId: windowId,
                                               terminalApp: terminalApp,
                                               detail: "key=\(key) cgWin=\(cgWindowNumber)")
    }

    // MARK: - Generic Apps (anything that isn't iTerm2 / Terminal / Claude)

    /// Bundle ids Quip has a first-class injection path for. Everything else
    /// must go through `sendTextToApp` / `sendKeystrokeToApp`.
    ///
    /// Why this exists: `terminalAppForWindow` maps every unrecognized bundle
    /// id to `.terminal`, and the `.terminal` path does
    /// `tell application "Terminal" to activate` + keystroke into
    /// `process "Terminal"`. So dictating into a Slack or Xcode card on the
    /// phone typed the text into Terminal.app instead — a silent misroute into
    /// a shell prompt. Callers ask this first and branch.
    nonisolated static func isFirstClassHost(bundleId: String) -> Bool {
        TerminalApp.allCases.contains { $0.bundleIdentifier == bundleId }
    }

    /// The System Events command for one key, for a generic (non-terminal) app.
    /// Same key vocabulary as `sendKeystroke`'s Terminal.app path so the phone
    /// speaks one language regardless of what the target app is. Returns nil
    /// for an unknown key so the caller can report it instead of injecting
    /// keycode 0 (the `a` key).
    ///
    /// `nonisolated static` + pure so the whole table is unit-testable.
    nonisolated static func genericKeystrokeCommand(for key: String) -> String? {
        // (System Events key name or literal, modifier list)
        let mapping: (key: String, modifiers: String)?
        switch key.lowercased() {
        case "return", "enter":     mapping = ("return", "")
        case "escape", "esc":       mapping = ("escape", "")
        case "tab":                 mapping = ("tab", "")
        case "shift+tab":           mapping = ("tab", "shift down")
        case "space":               mapping = ("space", "")
        case "up", "down", "left", "right":
                                    mapping = (key.lowercased(), "")
        case "backspace", "delete": mapping = ("delete", "")
        case "ctrl+c":              mapping = ("c", "control down")
        case "ctrl+d":              mapping = ("d", "control down")
        case "ctrl+u":              mapping = ("u", "control down")
        default:                    mapping = nil
        }
        guard let mapping else { return nil }
        // Same keyCodeFor-driven split as `keystrokeScript`: a key with a real
        // virtual keycode goes as `key code N`, everything else as a literal
        // `keystroke "x"`. One table, so the two paths can't drift.
        if let code = keyCodeFor(mapping.key) {
            return mapping.modifiers.isEmpty
                ? "key code \(code)"
                : "key code \(code) using {\(mapping.modifiers)}"
        }
        return mapping.modifiers.isEmpty
            ? "keystroke \"\(mapping.key)\""
            : "keystroke \"\(mapping.key)\" using {\(mapping.modifiers)}"
    }

    /// AppleScript that runs `body` inside the process with this unix id.
    ///
    /// Targets by **unix id, not by name**: a process's System Events name is
    /// not its app name (`Code` vs "Visual Studio Code", localized names, apps
    /// with two processes), and a name miss either errors or — worse — hits a
    /// different app. The pid comes straight from the CG window list, so it is
    /// exactly the process owning the window the phone tapped.
    ///
    /// `nonisolated static` so tests can lock the script shape.
    nonisolated static func genericAppScript(pid: pid_t, body: String, activateDelay: Double = 0.15) -> String {
        """
        tell application "System Events"
            set quipProcs to (every application process whose unix id is \(pid))
            if quipProcs is {} then error "Quip: no process with unix id \(pid)"
            set quipProc to item 1 of quipProcs
            set frontmost of quipProc to true
            delay \(activateDelay)
            tell quipProc
                \(body)
            end tell
        end tell
        """
    }

    /// Type text into an arbitrary app's focused window via System Events.
    ///
    /// The caller must have raised the target window first
    /// (`WindowManager.focusWindow`) — this addresses the *process*, and System
    /// Events types into whatever window that process has focused. Multi-window
    /// apps therefore depend on the AX raise, exactly like the Terminal.app path.
    ///
    /// Newlines are typed as Return between lines rather than as a literal
    /// `\n` in one keystroke, because a chat app (Slack, Messages) sends the
    /// message on Return — so a multi-line transcript becomes several sends,
    /// which is what a person typing it would get too.
    @discardableResult
    func sendTextToApp(_ text: String, to windowId: String, pressReturn: Bool,
                       pid: pid_t, appName: String) async -> InjectionResult {
        let lines = text.components(separatedBy: "\n")
        var cmds: [String] = []
        for (i, line) in lines.enumerated() {
            if !line.isEmpty {
                cmds.append("keystroke \"\(escapeForAppleScript(line))\"")
            }
            if i < lines.count - 1 { cmds.append("key code 36") }
        }
        if pressReturn { cmds.append("key code 36") }
        guard !cmds.isEmpty else {
            return InjectionResult(success: true, error: nil)
        }
        let script = Self.genericAppScript(
            pid: pid,
            body: cmds.joined(separator: "\n                ")
        )
        return await executeAppleScriptOffMain(
            script, op: "sendTextToApp", windowId: windowId, terminalApp: nil,
            detail: "app=\(appName) pid=\(pid)"
        )
    }

    /// Send one keystroke to an arbitrary app. Generic counterpart of
    /// `sendKeystroke`, which only speaks iTerm2 / Terminal.app.
    @discardableResult
    func sendKeystrokeToApp(_ key: String, to windowId: String,
                            pid: pid_t, appName: String) async -> InjectionResult {
        guard let cmd = Self.genericKeystrokeCommand(for: key) else {
            return InjectionResult(success: false, error: "Unknown key: \(key)")
        }
        let script = Self.genericAppScript(pid: pid, body: cmd)
        return await executeAppleScriptOffMain(
            script, op: "sendKeystrokeToApp", windowId: windowId, terminalApp: nil,
            detail: "key=\(key) app=\(appName) pid=\(pid)"
        )
    }

    /// Paste an image into an arbitrary app: image bytes onto the clipboard,
    /// then Cmd+V into that pid. Generic counterpart of `pasteImage`, which
    /// only knows iTerm2's paste-confirm dance.
    ///
    /// The user's clipboard is snapshotted and restored through the same shared
    /// coordinator the terminal paths use, so an overlapping text paste can't
    /// leave the injected image sitting on the clipboard.
    @discardableResult
    func pasteImageToApp(at imageURL: URL, to windowId: String,
                         pid: pid_t, appName: String) async -> InjectionResult {
        guard let image = NSImage(contentsOf: imageURL) else {
            return InjectionResult(success: false, error: "couldn't load image at \(imageURL.path)")
        }
        Self.beginClipboardInjection()
        Self.writeImagePayload(image, fileURL: imageURL, to: NSPasteboard.general)
        // Same 0.6s floor as `pasteImage`: the delay must outlast Cmd+V landing
        // in the target app, or the restore races the paste and pastes nothing.
        defer { Self.endClipboardInjection(after: 0.6) }
        return await pasteClipboardToApp(to: windowId, pressReturn: false,
                                         pid: pid, appName: appName)
    }

    /// Paste the clipboard into an arbitrary app (Cmd+V), optionally pressing
    /// Return after. Used for the image path: a generic app has no PTY to
    /// write bytes into, so pasted bytes are the only route.
    @discardableResult
    func pasteClipboardToApp(to windowId: String, pressReturn: Bool,
                             pid: pid_t, appName: String) async -> InjectionResult {
        var body = "keystroke \"v\" using {command down}"
        if pressReturn { body += "\n                key code 36" }
        let script = Self.genericAppScript(pid: pid, body: body)
        return await executeAppleScriptOffMain(
            script, op: "pasteClipboardToApp", windowId: windowId, terminalApp: nil,
            detail: "app=\(appName) pid=\(pid)"
        )
    }

    /// Map a key descriptor to an AppleScript expression suitable as the
    /// argument to iTerm2's `write text` verb. Single-byte keys come back as
    /// `(character id N)`. Multi-byte sequences (CSI escape codes like Shift+Tab)
    /// come back as a concatenation of `character id` plus a literal string,
    /// which iTerm2 writes verbatim into the session — same effect as a real
    /// terminal seeing those bytes from the keyboard. Returns nil for unknown keys.
    ///
    /// Exposed `internal static` so unit tests can lock the AppleScript shape
    /// for every key (any drift here breaks every keystroke — high-stakes table).
    /// Marked `nonisolated` because it's pure / has no instance state, which
    /// also lets non-MainActor tests call it without an actor hop.
    nonisolated static func iTerm2WriteExpression(for key: String) -> String? {
        switch key.lowercased() {
        case "return", "enter":      return "(character id 13)"   // CR
        case "escape", "esc":        return "(character id 27)"   // ESC
        case "tab":                  return "(character id 9)"    // HT
        case "space":                return "(character id 32)"   // SP — toggles the highlighted checkbox in Ink multiselects
        // Arrow keys as CSI sequences (ESC [ A/B), same verbatim-byte approach as
        // shift+tab below. Ink TUIs (Claude Code) read these as up/down navigation.
        case "up":                   return #"((character id 27) & "[A")"#
        case "down":                 return #"((character id 27) & "[B")"#
        // Right-arrow (CSI C) — the primary accept-autocomplete key: zsh-autosuggestions,
        // fish, and Claude Code inline suggest all accept the greyed ghost text on Right.
        // Bytes derive from TerminalKeyBytes.csi(for: "right").
        case "right":                return #"((character id 27) & "[C")"#
        case "backspace", "delete":  return "(character id 127)"  // DEL
        case "ctrl+c":               return "(character id 3)"    // ETX / SIGINT
        case "ctrl+d":               return "(character id 4)"    // EOT / EOF
        // NAK — readline "kill backward" (clears prompt to start of line in
        // most TUI input layers, including Claude Code's Ink-based prompt).
        case "ctrl+u":               return "(character id 21)"
        // Shift+Tab is the standard CSI sequence ESC [ Z (`back-tab`). Used by
        // Claude Code to cycle the editing mode (normal → autoAccept → plan → normal).
        // iTerm2 writes the concatenated bytes verbatim — the TUI sees them as
        // the same keypress the user would have pressed on a real keyboard.
        case "shift+tab":            return #"((character id 27) & "[Z")"#
        default:                     return nil
        }
    }

    // MARK: - Scrollback (§38)

    /// Direction of scrollback navigation in a terminal window. Mapped to
    /// iTerm2's default menu shortcuts: Shift+PageUp/Down for one page,
    /// Cmd+Home/End for top/bottom. Phone-driven; the user pans the
    /// terminal panel and gets the corresponding action up here.
    enum ScrollDirection: String, Sendable, CaseIterable {
        case pageUp
        case pageDown
        case top
        case bottom

        /// Mac virtual keycode + modifier flags shipped to System Events.
        /// Pulled out as a pure mapping so the unit tests don't need to
        /// stand up an AppleScript runtime.
        var iTerm2Keystroke: (keyCode: Int, modifiers: [String]) {
            switch self {
            case .pageUp:   return (116, ["shift down"])      // Shift+PageUp
            case .pageDown: return (121, ["shift down"])      // Shift+PageDown
            case .top:      return (115, ["command down"])    // Cmd+Home
            case .bottom:   return (119, ["command down"])    // Cmd+End
            }
        }
    }

    /// Scroll the iTerm2 scrollback for a specific window. AppleScript
    /// path: activate iTerm2, walk window→tab→session to select the
    /// target session (so the menu shortcut applies to the right pane),
    /// then send the corresponding keystroke via System Events. (§38.)
    ///
    /// Terminal.app + Claude Desktop are not supported; phone UI should
    /// hide the scroll buttons for those host apps.
    @discardableResult
    func iterm2Scroll(_ direction: ScrollDirection,
                      to windowId: String,
                      iterm2SessionId: String?) async -> InjectionResult {
        if let refused = notRunningRefusal(op: "iterm2Scroll", windowId: windowId, terminalApp: .iterm2) {
            return refused
        }
        guard let sessionId = iterm2SessionId else {
            let err = "iTerm2 session not yet mapped for window \(windowId)"
            // iTerm2-only by construction — the phone hides scroll for other hosts.
            Self.logInjectionFailure(op: "iterm2Scroll", windowId: windowId,
                                     terminalApp: .iterm2, kind: .sessionNotFound,
                                     message: err)
            return InjectionResult(success: false, error: err, kind: .sessionNotFound)
        }
        let escapedId = escapeForAppleScript(sessionId)
        let (keyCode, modifiers) = direction.iTerm2Keystroke
        let modSuffix = modifiers.isEmpty ? "" : " using {\(modifiers.joined(separator: ", "))}"

        let script = """
        tell application id "com.googlecode.iterm2"
            set quipFound to false
            repeat with aWindow in windows
                tell aWindow
                    repeat with aTab in tabs
                        tell aTab
                            repeat with aSession in sessions
                                if unique id of aSession is "\(escapedId)" then
                                    select aSession
                                    set quipFound to true
                                    exit repeat
                                end if
                            end repeat
                        end tell
                        if quipFound then exit repeat
                    end repeat
                end tell
                if quipFound then exit repeat
            end repeat
            if not quipFound then
                error "Quip: iTerm2 session \(escapedId) not found"
            end if
            activate
        end tell
        delay 0.05
        tell application "System Events"
            tell process "iTerm2"
                key code \(keyCode)\(modSuffix)
            end tell
        end tell
        """
        return await executeAppleScriptOffMain(script, op: "iterm2Scroll", windowId: windowId,
                                               terminalApp: .iterm2,
                                               detail: "direction=\(direction.rawValue)")
    }

    // MARK: - Spawn Terminal

    /// Open a new terminal window, cd to a directory, and run `claude`.
    /// - Parameters:
    ///   - directory: The directory to change to
    ///   - terminalApp: Which terminal to open
    /// - Returns: Result indicating success or failure
    @discardableResult
    func spawnTerminal(in directory: String, terminalApp: TerminalApp) async -> InjectionResult {
        // Shell first, then AppleScript — the directory lands inside `cd "…"`,
        // so a `$` or a backtick in the path would otherwise expand or run.
        let escapedDir = escapeForAppleScript(escapeForShell(directory))
        let script: String

        switch terminalApp {
        case .claudeDesktop:
            return InjectionResult(success: false, error: "Cannot spawn a terminal inside Claude Desktop")

        case .terminal:
            script = """
            tell application "Terminal"
                activate
                do script "cd \\"\(escapedDir)\\" && claude"
            end tell
            """

        case .iterm2:
            script = """
            tell application id "com.googlecode.iterm2"
                activate
                create window with default profile
                tell current session of current window
                    write text "cd \\"\(escapedDir)\\" && claude"
                end tell
            end tell
            """
        }

        return await executeAppleScriptOffMain(script, op: "spawnTerminal", windowId: "-",
                                               terminalApp: nil, detail: "dir=\(directory)")
    }

    /// Open a new iTerm2 window (not tab), `cd` to the given directory, and
    /// run the given command. Like `spawnTerminal(in:terminalApp:)` but with
    /// a configurable command instead of hardcoded `claude`. Pass an empty
    /// string as `command` to land in a bare shell with no follow-on command.
    ///
    /// Terminal.app is not supported in this method — call `spawnTerminal` for
    /// that path, or wait for the Terminal.app branch to be added later (see
    /// wishlist).
    ///
    /// - Parameters:
    ///   - directory: Absolute path to `cd` to in the new window.
    ///   - command: Shell command to run after `cd`. Empty string means no command.
    ///   - terminalApp: Must be `.iterm2` — returns an error for `.terminal`.
    /// - Returns: Result indicating success or failure.
    @discardableResult
    func spawnWindow(in directory: String, command: String, terminalApp: TerminalApp) async -> InjectionResult {
        guard terminalApp == .iterm2 else {
            return InjectionResult(
                success: false,
                error: "spawnWindow only supports iTerm2 in v1; use spawnTerminal for Terminal.app"
            )
        }

        // Build the shell command: `cd "<dir>"` optionally followed by ` && <command>`.
        // Escape the directory and command for shell, then the whole composed string
        // gets escaped again for AppleScript string-literal safety.
        let shellDir = escapeForShell(directory)
        let shellCmd = escapeForShell(command)
        let composed: String
        if command.isEmpty {
            composed = "cd \"\(shellDir)\""
        } else {
            composed = "cd \"\(shellDir)\" && \(shellCmd)"
        }
        let scriptSafeComposed = escapeForAppleScript(composed)

        let script = """
        tell application id "com.googlecode.iterm2"
            activate
            create window with default profile
            tell current session of current window
                write text "\(scriptSafeComposed)"
            end tell
        end tell
        """

        return await executeAppleScriptOffMain(script, op: "spawnWindow", windowId: "-",
                                               terminalApp: nil,
                                               detail: "dir=\(directory) cmd=\(command)")
    }

    /// Destructively close an iTerm2 window whose title matches `windowName`.
    /// Iterates iTerm2's window list and closes the FIRST match — if two
    /// windows share a title, only one is closed (the one iTerm2 returns
    /// first, implementation-defined order). This limitation is documented
    /// on the wishlist for a proper AX-handle-based fix.
    ///
    /// Terminal.app is not supported in v1 — returns an error.
    ///
    /// Note on matching: iTerm2's AppleScript `id of window` returns iTerm2's
    /// own internal window identifier, NOT a `CGWindowID`, as proven
    /// empirically in commit `24e820f`. So we match by `name` (window title)
    /// instead, which IS a real string comparison.
    ///
    /// - Parameters:
    ///   - windowName: The window title to match. Passed through
    ///     `escapeForAppleScript` only — no shell escaping, because the
    ///     value is used as an AppleScript string literal, not a shell
    ///     fragment.
    ///   - terminalApp: Must be `.iterm2` — returns an error for `.terminal`.
    /// - Returns: Result indicating success or failure.
    @discardableResult
    func closeWindow(windowName: String, terminalApp: TerminalApp) async -> InjectionResult {
        guard terminalApp == .iterm2 else {
            return InjectionResult(
                success: false,
                error: "closeWindow only supports iTerm2 in v1"
            )
        }
        if let refused = notRunningRefusal(op: "closeWindow", windowId: windowName, terminalApp: .iterm2) {
            return refused
        }

        let escapedName = escapeForAppleScript(windowName)
        let script = """
        tell application id "com.googlecode.iterm2"
            try
                repeat with w in windows
                    if name of w is "\(escapedName)" then
                        close w
                        return
                    end if
                end repeat
            end try
        end tell
        """

        return await executeAppleScriptOffMain(script, op: "closeWindow", windowId: "-",
                                               terminalApp: nil, detail: "name=\(windowName)")
    }

    // MARK: - Read Terminal Content

    /// What one `readContent` call actually learned.
    ///
    /// The third case is the point. A cached iTerm2 session id that no longer
    /// resolves — the session was recreated, which is the self-healable failure
    /// this whole path exists to survive — used to be indistinguishable from a
    /// quiet terminal: the session walk found no match, fell off the end of the
    /// script, and returned `""` from a *successful* AppleScript run. Callers
    /// then reported "reads succeeded but the buffer stayed empty — the agent
    /// had nothing to say" about a window they could not read at all.
    enum ContentRead: Sendable, Equatable {
        /// The read worked. `""` here means the buffer really was empty.
        case ok(String)
        /// The AppleScript itself errored — usually a revoked Automation grant.
        case failed
        /// The script ran, but the session id we were given is not in iTerm2's
        /// window → tab → session tree (or we had none). Points at the session
        /// map, not at permissions.
        case sessionGone
        /// The terminal app itself is not running (or has not finished
        /// launching), so there is nothing to read and no script was sent —
        /// `tell application` would have LAUNCHED it. Not `.sessionGone`: that
        /// drives the session-heal path, and there is no session map to heal.
        case appNotRunning
    }

    /// Emitted by the iTerm2 read script when the session walk completes without
    /// matching, so "no such session" stops looking like "empty buffer".
    ///
    /// Compared against the RAW script output, before trimming or redaction, and
    /// only as a whole-string equality: a terminal that happened to display this
    /// token would also be displaying a prompt around it and so could not match.
    nonisolated static let sessionGoneSentinel = "___QUIP_SESSION_NOT_FOUND___"

    /// Read the visible/recent text content from a terminal window via AppleScript.
    ///
    /// Returns nil for both "could not look" and "the session is gone" — see
    /// `readContentDetailed` for the caller that needs to tell them apart.
    ///
    /// Synchronous, and therefore OFF-MAIN ONLY — every caller (the mode poll,
    /// the TTS/prompt scrapes, the request_content handler) already dispatches to
    /// a background queue, which is what makes this safe. It is also the script
    /// Quip runs most often: one per tracked window every 2s. Calling it on main
    /// would put the UI behind all of them.
    nonisolated func readContent(terminalApp: TerminalApp, cgWindowNumber: CGWindowID = 0, iterm2SessionId: String? = nil) -> String? {
        guard case .ok(let content) = readContentDetailed(terminalApp: terminalApp,
                                                          cgWindowNumber: cgWindowNumber,
                                                          iterm2SessionId: iterm2SessionId)
        else { return nil }
        return content
    }

    /// `readContent` without the lossy `String?` collapse. Same thread rules.
    /// `fullHistory` asks Terminal.app for the whole scrollback (`history`)
    /// instead of the visible screen (`contents`). Only the phone's
    /// `request_content` read wants it (GH #37); detectors keep reading the
    /// screen. iTerm2's `contents` already includes scrollback.
    ///
    /// `isRunning` / `run` are injectable so a test can assert that no script
    /// is sent when the terminal is not running (Q-98): this runs every 2s per
    /// tracked window and `tell application` launches a target that is not up.
    nonisolated func readContentDetailed(
        terminalApp: TerminalApp,
        cgWindowNumber: CGWindowID = 0,
        iterm2SessionId: String? = nil,
        fullHistory: Bool = false,
        isRunning: (String) -> Bool = WindowManager.isAppRunning(bundleId:),
        run: (String) -> AppleScriptRunner.Output = { AppleScriptRunner.run($0, cached: true) }
    ) -> ContentRead {
        // Before the switch, so an iTerm2 with no session id reports "not
        // running" rather than "session gone".
        if terminalApp != .claudeDesktop, !isRunning(terminalApp.bundleIdentifier) {
            return .appNotRunning
        }
        let script: String
        switch terminalApp {
        case .claudeDesktop:
            return .failed
        case .terminal:
            // Terminal.app's AppleScript `id of window` IS the CGWindowID —
            // verified against CGWindowListCopyWindowInfo (ids 72 and 968 matched
            // exactly on two live windows). That makes an exact per-window read
            // possible, and it reads a window that isn't frontmost just fine.
            //
            // It matters because the old `contents of front window` made every
            // Terminal.app read window-blind: with two windows open, the prompt
            // scrape that drives push notifications, the mode poll, and answer
            // re-validation could all be looking at a different window than the
            // one they were asked about. (iTerm2 has targeted by session id all
            // along — this closes the same hole for Terminal.app.)
            //
            // `front window` stays as the fallback for a caller that has no
            // window number, which is what every caller used to get anyway.
            script = Self.terminalAppReadScript(windowNumber: cgWindowNumber, fullHistory: fullHistory)
        case .iterm2:
            // Read falls under the same "don't guess" rule as sendText. Without
            // a verified session id, the old fallback returned the contents of
            // whichever iTerm2 window happened to be frontmost — that's how
            // the phone ended up displaying another window's buffer while the
            // user thought they were looking at their selection.
            //
            // No id is the same class of answer as an id that no longer
            // resolves: the session map, not permissions.
            guard let sessionId = iterm2SessionId else { return .sessionGone }
            let escapedId = sessionId
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            // window → tab → session — see sendText for why the shortcut
            // `sessions of w` can't be used here.
            script = """
            tell application id "com.googlecode.iterm2"
                repeat with aWindow in windows
                    tell aWindow
                        repeat with aTab in tabs
                            tell aTab
                                repeat with aSession in sessions
                                    if unique id of aSession is "\(escapedId)" then
                                        tell aSession
                                            return contents
                                        end tell
                                    end if
                                end repeat
                            end tell
                        end repeat
                    end tell
                end repeat
                -- Walking off the end means the id is stale (session recreated),
                -- NOT that the buffer is empty. Returning "" here made those two
                -- indistinguishable to every caller.
                return "\(Self.sessionGoneSentinel)"
            end tell
            """
        }

        let result = run(script)
        if result.failed { return .failed }
        guard let raw = result.stringValue else { return .failed }
        // Checked against the raw output, before trimming/redaction, so neither
        // transform can hide or manufacture the marker.
        if raw == Self.sessionGoneSentinel { return .sessionGone }
        // Redact HERE, not at the broadcast, so the Mac reasons over exactly the
        // bytes the phone was shown. Prompt fingerprints are hashes of on-screen
        // text: the phone can only ever hash redacted content, so if the Mac
        // re-hashed the raw buffer, any prompt containing something the redactor
        // rewrites would never re-validate and every answer to it would be
        // dropped as "Prompt changed — not sent". One canonical form removes the
        // whole class. `redact` is a fixed set of regex substitutions — same
        // input, same output — so hashes stay stable.
        return .ok(SecretRedactor.redact(Self.trimTrailingBlankLines(raw)))
    }

    /// The AppleScript that reads a Terminal.app window. `contents` is "the
    /// currently visible contents of the tab"; `history` is "the contents of
    /// the entire scrolling buffer" (Terminal's scripting dictionary). Both
    /// live on the tab, so read the window's selected tab.
    nonisolated static func terminalAppReadScript(windowNumber: CGWindowID, fullHistory: Bool) -> String {
        // The visible-screen form is unchanged from before GH #37, since the
        // prompt detectors depend on it.
        let target: (String) -> String = { window in
            fullHistory ? "history of selected tab of \(window)" : "contents of \(window)"
        }
        guard windowNumber != 0 else {
            return """
            tell application "Terminal"
                return \(target("front window"))
            end tell
            """
        }
        return """
        tell application "Terminal"
            if (exists window id \(windowNumber)) then
                return \(target("window id \(windowNumber)"))
            end if
            return \(target("front window"))
        end tell
        """
    }

    /// Drop the blank lines a terminal pads its buffer with below the last
    /// painted row.
    ///
    /// This is not cosmetic. Both terminals return the FULL window height, so a
    /// prompt drawn near the top of a tall window sits dozens of blank lines
    /// above the end of the string — past `NumberedPromptDetector.scanLineLimit`,
    /// which only ever looks at the trailing lines. Every detector then reports
    /// "no prompt": one-tap answers got dropped as "Prompt changed — not sent"
    /// (the phone hashes the TRIMMED content it was sent, the Mac re-hashed the
    /// padded one and got nil) and multi-select fell through to the typed-text
    /// path. Trimming here — the single choke point every reader goes through —
    /// keeps all consumers looking at the same shape the phone does.
    nonisolated static func trimTrailingBlankLines(_ content: String) -> String {
        var lines = content.components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Capture Window Screenshot

    // Screenshot capture is requested repeatedly (every window-content refresh)
    // and independently PER WINDOW, so a persistent cause — a revoked Screen
    // Recording grant fails EVERY call — would spam the log on a per-frame
    // cadence if we logged unconditionally. Log state *transitions* instead:
    // the first failure, any change of cause, and the recovery.
    //
    // The state MUST be keyed by window. A single global "last failure" slot
    // (the first cut of this) alternates failure/recovery every cycle whenever
    // one window fails while another succeeds — worse than no dedup, and the
    // "recovered" line is a lie while capture is still broken elsewhere. The
    // cause string likewise carries no window-identifying data (no id, no tmp
    // path), so two windows failing the same way compare equal.
    nonisolated private static let captureGate = LogTransitionGate<CGWindowID>()

    nonisolated private static func reportCaptureFailure(
        window: CGWindowID,
        cause: String?,
        severity: QuipLog.Severity = .error,
        hint: String = ""
    ) {
        switch captureGate.evaluate(window, cause: cause) {
        case .stayQuiet:
            return
        case .report:
            guard let cause else { return } // unreachable: .report implies a cause
            QuipLog.write(
                severity: severity, subsystem: "screenshot",
                message: "screencapture failed for window \(window): \(cause). "
                       + "The phone will show no screenshot for it.\(hint)",
                to: LogPaths.webSocketPath
            )
        case .reportRecovery:
            QuipLog.write(
                severity: .info, subsystem: "screenshot",
                message: "screencapture recovered for window \(window)",
                to: LogPaths.webSocketPath
            )
        }
    }

    /// Attached only to causes that really do point at TCC. A window that closes
    /// mid-capture also makes `screencapture` exit non-zero, and dressing that
    /// benign race up as a lost Screen Recording grant sends the reader hunting
    /// a permission bug that isn't there.
    nonisolated private static let screenRecordingHint =
        " Most common cause: Quip lost its Screen Recording grant "
        + "(System Settings > Privacy & Security > Screen Recording)."

    /// Capture a screenshot of a specific window via the `screencapture` CLI.
    /// Returns base64-encoded PNG data, or nil on failure.
    ///
    /// Every failure exit here used to return a bare `nil`, so a window that
    /// wouldn't capture was indistinguishable from one that had nothing to show
    /// — and the overwhelmingly likely cause (a Screen Recording TCC grant lost
    /// on a Mac rebuild) left no trace anywhere.
    nonisolated func captureWindowScreenshot(cgWindowNumber: CGWindowID) -> String? {
        guard cgWindowNumber != 0 else { return nil } // no window — nothing to capture
        let tmpPath = NSTemporaryDirectory() + "quip_capture_\(cgWindowNumber).png"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-l", "\(cgWindowNumber)", "-x", "-o", tmpPath]
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            // Key the cause on the error's SHAPE (domain + code), never on its
            // interpolation. `process.run()` throws a Cocoa NSError, and
            // interpolating an NSError renders its userInfo dictionary — whose
            // key order is not stable. Measured: 50 identical NSErrors produce
            // 40 distinct strings. A gate whose cause never compares equal never
            // suppresses, so `\(error)` here would silently defeat the throttle
            // and flood this 0.5s-per-window path. (`StableCause` does this for
            // errors that reach a gate through a shared path.)
            let ns = error as NSError
            Self.reportCaptureFailure(
                window: cgWindowNumber,
                cause: "could not launch /usr/sbin/screencapture (\(ns.domain) \(ns.code))"
            )
            return nil
        }
        guard process.terminationStatus == 0 else {
            // A window that closes while we're capturing it exits non-zero too,
            // and that race is ordinary — .warn, and no TCC accusation. A grant
            // that's actually gone shows up as the exit-0-no-file case below,
            // or as this failing for every window at once.
            Self.reportCaptureFailure(
                window: cgWindowNumber,
                cause: "screencapture exited \(process.terminationStatus)",
                severity: .warn,
                hint: " Usually the window closed mid-capture; if every window "
                    + "fails this way, suspect Screen Recording."
            )
            return nil
        }
        defer { try? FileManager.default.removeItem(atPath: tmpPath) }
        guard let data = FileManager.default.contents(atPath: tmpPath) else {
            // Exit code 0 but no file on disk is the classic silent-TCC-denial
            // shape: screencapture "succeeds" and writes nothing.
            Self.reportCaptureFailure(
                window: cgWindowNumber,
                cause: "screencapture exited 0 but wrote no file",
                hint: Self.screenRecordingHint
            )
            return nil
        }
        Self.reportCaptureFailure(window: cgWindowNumber, cause: nil) // success — announces recovery
        // `screencapture` writes a full-resolution (Retina) PNG — commonly
        // 1–10 MiB — but the phone only renders a window thumbnail. Over remote
        // links (Tailscale/tunnel) full-res frames saturate the pipe and stall
        // the socket, and per-frame transfer time IS the window-update latency.
        // 1400px / q0.72 JPEG keeps terminal text crisp at ~80–160 KB. The
        // phone's `UIImage(data:)` decodes JPEG and PNG alike — no protocol
        // change. Raw bytes only if re-encoding somehow fails.
        return Self.downscaledJPEGBase64(data, maxPixel: 1400, quality: 0.72)
            ?? data.base64EncodedString()
    }

    /// Downscale `imageData` so its longest side is ≤ `maxPixel`, re-encode as
    /// JPEG at `quality`, return base64. ImageIO is thread-safe, so this is fine
    /// on the off-main path `captureWindowScreenshot` runs on. nil on failure.
    private nonisolated static func downscaledJPEGBase64(_ imageData: Data, maxPixel: Int, quality: Double) -> String? {
        guard let src = CGImageSourceCreateWithData(imageData as CFData, nil) else { return nil }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, thumb, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (out as Data).base64EncodedString()
    }

    // MARK: - Helpers

    /// Build a System Events keystroke AppleScript targeting the correct terminal window.
    ///
    /// For iTerm2 with a non-zero `cgWindowNumber`, emits a `repeat with w in windows`
    /// loop that selects the window whose id matches the CGWindowID before sending
    /// the System Events keystroke. This mirrors the same window-targeting pattern
    /// `sendText` already uses for iTerm2 (see the `.iterm2` branch of `sendText`)
    /// and prevents keystrokes from landing in the wrong iTerm2 window when
    /// multiple are open.
    ///
    /// For Terminal.app, or for iTerm2 with `cgWindowNumber == 0`, falls back to
    /// bare `activate` on the app, which targets whichever window is currently
    /// frontmost within that process. Terminal.app window targeting is tracked
    /// as a separate wishlist item because Terminal.app's AppleScript window
    /// model doesn't expose CGWindowID directly.
    private func keystrokeScript(key: String, using modifiers: String, terminalApp: TerminalApp, cgWindowNumber: CGWindowID, windowIndex: Int) -> String {
        let appName = terminalApp.rawValue

        // A key with a known virtual keycode is injected as `key code N` (special
        // keys: return/escape/tab/delete/arrows); everything else is typed as a
        // literal `keystroke "x"`. Driving this off keyCodeFor (not a parallel
        // list) means the two can't drift — and an unmapped "special" key falls
        // to a visible literal keystroke instead of silently injecting keycode 0
        // (= the `a` key).
        let keystrokeCmd: String
        if let code = Self.keyCodeFor(key) {
            keystrokeCmd = modifiers.isEmpty
                ? "key code \(code)"
                : "key code \(code) using {\(modifiers)}"
        } else {
            keystrokeCmd = modifiers.isEmpty
                ? "keystroke \"\(key)\""
                : "keystroke \"\(key)\" using {\(modifiers)}"
        }

        // NOTE on window targeting: an earlier version of this function tried
        // to iterate iTerm2's windows and `select` one whose `id` matched the
        // CGWindowID, so the keystroke would land in a specific window even
        // when multiple iTerm2 windows were open. That DIDN'T WORK — iTerm2's
        // AppleScript `id of window` returns iTerm2's internal window
        // identifier, NOT a CGWindowID, so the repeat loop silently never
        // matched. Combined with a removed `delay 0.1`, keystrokes were
        // firing before iTerm2 was even frontmost.
        //
        // For now, we rely on `windowManager.focusWindow(windowId)` (called
        // from the caller) to AX-raise the target window, and `delay 0.1`
        // here to give that raise time to propagate. Multi-iTerm2-window
        // targeting is a wishlist item — it needs a different identifier
        // like iTerm2 session unique id, or a lower-level AX-based keystroke
        // injection that bypasses System Events entirely.
        return """
        tell application "\(appName)" to activate
        delay 0.1
        tell application "System Events"
            tell process "\(appName)"
                \(keystrokeCmd)
            end tell
        end tell
        """
    }

    /// Map key names to macOS virtual key codes, or nil for an unmapped key.
    /// `nonisolated static` + internal so the table is unit-testable (mirrors
    /// `iTerm2WriteExpression`). Returning nil (not 0) stops `keystrokeScript`
    /// from silently injecting keycode 0 — the `a` key — for an unknown key.
    nonisolated static func keyCodeFor(_ key: String) -> Int? {
        switch key.lowercased() {
        case "return", "enter": return 36
        case "escape", "esc": return 53
        case "tab": return 48
        case "delete": return 51
        case "space": return 49
        case "down": return 125
        case "up": return 126
        case "right": return 124
        case "left": return 123
        default: return nil
        }
    }

    /// Escape text for use inside AppleScript string literals
    private func escapeForAppleScript(_ text: String) -> String {
        Self.escapeForAppleScriptStatic(text)
    }

    /// Static variant so pure script builders (e.g. `pasteTextScript`) can
    /// produce the same escape without needing an instance. `nonisolated`
    /// to let unit tests call without hopping the main actor.
    nonisolated static func escapeForAppleScriptStatic(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Escape a string for safe interpolation into a shell command that's
    /// itself embedded in an AppleScript `write text` or `do script` call.
    /// Handles backslashes, double-quotes, dollar signs, and backticks —
    /// the characters that would otherwise let a shell expansion or command
    /// substitution leak into what should be a literal.
    ///
    /// Apply this BEFORE `escapeForAppleScript` — the shell safety happens
    /// at the shell level, and then the whole resulting string gets escaped
    /// again for the AppleScript string literal.
    private func escapeForShell(_ text: String) -> String {
        Self.escapeForShellStatic(text)
    }

    /// Same rule, callable without an instance — the sidebar's "spawn a
    /// terminal here" action builds its own AppleScript and needs it too.
    /// `nonisolated` so tests and non-main-actor callers can reach it.
    nonisolated static func escapeForShellStatic(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
    }

    /// Execute an AppleScript and return the result.
    ///
    /// Synchronous, and therefore OFF-MAIN ONLY (`AppleScriptRunner.run` blocks
    /// on the shared serial queue). `pasteText` is the one caller that qualifies
    /// — it is nonisolated and runs on `pasteInjectQueue`. Everything reachable
    /// from the main actor goes through `executeAppleScriptOffMain`.
    nonisolated private func executeAppleScript(_ source: String, op: String,
                                                windowId: String,
                                                terminalApp: TerminalApp?,
                                                detail: String = "") -> InjectionResult {
        if source.contains("tell application \"System Events\"") {
            Self.wakeDisplayForKeystrokes()
        }
        let result = AppleScriptRunner.run(source)

        if let message = result.errorMessage {
            let kind = Self.classifyAppleScriptError(message)
            // This is the path EVERY classified failure takes, TCC denials
            // included — the one case injection.log exists to make greppable.
            // It used to pass the whole prose context as `op` and "-" for the
            // window and app, so the primary lines were both unparseable and
            // missing data every caller already had in hand.
            Self.logInjectionFailure(op: op, windowId: windowId,
                                     terminalApp: terminalApp, kind: kind,
                                     message: message, detail: detail)
            return InjectionResult(success: false, error: message, kind: kind)
        }

        return InjectionResult(success: true, error: nil)
    }

    // Reused across calls so repeated sends refresh one assertion instead of
    // stacking new ones. Touched from the injection queues;
    // IOPMAssertionDeclareUserActivity tolerates the race.
    nonisolated(unsafe) private static var userActivityAssertion: IOPMAssertionID = 0

    /// System Events keystrokes are silently dropped while the display is
    /// asleep — and when the phone reaches the Mac remotely it's usually in
    /// DarkWake with the display off. Synthetic events don't count as user
    /// activity, so nothing wakes it: AppleScript reports success, the text
    /// goes nowhere. Declaring user activity brings the Mac to FullWake with
    /// the display on (same as touching the mouse); then wait for it before
    /// typing. iTerm2's `write text` doesn't need this — it skips the HID path.
    /// Blocks up to 3s, so off-main only (it runs from `executeAppleScript`).
    nonisolated static func wakeDisplayForKeystrokes() {
        IOPMAssertionDeclareUserActivity("Quip typing from phone" as CFString,
                                         kIOPMUserActiveLocal, &userActivityAssertion)
        let deadline = Date().addingTimeInterval(3)
        while CGDisplayIsAsleep(CGMainDisplayID()) != 0, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    /// `executeAppleScript` for @MainActor callers — same script, same serial
    /// queue, but main *awaits* rather than blocks. Everything the phone can
    /// trigger (send_text, quick actions, spawn/close, scroll) lands here, and
    /// all of it is latency-critical: the person who tapped is watching. If main
    /// blocked instead, it would wait out every mode poll already on the queue,
    /// and — when the target terminal is wedged, or the Automation consent dialog
    /// is up and unanswered — the whole AppleEvent timeout with it.
    nonisolated private func executeAppleScriptOffMain(_ source: String, op: String,
                                                       windowId: String,
                                                       terminalApp: TerminalApp?,
                                                       detail: String = "") async -> InjectionResult {
        await AppleScriptRunner.offMain {
            self.executeAppleScript(source, op: op, windowId: windowId,
                                    terminalApp: terminalApp, detail: detail)
        }
    }
}
