import XCTest
@testable import Quip

final class FakeTranscriber: WhisperTranscriber, @unchecked Sendable {
    var canned: String = "hello"
    var throwError: Error?
    var lastSampleCount: Int = 0
    func transcribe(audioArray: [Float]) async throws -> String {
        lastSampleCount = audioArray.count
        if let throwError { throw throwError }
        return canned
    }
}

final class WhisperDictationServiceTests: XCTestCase {

    func chunk(sessionId: UUID, seq: Int, samples: Int, isFinal: Bool = false) -> AudioChunkMessage {
        // fake int16 LE samples — zeros are fine
        let data = Data(count: samples * 2)
        return AudioChunkMessage(sessionId: sessionId, seq: seq,
                                 pcmBase64: data.base64EncodedString(), isFinal: isFinal)
    }

    /// `ingest` is called from the MainActor message loop once per audio chunk
    /// of every PTT stream. Decoding there blocks main for the length of the
    /// decode, every chunk — so the count has to stay at zero for both entry
    /// points, including the one the other tests in this file drive.
    /// `@MainActor` is load-bearing, not decoration: a plain `async` XCTest
    /// method runs on a cooperative thread, so without it the call below is not
    /// coming from main and a zero count would prove nothing. The first
    /// assertion exists to keep that true if anyone drops the attribute.
    @MainActor
    func testChunkDecodeNeverRunsOnTheMainThread() async {
        WhisperDictationService.resetMainThreadChunkDecodeCount()
        let fake = FakeTranscriber()
        let svc = WhisperDictationService(transcriber: fake) { _ in }
        let sid = UUID()

        XCTAssertTrue(Thread.isMainThread, "the counter only proves anything if the caller IS main")
        svc.ingest(chunk(sessionId: sid, seq: 0, samples: 1600))
        await svc.ingestAsync(chunk(sessionId: sid, seq: 1, samples: 1600))
        // Ordered behind both appends on the same serial queue, so by the time
        // this returns the decodes have happened.
        XCTAssertTrue(svc.hasBuffer(for: sid))

        XCTAssertEqual(
            WhisperDictationService.mainThreadChunkDecodes, 0,
            "a PCM chunk was base64-decoded on the main thread")
    }

    func testBuffersPerSession() async {
        let fake = FakeTranscriber()
        var sent: [Any] = []
        let svc = WhisperDictationService(transcriber: fake) { sent.append($0) }
        let a = UUID(); let b = UUID()
        svc.ingest(chunk(sessionId: a, seq: 0, samples: 1600))
        svc.ingest(chunk(sessionId: b, seq: 0, samples: 3200))

        // nothing sent yet — no final
        XCTAssertTrue(sent.isEmpty)
    }

