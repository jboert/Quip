// WindowObserver.swift
// QuipMac — Hears real windows move and resize, and reports where they settled

import AppKit
import ApplicationServices

/// One `AXObserver` per watched app, on the application element, listening
/// for window moved / resized. (No destroyed notification: on the application
/// element it does not fire for a window closing; the snapshot covers closes.) A mouse drag fires dozens of
/// notifications; they only restart a settle timer, and once the app has been
/// quiet for `LiveLayoutRules.settleDelay` (and the mouse button is up) the
/// notified elements are read once, off the main actor, and matched to the
/// tracked windows.
///
/// Apps whose observer cannot be created are left to the 2.0 s poll
/// (`LiveLayoutSync`), logged once per pid.
///
/// A single long-lived instance: the C callback reaches it through an
/// unretained pointer, which is only sound because it never goes away.
/// What `LiveLayoutSync` needs from the observer, so tests can hand it a fake
/// instead of a second real instance (whose unretained callback pointer could
/// dangle).
@MainActor
protocol WindowObserving: AnyObject {
    var onSettled: (@MainActor ([WindowObserver.Settled]) -> Void)? { get set }
    func track(_ windows: [WindowObserver.Tracked], livePids: Set<pid_t>)
    func stopAll()
    func hasObserver(for pid: pid_t) -> Bool
}

@MainActor
final class WindowObserver: WindowObserving {
    static let shared = WindowObserver()

    /// A window to report on, copied off `ManagedWindow` on the main actor.
    struct Tracked: Equatable, Sendable {
        let id: String
        let pid: pid_t
        let windowNumber: CGWindowID
        let title: String
        let app: String
    }

    /// A window's frame after it stopped moving, re-read from CG.
    struct Settled: Equatable, Sendable {
        let id: String
        let frame: CGRect
    }

    var onSettled: (@MainActor ([Settled]) -> Void)?

    private struct PidObserver {
        let observer: AXObserver
        let source: CFRunLoopSource
    }

    /// AX objects created on the AX queue, carried to the main actor once.
    private final class ObserverBox: @unchecked Sendable {
        let observer: AXObserver
        init(_ observer: AXObserver) { self.observer = observer }
    }

    private final class ElementsBox: @unchecked Sendable {
        let elements: [AXUIElement]
        init(_ elements: [AXUIElement]) { self.elements = elements }
    }

    private enum Creation: Sendable {
        case created(ObserverBox)
        case failed(String)
    }

    private var observers: [pid_t: PidObserver] = [:]
    private var creating: Set<pid_t> = []
    /// Pids whose observer could not be created; logged once, polled instead.
    private var failedPids: Set<pid_t> = []
    private var tracked: [String: Tracked] = [:]
    private var pendingElements: [pid_t: [AXUIElement]] = [:]
    private var settleGeneration: [pid_t: Int] = [:]

    /// Private: the C callback holds an UNRETAINED pointer to the instance,
    /// so only the immortal `shared` may ever register an observer. Tests use
    /// a fake behind `WindowObserving`.
    private init() {}

    func hasObserver(for pid: pid_t) -> Bool { observers[pid] != nil }

    /// Watch exactly these windows. Observers for pids no longer watched, or
    /// gone from the snapshot (`livePids`), are reaped; pids are recycled, so
    /// a failure remembered for a dead pid is forgotten with it.
    func track(_ windows: [Tracked], livePids: Set<pid_t>) {
        tracked = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let wanted = Set(windows.map(\.pid)).intersection(livePids)
        for pid in Array(observers.keys) where !wanted.contains(pid) { remove(pid) }
        failedPids.formIntersection(livePids)
        // Without the grant every AddNotification fails; wait for it rather
        // than writing a failure line per app.
        guard AXIsProcessTrusted() else { return }
        for window in windows where wanted.contains(window.pid) {
            let pid = window.pid
            guard observers[pid] == nil, !creating.contains(pid), !failedPids.contains(pid) else { continue }
            create(pid: pid, app: window.app)
        }
    }

    func stopAll() {
        for pid in Array(observers.keys) { remove(pid) }
        tracked = [:]
        pendingElements = [:]
    }

    // MARK: - Lifecycle

