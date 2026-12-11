import XCTest
@testable import Quip

/// A press whose final chunk cannot be sent must not wait 8 s for a
/// transcript that cannot come. Background in `RemoteChunkDelivery`.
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
        var onPrimary: [Int] = []
        let primary = client(up: true) { onPrimary.append($0.seq) }
        let count = RemoteChunkCount()
        var lost = 0
        for seq in 0..<3 {
            RemoteChunkDelivery.send(chunk(seq, final: seq == 2), primary: primary,
                                     count: count, finalLost: { lost += 1 })
        }
        XCTAssertEqual(onPrimary, [0, 1, 2])
        XCTAssertEqual(count.sent, 3)
        XCTAssertEqual(count.unsent, 0)
        XCTAssertEqual(count.final, .sent)
        XCTAssertEqual(lost, 0)
    }

    /// The connection dropped mid-press: earlier chunks are counted unsent,
    /// and the final one ends the press, once.
    func testAFinalChunkWithNoSocketEndsThePressOnce() {
        let primary = client(up: false)
        let count = RemoteChunkCount()
        var lost = 0
        for seq in 0..<3 {
            RemoteChunkDelivery.send(chunk(seq, final: seq == 2), primary: primary,
                                     count: count, finalLost: { lost += 1 })
        }
        RemoteChunkDelivery.send(chunk(3, final: true), primary: primary,
                                 count: count, finalLost: { lost += 1 })
        XCTAssertEqual(count.unsent, 4)
        XCTAssertEqual(count.final, .lost)
        XCTAssertEqual(lost, 1, "a second final must not resolve again")
    }

    /// A press whose earlier chunks did not go out but whose final one did
    /// is not ended early: the Mac will answer for what it got.
    func testOnlyTheFinalChunkDecides() {
        var up = false
        let primary = WebSocketClient()
        primary.audioChunkSink = { _ in up }
        let count = RemoteChunkCount()
        var lost = 0
        RemoteChunkDelivery.send(chunk(0), primary: primary, count: count, finalLost: { lost += 1 })
        up = true
        RemoteChunkDelivery.send(chunk(1, final: true), primary: primary, count: count, finalLost: { lost += 1 })
        XCTAssertEqual(count.unsent, 1)
        XCTAssertEqual(count.sent, 1)
        XCTAssertEqual(count.final, .sent)
        XCTAssertEqual(lost, 0)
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
                RemoteChunkDelivery.send(msg, primary: primary, count: count,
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
    }
}
