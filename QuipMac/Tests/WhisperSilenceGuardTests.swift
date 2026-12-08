import XCTest
@testable import Quip

/// What the Mac refuses to send as a transcript, and that the service applies
/// it. Background in `WhisperSilenceGuard`.
final class WhisperSilenceGuardTests: XCTestCase {

    func testTheTwoMeasuredSilenceOutputsAreCaught() {
        XCTAssertTrue(WhisperSilenceGuard.isSilenceArtifact("Thank you."))
        XCTAssertTrue(WhisperSilenceGuard.isSilenceArtifact("."))
    }

    func testCaseSpacingAndPunctuationDoNotMatter() {
        for text in ["thank you", " Thank you! ", "THANK YOU.", "Thank  you…", "Thanks for watching!",
                     "Bye.", "you", "...", "?!", "♪"] {
            XCTAssertTrue(WhisperSilenceGuard.isSilenceArtifact(text), text)
        }
    }

    /// The list is exact phrases, not a prefix or a length rule: anything said
    /// around the phrase, and any short command, goes through.
    func testRealDictationsGoThrough() {
        for text in ["Thank you, now run the tests.", "Yes.", "No", "Commit it and push.", "Okay.",
                     "you should have different agents", "Say thank you to them", "2", "Bye for now"] {
            XCTAssertFalse(WhisperSilenceGuard.isSilenceArtifact(text), text)
        }
    }

    /// A longer silence can come back as the phrase more than once.
    func testATranscriptMadeOnlyOfListedSentencesIsCaught() {
        for text in ["Thank you. Thank you.", "Thank you. Bye.", "Thank you!\nThank you.", "you. you. you."] {
            XCTAssertTrue(WhisperSilenceGuard.isSilenceArtifact(text), text)
        }
    }

    /// One real sentence keeps the whole transcript, listed sentences included.
    func testOneRealSentenceKeepsEverything() {
        for text in ["Thank you. Now run the tests.", "Run the tests. Thank you.", "Thank you thank you",
                     "Bye. See you at 3.5 percent."] {
            XCTAssertFalse(WhisperSilenceGuard.isSilenceArtifact(text), text)
        }
    }

    func testAnEmptyTranscriptIsNotAnArtifact() {
        XCTAssertFalse(WhisperSilenceGuard.isSilenceArtifact(""))
    }

    private func chunk(_ sessionId: UUID, seq: Int, samples: Int, isFinal: Bool = false) -> AudioChunkMessage {
        AudioChunkMessage(sessionId: sessionId, seq: seq,
                          pcmBase64: Data(count: samples * 2).base64EncodedString(), isFinal: isFinal)
    }

    /// The wiring: the service sends the artifact as an EMPTY transcript with
    /// no error (the phone's cue to use its captions) and says so in the log
    /// without the words.
    func testTheServiceSendsASilencePhraseAsEmptyAndLogsIt() async {
        let fake = FakeTranscriber(); fake.canned = " Thank you."
        var sent: [Any] = []
        let lines = LockedLines()
        let service = WhisperDictationService(transcriber: fake, log: { lines.append($0) }) { sent.append($0) }
        let sid = UUID()
        service.ingest(chunk(sid, seq: 0, samples: 24_000))
        await service.ingestAsync(chunk(sid, seq: 1, samples: 0, isFinal: true))

        let results = sent.compactMap { $0 as? TranscriptResultMessage }
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.text, "")
        XCTAssertNil(results.first?.error)
        let line = lines.all.first { $0.hasPrefix("transcribe ") } ?? ""
        XCTAssertTrue(line.contains("raw_chars=11 chars=0 dropped=silence-phrase"), line)
        XCTAssertFalse(line.lowercased().contains("thank"), "lengths only, never the words")
    }

    func testTheServiceSendsRealSpeechUnchangedWithNoDroppedField() async {
        let fake = FakeTranscriber(); fake.canned = " Thank you, now run the tests."
        var sent: [Any] = []
        let lines = LockedLines()
        let service = WhisperDictationService(transcriber: fake, log: { lines.append($0) }) { sent.append($0) }
        let sid = UUID()
        service.ingest(chunk(sid, seq: 0, samples: 24_000))
        await service.ingestAsync(chunk(sid, seq: 1, samples: 0, isFinal: true))

        let results = sent.compactMap { $0 as? TranscriptResultMessage }
        XCTAssertEqual(results.first?.text, "Thank you, now run the tests.")
        let line = lines.all.first { $0.hasPrefix("transcribe ") } ?? ""
        XCTAssertFalse(line.contains("dropped="), line)
    }
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}
