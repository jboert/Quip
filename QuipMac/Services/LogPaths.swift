import Foundation

/// Canonical on-disk locations for Quip's append-only diagnostic logs.
///
/// These used to live in `/tmp/`, which is world-readable on shared hosts and
/// gets wiped on reboot — taking the breadcrumbs that explain "what happened
/// last time" with it. They now live under Apple's `~/Library/Logs/Quip/`
/// convention, which `Console.app` indexes and which survives reboots.
///
/// Each accessor calls `ensureDirectoryExists()` on read, so the first writer
/// to touch a path creates the parent directory. Failures are swallowed — a
/// logger that crashes the app on a disk-full event isn't doing its job.
enum LogPaths {
    /// Default ceiling for a single diagnostic log. Past this, the file is
    /// rolled to `<path>.1` and a fresh one starts. One generation is kept:
    /// these are debugging breadcrumbs, not an audit trail, and `push.log`
    /// had reached 231 MB unbounded.
    static let maxLogBytes = 16 * 1024 * 1024

    /// Roll `path` to `path + ".1"` when it exceeds `maxBytes`. Any previous
    /// `.1` is replaced. Returns true when a rotation happened.
    ///
    /// Failures are swallowed, consistent with the rest of this file: a logger
    /// must never take the app down. If the move fails the file simply keeps
    /// growing, which is the status quo.
    @discardableResult
    static func rotateIfNeeded(path: String, maxBytes: Int = maxLogBytes) -> Bool {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int,
              size > maxBytes else { return false }

        let rolled = path + ".1"
        try? fm.removeItem(atPath: rolled)
        do {
            try fm.moveItem(atPath: path, toPath: rolled)
            return true
        } catch {
            return false
        }
    }

    /// Parent directory for all Quip logs.
    ///
    /// Under XCTest the logs go to a scratch folder instead. The Mac tests are
    /// app-hosted, so every logger a test drives used to append to the
    /// owner's real logs: `swrm.log` carried 199 fake
    /// `cursor load failed for /Users/me/...` lines, which read like a real
    /// fault when debugging.
    static var directory: URL {
        if SingleInstanceGuard.isRunningTests {
            return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("QuipTestLogs", isDirectory: true)
        }
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library", isDirectory: true)
        return base.appendingPathComponent("Logs/Quip", isDirectory: true)
    }

    /// APNs push pipeline diagnostics. The "I didn't get a notification"
    /// debugging path lands here.
    static var pushPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("push.log").path
    }

    /// WebSocket handshake and message-arrival breadcrumbs. The
    /// "photo upload spins forever" debugging path lands here — see
    /// CLAUDE.md for the full pipeline checklist.
    static var webSocketPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("websocket.log").path
    }

    /// Kokoro TTS daemon lifecycle and synth events.
    static var kokoroPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("kokoro.log").path
    }

    /// Per-message text-land timing — one line per send_text completion with
    /// the routing path (pasteText / sendText), text length, and Mac-side
    /// processing time. Drives the latency-regression detector + the
    /// in-app diagnostics view.
    static var latencyPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("latency.log").path
    }

    /// Image upload pipeline diagnostics. One line per save/inject/ack/error
    /// so phone-side spinners can be traced without needing Xcode attached.
    static var imageUploadPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("image-upload.log").path
    }

    /// QA mode pair lifecycle: set/clear/lost events + per-tick broadcast
    /// filter counts. One line per event.
    static var qaModePath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("qa-mode.log").path
    }

    /// swrm board-integration tailer: per-project event-log tail lifecycle
    /// (start/stop), cursor advances, delivered events, and trigger
    /// firings. One line per event. See the swrm-board-integration PRD.
    static var swrmPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("swrm.log").path
    }

    /// CLI classification decisions — one line per on-demand `refreshCLIKind`
    /// (the just-in-time path PTT/send_text and image_upload take right before
    /// routing input). Records the chosen `CLIKind`, the prior cached kind, and
    /// the raw process `comm` list the classifier saw. This is the missing
    /// "why did voice land in the wrong place / nowhere" breadcrumb: a line
    /// reading `chosen=shell comms=[zsh|grok]` proves the classifier saw grok
    /// but returned shell (classifier bug), vs `comms=[zsh]` (process-tree walk
    /// missed the agent → stale PID), vs `chosen=grok` (paste/inject is at
    /// fault, not classification). One line per user action, not per poll.
    /// Whisper/WhisperKit model lifecycle. Its own file because the failure
    /// this exists to catch is a silent one: `setupWhisper` used to swallow the
    /// init error into `whisperStatusStore` and the phone banner, so the Mac
    /// had no record at all and a restart erased the evidence.
    static var whisperPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("whisper.log").path
    }

    /// Keystroke/text injection outcomes — one line per FAILED injection, with
    /// the operation, target window, terminal app, structured failure kind, and
    /// the AppleScript message.
    ///
    /// This file exists because the injector's only record used to be `print`,
    /// which reaches neither this directory nor the unified log: a Quip launched
    /// from Finder dropped every "iTerm2 session not yet mapped" and every TCC
    /// denial on the floor. The phone showed a red toast and the Mac kept no
    /// evidence at all, so "did the keystrokes land?" could only be answered by
    /// looking at the user's screen (2026-09-11).
    static var injectionPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("injection.log").path
    }

    /// Diagnostics the phone sends over the WebSocket (`phone_log`): which
    /// speech engine each dictation used, model readiness, flush timeouts.
    /// The phone's own decisions, readable without a cabled console.
    static var phonePath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("phone.log").path
    }

    /// Q-87: files Claude opened, their terminal and Preview-window matches,
    /// and the Settings switch's hook install/uninstall results.
    static var claudePreviewsPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("claude-previews.log").path
    }

    /// Live layout sync: one line per window an apply FAILED to move
    /// (`LAYOUT_APPLY failed …`) and one per app whose move/resize observer
    /// could not be created (`LAYOUT_OBSERVE failed …`, polled instead).
    /// Successes are not written.
    static var layoutPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("layout.log").path
    }

    static var classifyPath: String {
        ensureDirectoryExists()
        return directory.appendingPathComponent("classify.log").path
    }

    private static func ensureDirectoryExists() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}
