import XCTest
@testable import Quip

/// A press whose own connection is gone must not lose its final chunk, or
/// wait 8 s for a transcript that cannot come. Background in
/// `RemoteChunkDelivery`.
@MainActor
final class RemoteChunkDeliveryTests: XCTestCase {

    private let session = UUID()

    private func chunk(_ seq: Int, final: Bool = false) -> AudioChunkMessage {
        AudioChunkMessage(sessionId: session, seq: seq, pcmBase64: "", isFinal: final)
    }

    /// A client whose sends succeed (`up`) or find no socket.
    private func client(up: Bool, connected: Bool = true,
                        into received: @escaping (AudioChunkMessage) -> Void = { _ in }) -> WebSocketClient {
        let c = WebSocketClient()
        c.isConnected = connected
        c.audioChunkSink = { msg in
            if up { received(msg) }
            return up
        }
        return c
    }

    func testChunksGoOnThePressesOwnConnectionWhenItIsUp() {
        var onPrimary: [Int] = [], onOther: [Int] = []
        let primary = client(up: true) { onPrimary.append($0.seq) }
        let other = client(up: true) { onOther.append($0.seq) }
        let count = RemoteChunkCount()
        var lost = 0
        for seq in 0..<3 {
            RemoteChunkDelivery.send(chunk(seq, final: seq == 2), primary: primary,
                                     alternate: { other }, count: count, finalLost: { lost += 1 })
        }
        XCTAssertEqual(onPrimary, [0, 1, 2])
        XCTAssertEqual(onOther, [])
        XCTAssertEqual(count.sent, 3)
        XCTAssertEqual(count.unsent, 0)
        XCTAssertEqual(count.final, .sent)
        XCTAssertEqual(lost, 0)
    }

    /// The press's connection dropped mid-press: earlier chunks are not
    /// resent (the Mac would append them twice), the final one is.
    func testTheFinalChunkMovesToTheOtherConnection() {
        var onOther: [Int] = []
        let primary = client(up: false)
        let other = client(up: true) { onOther.append($0.seq) }
        let count = RemoteChunkCount()
        var lost = 0
        for seq in 0..<3 {
            RemoteChunkDelivery.send(chunk(seq, final: seq == 2), primary: primary,
                                     alternate: { other }, count: count, finalLost: { lost += 1 })
        }
        XCTAssertEqual(onOther, [2])
        XCTAssertEqual(count.unsent, 3)
        XCTAssertEqual(count.final, .rerouted)
        XCTAssertEqual(lost, 0)
    }

    func testWithNoOtherConnectionThePressEndsAtOnce() {
        let primary = client(up: false)
        let count = RemoteChunkCount()
        var lost = 0
        RemoteChunkDelivery.send(chunk(0, final: true), primary: primary,
                                 alternate: { nil }, count: count, finalLost: { lost += 1 })
        XCTAssertEqual(count.final, .lost)
        XCTAssertEqual(lost, 1)
    }

    /// The "other" connection is the same client (the phone has one
    /// connection to this Mac), or it is not connected: neither counts.
    func testTheSameOrADisconnectedClientIsNotARescue() {
        for useSame in [true, false] {
            var onOther: [Int] = []
            let primary = client(up: false)
            let disconnected = client(up: true, connected: false) { onOther.append($0.seq) }
            let count = RemoteChunkCount()
            var lost = 0
            RemoteChunkDelivery.send(chunk(0, final: true), primary: primary,
                                     alternate: { useSame ? primary : disconnected },
                                     count: count, finalLost: { lost += 1 })
            XCTAssertEqual(onOther, [], "same=\(useSame)")
            XCTAssertEqual(count.final, .lost, "same=\(useSame)")
            XCTAssertEqual(lost, 1, "same=\(useSame)")
        }
    }

    /// End to end with the ledger: a lost final chunk resolves the released
    /// press now, from its captions, not after the 8 s timeout.
    func testALostFinalChunkResolvesThePressFromItsCaptionsWithoutWaiting() async {
        let ledger = RemoteDictationLedger()
        let primary = client(up: false)
        let count = RemoteChunkCount()
        let id = session
        let sender = WhisperAudioSender(sessionId: id) { msg in
            Task { @MainActor in
                RemoteChunkDelivery.send(msg, primary: primary, alternate: { nil }, count: count,
                                         finalLost: { _ = ledger.route(sessionId: id, text: "",
                                                                       error: "final-chunk-not-sent") })
            }
        }
        let remote = RemoteSpeechSession(sessionId: id, sender: sender, safetyTimeout: 8)
        ledger.beginPress(id)
        ledger.noteCaption("from the phone", for: id)
        let started = Date()
        let done = expectation(description: "resolved")
        var got: (String, String)?
        ledger.release(remote) { mac, captions in
            got = (mac, captions)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 2)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "must not wait for the 8 s timeout")
        XCTAssertEqual(got?.0, "")
        XCTAssertEqual(got?.1, "from the phone")
        XCTAssertEqual(count.final, .lost)
        XCTAssertEqual(ledger.awaitingCount, 0)
    }

    func testTheLogLineSaysWhatBecameOfTheFinalChunk() {
        let choice = RemoteDictationOutcome.Choice(raw: "x", usedWhisper: false)
        XCTAssertEqual(
            RemoteDictationOutcome.logLine(whisperChars: 0, captionChars: 20, choice: choice,
                                           finalChars: 20, sent: 12, unsent: 9, late: false,
                                           failed: 2, final: .lost),
            "ptt stop path=remote whisper_chars=0 caption_chars=20 used=captions chars=20 sent=12 unsent=9 failed=2 final=lost")
        XCTAssertEqual(
            RemoteDictationOutcome.logLine(whisperChars: 18, captionChars: 20, choice: choice,
                                           finalChars: 20, sent: 12, unsent: 9, late: false,
                                           final: .rerouted),
            "ptt stop path=remote whisper_chars=18 caption_chars=20 used=captions chars=20 sent=12 unsent=9 final=rerouted")
    }
}