    private func create(pid: pid_t, app: String) {
        creating.insert(pid)
        // The pointer crosses to the AX queue as bits: the instance is
        // immortal (`shared`), so an unretained reference cannot dangle.
        let refBits = Int(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        LayoutAXQueue.queue.async { [self] in
            let creation = WindowObserver.makeObserver(pid: pid, refBits: refBits)
            Task { @MainActor in self.install(pid: pid, app: app, creation) }
        }
    }

    private func install(pid: pid_t, app: String, _ creation: Creation) {
        creating.remove(pid)
        switch creation {
        case .failed(let reason):
            if failedPids.insert(pid).inserted {
                LayoutLog.write(LayoutLog.observeFailedLine(pid: pid, app: app, reason: reason))
            }
        case .created(let box):
            // Reaped while it was being made: drop it.
            guard tracked.values.contains(where: { $0.pid == pid }), observers[pid] == nil else { return }
            let source = AXObserverGetRunLoopSource(box.observer)
            // Common modes, so notifications still arrive while a menu or a
            // drag in Quip's own window is tracking the run loop.
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            observers[pid] = PidObserver(observer: box.observer, source: source)
        }
    }

    private func remove(_ pid: pid_t) {
        if let entry = observers.removeValue(forKey: pid) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), entry.source, .commonModes)
        }
        pendingElements[pid] = nil
        settleGeneration[pid] = nil
    }

    /// Runs on the AX queue. AddNotification is a round trip to the app.
    nonisolated private static func makeObserver(pid: pid_t, refBits: Int) -> Creation {
        var created: AXObserver?
        let status = AXObserverCreate(pid, { _, element, _, refcon in
            guard let refcon else { return }
            let manager = Unmanaged<WindowObserver>.fromOpaque(refcon).takeUnretainedValue()
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)
            nonisolated(unsafe) let element = element
            // The run-loop source is on the main run loop (install), so this
            // callback is on the main thread.
            MainActor.assumeIsolated {
                manager.note(element: element, pid: pid)
            }
        }, &created)
        guard status == .success, let observer = created else {
            return .failed("AXObserverCreate \(status.rawValue)")
        }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, LayoutAXQueue.messagingTimeout)
        let refcon = UnsafeMutableRawPointer(bitPattern: refBits)
        func add(_ name: String) -> AXError {
            AXObserverAddNotification(observer, appElement, name as CFString, refcon)
        }
        func ok(_ error: AXError) -> Bool { error == .success || error == .notificationAlreadyRegistered }
        let moved = add(kAXWindowMovedNotification)
        let resized = add(kAXWindowResizedNotification)
        guard ok(moved) || ok(resized) else {
            return .failed("AXObserverAddNotification moved=\(moved.rawValue) resized=\(resized.rawValue)")
        }
        return .created(ObserverBox(observer))
    }

    // MARK: - Notifications

    private func note(element: AXUIElement, pid: pid_t) {
        guard observers[pid] != nil else { return }
        var elements = pendingElements[pid] ?? []
        if !elements.contains(where: { CFEqual($0, element) }), elements.count < 16 {
            elements.append(element)
        }
        pendingElements[pid] = elements
        scheduleSettle(pid)
    }

    private func scheduleSettle(_ pid: pid_t) {
        let generation = (settleGeneration[pid] ?? 0) + 1
        settleGeneration[pid] = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: LiveLayoutRules.settleDelay)
            self?.settle(pid, generation: generation)
        }
    }

    private func settle(_ pid: pid_t, generation: Int) {
        guard settleGeneration[pid] == generation else { return }
        // Still holding the window: the drag has not ended, however still the
        // mouse is. Read it when the button comes up.
        if NSEvent.pressedMouseButtons & 1 != 0 {
            scheduleSettle(pid)
            return
        }
        let elements = ElementsBox(pendingElements.removeValue(forKey: pid) ?? [])
        let windows = tracked.values.filter { $0.pid == pid }
        guard !elements.elements.isEmpty, !windows.isEmpty else { return }
        Task { @MainActor [weak self] in
            let settled = await LayoutAXQueue.run { WindowObserver.resolve(elements, windows) }
            guard let self, !settled.isEmpty, self.observers[pid] != nil else { return }
            self.onSettled?(settled)
        }
    }

    /// Runs on the AX queue. Each notified element is read once and matched
    /// against the live CG bounds of the app's tracked windows with the same
    /// rule focus uses (`resolveAXWindow`). An element that matches no
    /// window, or more than one, is ignored rather than guessed.
    nonisolated private static func resolve(_ box: ElementsBox, _ windows: [Tracked]) -> [Settled] {
        let live: [(Tracked, CGRect)] = windows.compactMap { window in
            WindowManager.liveBounds(for: window.windowNumber).map { (window, $0) }
        }
        var settled: [Settled] = []
        for element in box.elements {
            let candidate = LayoutAXQueue.candidate(of: element)
            let hits = live.filter { window, bounds in
                let target = WindowManager.AXFocusTarget(origin: bounds.origin, size: bounds.size, title: window.title)
                if case .unique = WindowManager.resolveAXWindow(target: target, candidates: [candidate]) { return true }
                return false
            }
            guard hits.count == 1 else { continue }
            let (window, bounds) = hits[0]
            if !settled.contains(where: { $0.id == window.id }) {
                settled.append(Settled(id: window.id, frame: bounds))
            }
        }
        return settled
    }
}
