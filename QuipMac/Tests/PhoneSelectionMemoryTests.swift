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
        let before = PhoneSelectionMemory(defaults: defaults)
        XCTAssertEqual(before.reconcile(current: "com.example.term.7", windows: windows), "com.example.term.7")

        let after = PhoneSelectionMemory(defaults: defaults)      // the app restarted
        XCTAssertEqual(after.reconcile(current: nil, windows: windows), "com.example.term.7")
    }

    /// The window list is empty for the first passes after launch. Deciding
    /// then would forget the selection before its window could be seen.
    func testItWaitsForTheWindowListBeforeDeciding() {
        _ = PhoneSelectionMemory(defaults: defaults).reconcile(current: "com.example.term.7", windows: windows)

        let after = PhoneSelectionMemory(defaults: defaults)
        XCTAssertNil(after.reconcile(current: nil, windows: [:]))
        XCTAssertNil(after.reconcile(current: nil, windows: [:]))
        XCTAssertEqual(after.reconcile(current: nil, windows: windows), "com.example.term.7")
    }

    /// CGWindowIDs start over after a logout or reboot: the same id can name
    /// another app's window. The owning pid has to match too.
    func testAWindowWithTheSameIdButAnotherProcessIsNotRestored() {
        _ = PhoneSelectionMemory(defaults: defaults).reconcile(current: "com.example.term.7", windows: windows)

        let after = PhoneSelectionMemory(defaults: defaults)
        XCTAssertNil(after.reconcile(current: nil, windows: ["com.example.term.7": 999]))
        XCTAssertNil(PhoneSelectionMemory(defaults: defaults).reconcile(current: nil, windows: windows),
                     "and it is forgotten, not offered again on the next restart")
    }

    func testAClosedWindowIsNotRestored() {
        _ = PhoneSelectionMemory(defaults: defaults).reconcile(current: "com.example.term.7", windows: windows)
        let after = PhoneSelectionMemory(defaults: defaults)
        XCTAssertNil(after.reconcile(current: nil, windows: ["com.example.term.8": 100]))
    }

    /// Offered once. If the phone then deselects, or the window goes, the old
    /// selection must not come back on a later pass.
    func testTheRememberedSelectionIsOfferedOnlyOnce() {
        _ = PhoneSelectionMemory(defaults: defaults).reconcile(current: "com.example.term.7", windows: windows)
        let after = PhoneSelectionMemory(defaults: defaults)
        XCTAssertEqual(after.reconcile(current: nil, windows: windows), "com.example.term.7")
        XCTAssertNil(after.reconcile(current: nil, windows: windows),
                     "the caller cleared it (window left the snapshot): stay cleared")
        XCTAssertNil(PhoneSelectionMemory(defaults: defaults).reconcile(current: nil, windows: windows))
    }

    func testThePhonesOwnSelectionWinsOverTheRememberedOne() {
        _ = PhoneSelectionMemory(defaults: defaults).reconcile(current: "com.example.term.7", windows: windows)
        let after = PhoneSelectionMemory(defaults: defaults)
        XCTAssertEqual(after.reconcile(current: "com.example.term.8", windows: windows), "com.example.term.8")
        XCTAssertEqual(PhoneSelectionMemory(defaults: defaults).reconcile(current: nil, windows: windows),
                       "com.example.term.8")
    }

    func testNothingRememberedRestoresNothing() {
        XCTAssertNil(PhoneSelectionMemory(defaults: defaults).reconcile(current: nil, windows: windows))
    }
}