    func testFinalTriggersTranscribeAndSend() async {
        let fake = FakeTranscriber(); fake.canned = "transcribed"
        var sent: [Any] = []
        let svc = WhisperDictationService(transcriber: fake) { sent.append($0) }
        let sid = UUID()
        svc.ingest(chunk(sessionId: sid, seq: 0, samples: 1600))
        await svc.ingestAsync(chunk(sessionId: sid, seq: 1, samples: 0, isFinal: true))

        let results = sent.compactMap { $0 as? TranscriptResultMessage }
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].sessionId, sid)
        XCTAssertEqual(results[0].text, "transcribed")
        XCTAssertNil(results[0].error)
        XCTAssertEqual(fake.lastSampleCount, 1600)
    }

    // MARK: - One whisper.log line per dictation

    /// Collects log lines from whichever thread writes them.
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    /// 2026-12-08: `phone.log` showed Mac Whisper returning nothing for 171 of
    /// 175 remote dictations in a week, and the Mac had written nothing about
    /// any of them. One line each now, with what tells the causes apart.
    func testATranscriptionLogsItsAudioLengthAndResultLengthsButNotTheWords() async {
        let fake = FakeTranscriber(); fake.canned = "[BLANK_AUDIO] deploy the secret thing"
        let lines = Lines()
        let svc = WhisperDictationService(transcriber: fake, log: { lines.add($0) }) { _ in }
        let sid = UUID()
        svc.ingest(chunk(sessionId: sid, seq: 0, samples: 24_000))
        await svc.ingestAsync(chunk(sessionId: sid, seq: 1, samples: 0, isFinal: true))

        XCTAssertEqual(lines.all.count, 1)
        let line = lines.all[0]
        XCTAssertTrue(line.hasPrefix("transcribe session=\(sid.uuidString.prefix(8)) chunks=2 audio_s=1.5 recv_ms="), line)
        XCTAssertTrue(line.contains(" ms="), line)
        XCTAssertTrue(line.contains(" raw_chars=\(fake.canned.count) "), line)
        XCTAssertTrue(line.hasSuffix(" chars=\(WhisperOutputCleaner.clean(fake.canned).count)"), line)
        XCTAssertFalse(line.contains("secret"), "what was said belongs in audit.log only")
        XCTAssertFalse(line.contains("error="))
    }

    func testAFailedTranscriptionLogsTheError() async {
        struct Boom: LocalizedError { var errorDescription: String? { "model \"x\" not loaded" } }
        let fake = FakeTranscriber(); fake.throwError = Boom()
        let lines = Lines()
        let svc = WhisperDictationService(transcriber: fake, log: { lines.add($0) }) { _ in }
        await svc.ingestAsync(chunk(sessionId: UUID(), seq: 0, samples: 800, isFinal: true))

        XCTAssertEqual(lines.all.count, 1)
        XCTAssertTrue(lines.all[0].hasSuffix(" error=\"model \\\"x\\\" not loaded\""), lines.all[0])
        XCTAssertFalse(lines.all[0].contains("chars="))
    }

    /// `ms` is the decode, final chunk to result: the clock the phone's 8 s
    /// wait runs on (it starts after the final chunk is sent). `recv_ms` is
    /// first chunk to final chunk and includes the speaking, so a 9 s
    /// dictation decoded in 0.4 s must not read as a timeout.
    func testTheLineSeparatesDecodeTimeFromTimeSpentReceiving() {
        let sid = UUID()
        let line = WhisperDictationService.transcriptionLogLine(
            sessionId: sid, sampleCount: 32_000, chunkCount: 20,
            receiving: 9.25, elapsed: 0.4,
            rawLength: 12, cleanedLength: 12, error: nil)
        XCTAssertEqual(line, "transcribe session=\(sid.uuidString.prefix(8)) chunks=20 audio_s=2.0"
                             + " recv_ms=9250 ms=400 raw_chars=12 chars=12")
    }

    /// Audio that arrives while WhisperKit is loading or failed is dropped
    /// before the service exists. One line says so.
    func testAudioWithNoServiceHasItsOwnLine() {
        let sid = UUID()
        XCTAssertEqual(WhisperDictationService.noServiceLogLine(sessionId: sid, state: "failed"),
                       "dropped session=\(sid.uuidString.prefix(8)) reason=no-service state=failed")
    }

    /// Audio whose final chunk never came is never transcribed. The phone
    /// waits 8 s and falls back to its captions; this was invisible too.
    func testAudioThatNeverGotItsFinalChunkIsLoggedWhenPurged() async {
        let lines = Lines()
        let svc = WhisperDictationService(transcriber: FakeTranscriber(), staleWindow: 0,
                                          log: { lines.add($0) }) { _ in }
        await svc.ingestAsync(chunk(sessionId: UUID(), seq: 0, samples: 16_000))
        svc.purgeStaleSessions()
        XCTAssertEqual(lines.all, ["purged sessions=1 audio_s=1.0 reason=no-final-chunk"])

        svc.purgeStaleSessions()
        XCTAssertEqual(lines.all.count, 1, "a purge that drops nothing logs nothing")
    }

    func testTranscribeFailurePropagatesAsError() async {
        struct Boom: Error {}
        let fake = FakeTranscriber(); fake.throwError = Boom()
        var sent: [Any] = []
        let svc = WhisperDictationService(transcriber: fake) { sent.append($0) }
        let sid = UUID()
        await svc.ingestAsync(chunk(sessionId: sid, seq: 0, samples: 800, isFinal: true))

        let results = sent.compactMap { $0 as? TranscriptResultMessage }
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results[0].text, "")
        XCTAssertNotNil(results[0].error)
    }

    func testSessionBufferClearsAfterFinal() async {
        let fake = FakeTranscriber()
        var sent: [Any] = []
        let svc = WhisperDictationService(transcriber: fake) { sent.append($0) }
        let sid = UUID()
        svc.ingest(chunk(sessionId: sid, seq: 0, samples: 1600))
        await svc.ingestAsync(chunk(sessionId: sid, seq: 1, samples: 0, isFinal: true))
        XCTAssertFalse(svc.hasBuffer(for: sid))
    }

    func testStaleSessionsPurged() async {
        let fake = FakeTranscriber()
        var sent: [Any] = []
        let svc = WhisperDictationService(transcriber: fake, staleWindow: 0.1) { sent.append($0) }
        let sid = UUID()
        svc.ingest(chunk(sessionId: sid, seq: 0, samples: 1600))
        try? await Task.sleep(nanoseconds: 250_000_000)
        svc.purgeStaleSessions()
        XCTAssertFalse(svc.hasBuffer(for: sid))
    }

    // MARK: - Model ladder

    func test_ladderPrefersTurboThenTheModelAlreadyOnDisk() {
        XCTAssertEqual(WhisperModelLadder.models.first, "openai_whisper-large-v3-v20240930_626MB")
    }

    func test_ladderEndsOnTheModelAlreadyOnDisk() {
        // small.en is what every existing install already downloaded, so a
        // failed turbo download still leaves dictation working.
        XCTAssertEqual(WhisperModelLadder.models.last, "openai_whisper-small.en")
    }
}
