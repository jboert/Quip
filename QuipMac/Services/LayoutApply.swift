// LayoutApply.swift
// QuipMac — The one path that moves real windows to layout frames.
//
// The main window's Arrange, saved presets, the menu-bar Arrange, the phone's
// arrange command and the live preview all come through
// `WindowManager.apply(frames:on:area:reason:)`, so normalized → CG conversion
// lives in one place. The Accessibility work runs on a serial queue off the
// main actor: AX round trips are slow on a busy Mac, and Quip's "crashes" have
// always been main-actor hangs.

import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - Inputs

/// Which part of a display a layout fills.
enum LayoutArea: Sendable {
    /// The display's `visibleFrame` (below the menu bar, beside the Dock).
    /// The main window's preview, Arrange and live sync all use this, both
    /// ways, so a frame read back from the screen maps onto the same tile.
    case visible
    /// The display's whole frame. The phone's arrange command and the
    /// menu-bar Arrange keep targeting this, exactly as before.
    case full
}

/// Why frames are being applied. Only applies started from the main window
/// register expected frames with the loop guard; the phone's and the menu
/// bar's results are meant to reach the preview as ordinary screen moves.
enum LayoutApplyReason: String, Sendable {
    case arrange, preset, layoutMode, resetSizes, previewResize, previewReorder
    case menuBar = "menu-bar"
    case phone

    var registersExpectedFrames: Bool {
        switch self {
        case .menuBar, .phone: return false
        default: return true
        }
    }
}

/// One window to move, with everything the AX queue needs copied off the
/// main actor first.
struct WindowMoveTarget: Sendable, Equatable {
    let id: String
    let app: String
    let title: String
    let pid: pid_t
    let windowNumber: CGWindowID
    let frame: CGRect
}

struct WindowMoveFailure: Sendable, Equatable {
    let id: String
    let app: String
    let reason: String
}

/// The AX side of an apply, behind a protocol so tests record calls instead
/// of moving real windows.
protocol WindowFrameApplying: Sendable {
    /// Whether Accessibility is granted. Checked silently: the prompting
    /// variant fires the system dialog on every call.
    func isTrusted() -> Bool
    /// Move and resize every target. Returns the ones that failed.
    func move(_ targets: [WindowMoveTarget]) async -> [WindowMoveFailure]
    /// The windows' real frames now, keyed by id. A window CG no longer knows
    /// is absent.
    func liveFrames(of targets: [WindowMoveTarget]) async -> [String: CGRect]
}

// MARK: - Plan

enum LayoutApplyPlan {
    /// Normalized frames → move targets inside `area`, in window-list order.
    /// `missing` lists ids that are not (or no longer) in the window list.
    static func targets(frames: [String: NormalizedRect],
                        windows: [ManagedWindow],
                        area: CGRect) -> (targets: [WindowMoveTarget], missing: [String]) {
        var targets: [WindowMoveTarget] = []
        var seen = Set<String>()
        for window in windows {
            guard let rect = frames[window.id] else { continue }
            seen.insert(window.id)
            targets.append(WindowMoveTarget(
                id: window.id, app: window.app, title: window.name,
                pid: window.pid, windowNumber: window.windowNumber,
                frame: LiveLayoutRules.cgRect(rect, in: area)
            ))
        }
        let missing = frames.keys.filter { !seen.contains($0) }.sorted()
        return (targets, missing)
    }
}

// MARK: - Log

/// `~/Library/Logs/Quip/layout.log`: one line per FAILED window move, in the
/// `injection.log` style. Successes are not logged.
enum LayoutLog {
    static func applyFailedLine(window: String, app: String, trigger: LayoutApplyReason, reason: String) -> String {
        "LAYOUT_APPLY failed window=\(KeystrokeInjector.injectionLogToken(window)) "
            + "app=\(KeystrokeInjector.injectionLogToken(app)) trigger=\(trigger.rawValue) "
            + "reason=\"\(KeystrokeInjector.injectionLogValue(reason))\""
    }

