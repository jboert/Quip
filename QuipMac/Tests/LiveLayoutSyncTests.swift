import XCTest
@testable import Quip

/// Live two-way sync between the layout preview and the real windows
/// (docs/superpowers/specs/2026-12-11-mac-live-layout-sync-design.md).
/// No test here moves a real window: the apply path runs against a recorder.
@MainActor
final class LiveLayoutSyncTests: XCTestCase {

    // MARK: - Arrange re-tiles in Live mode

    /// In Live mode every window's frame is seeded from where it really is,
    /// so an Arrange that kept those frames re-applied the jammed layout and
    /// nothing moved (owner, 2026-12-11: "the windows are jammed"). Arrange
    /// with Live on lays the windows out by the selected layout.
    func test_arrangeWithLiveOn_dropsSeededFrames() {
        let seeded = ["a": NormalizedRect(x: 0.5, y: 0, width: 0.1, height: 1)]
        XCTAssertTrue(LiveLayoutRules.framesForArrange(customFrames: seeded, isLive: true).isEmpty)
    }

    /// With Live off the frames are the user's own plan, so Arrange keeps them.
    func test_arrangeWithLiveOff_keepsHandDraggedFrames() {
        let planned = ["a": NormalizedRect(x: 0.5, y: 0, width: 0.1, height: 1)]
        XCTAssertEqual(LiveLayoutRules.framesForArrange(customFrames: planned, isLive: false).keys.sorted(), ["a"])
    }

    // MARK: - Only on-screen windows get a layout slot

    /// An enabled window on another desktop (or minimized) took a column, so
    /// five visible windows were squeezed into the right half of the display
    /// (owner, 2026-12-11: "the windows are jammed"; 3440 / 10 = 344 pt each).
    func test_enabledWindows_skipsWindowsNotOnScreen() {
        let wm = manager(windows: ["a", "b", "c"], applier: RecordingApplier())
        wm.windows[1].isOnVisibleScreen = false
        let state = LayoutState(defaults: defaults)
        XCTAssertEqual(state.enabledWindows(in: wm).map(\.id), ["a", "c"])
        XCTAssertEqual(state.currentFrames(for: state.enabledWindows(in: wm)).count, 2)
    }

    // MARK: - The mode picker shows a mode only while the preview matches it

    /// With Live on, the preview shows where the windows really are. After a
    /// real window was moved by hand the tab still said "Columns" over a
    /// non-column picture (handoff 2026-12-11: "the mode picker lies").
    func test_matchesMode_noHandFrames_isTrue() {
        let wm = manager(windows: ["a", "b"], applier: RecordingApplier())
        let state = LayoutState(defaults: defaults)
        XCTAssertTrue(state.previewMatchesMode(for: state.enabledWindows(in: wm)))
    }

    func test_matchesMode_framesEqualToTheLayout_isTrue() {
        let wm = manager(windows: ["a", "b"], applier: RecordingApplier())
        let state = LayoutState(defaults: defaults)
        let enabled = state.enabledWindows(in: wm)
        let columns = LayoutCalculator.calculate(mode: .columns, windowCount: 2)
        state.customFrames = ["a": columns[0], "b": columns[1]]
        XCTAssertTrue(state.previewMatchesMode(for: enabled))
    }

    /// iTerm snaps to its cell grid, so a window a few points off its column
    /// still reads as that column.
    func test_matchesMode_withinTolerance_isTrue() {
        let wm = manager(windows: ["a", "b"], applier: RecordingApplier())
        let state = LayoutState(defaults: defaults)
        let columns = LayoutCalculator.calculate(mode: .columns, windowCount: 2)
        var snapped = columns[1]
        snapped.width -= 0.004
        state.customFrames = ["a": columns[0], "b": snapped]
        XCTAssertTrue(state.previewMatchesMode(for: state.enabledWindows(in: wm)))
    }

    func test_matchesMode_windowMovedByHand_isFalse() {
        let wm = manager(windows: ["a", "b"], applier: RecordingApplier())
        let state = LayoutState(defaults: defaults)
        let columns = LayoutCalculator.calculate(mode: .columns, windowCount: 2)
        state.customFrames = ["a": columns[0], "b": NormalizedRect(x: 0.2, y: 0.1, width: 0.5, height: 0.6)]
        XCTAssertFalse(state.previewMatchesMode(for: state.enabledWindows(in: wm)))
    }

