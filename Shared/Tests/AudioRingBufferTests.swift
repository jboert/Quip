import XCTest
import AVFoundation
@testable import Quip

final class AudioRingBufferTests: XCTestCase {
    private func makeBuffer() -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        return AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
    }

    func testAppendDropsBuffersOlderThanWindow() {
        let ring = AudioRingBuffer(window: 0.5)  // 500ms
        let now = Date()
        ring.append(buffer: makeBuffer(), at: now.addingTimeInterval(-1.0))  // 1s ago
        ring.append(buffer: makeBuffer(), at: now.addingTimeInterval(-0.3))  // 300ms ago
        ring.append(buffer: makeBuffer(), at: now)
        let kept = ring.entries(relativeTo: now)
        XCTAssertEqual(kept.count, 2, "Entries older than window should drop")
    }

    func testReplayIsOrderPreserving() {
        let ring = AudioRingBuffer(window: 1.0)
        let base = Date()
        let b1 = makeBuffer()
        let b2 = makeBuffer()
        let b3 = makeBuffer()
        ring.append(buffer: b1, at: base.addingTimeInterval(-0.4))
        ring.append(buffer: b2, at: base.addingTimeInterval(-0.2))
        ring.append(buffer: b3, at: base)
        let kept = ring.entries(relativeTo: base)
        XCTAssertEqual(kept.count, 3)
        XCTAssertTrue(kept[0].buffer === b1)
        XCTAssertTrue(kept[1].buffer === b2)
        XCTAssertTrue(kept[2].buffer === b3)
    }

    func testClearRemovesAll() {
        let ring = AudioRingBuffer(window: 1.0)
        ring.append(buffer: makeBuffer(), at: Date())
        ring.clear()
        XCTAssertTrue(ring.entries(relativeTo: Date()).isEmpty)
    }

    /// The microphone tap appends from the audio thread while the speech
    /// worker reads and clears from its own queue. Without the lock this is a
    /// data race on the storage array (it crashes, or returns garbage, some of
    /// the time); with it, every read is a consistent snapshot.
    func testConcurrentAppendReadAndClearAreSafe() {
        let ring = AudioRingBuffer(window: 0.5)
        let buffer = makeBuffer()
        let base = Date()
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for step in 0..<3_000 {
                let at = base.addingTimeInterval(Double(step) * 0.001)
                switch (worker + step) % 4 {
                case 0, 1: ring.append(buffer: buffer, at: at)
                case 2:
                    let kept = ring.entries(relativeTo: at)
                    XCTAssertLessThanOrEqual(kept.count, 8 * 3_000)
                default: ring.clear()
                }
            }
        }
        ring.clear()
        XCTAssertTrue(ring.entries(relativeTo: base).isEmpty)
    }

    func testDiagnosticsCountEveryAppendAndAgeTheNewestWithoutPruning() {
        let ring = AudioRingBuffer(window: 0.5)
        let now = Date()
        XCTAssertEqual(ring.diagnostics(relativeTo: now).total, 0)
        XCTAssertNil(ring.diagnostics(relativeTo: now).newestAgeMs)
        ring.append(buffer: makeBuffer(), at: now.addingTimeInterval(-3.0))
        ring.append(buffer: makeBuffer(), at: now.addingTimeInterval(-2.0))
        // Both are older than the window, and the newest is still reported:
        // that is the "tap stopped two seconds ago" reading.
        let state = ring.diagnostics(relativeTo: now)
        XCTAssertEqual(state.total, 2)
        XCTAssertEqual(state.newestAgeMs, 2000)
        XCTAssertTrue(ring.entries(relativeTo: now).isEmpty)
        XCTAssertEqual(ring.diagnostics(relativeTo: now).total, 2, "the count survives pruning")
        XCTAssertNil(ring.diagnostics(relativeTo: now).newestAgeMs)
    }
}
