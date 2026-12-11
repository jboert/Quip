// ClaudeModeDetector.swift
// QuipMac — Scrapes Claude Code's current mode (normal / plan / autoAccept) from
// the terminal buffer of each enabled window. Foundation for shortcut features
// like real plan-mode cycling (#6) and context-aware prompt-response buttons (#18).
//
// Design:
//   - Reading the terminal buffer costs ~50-200ms per window (AppleScript hop to
//     iTerm2), so the poll cadence here is deliberately slower (2s) than
//     TerminalStateDetector's 0.25s. Mode changes are rare — caused only by the
//     user pressing Shift+Tab — and a 2s detection latency is invisible in practice.
//   - All buffer reads happen on a background queue; the main-actor state is only
//     touched for publishing results.
//   - Only the LAST ~40 lines of the buffer are scanned: Claude Code renders its
//     mode indicator in the status/footer region, and scanning prose anywhere
//     earlier would false-positive on transcripts that mention "plan mode on"
//     in a code block or chat history.

import CoreGraphics
import Foundation
import Observation

enum ClaudeModeScanner {
    /// Scan terminal buffer text for Claude Code's current mode indicator.
    /// Returns `nil` if no indicator was found (treat as "unknown" / "not a Claude session").
    /// Only the tail of the buffer is inspected — see `tailLineCount` rationale above.
    ///
    /// Cycle order (Shift+Tab): normal → autoAccept → plan → normal. In normal mode
    /// neither "plan mode on" nor "auto-accept edits on" is visible, so returning .normal
    /// requires a positive signal that Claude Code is present AND neither string is in the
    /// tail. We conservatively return nil when neither indicator is found — callers can
    /// decide to treat nil as "normal mode" if they also have confirmation (e.g. isThinking)
    /// that Claude is running in that window.
    static func detect(in bufferText: String, tailLineCount: Int = 40) -> ClaudeMode? {
        // Take the last N lines — everything above is old prose that could
        // false-positive on literal mentions of "plan mode on".
        let lines = bufferText.split(separator: "\n", omittingEmptySubsequences: false)
        let tail = lines.suffix(tailLineCount).joined(separator: "\n").lowercased()

        // Check plan mode first — if both strings appeared (shouldn't happen),
        // plan is the more specific state and wins.
        if tail.contains("plan mode on") {
            return .plan
        }
        if tail.contains("auto-accept edits on") {
            return .autoAccept
        }
        return nil
    }
}

@MainActor
@Observable
final class ClaudeModeDetector {

    /// Maps window IDs to their last-detected Claude mode. Windows not in the
    /// dict (or mapped to nil) either haven't been scanned yet or aren't running
    /// Claude Code at all.
    var windowModes: [String: ClaudeMode] = [:]

    /// Fires with (windowId, oldMode, newMode) whenever a window's mode changes
    /// (including first-detection transitions from nil → a value).
    var onModeChange: ((String, ClaudeMode?, ClaudeMode?) -> Void)?

    /// Fires with (windowId, content) for every SUCCESSFUL buffer read.
    ///
    /// This poll is already the most expensive read in the app — one
    /// AppleScript per tracked window every 2s — so the output-activity signal
    /// rides it rather than paying for a second pass. A failed read is not
    /// reported at all: it is not evidence that the window stayed still.
    var onContentRead: ((String, String) -> Void)?

    /// Cadence at which each tracked window's terminal buffer is scanned.
    /// 2s is a deliberate compromise between latency and AppleScript cost —
    /// faster polling would starve the MainActor when many windows are open.
    var pollingInterval: TimeInterval = 2.0

    private var pollTimer: Timer?
    private let pollQueue = DispatchQueue(label: "quip.claude-mode-poll", qos: .utility,
                                          autoreleaseFrequency: .workItem)

    /// One pass at a time. The timer fires every 2s whether or not the last
    /// pass has finished, and a pass is one AppleScript read per tracked window
    /// behind every other script in the app. With nine iTerm2 windows a pass ran
    /// past 2s, so passes queued without bound (about 90 deep after 9 minutes),
    /// each read windows from a snapshot minutes old, keystrokes waited behind
    /// them, and the thread never idled to drain its autorelease pool
    /// (2026-12-08). The window poll has had the same gate since it moved onto
    /// the shared script queue; this poll did not.
    private let passGate = PollPassGate()