    /// The same picture is Columns, not Rows.
    func test_matchesMode_otherMode_isFalse() {
        let wm = manager(windows: ["a", "b"], applier: RecordingApplier())
        let state = LayoutState(defaults: defaults)
        let columns = LayoutCalculator.calculate(mode: .columns, windowCount: 2)
        state.customFrames = ["a": columns[0], "b": columns[1]]
        state.layoutMode = .rows
        XCTAssertFalse(state.previewMatchesMode(for: state.enabledWindows(in: wm)))
    }

    /// Picking the mode the tab already holds re-lays the windows out, so it
    /// must drop the hand frames; picking another mode just switches.
    func test_pickMode_sameModeWhileMoved_isReapply() {
        XCTAssertEqual(LiveLayoutRules.pick(.columns, current: .columns), .reapply)
        XCTAssertEqual(LiveLayoutRules.pick(.rows, current: .columns), .switchTo(.rows))
    }

    // MARK: - Dropping a tile on empty space moves the window there

    /// A tile dropped on empty space keeps its size and moves by the drag.
    func test_moved_keepsSizeAndShiftsOrigin() {
        let r = LiveLayoutRules.moved(NormalizedRect(x: 0.5, y: 0, width: 0.1, height: 1), dx: -0.4, dy: 0)
        XCTAssertEqual(r.x, 0.1, accuracy: 1e-9)
        XCTAssertEqual(r.y, 0, accuracy: 1e-9)
        XCTAssertEqual(r.width, 0.1, accuracy: 1e-9)
        XCTAssertEqual(r.height, 1, accuracy: 1e-9)
    }

    /// A drop past the edge stops at the edge instead of pushing the window
    /// off the display.
    func test_moved_staysOnDisplay() {
        let r = LiveLayoutRules.moved(NormalizedRect(x: 0.5, y: 0.5, width: 0.2, height: 0.4), dx: 0.9, dy: -0.9)
        XCTAssertEqual(r.x, 0.8, accuracy: 1e-9)
        XCTAssertEqual(r.y, 0, accuracy: 1e-9)
        XCTAssertEqual(r.width, 0.2, accuracy: 1e-9)
    }

    // MARK: - Fixtures

