#if DEBUG
import XCTest
import AVFoundation
@testable import Quip

/// Replays a dictation session through the phone's REAL audio path, with a
/// stand-in for the Mac, so "dictate five times, some back to back" does not
/// need a person. Opt-in, because it records from the microphone for about
/// half a minute:
///
///     xcrun simctl privacy <udid> grant microphone <app bundle id>
///     TEST_RUNNER_QUIP_PTT_HARNESS=1 xcodebuild test … \
///         -only-testing:QuipiOSTests/PTTRapidPressHarnessTests
///
/// Add `TEST_RUNNER_QUIP_PTT_HARNESS_OLD_MAC_LIMIT=1` to see it fail the way
/// the owner's dictations did before the Mac's rate limit was fixed.
///
/// What is real: `SpeechService`, its audio worker (engine, tap, pre-roll
/// ring), `WhisperAudioSender`, `RemoteSpeechSession`, the ledger. What is
/// stood in: the socket (`WebSocketClient.audioChunkSink`) and the Mac, which
/// answers each final chunk one second later, as the real one does.
/// The stand-in Mac has no rate limit: the real one's is covered by
/// `InboundRateLimiterTests` on the Mac side, not here.
///
/// It checks what the Mac's log showed going wrong on 2026-12-09: a press
/// whose final chunk never arrives, a press that never resolves, and audio
/// that is shorter than the press.
@MainActor
final class PTTRapidPressHarnessTests: XCTestCase {

    private struct Press {
        var startedAt = Date()
        var releasedAt: Date?
        var hold: TimeInterval = 0
        var sessionId: UUID?
        var chunks = 0
        var samples = 0
        var burstSamples = 0          // arrived within 150 ms of the first chunk
        var firstChunkAt: Date?
        var finalAt: Date?
        var seqInOrder = true
        var lastSeq = -1
        var chunksAfterFinal = 0
        var completedAt: Date?
        var text: String?
    }

