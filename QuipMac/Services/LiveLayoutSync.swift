// LiveLayoutSync.swift
// QuipMac — Keeps the layout preview and the real windows the same, both ways

import AppKit
import Observation

/// Live two-way sync (docs/superpowers/specs/2026-12-11-mac-live-layout-sync-design.md).
///
/// - Preview → screen: gestures in the main window's preview apply at once
///   (`apply`, `reorder`), through `WindowManager.apply`.
/// - Screen → preview: a settled move/resize (from `WindowObserver`, or the
///   2.0 s poll for apps without an observer) rewrites that window's entry in
///   `LayoutState.customFrames`. It never moves a window and never touches the
///   order, so nothing ever moves in response to another window moving.
///
/// App-wide, so the preview stays true while the main window is closed.
@MainActor
@Observable
final class LiveLayoutSync {
    @ObservationIgnored private weak var windowManager: WindowManager?
    @ObservationIgnored private var layoutState: LayoutState?
    @ObservationIgnored private let observer: any WindowObserving
    /// Each enabled window's bounds at the previous snapshot, for the poll
    /// fallback's "did it move" test.
    @ObservationIgnored private var lastPolled: [String: CGRect] = [:]

    /// Whether the primary mouse button is down. A seam so unit tests do not
    /// read the real hardware state.
    @ObservationIgnored private let isMouseDown: @MainActor () -> Bool