    /// Set of (windowId, terminalApp, windowNumber, iterm2SessionId) tuples to poll.
    /// Populated by the app (QuipMacApp.swift) via setTrackedWindows() each poll cycle.
    private var tracked: [TrackedWindow] = []

    struct TrackedWindow: Sendable {
        let windowId: String
        let terminalApp: TerminalApp
        let windowNumber: CGWindowID
        let iterm2SessionId: String?
    }

    /// Called by the app to refresh the set of windows to scan. Passing enabled
    /// windows only keeps the poll cost bounded to the windows the user actually cares about.
    func setTrackedWindows(_ windows: [TrackedWindow]) {
        tracked = windows
    }

    func startMonitoring(keystrokeInjector: KeystrokeInjector) {
        guard pollTimer == nil else { return }
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollingInterval, repeats: true) { [weak self] _ in
            // Timer fires on the main runloop; assumeIsolated keeps the
            // @MainActor pollOnce call legal under Swift 6 strict concurrency.
            MainActor.assumeIsolated {
                self?.pollOnce(keystrokeInjector: keystrokeInjector)
            }
        }
        print("[ClaudeModeDetector] Started monitoring (interval: \(pollingInterval)s)")
    }

    func stopMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
        print("[ClaudeModeDetector] Stopped monitoring")
    }

    private func pollOnce(keystrokeInjector: KeystrokeInjector) {
        // Skip this tick while the last pass is still reading: it publishes
        // when it lands, and the next tick is 2s away.
        guard passGate.begin() else { return }
        let gate = passGate
        let snapshot = tracked
        pollQueue.async { [weak self] in
            defer { gate.end() }
            guard let self else { return }
            var results: [(String, ClaudeMode?)] = []
            var reads: [(String, String)] = []
            for tw in snapshot {
                // This loop is the single biggest consumer of the shared serial
                // AppleScript queue: one script per tracked window, every 2s. The
                // queue is strict FIFO, so anything we enqueue now runs BEFORE a
                // keystroke the user is about to send — and a keystroke is
                // latency-critical (someone is holding a phone, waiting) while a
                // mode poll is not; a mode changes only when the user presses
                // Shift+Tab, and the next pass is 2s away. So yield the rest of
                // the pass: the windows we skip are picked up on the next tick,
                // and the results we already have are still published below.
                if AppleScriptRunner.isUserScriptPending { break }
                // `Detailed` so a failed read or a dead session id does not
                // arrive as an empty buffer: mode detection treats "" as "no
                // indicator", which is harmless, but reporting "" as CONTENT
                // would make an unreadable window look like one that just
                // cleared its screen — i.e. maximally active.
                let read = keystrokeInjector.readContentDetailed(
                    terminalApp: tw.terminalApp,
                    cgWindowNumber: tw.windowNumber,
                    iterm2SessionId: tw.iterm2SessionId
                )
                let content = if case .ok(let value) = read { value } else { "" }
                let mode = ClaudeModeScanner.detect(in: content)
                if case .ok = read { reads.append((tw.windowId, content)) }
                results.append((tw.windowId, mode))
            }
            let observedReads = reads
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                for (windowId, content) in observedReads {
                    self.onContentRead?(windowId, content)
                }
                for (windowId, newMode) in results {
                    let oldMode = self.windowModes[windowId]
                    if oldMode != newMode {
                        self.windowModes[windowId] = newMode
                        self.onModeChange?(windowId, oldMode, newMode)
                    }
                }
            }
        }
    }
}

/// A slot one poll pass holds from start to finish. `begin()` is false while a
/// pass holds it, and the caller then skips its tick instead of queueing
/// another pass behind the running one. Locked, because the pass ends on the
/// poll queue and the next tick asks on main.
final class PollPassGate: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = false

    /// Claim the slot. False when a pass is still running.
    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if inFlight { return false }
        inFlight = true
        return true
    }

    func end() {
        lock.lock()
        defer { lock.unlock() }
        inFlight = false
    }
}
