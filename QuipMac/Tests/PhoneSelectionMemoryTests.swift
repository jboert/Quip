import XCTest
@testable import Quip

/// 2026-12-08: after each restart of the Mac app every push was skipped
/// `selection_mismatch … selected=nil` until the owner tapped a window on the
/// phone again, because the phone's selection lived in memory only.
final class PhoneSelectionMemoryTests: XCTestCase {

    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "PhoneSelectionMemoryTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private let windows: [String: Int32] = ["com.example.term.7": 100, "com.example.term.8": 100]

    func testTheSelectionSurvivesARestart() {
        let before = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)
        XCTAssertEqual(before.reconcile(current: "com.example.term.7", windows: windows), "com.example.term.7")

        let after = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)      // the app restarted
        XCTAssertEqual(after.reconcile(current: nil, windows: windows), "com.example.term.7")
    }

    /// The window list is empty for the first passes after launch. Deciding
    /// then would forget the selection before its window could be seen.
    func testItWaitsForTheWindowListBeforeDeciding() {
        _ = PhoneSelectionMemory(defaults: defaults, bootTime: 1000).reconcile(current: "com.example.term.7", windows: windows)

        let after = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)
        XCTAssertNil(after.reconcile(current: nil, windows: [:]))
        XCTAssertNil(after.reconcile(current: nil, windows: [:]))
        XCTAssertEqual(after.reconcile(current: nil, windows: windows), "com.example.term.7")
    }

    /// CGWindowIDs start over after a logout or reboot: the same id can name
    /// another app's window. The owning pid has to match too.
    func testAWindowWithTheSameIdButAnotherProcessIsNotRestored() {
        _ = PhoneSelectionMemory(defaults: defaults, bootTime: 1000).reconcile(current: "com.example.term.7", windows: windows)

        let after = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)
        XCTAssertNil(after.reconcile(current: nil, windows: ["com.example.term.7": 999]))
        XCTAssertNil(PhoneSelectionMemory(defaults: defaults, bootTime: 1000).reconcile(current: nil, windows: windows),
                     "and it is forgotten, not offered again on the next restart")
    }

    func testAClosedWindowIsNotRestored() {
        _ = PhoneSelectionMemory(defaults: defaults, bootTime: 1000).reconcile(current: "com.example.term.7", windows: windows)
        let after = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)
        XCTAssertNil(after.reconcile(current: nil, windows: ["com.example.term.8": 100]))
    }

    /// Offered once. If the phone then deselects, or the window goes, the old
    /// selection must not come back on a later pass.
    func testTheRememberedSelectionIsOfferedOnlyOnce() {
        _ = PhoneSelectionMemory(defaults: defaults, bootTime: 1000).reconcile(current: "com.example.term.7", windows: windows)
        let after = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)
        XCTAssertEqual(after.reconcile(current: nil, windows: windows), "com.example.term.7")
        XCTAssertNil(after.reconcile(current: nil, windows: windows),
                     "the caller cleared it (window left the snapshot): stay cleared")
        XCTAssertNil(PhoneSelectionMemory(defaults: defaults, bootTime: 1000).reconcile(current: nil, windows: windows))
    }

    func testThePhonesOwnSelectionWinsOverTheRememberedOne() {
        _ = PhoneSelectionMemory(defaults: defaults, bootTime: 1000).reconcile(current: "com.example.term.7", windows: windows)
        let after = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)
        XCTAssertEqual(after.reconcile(current: "com.example.term.8", windows: windows), "com.example.term.8")
        XCTAssertEqual(PhoneSelectionMemory(defaults: defaults, bootTime: 1000).reconcile(current: nil, windows: windows),
                       "com.example.term.8")
    }

    /// Process ids start over at a reboot, like window ids, so the same id and
    /// pid can recur on another boot and name another window.
    func testNothingRememberedBeforeTheLastBootIsRestored() {
        _ = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)
            .reconcile(current: "com.example.term.7", windows: windows)

        let afterReboot = PhoneSelectionMemory(defaults: defaults, bootTime: 2000)
        XCTAssertNil(afterReboot.reconcile(current: nil, windows: windows))
        XCTAssertEqual(afterReboot.droppedCandidate, "com.example.term.7 (remembered before the last boot)")
        XCTAssertNil(PhoneSelectionMemory(defaults: defaults, bootTime: 2000)
            .reconcile(current: nil, windows: windows), "and it is forgotten")
    }

    /// A selection that is dropped must say so once: silence here is a push
    /// that never comes with nothing in the log to explain it.
    func testADroppedSelectionIsReported() {
        _ = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)
            .reconcile(current: "com.example.term.7", windows: windows)
        let after = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)
        XCTAssertNil(after.droppedCandidate)
        _ = after.reconcile(current: nil, windows: ["com.example.term.8": 100])
        XCTAssertEqual(after.droppedCandidate, "com.example.term.7 (no such window of that process)")

        let kept = PhoneSelectionMemory(defaults: defaults, bootTime: 1000)
        XCTAssertNil(kept.droppedCandidate, "nothing remembered any more, nothing to report")
    }

    func testTheRealBootTimeIsReadable() {
        let boot = PhoneSelectionMemory.systemBootTime()
        XCTAssertGreaterThan(boot, 1_600_000_000)
        XCTAssertLessThanOrEqual(boot, Int(Date().timeIntervalSince1970))
    }

    func testNothingRememberedRestoresNothing() {
        XCTAssertNil(PhoneSelectionMemory(defaults: defaults, bootTime: 1000).reconcile(current: nil, windows: windows))
    }
}