    init(observer: any WindowObserving = WindowObserver.shared,
         isMouseDown: @escaping @MainActor () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }) {
        self.observer = observer
        self.isMouseDown = isMouseDown
    }

    /// Idempotent: the app attaches at launch, the main window again on appear.
    func attach(windowManager: WindowManager, layoutState: LayoutState) {
        guard self.windowManager == nil else { return }
        self.windowManager = windowManager
        self.layoutState = layoutState
        windowManager.onSnapshotApplied = { [weak self] in self?.windowListDidChange() }
        observer.onSettled = { [weak self] settled in self?.handleSettled(settled) }
        windowListDidChange()
    }

    // MARK: - Screen → preview

    /// After every snapshot, a Live toggle, a display pick or an enable
    /// change: keep the observers on the right windows, fold in moves the
    /// poll saw for apps without an observer, and give every enabled window
    /// on the display an entry from its real bounds. Never moves a window.
    func windowListDidChange() {
        guard let windowManager, let layoutState else { return }
        // A window that closed mid-gesture must not stay "in the preview's
        // hands" and be ignored from then on.
        if let held = layoutState.interactingWindowId,
           !windowManager.windows.contains(where: { $0.id == held }) {
            layoutState.interactingWindowId = nil
        }
        guard layoutState.isLiveSyncEnabled,
              let display = layoutState.selectedDisplay(in: windowManager.displays) else {
            observer.stopAll()
            lastPolled = [:]
            return
        }
        let area = windowManager.layoutRect(for: display, area: .visible)
        let onDisplay = layoutState.enabledWindows(in: windowManager)
        observer.track(onDisplay.map {
            WindowObserver.Tracked(id: $0.id, pid: $0.pid, windowNumber: $0.windowNumber,
                                   title: $0.name, app: $0.app)
        }, livePids: Set(windowManager.windows.map(\.pid)))

        var frames = layoutState.customFrames
        var changed = false
        let now = Date()
        let mouseDown = isMouseDown()
        let onDisplayIDs = Set(onDisplay.map(\.id))
        let single = windowManager.displays.count <= 1
        var polled: [String: CGRect] = [:]
        for window in windowManager.windows where window.isEnabled {
            polled[window.id] = window.bounds
            guard let last = lastPolled[window.id],
                  !LiveLayoutRules.edgesMatch(last, window.bounds) else { continue }
            // Mid-drag, or in the preview's hands: look again next snapshot.
            if mouseDown || window.id == layoutState.interactingWindowId {
                polled[window.id] = last
                continue
            }
            // Observed apps report through the observer; the poll's snapshot
            // can be seconds older than what the observer read. And a window
            // Quip just moved is the apply's to report.
            guard !observer.hasObserver(for: window.pid) else { continue }
            // Keep the old bounds while Quip's own move is in flight, so a
            // real move in the same window is still seen once the guard ends
            // (a move Quip made reads back as already shown: no change).
            if windowManager.layoutEchoGuard.isGuarded(window.id, now: now) {
                polled[window.id] = last
                continue
            }
            let displayID = single ? display.id : window.displayID
            if let next = LiveLayoutRules.applyingScreenFrame(
                id: window.id, frame: window.bounds, displayID: displayID,
                selectedDisplayID: display.id, area: area, customFrames: frames) {
                frames = next
                changed = true
            }
        }
        lastPolled = polled

        // A window that left this display leaves its preview. Windows that
        // are not enabled keep whatever they had.
        if !single {
            for window in windowManager.windows where window.isEnabled && !onDisplayIDs.contains(window.id) {
                if frames.removeValue(forKey: window.id) != nil { changed = true }
            }
        }
        if let seeded = LiveLayoutRules.seeding(onDisplay.map { (id: $0.id, bounds: $0.bounds) },
                                                area: area, customFrames: frames) {
            frames = seeded
            changed = true
        }
        if changed { layoutState.customFrames = frames }
    }

    /// Live switched on or off. Clears any gesture left hanging, then
    /// seeds (on) or stops the observers (off).
    func liveSyncToggled() {
        layoutState?.interactingWindowId = nil
        windowListDidChange()
    }

    private func handleSettled(_ settled: [WindowObserver.Settled]) {
        guard let windowManager, let layoutState, layoutState.isLiveSyncEnabled,
              let display = layoutState.selectedDisplay(in: windowManager.displays) else { return }
        let area = windowManager.layoutRect(for: display, area: .visible)
        let displays = windowManager.cgDisplayRects()
        let now = Date()
        var frames = layoutState.customFrames
        var changed = false
        for item in settled {
            lastPolled[item.id] = item.frame
            guard item.id != layoutState.interactingWindowId,
                  !windowManager.layoutEchoGuard.isEcho(item.id, frame: item.frame, now: now) else { continue }
            let displayID = displays.count <= 1
                ? display.id
                : LiveLayoutRules.displayID(for: item.frame, displays: displays)
            if let next = LiveLayoutRules.applyingScreenFrame(
                id: item.id, frame: item.frame, displayID: displayID,
                selectedDisplayID: display.id, area: area, customFrames: frames) {
                frames = next
                changed = true
            }
        }
        if changed { layoutState.customFrames = frames }
        // A window that changed display drops out of the list on the next
        // snapshot; fetch it now rather than in up to 2 s.
        if changed { windowManager.refreshWindowListOffMain() }
    }

    // MARK: - Preview → screen

    /// Apply the preview's frames to the real windows on the selected display:
    /// all enabled windows when `ids` is nil, else just those. Returns false
    /// when Accessibility is not granted (nothing moved).
    ///
    /// With Live on, the applied frames are also written into
    /// `customFrames`, so the preview is drawn from them and not from the
    /// window order, and read-back replaces any the app refused.
    @discardableResult
    func apply(_ ids: Set<String>?, reason: LayoutApplyReason) -> Bool {
        guard let windowManager, let layoutState,
              let display = layoutState.selectedDisplay(in: windowManager.displays) else { return true }
        let enabled = layoutState.enabledWindows(in: windowManager)
        let frames = layoutState.currentFrames(for: enabled)
        var targets: [String: NormalizedRect] = [:]
        for (index, window) in enabled.enumerated() where index < frames.count {
            if let ids, !ids.contains(window.id) { continue }
            targets[window.id] = frames[index]
        }
        let area = windowManager.layoutRect(for: display, area: .visible)
        let applied = windowManager.apply(frames: targets, on: display, area: .visible, reason: reason) {
            [weak layoutState] corrections in
            guard let layoutState, layoutState.isLiveSyncEnabled else { return }
            // The tile under the cursor stays where the user is putting it.
            for (id, real) in corrections where id != layoutState.interactingWindowId {
                if let rect = LiveLayoutRules.normalized(real, in: area) { layoutState.customFrames[id] = rect }
            }
        }
        if applied && layoutState.isLiveSyncEnabled {
            for (id, rect) in targets { layoutState.customFrames[id] = rect }
        }
        return applied
    }

    /// A finished reorder drag with Live on: the two windows trade rects and
    /// numbers, and exactly those two move.
    @discardableResult
    func reorder(_ first: String, with second: String) -> Bool {
        guard let windowManager, let layoutState else { return true }
        let enabled = layoutState.enabledWindows(in: windowManager)
        let frames = layoutState.currentFrames(for: enabled)
        var effective: [String: NormalizedRect] = [:]
        for (index, window) in enabled.enumerated() where index < frames.count {
            effective[window.id] = frames[index]
        }
        layoutState.customFrames = LiveLayoutRules.swappingRects(
            first, second, effective: effective, customFrames: layoutState.customFrames)
        windowManager.swapOrder(first, with: second)
        return apply([first, second], reason: .previewReorder)
    }
}