    /// Records what an apply asked for instead of calling Accessibility.
    private final class RecordingApplier: WindowFrameApplying, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[WindowMoveTarget]] = []
        var trusted = true
        var onMove: (@Sendable () -> Void)?

        func isTrusted() -> Bool { trusted }
        func move(_ targets: [WindowMoveTarget]) async -> [WindowMoveFailure] {
            lock.withLock { recorded.append(targets) }
            onMove?()
            return []
        }
        func liveFrames(of targets: [WindowMoveTarget]) async -> [String: CGRect] { [:] }
        var moves: [[WindowMoveTarget]] { lock.withLock { recorded } }
    }

    /// Stands in for `WindowObserver.shared`: records what it was asked to
    /// watch and never registers a real AX observer.
    private final class FakeObserver: WindowObserving {
        var onSettled: (@MainActor ([WindowObserver.Settled]) -> Void)?
        var tracked: [[WindowObserver.Tracked]] = []
        var observedPids: Set<pid_t> = []
        func track(_ windows: [WindowObserver.Tracked], livePids: Set<pid_t>) { tracked.append(windows) }
        func stopAll() {}
        func hasObserver(for pid: pid_t) -> Bool { observedPids.contains(pid) }
    }

    private static let suiteName = "com.quip.mac.tests.live-layout"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = TestSafeDefaults.suite("live-layout")
        defaults.removePersistentDomain(forName: Self.suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: Self.suiteName)
        defaults = nil
        super.tearDown()
    }

    private func window(_ id: String, number: CGWindowID, enabled: Bool = true,
                        bounds: CGRect = CGRect(x: 0, y: 0, width: 100, height: 100),
                        displayID: String? = "d1") -> ManagedWindow {
        var w = ManagedWindow(id: id, name: id, app: "Test", subtitle: "",
                              cwdPath: nil, bundleId: "com.test", icon: nil,
                              isEnabled: enabled, assignedColor: "#000000",
                              pid: 1, windowNumber: number, bounds: bounds,
                              iterm2SessionId: nil, iterm2Tty: nil,
                              isOnVisibleScreen: true)
        w.displayID = displayID
        return w
    }

    /// One display, the real primary, so `layoutRect` flips against itself.
    private func primaryDisplay() -> WindowManager.DisplayInfo {
        let frame = NSScreen.screens.first?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        return WindowManager.DisplayInfo(id: "d1", name: "Primary", frame: frame, isPrimary: true,
                                         visibleFrame: CGRect(x: frame.minX, y: frame.minY + 50,
                                                              width: frame.width, height: frame.height - 75))
    }

    private func manager(windows ids: [String], applier: RecordingApplier) -> WindowManager {
        let wm = WindowManager(defaults: defaults)
        wm.frameApplier = applier
        // Never read the real CG window list from a unit test.
        wm.snapshotFetcher = { nil }
        wm.displays = [primaryDisplay()]
        wm.windows = ids.enumerated().map { window($1, number: CGWindowID($0 + 1)) }
        wm.setOrder(ids)
        return wm
    }

    private func assertRect(_ r: NormalizedRect?, _ x: Double, _ y: Double, _ w: Double, _ h: Double,
                            file: StaticString = #filePath, line: UInt = #line) {
        guard let r else { return XCTFail("no rect", file: file, line: line) }
        XCTAssertEqual(r.x, x, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(r.y, y, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(r.width, w, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(r.height, h, accuracy: 1e-9, file: file, line: line)
    }

    // MARK: - Coordinates

    /// A secondary display ABOVE the primary sits at negative CG y. The
    /// visible frame is flipped against the primary's full frame, and a frame
    /// read off the screen normalizes back to the rect that produced it.
    func test_secondaryAbovePrimary_roundTripsThroughTheVisibleFrame() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        // NSScreen space, y up: the secondary's bottom edge is the primary's top.
        let secondaryVisible = CGRect(x: 0, y: 900, width: 1920, height: 1055)
        let area = LiveLayoutRules.layoutRect(displayFrame: secondaryVisible, primaryFrame: primary)
        XCTAssertEqual(area, CGRect(x: 0, y: -1055, width: 1920, height: 1055))

        let tile = NormalizedRect(x: 0.25, y: 0.5, width: 0.25, height: 0.5)
        let cg = LiveLayoutRules.cgRect(tile, in: area)
        XCTAssertEqual(cg, CGRect(x: 480, y: -527.5, width: 480, height: 527.5))
        assertRect(LiveLayoutRules.normalized(cg, in: area), 0.25, 0.5, 0.25, 0.5)
    }

    func test_secondaryAbovePrimary_windowBelongsToTheSecondary() {
        let displays: [(id: String, isPrimary: Bool, rect: DisplayRect)] = [
            (id: "primary", isPrimary: true, rect: DisplayRect(x: 0, y: 0, width: 1440, height: 900)),
            (id: "top", isPrimary: false, rect: DisplayRect(x: 0, y: -1080, width: 1920, height: 1080)),
        ]
        XCTAssertEqual(LiveLayoutRules.displayID(for: CGRect(x: 100, y: -900, width: 600, height: 400),
                                                 displays: displays), "top")
        XCTAssertEqual(LiveLayoutRules.displayID(for: CGRect(x: 100, y: 100, width: 600, height: 400),
                                                 displays: displays), "primary")
    }

    func test_normalized_degenerateArea_isNil() {
        XCTAssertNil(LiveLayoutRules.normalized(CGRect(x: 0, y: 0, width: 10, height: 10), in: .zero))
    }

    // MARK: - Read-back

    func test_readBack_withinTolerance_keepsTheTarget() {
        let target = CGRect(x: 100, y: 100, width: 500, height: 400)
        XCTAssertNil(LiveLayoutRules.readBackCorrection(target: target, actual: target.offsetBy(dx: 2, dy: -2)))
        XCTAssertNil(LiveLayoutRules.readBackCorrection(target: target, actual: nil))
    }

    func test_readBack_beyondTolerance_reportsTheRealFrame() {
        let target = CGRect(x: 100, y: 100, width: 500, height: 400)
        // iTerm snapped the width to whole cells.
        let snapped = CGRect(x: 100, y: 100, width: 493, height: 400)
        XCTAssertEqual(LiveLayoutRules.readBackCorrection(target: target, actual: snapped), snapped)
    }

    // MARK: - Loop guard

    func test_guard_beforeReadBack_consumesEverything() {
        var guardrail = LayoutEchoGuard()
        let t0 = Date()
        guardrail.expect("a", frame: CGRect(x: 0, y: 0, width: 100, height: 100), now: t0)
        XCTAssertTrue(guardrail.isEcho("a", frame: CGRect(x: 40, y: 40, width: 10, height: 10), now: t0))
        XCTAssertFalse(guardrail.isEcho("b", frame: .zero, now: t0))
    }

    func test_guard_afterReadBack_consumesTargetAndSnappedOnly() {
        var guardrail = LayoutEchoGuard()
        let t0 = Date()
        let target = CGRect(x: 0, y: 0, width: 500, height: 400)
        let snapped = CGRect(x: 0, y: 0, width: 493, height: 400)
        guardrail.expect("a", frame: target, now: t0)
        guardrail.noteReadBack("a", actual: snapped, now: t0.addingTimeInterval(0.3))
        let t1 = t0.addingTimeInterval(0.5)
        XCTAssertTrue(guardrail.isEcho("a", frame: target.offsetBy(dx: 1, dy: 1), now: t1))
        XCTAssertTrue(guardrail.isEcho("a", frame: snapped, now: t1))
        // A real user move, outside tolerance, passes.
        XCTAssertFalse(guardrail.isEcho("a", frame: target.offsetBy(dx: 40, dy: 0), now: t1))
    }

    func test_guard_afterDeadline_passesEvenTheTarget() {
        var guardrail = LayoutEchoGuard()
        let t0 = Date()
        let target = CGRect(x: 0, y: 0, width: 500, height: 400)
        guardrail.expect("a", frame: target, now: t0)
        guardrail.noteReadBack("a", actual: target, now: t0.addingTimeInterval(0.3))
        XCTAssertTrue(guardrail.isGuarded("a", now: t0.addingTimeInterval(1.7)))
        XCTAssertFalse(guardrail.isEcho("a", frame: target, now: t0.addingTimeInterval(1.9)))
        XCTAssertFalse(guardrail.isGuarded("a", now: t0.addingTimeInterval(1.9)))
    }

    // MARK: - Screen → preview

    private let area = CGRect(x: 0, y: 25, width: 1000, height: 800)

    func test_screenFrame_writesTheRealFrameAndTouchesNothingElse() {
        let other = NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1)
        let next = LiveLayoutRules.applyingScreenFrame(
            id: "a", frame: CGRect(x: 100, y: 225, width: 300, height: 400),
            displayID: "d1", selectedDisplayID: "d1", area: area, customFrames: ["b": other])
        assertRect(next?["a"], 0.1, 0.25, 0.3, 0.5)
        assertRect(next?["b"], 0.5, 0, 0.5, 1)
    }

    func test_screenFrame_alreadyShown_isNoChange() {
        let shown = NormalizedRect(x: 0.1, y: 0.25, width: 0.3, height: 0.5)
        XCTAssertNil(LiveLayoutRules.applyingScreenFrame(
            id: "a", frame: CGRect(x: 101, y: 226, width: 299, height: 400),
            displayID: "d1", selectedDisplayID: "d1", area: area, customFrames: ["a": shown]))
    }

    func test_screenFrame_onAnotherDisplay_dropsTheEntry() {
        let shown = NormalizedRect(x: 0.1, y: 0.25, width: 0.3, height: 0.5)
        let next = LiveLayoutRules.applyingScreenFrame(
            id: "a", frame: CGRect(x: 3000, y: 0, width: 300, height: 400),
            displayID: "d2", selectedDisplayID: "d1", area: area, customFrames: ["a": shown])
        XCTAssertNotNil(next)
        XCTAssertNil(next?["a"])
        XCTAssertNil(LiveLayoutRules.applyingScreenFrame(
            id: "a", frame: .zero, displayID: "d2", selectedDisplayID: "d1", area: area, customFrames: [:]))
    }

    func test_seeding_fillsOnlyMissingEntriesFromRealBounds() {
        let kept = NormalizedRect(x: 0, y: 0, width: 0.5, height: 1)
        let next = LiveLayoutRules.seeding(
            [(id: "a", bounds: CGRect(x: 500, y: 25, width: 500, height: 800)),
             (id: "b", bounds: CGRect(x: 0, y: 0, width: 10, height: 10))],
            area: area, customFrames: ["b": kept])
        assertRect(next?["a"], 0.5, 0, 0.5, 1)
        assertRect(next?["b"], 0, 0, 0.5, 1)
        XCTAssertNil(LiveLayoutRules.seeding([(id: "b", bounds: .zero)], area: area, customFrames: ["b": kept]))
    }

    // MARK: - Preview → screen

    func test_swappingRects_tradesTheTwoAndNothingElse() {
        let effective = [
            "a": NormalizedRect(x: 0, y: 0, width: 0.2, height: 1),
            "b": NormalizedRect(x: 0.2, y: 0, width: 0.5, height: 1),
            "c": NormalizedRect(x: 0.7, y: 0, width: 0.3, height: 1),
        ]
        let next = LiveLayoutRules.swappingRects("a", "b", effective: effective, customFrames: [:])
        assertRect(next["a"], 0.2, 0, 0.5, 1)
        assertRect(next["b"], 0, 0, 0.2, 1)
        XCTAssertNil(next["c"])
    }

    func test_plan_convertsIntoTheAreaAndReportsUnknownIds() {
        let windows = [window("a", number: 1), window("b", number: 2)]
        let plan = LayoutApplyPlan.targets(
            frames: ["b": NormalizedRect(x: 0.5, y: 0, width: 0.5, height: 1),
                     "gone": NormalizedRect(x: 0, y: 0, width: 1, height: 1)],
            windows: windows, area: CGRect(x: 0, y: -1055, width: 1920, height: 1055))
        XCTAssertEqual(plan.targets.map(\.id), ["b"])
        XCTAssertEqual(plan.targets.first?.frame, CGRect(x: 960, y: -1055, width: 960, height: 1055))
        XCTAssertEqual(plan.targets.first?.windowNumber, 2)
        XCTAssertEqual(plan.missing, ["gone"])
    }

    func test_apply_withoutAccessibility_movesNothingAndSaysSo() {
        let applier = RecordingApplier()
        applier.trusted = false
        let wm = manager(windows: ["a"], applier: applier)
        XCTAssertFalse(wm.apply(frames: ["a": NormalizedRect(x: 0, y: 0, width: 1, height: 1)],
                                on: primaryDisplay(), area: .visible, reason: .previewResize))
        XCTAssertTrue(applier.moves.isEmpty)
        XCTAssertFalse(wm.layoutEchoGuard.isGuarded("a", now: Date()))
    }

    func test_apply_onlyPreviewAppliesRegisterExpectedFrames() {
        let applier = RecordingApplier()
        let wm = manager(windows: ["a", "b"], applier: applier)
        let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        XCTAssertTrue(wm.apply(frames: ["a": full], on: primaryDisplay(), area: .visible, reason: .previewResize))
        XCTAssertTrue(wm.apply(frames: ["b": full], on: primaryDisplay(), area: .full, reason: .phone))
        XCTAssertTrue(wm.layoutEchoGuard.isGuarded("a", now: Date()))
        XCTAssertFalse(wm.layoutEchoGuard.isGuarded("b", now: Date()))
    }

    /// A live reorder moves exactly the two windows that traded places, each
    /// to the other's rect, and renumbers them.
    func test_liveReorder_movesExactlyTheTwo() async {
        let applier = RecordingApplier()
        let moved = expectation(description: "move")
        applier.onMove = { moved.fulfill() }
        let ids = ["a", "b", "c", "d", "e"]
        let wm = manager(windows: ids, applier: applier)
        let state = LayoutState(defaults: defaults)
        state.selectedDisplayId = "d1"
        // Attach with Live off, then turn it on: the preview is the plain
        // five-column preset.
        state.isLiveSyncEnabled = false
        let sync = LiveLayoutSync(observer: FakeObserver(), isMouseDown: { false })
        sync.attach(windowManager: wm, layoutState: state)
        state.isLiveSyncEnabled = true

        XCTAssertTrue(sync.reorder("b", with: "d"))
        await fulfillment(of: [moved], timeout: 2)

        XCTAssertEqual(applier.moves.count, 1)
        XCTAssertEqual(Set(applier.moves[0].map(\.id)), ["b", "d"])
        XCTAssertEqual(wm.windows.map(\.id), ["a", "d", "c", "b", "e"])
        assertRect(state.customFrames["b"], 0.6, 0, 0.2, 1)
        assertRect(state.customFrames["d"], 0.2, 0, 0.2, 1)
        let area = wm.layoutRect(for: primaryDisplay(), area: .visible)
        let byID = Dictionary(uniqueKeysWithValues: applier.moves[0].map { ($0.id, $0.frame) })
        let expected = NormalizedRect(x: 0.6, y: 0, width: 0.2, height: 1).toCGRect(in: area)
        XCTAssertTrue(LiveLayoutRules.edgesMatch(byID["b"] ?? .zero, expected, tolerance: 0.001))
    }

    func test_liveSync_off_seedsNothing() {
        let applier = RecordingApplier()
        let wm = manager(windows: ["a"], applier: applier)
        let state = LayoutState(defaults: defaults)
        state.isLiveSyncEnabled = false
        LiveLayoutSync(observer: FakeObserver(), isMouseDown: { false }).attach(windowManager: wm, layoutState: state)
        XCTAssertTrue(state.customFrames.isEmpty)
        XCTAssertTrue(applier.moves.isEmpty)
    }

    /// The poll fallback must not lose a real move made while Quip's own move
    /// of the same window was guarded: it keeps the old bounds until the guard
    /// ends, then sees the move.
    func test_pollFallback_guardedWindow_keepsItsMoveForLater() {
        let applier = RecordingApplier()
        let wm = manager(windows: ["a"], applier: applier)
        let state = LayoutState(defaults: defaults)
        state.isLiveSyncEnabled = true
        state.selectedDisplayId = "d1"
        let sync = LiveLayoutSync(observer: FakeObserver(), isMouseDown: { false })
        sync.attach(windowManager: wm, layoutState: state)
        let area = wm.layoutRect(for: primaryDisplay(), area: .visible)
        let moved = CGRect(x: area.minX + 100, y: area.minY + 100, width: 300, height: 200)

        wm.layoutEchoGuard.expect("a", frame: .zero, now: Date())
        wm.windows[0].bounds = moved
        sync.windowListDidChange()
        let whileGuarded = state.customFrames["a"].map { LiveLayoutRules.cgRect($0, in: area) }
        XCTAssertFalse(LiveLayoutRules.edgesMatch(whileGuarded ?? .zero, moved))

        wm.layoutEchoGuard = LayoutEchoGuard()   // the guard ran out
        sync.windowListDidChange()
        let after = state.customFrames["a"].map { LiveLayoutRules.cgRect($0, in: area) }
        XCTAssertTrue(LiveLayoutRules.edgesMatch(after ?? .zero, moved, tolerance: 0.001))
    }

    func test_interactingWindow_isReleasedWhenItLeavesTheSnapshot() {
        let applier = RecordingApplier()
        let wm = manager(windows: ["a", "b"], applier: applier)
        let state = LayoutState(defaults: defaults)
        state.isLiveSyncEnabled = true
        let sync = LiveLayoutSync(observer: FakeObserver(), isMouseDown: { false })
        sync.attach(windowManager: wm, layoutState: state)
        state.interactingWindowId = "b"
        wm.windows.removeAll { $0.id == "b" }
        sync.windowListDidChange()
        XCTAssertNil(state.interactingWindowId)

        state.interactingWindowId = "a"
        sync.liveSyncToggled()
        XCTAssertNil(state.interactingWindowId)
    }

    func test_layoutState_liveDefaultsOnAndPersists() {
        XCTAssertTrue(LayoutState(defaults: defaults).isLiveSyncEnabled)
        LayoutState(defaults: defaults).isLiveSyncEnabled = false
        XCTAssertFalse(LayoutState(defaults: defaults).isLiveSyncEnabled)
    }

    func test_layoutLog_lineShape() {
        XCTAssertEqual(
            LayoutLog.applyFailedLine(window: "com.googlecode.iterm2-42", app: "iTerm 2",
                                      trigger: .previewResize, reason: "ax-match-none"),
            "LAYOUT_APPLY failed window=com.googlecode.iterm2-42 app=iTerm_2 trigger=previewResize reason=\"ax-match-none\"")
    }
}
