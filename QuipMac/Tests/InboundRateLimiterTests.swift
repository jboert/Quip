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
        XCTAssertFalse(limiter.admit(.other, now: t0).isAllowed, "one more than the budget for other messages")
        XCTAssertTrue(limiter.admit(.audioChunk, now: t0).isAllowed, "audio still has room")
    }

    func testOtherMessagesAreLimitedAndOnlyTheFirstFewDropsOfAWindowAreReported() {
        var limiter = InboundRateLimiter()
        var verdicts: [InboundRateLimiter.Verdict] = []
        let limit = InboundRateLimiter.maxMessagesPerSecond
        for _ in 0..<(limit + 6) { verdicts.append(limiter.admit(.other, now: t0.addingTimeInterval(0.5))) }
        XCTAssertEqual(verdicts.filter(\.isAllowed).count, limit)
        XCTAssertEqual(Array(verdicts.suffix(6)), [.dropReport, .dropReport, .dropReport, .drop, .drop, .drop])
        // A new window allows again, and reports its own drops again.
        XCTAssertEqual(limiter.admit(.other, now: t0.addingTimeInterval(1.6)), .allow)
        for _ in 0..<(limit - 1) { _ = limiter.admit(.other, now: t0.addingTimeInterval(1.7)) }
        XCTAssertEqual(limiter.admit(.other, now: t0.addingTimeInterval(1.7)), .dropReport)
    }

    /// `stt_state` then `send_text`, both over the budget: the log must be
    /// able to name the second one, which is the dictation's text.
    func testTheDropAfterTheFirstIsAlsoReported() {
        var limiter = InboundRateLimiter()
        for _ in 0..<InboundRateLimiter.maxMessagesPerSecond { _ = limiter.admit(.other, now: t0) }
        XCTAssertEqual(limiter.admit(.other, now: t0), .dropReport)   // stt_state
        XCTAssertEqual(limiter.admit(.other, now: t0), .dropReport)   // send_text
    }

    /// The wall clock set back by an hour must not shut the window for an hour.
    func testAClockSetBackStartsANewWindow() {
        var limiter = InboundRateLimiter()
        for _ in 0..<(InboundRateLimiter.maxMessagesPerSecond + 2) { _ = limiter.admit(.other, now: t0) }
        let earlier = t0.addingTimeInterval(-3600)
        XCTAssertEqual(limiter.admit(.other, now: earlier), .allow)
        XCTAssertEqual(limiter.admit(.other, now: earlier.addingTimeInterval(0.1)), .allow)
    }

    /// The type is written to `websocket.log` and comes from the peer.
    func testAMessageTypeIsMadeSafeForTheLog() {
        XCTAssertEqual(InboundRateLimiter.logSafe(type: "send_text"), "send_text")
        XCTAssertEqual(InboundRateLimiter.logSafe(type: nil), "unknown")
        XCTAssertEqual(InboundRateLimiter.logSafe(type: ""), "unknown")
        XCTAssertEqual(InboundRateLimiter.logSafe(type: "a\n2026-12-09T00:00:00Z [INFO] forged \"line\""),
                       "a?2026-12-09T00?00?00Z??INFO??forged??li")   // and cut at 40
        XCTAssertEqual(InboundRateLimiter.logSafe(type: String(repeating: "x", count: 5_000)).count, 40)
    }

    func testAFloodOfAudioIsStillBounded() {
        var limiter = InboundRateLimiter()
        let allowed = (0..<500).filter { _ in limiter.admit(.audioChunk, now: t0).isAllowed }.count
        XCTAssertEqual(allowed, InboundRateLimiter.maxAudioChunksPerSecond)
    }
}