    func testEveryPressDeliversItsAudioItsFinalChunkAndItsResult() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QUIP_PTT_HARNESS"] == "1",
                          "opt-in: set TEST_RUNNER_QUIP_PTT_HARNESS=1")
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
        try audio.setActive(true)

        try XCTSkipUnless(audio.recordPermission == .granted,
                          "the microphone is not granted to the test host (simctl privacy grant microphone)")
        let speech = SpeechService()
        speech.authorizeForTesting()
        print("QUIP-HARNESS input rate=\(audio.sampleRate) inputs=\(audio.currentRoute.inputs.map(\.portType.rawValue))")

        let client = WebSocketClient()
        client.isConnected = true
        client.whisperStatus = .ready
        var presses: [Press] = []
        var bySession: [UUID: Int] = [:]
        // QUIP_PTT_HARNESS_OLD_MAC_LIMIT=1 makes the stand-in Mac read only 10
        // messages a second, as the real one did until `7e88516`. The test is
        // then EXPECTED TO FAIL: it is how the lost audio was reproduced.
        let oldMacLimit = ProcessInfo.processInfo.environment["QUIP_PTT_HARNESS_OLD_MAC_LIMIT"] == "1"
        var windowStart = Date.distantPast
        var windowCount = 0
        var droppedByLimit = 0
        client.audioChunkSink = { msg in
            let now = Date()
            if oldMacLimit {
                if now.timeIntervalSince(windowStart) >= 1.0 {
                    windowStart = now
                    windowCount = 1
                } else {
                    windowCount += 1
                    // The phone did send it; the stand-in Mac threw it away.
                    if windowCount > 10 { droppedByLimit += 1; return true }
                }
            }
            let index: Int
            if let known = bySession[msg.sessionId] {
                index = known
            } else {
                // A new session belongs to the newest press that has none yet.
                guard let free = presses.indices.last(where: { presses[$0].sessionId == nil }) else { return true }
                presses[free].sessionId = msg.sessionId
                bySession[msg.sessionId] = free
                index = free
            }
            let count = (Data(base64Encoded: msg.pcmBase64)?.count ?? 0) / 2
            if presses[index].finalAt != nil { presses[index].chunksAfterFinal += 1 }
            if presses[index].firstChunkAt == nil { presses[index].firstChunkAt = now }
            if msg.seq != presses[index].lastSeq + 1 { presses[index].seqInOrder = false }
            presses[index].lastSeq = msg.seq
            presses[index].chunks += 1
            presses[index].samples += count
            if now.timeIntervalSince(presses[index].firstChunkAt!) < 0.15 { presses[index].burstSamples += count }
            if msg.isFinal {
                presses[index].finalAt = now
                let sid = msg.sessionId
                // The Mac: about a second to transcribe, then the result.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    client.onTranscriptResult?(sid, "mac text \(index)", nil)
                }
            }
            return true
        }
        speech.attachWebSocket(client)
        speech.arm()
        try await Task.sleep(nanoseconds: 2_000_000_000)   // the ring fills

        // (hold, gap before the next press). The short gaps are the rapid
        // second presses; the Mac's answer for the press before is still due.
        let plan: [(Double, Double)] = [
            (2.0, 2.5), (2.0, 0.3), (2.0, 0.3), (1.5, 0.1), (3.0, 1.2),
            (1.0, 0.05), (2.0, 0.6), (2.5, 0.2), (2.0, 3.0), (2.0, 0.0),
        ]
        for (i, step) in plan.enumerated() {
            presses.append(Press(startedAt: Date(), hold: step.0))
            XCTAssertTrue(speech.startRecording(), "press \(i) was refused")
            try await Task.sleep(nanoseconds: UInt64(step.0 * 1_000_000_000))
            presses[i].releasedAt = Date()
            speech.stopRecording { text in
                presses[i].completedAt = Date()
                presses[i].text = text
            }
            try await Task.sleep(nanoseconds: UInt64(step.1 * 1_000_000_000))
        }
        // Past the phone's 8 s safety timeout, so a press with no answer still resolves.
        try await Task.sleep(nanoseconds: 10_000_000_000)
        speech.disarm()

        for (i, p) in presses.enumerated() {
            let audioS = Double(p.samples) / 16_000
            let firstLag = p.firstChunkAt.map { Int($0.timeIntervalSince(p.startedAt) * 1000) } ?? -1
            let finalLag = (p.finalAt != nil && p.releasedAt != nil)
                ? Int(p.finalAt!.timeIntervalSince(p.releasedAt!) * 1000) : -1
            let resolveLag = (p.completedAt != nil && p.releasedAt != nil)
                ? Int(p.completedAt!.timeIntervalSince(p.releasedAt!) * 1000) : -1
            print("QUIP-HARNESS press=\(i) hold_s=\(p.hold) gap_s=\(plan[i].1) chunks=\(p.chunks)"
                + " audio_s=\(String(format: "%.2f", audioS)) audio_minus_hold_s=\(String(format: "%+.2f", audioS - p.hold))"
                + " burst_ms=\(p.burstSamples / 16) first_chunk_ms=\(firstLag) final_ms=\(finalLag)"
                + " after_final=\(p.chunksAfterFinal) in_order=\(p.seqInOrder) resolve_ms=\(resolveLag)"
                + " text=\(p.text ?? "NONE")")
        }
        print("QUIP-HARNESS old_mac_limit=\(oldMacLimit) chunks_dropped_by_it=\(droppedByLimit)")
        for (i, p) in presses.enumerated() {
            XCTAssertNotNil(p.sessionId, "press \(i): no audio reached the Mac at all")
            XCTAssertNotNil(p.finalAt, "press \(i): the final chunk never reached the Mac")
            XCTAssertNotNil(p.completedAt, "press \(i): never resolved, nothing would be typed")
            XCTAssertEqual(p.text, "mac text \(i)", "press \(i): typed another press's text, or none")
            XCTAssertTrue(p.seqInOrder, "press \(i): chunks out of order")
            XCTAssertEqual(p.chunksAfterFinal, 0, "press \(i): audio sent after its final chunk")
            // All of the press, plus most of the 0.5 s pre-roll. Measured
            // with nothing lost: hold + 0.38 to + 0.59. The lower bound lets
            // up to about 0.2 s of loss through, so read the printed
            // `audio_minus_hold_s` too. The upper bound catches pre-roll or
            // chunks sent twice.
            XCTAssertGreaterThan(Double(p.samples) / 16_000, p.hold + 0.2,
                                 "press \(i): the Mac got less audio than the press lasted plus pre-roll")
            XCTAssertLessThan(Double(p.samples) / 16_000, p.hold + 0.8,
                              "press \(i): the Mac got more audio than the press and its pre-roll hold")
        }
    }
}
#endif