    static func observeFailedLine(pid: pid_t, app: String, reason: String) -> String {
        "LAYOUT_OBSERVE failed pid=\(pid) app=\(KeystrokeInjector.injectionLogToken(app)) "
            + "action=poll-fallback reason=\"\(KeystrokeInjector.injectionLogValue(reason))\""
    }

    static func write(_ line: String) {
        QuipLog.write(severity: .error, subsystem: "layout", message: line, to: LogPaths.layoutPath)
    }
}

// MARK: - Accessibility implementation

/// The one serial queue every live-layout AX read and write runs on, so
/// applies, read-backs and observer reads never interleave.
enum LayoutAXQueue {
    static let queue = DispatchQueue(label: "com.quip.layout.ax", qos: .userInitiated)
    /// Bound on one AX round trip to another app. The default is 6 s; a hung
    /// app must not stall every other window's move behind it.
    static let messagingTimeout: Float = 0.5

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    /// Position, size and title of one AX element. Any can be unreadable.
    static func candidate(of element: AXUIElement) -> WindowManager.AXCandidate {
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        var candidate = WindowManager.AXCandidate()
        var posRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
           let value = posRef, CFGetTypeID(value) == AXValueGetTypeID() {
            var point = CGPoint.zero
            AXValueGetValue(value as! AXValue, .cgPoint, &point)
            candidate.origin = point
        }
        var sizeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let value = sizeRef, CFGetTypeID(value) == AXValueGetTypeID() {
            var size = CGSize.zero
            AXValueGetValue(value as! AXValue, .cgSize, &size)
            candidate.size = size
        }
        var titleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success {
            candidate.title = titleRef as? String
        }
        return candidate
    }
}

struct AXWindowFrameApplier: WindowFrameApplying {
    func isTrusted() -> Bool { AXIsProcessTrusted() }

    func move(_ targets: [WindowMoveTarget]) async -> [WindowMoveFailure] {
        await LayoutAXQueue.run { targets.compactMap(Self.moveOne) }
    }

    func liveFrames(of targets: [WindowMoveTarget]) async -> [String: CGRect] {
        await LayoutAXQueue.run {
            var frames: [String: CGRect] = [:]
            for target in targets {
                if let rect = WindowManager.liveBounds(for: target.windowNumber) { frames[target.id] = rect }
            }
            return frames
        }
    }

    /// Move and resize one window. The AX element is found from the window's
    /// LIVE CG bounds and title (`resolveAXWindow`), never from the 2.0 s
    /// poll's `bounds`, and never by falling back to the app's first window:
    /// a guess moved some other window the user did not touch.
    private static func moveOne(_ target: WindowMoveTarget) -> WindowMoveFailure? {
        func fail(_ reason: String) -> WindowMoveFailure {
            WindowMoveFailure(id: target.id, app: target.app, reason: reason)
        }
        guard let live = WindowManager.liveBounds(for: target.windowNumber) else {
            return fail("window-gone")
        }
        let appElement = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appElement, LayoutAXQueue.messagingTimeout)
        var windowsRef: CFTypeRef?
        let attrResult = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        guard attrResult == .success, let axWindows = windowsRef as? [AXUIElement] else {
            return fail("ax-windows-failed(\(attrResult.rawValue))")
        }
        let candidates = axWindows.map(LayoutAXQueue.candidate(of:))
        let wanted = WindowManager.AXFocusTarget(origin: live.origin, size: live.size, title: target.title)
        let element: AXUIElement
        switch WindowManager.resolveAXWindow(target: wanted, candidates: candidates) {
        case .unique(let index): element = axWindows[index]
        case .ambiguous(let indexes): return fail("ax-match-ambiguous(\(indexes.count))")
        case .none: return fail("ax-match-none")
        }

