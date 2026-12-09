import XCTest
@testable import Quip

/// The Mac's per-client inbound budget. Background in `InboundRateLimiter`.
final class InboundRateLimiterTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testOnlyAudioChunksGetTheAudioBudget() {
        XCTAssertEqual(InboundRateLimiter.kind(ofMessageType: "audio_chunk"), .audioChunk)
        for type in ["send_text", "stt_state", "phone_log", "select_window", nil] as [String?] {
            XCTAssertEqual(InboundRateLimiter.kind(ofMessageType: type), .other)
        }
    }

    /// One real dictation second, the one that used to lose audio: the 5-chunk
    /// pre-roll burst at the press, 10 live chunks, and the messages around
    /// them. Under the old single budget of 10, 8 of these 18 were dropped.
    func testTheFirstSecondOfADictationLosesNothing() {
        var limiter = InboundRateLimiter()
        var dropped = 0
        func send(_ kind: InboundRateLimiter.Kind, at ms: Int) {
            if !limiter.admit(kind, now: t0.addingTimeInterval(Double(ms) / 1000)).isAllowed { dropped += 1 }
        }
        send(.other, at: 0)                                   // stt_state started
        for _ in 0..<5 { send(.audioChunk, at: 5) }           // pre-roll burst
        for i in 0..<10 { send(.audioChunk, at: 50 + i * 95) } // live audio
        send(.other, at: 400)                                 // phone_log
        send(.other, at: 800)                                 // heartbeat_ack
        XCTAssertEqual(dropped, 0)
    }

    /// Two presses back to back: the tail and final chunk of one, the burst of
    /// the next, in one second, for many seconds.
    func testRapidPressesKeepEveryChunkIncludingTheFinalOne() {
        var limiter = InboundRateLimiter()
        var dropped = 0
        for second in 0..<30 {
            for i in 0..<10 {
                let now = t0.addingTimeInterval(Double(second) + Double(i) * 0.1)
                if !limiter.admit(.audioChunk, now: now).isAllowed { dropped += 1 }     // live
                if i == 4 {
                    for _ in 0..<6 where !limiter.admit(.audioChunk, now: now).isAllowed { dropped += 1 } // final + burst
                    if !limiter.admit(.other, now: now).isAllowed { dropped += 1 }       // stt_state
                }
            }
        }
        XCTAssertEqual(dropped, 0)
    }

    func testAudioDoesNotSpendTheBudgetOfOtherMessagesNorTheReverse() {
        var limiter = InboundRateLimiter()
        for _ in 0..<50 { XCTAssertTrue(limiter.admit(.audioChunk, now: t0).isAllowed) }
        for _ in 0..<InboundRateLimiter.maxMessagesPerSecond {
            XCTAssertTrue(limiter.admit(.other, now: t0).isAllowed)
        }
        XCTAssertFalse(limiter.admit(.other, now: t0).isAllowed, "the 11th other message in a second")
        XCTAssertTrue(limiter.admit(.audioChunk, now: t0).isAllowed, "audio still has room")
    }

    func testOtherMessagesAreStillLimitedToTenASecondAndTheFirstDropIsFlagged() {
        var limiter = InboundRateLimiter()
        var verdicts: [InboundRateLimiter.Verdict] = []
        for _ in 0..<13 { verdicts.append(limiter.admit(.other, now: t0.addingTimeInterval(0.5))) }
        XCTAssertEqual(verdicts.filter(\.isAllowed).count, 10)
        XCTAssertEqual(Array(verdicts.suffix(3)), [.dropFirstInWindow, .drop, .drop])
        // A new window allows again, and flags its own first drop again.
        XCTAssertEqual(limiter.admit(.other, now: t0.addingTimeInterval(1.6)), .allow)
    }

    func testAFloodOfAudioIsStillBounded() {
        var limiter = InboundRateLimiter()
        let allowed = (0..<500).filter { _ in limiter.admit(.audioChunk, now: t0).isAllowed }.count
        XCTAssertEqual(allowed, InboundRateLimiter.maxAudioChunksPerSecond)
    }
}
