import XCTest
@testable import Quip

/// 2026-12-08: the Claude-mode poll queued a new pass every 2s while the last
/// one was still reading nine iTerm2 windows. About 90 passes deep after nine
/// minutes, 330 MB a minute of AppleScript results nothing drained, and every
/// keystroke waiting behind them. One pass holds the gate; a tick that finds
/// it held is skipped.
final class PollPassGateTests: XCTestCase {

    func testASecondPassIsRefusedWhileTheFirstIsRunning() {
        let gate = PollPassGate()
        XCTAssertTrue(gate.begin())
        XCTAssertFalse(gate.begin(), "a tick during a running pass must be skipped, not queued")
        XCTAssertFalse(gate.begin(), "and it stays refused however many ticks pile up")
    }

    func testTheNextPassStartsOnceTheRunningOneEnds() {
        let gate = PollPassGate()
        XCTAssertTrue(gate.begin())
        gate.end()
        XCTAssertTrue(gate.begin(), "ending a pass frees the slot for the next tick")
    }

    /// The pass ends on the poll queue while the timer asks on main.
    func testOnlyOneOfManyRacingTicksGetsTheSlot() {
        let gate = PollPassGate()
        let won = NSLock()
        nonisolated(unsafe) var winners = 0
        DispatchQueue.concurrentPerform(iterations: 200) { _ in
            if gate.begin() { won.lock(); winners += 1; won.unlock() }
        }
        XCTAssertEqual(winners, 1)
    }
}