        // Size, position, size. Moving first can be refused or clipped when
        // the old size does not fit at the new origin (and across displays);
        // the second size catches an app that clamped the first one against
        // the window's old position.
        var size = target.frame.size
        var position = target.frame.origin
        guard let sizeValue = AXValueCreate(.cgSize, &size),
              let posValue = AXValueCreate(.cgPoint, &position) else { return fail("ax-value-create") }
        let firstSize = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeValue)
        let pos = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, posValue)
        let secondSize = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeValue)
        if pos != .success { return fail("set-position-failed(\(pos.rawValue))") }
        if firstSize != .success && secondSize != .success {
            return fail("set-size-failed(\(secondSize.rawValue))")
        }
        return nil
    }
}

// MARK: - WindowManager entry point

extension WindowManager {
    /// The rect a display's layout fills, in CG space. The one place a
    /// display becomes a layout area.
    func layoutRect(for display: DisplayInfo, area: LayoutArea) -> CGRect {
        let primary = NSScreen.screens.first?.frame ?? display.frame
        let frame = area == .visible ? display.visibleFrame : display.frame
        return LiveLayoutRules.layoutRect(displayFrame: frame, primaryFrame: primary)
    }

    /// Move the listed windows to their normalized frames on `display`.
    ///
    /// Returns false, moving nothing, when Accessibility is not granted, so
    /// every caller can say so instead of silently doing nothing. Otherwise
    /// returns at once: the AX work runs off the main actor. About 300 ms
    /// after the moves, each window's real frame is read back and
    /// `onReadBack` gets those that differ from their target by more than
    /// the tolerance (minimum size, cell snapping). Failures go to
    /// `layout.log`.
    @discardableResult
    func apply(frames: [String: NormalizedRect],
               on display: DisplayInfo,
               area: LayoutArea,
               reason: LayoutApplyReason,
               onReadBack: (@MainActor ([String: CGRect]) -> Void)? = nil) -> Bool {
        let applier = frameApplier
        // Silent check — the prompting variant fires the Accessibility dialog
        // EVERY call until granted, so a phone user spamming the arrange button
        // got the dialog on every tap. The one-time prompt is done from
        // `promptForAccessibilityIfNeeded()` at app launch.
        guard applier.isTrusted() else { return false }

        let plan = LayoutApplyPlan.targets(frames: frames, windows: windows,
                                           area: layoutRect(for: display, area: area))
        for id in plan.missing {
            LayoutLog.write(LayoutLog.applyFailedLine(window: id, app: "-", trigger: reason,
                                                      reason: "not-in-window-list"))
        }
        let targets = plan.targets
        guard !targets.isEmpty else { return true }
        if reason.registersExpectedFrames {
            let now = Date()
            for target in targets { layoutEchoGuard.expect(target.id, frame: target.frame, now: now) }
        }

        Task { @MainActor [weak self] in
            let failures = await applier.move(targets)
            for failure in failures {
                LayoutLog.write(LayoutLog.applyFailedLine(window: failure.id, app: failure.app,
                                                          trigger: reason, reason: failure.reason))
            }
            try? await Task.sleep(for: LiveLayoutRules.readBackDelay)
            let actual = await applier.liveFrames(of: targets)
            guard let self else { return }
            var corrections: [String: CGRect] = [:]
            let now = Date()
            for target in targets {
                if reason.registersExpectedFrames {
                    self.layoutEchoGuard.noteReadBack(target.id, actual: actual[target.id], now: now)
                }
                if let real = LiveLayoutRules.readBackCorrection(target: target.frame, actual: actual[target.id]) {
                    corrections[target.id] = real
                }
            }
            onReadBack?(corrections)
            self.refreshWindowListOffMain()
        }
        return true
    }

    /// Fetch the CG window list off the main actor, then apply it on main —
    /// the same pair the 2.0 s poll uses, without its AppleScript fetches.
    func refreshWindowListOffMain() {
        let fetch = snapshotFetcher
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let snapshot = fetch() else { return }
            Task { @MainActor in self?.applyWindowSnapshot(snapshot) }
        }
    }
}
