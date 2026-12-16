import XCTest
@testable import Quip

/// A released remote dictation always ends in exactly one completion, whatever
/// is pressed next. Background in `RemoteDictationLedger`.
@MainActor
final class RemoteDictationLedgerTests: XCTestCase {

    private func session(_ id: UUID = UUID(), timeout: TimeInterval = 5) -> RemoteSpeechSession {
        RemoteSpeechSession(sessionId: id,
                            sender: WhisperAudioSender(sessionId: id) { _ in },
                            safetyTimeout: timeout)
    }

    /// Let the ledger's `Task` reach `session.stop` (upload finished, waiting).
    private func settle() async {
        for _ in 0..<5 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    /// The bug: press, release, press again before the Mac answers. The first
    /// press's transcript must still be delivered, with its own captions.
    func testAPressReleasedBeforeANewOneStillGetsItsTranscript() async {
        let ledger = RemoteDictationLedger()
        let first = UUID(), second = UUID()
        var delivered: [(String, String)] = []

        ledger.beginPress(first)
        ledger.noteCaption("first captions", for: first)
        ledger.release(session(first)) { delivered.append(($0, $1)) }
        await settle()

        // A newer press begins and hears something of its own.
        ledger.beginPress(second)
        ledger.noteCaption("second captions", for: second)

        XCTAssertTrue(ledger.route(sessionId: first, text: "first from the Mac", error: nil))
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(delivered.first?.0, "first from the Mac")
        XCTAssertEqual(delivered.first?.1, "first captions")
        XCTAssertEqual(ledger.awaitingCount, 0)
    }

    func testTwoReleasedPressesEachGetTheirOwn() async {
        let ledger = RemoteDictationLedger()
        let a = UUID(), b = UUID()
        var got: [UUID: String] = [:]
        ledger.beginPress(a)
        ledger.release(session(a)) { text, _ in got[a] = text }
        ledger.beginPress(b)
        ledger.release(session(b)) { text, _ in got[b] = text }
        await settle()
        XCTAssertEqual(ledger.awaitingCount, 2)

        XCTAssertTrue(ledger.route(sessionId: b, text: "B", error: nil))
        XCTAssertTrue(ledger.route(sessionId: a, text: "A", error: nil))
        XCTAssertEqual(got, [a: "A", b: "B"])
        XCTAssertEqual(ledger.awaitingCount, 0)
    }

    /// Nothing but the ledger holds the session. Before, a replaced session
    /// was freed and its safety timeout never fired, so the press ended in no
    /// completion at all.
    func testWithNoAnswerTheTimeoutStillDeliversTheCaptions() async {
        let ledger = RemoteDictationLedger()
        let id = UUID()
        let done = expectation(description: "completion after the safety timeout")
        var delivered: (String, String)?
        ledger.beginPress(id)
        ledger.noteCaption("what the phone heard", for: id)
        ledger.release(session(id, timeout: 0.2)) { delivered = ($0, $1); done.fulfill() }
        ledger.beginPress(UUID())

        await fulfillment(of: [done], timeout: 3)
        XCTAssertEqual(delivered?.0, "")
        XCTAssertEqual(delivered?.1, "what the phone heard")
        XCTAssertEqual(ledger.awaitingCount, 0)
    }

    func testAMacErrorDeliversEmptyTextOnce() async {
        let ledger = RemoteDictationLedger()
        let id = UUID()
        var calls = 0
        var text: String?
        ledger.beginPress(id)
        ledger.release(session(id)) { macText, _ in calls += 1; text = macText }
        await settle()
        XCTAssertTrue(ledger.route(sessionId: id, text: "ignored", error: "model failed"))
        XCTAssertFalse(ledger.route(sessionId: id, text: "again", error: nil), "already resolved")
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(text, "")
    }

    func testATranscriptForAnUnknownPressIsNotRouted() {
        XCTAssertFalse(RemoteDictationLedger().route(sessionId: UUID(), text: "x", error: nil))
    }

    /// Captions of a press that was never released do not pile up, and a
    /// caption for a press the ledger does not know is ignored.
    func testCaptionsOfAnAbandonedPressAreDropped() async {
        let ledger = RemoteDictationLedger()
        let abandoned = UUID(), next = UUID()
        ledger.beginPress(abandoned)
        ledger.noteCaption("never released", for: abandoned)
        ledger.beginPress(next)
        ledger.noteCaption("late caption", for: abandoned)

        var heard: String?
        ledger.release(session(abandoned)) { _, captions in heard = captions }
        await settle()
        ledger.route(sessionId: abandoned, text: "", error: nil)
        XCTAssertEqual(heard, "", "the abandoned press's captions were dropped at the next press")
    }

    // MARK: - what is typed, and the log line

    func testTheMacTextWinsWhenThePhoneHeardAboutTheSame() {
        XCTAssertEqual(RemoteDictationOutcome.choose(macText: "from the Mac.", captions: "from the Mac"),
                       .init(raw: "from the Mac.", usedWhisper: true))
        // The measured agreeing pairs: captions one shorter than the Mac's text.
        for (mac, phone) in [(25, 24), (49, 48)] {
            let choice = RemoteDictationOutcome.choose(macText: String(repeating: "m", count: mac),
                                                       captions: String(repeating: "p", count: phone))
            XCTAssertTrue(choice.usedWhisper, "\(mac)/\(phone)")
        }
        // Up to four longer is still the Mac's (numbers spelled out, a filler word).
        XCTAssertTrue(RemoteDictationOutcome.choose(macText: "abcdef", captions: "abcdefghij").usedWhisper)
    }

    /// The measured clipped pairs: the Mac missed the start of the press.
    func testCaptionsWinWhenThePhoneClearlyHeardMore() {
        for (mac, phone) in [(34, 41), (36, 44), (27, 41), (1, 16)] {
            let captions = String(repeating: "p", count: phone)
            let choice = RemoteDictationOutcome.choose(macText: String(repeating: "m", count: mac),
                                                       captions: captions)
            XCTAssertEqual(choice, .init(raw: captions, usedWhisper: false, why: "mac-shorter"), "\(mac)/\(phone)")
        }
        XCTAssertEqual(RemoteDictationOutcome.clippedMargin, 5)
        XCTAssertFalse(RemoteDictationOutcome.choose(macText: "abcde", captions: "abcdefghij").usedWhisper,
                       "exactly the margin goes to the captions")
    }

    func testCaptionsStandInForAnEmptyMacText() {
        XCTAssertEqual(RemoteDictationOutcome.choose(macText: "", captions: "from the phone"),
                       .init(raw: "from the phone", usedWhisper: false))
        XCTAssertEqual(RemoteDictationOutcome.choose(macText: "", captions: ""),
                       .init(raw: "", usedWhisper: false))
    }

    func testTheLogLineCarriesLengthsAndCountsOnly() {
        XCTAssertEqual(
            RemoteDictationOutcome.logLine(whisperChars: 40, captionChars: 38,
                                           choice: .init(raw: "x", usedWhisper: true),
                                           finalChars: 40, sent: 36, unsent: 0, late: false),
            "ptt stop path=remote whisper_chars=40 caption_chars=38 used=whisper chars=40 sent=36 unsent=0")
        XCTAssertEqual(
            RemoteDictationOutcome.logLine(whisperChars: 27, captionChars: 41,
                                           choice: .init(raw: "x", usedWhisper: false, why: "mac-shorter"),
                                           finalChars: 41, sent: 29, unsent: 3, late: true),
            "ptt stop path=remote whisper_chars=27 caption_chars=41 used=captions chars=41 sent=29 unsent=3 why=mac-shorter late=1")
    }
}
