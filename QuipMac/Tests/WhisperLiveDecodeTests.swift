#if canImport(WhisperKit)
import XCTest
import WhisperKit
@testable import Quip

/// The decode options the app uses, and an opt-in run of the real model.
///
/// 2026-12-08: the Mac's transcript had come back empty for 2660 of 2741
/// remote dictations. Seeding the decode with the vocabulary prompt made
/// WhisperKit 0.18.0 return nothing for a spoken test sentence every time
/// (see `WhisperKitTranscriber.decodeOptions` for what that does and does not
/// explain).
final class WhisperLiveDecodeTests: XCTestCase {

    /// Fast, always runs: the app decodes with no prompt, in English.
    func testTheAppDecodesWithoutAPrompt() {
        let options = WhisperKitTranscriber.decodeOptions()
        XCTAssertNil(options.promptTokens, "any prompt empties the transcript with WhisperKit 0.18.0")
        XCTAssertNil(options.prefixTokens)
        XCTAssertEqual(options.language, "en")
        XCTAssertEqual(options.detectLanguage, false)
    }

    /// Opt-in, because it loads the 626 MB model (seconds warm, minutes cold):
    ///
    ///     TEST_RUNNER_QUIP_WHISPER_LIVE=1 xcodebuild test … \
    ///         -only-testing:QuipMacTests/WhisperLiveDecodeTests
    ///
    /// Builds WhisperKit with the app's own config, speaks a sentence with
    /// `say`, and sends it through the app's transcriber three times. With the
    /// vocabulary prompt in place all three came back empty. Then it checks
    /// what silence comes back as, and that the guard catches it.
    ///
    /// Skips where the model is not on disk; it never downloads the model or
    /// the tokenizer (both are read from the app's own folder).
    func testTheRealModelTranscribesEveryTimeAndSilenceIsCaught() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QUIP_WHISPER_LIVE"] == "1",
                          "opt-in: set TEST_RUNNER_QUIP_WHISPER_LIVE=1")
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Quip", isDirectory: true)
        let model = WhisperModelLadder.models[0]
        let folder = base.appendingPathComponent("models/argmaxinc/whisperkit-coreml/\(model)").path
        try XCTSkipUnless(FileManager.default.fileExists(atPath: folder),
                          "the model is not on this machine; this test never downloads it")
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: base.appendingPathComponent("models/openai").path),
            "the tokenizer is not on this machine; this test never downloads it")

        let samples = try Self.spokenSamples(
            "Please open the settings file and change the timeout, then run the tests again.")
        XCTAssertGreaterThan(samples.count, 16_000, "at least a second of audio")

        let kit = try await WhisperKit(WhisperKitTranscriber.kitConfig(
            model: model, downloadBase: base, modelFolder: folder, download: false))
        XCTAssertNotNil(kit.tokenizer, "the app's config loads the model and tokenizer at init")
        let transcriber = WhisperKitTranscriber(kit: kit)
        for call in 1...3 {
            let raw = try await transcriber.transcribe(audioArray: samples)
            let cleaned = WhisperOutputCleaner.clean(raw)
            XCTAssertTrue(cleaned.lowercased().contains("settings") && cleaned.lowercased().contains("tests"),
                          "call \(call) returned \(cleaned.count) characters: [\(cleaned)]")
            XCTAssertFalse(WhisperSilenceGuard.isSilenceArtifact(cleaned), "real speech is not dropped")
        }

        // Silence: whatever the model invents for it must not leave the Mac.
        for seconds in [1.5, 5.0, 12.0, 28.0, 45.0] {
            let raw = try await transcriber.transcribe(
                audioArray: [Float](repeating: 0, count: Int(seconds * 16_000)))
            let cleaned = WhisperOutputCleaner.clean(raw)
            print("QUIP-LIVE silence_s=\(seconds) chars=\(cleaned.count) caught=\(WhisperSilenceGuard.isSilenceArtifact(cleaned))")
            XCTAssertTrue(cleaned.isEmpty || WhisperSilenceGuard.isSilenceArtifact(cleaned),
                          "\(seconds) s of silence came back as [\(cleaned)], which the guard lets through")
        }
    }

    /// `say` to a temporary file, converted to the 16 kHz mono the phone sends.
    private static func spokenSamples(_ sentence: String) throws -> [Float] {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quip-whisper-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let aiff = dir.appendingPathComponent("s.aiff").path
        let wav = dir.appendingPathComponent("s.wav").path
        try run("/usr/bin/say", ["-o", aiff, sentence])
        try run("/usr/bin/afconvert", ["-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, wav])

        let data = try Data(contentsOf: URL(fileURLWithPath: wav))
        let marker = try XCTUnwrap(data.range(of: Data("data".utf8)), "no data chunk in the WAV")
        let pcm = data.subdata(in: (marker.upperBound + 4)..<data.count)
        var samples = [Float](repeating: 0, count: pcm.count / 2)
        pcm.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count { samples[i] = Float(Int16(littleEndian: p[i])) / 32767.0 }
        }
        return samples
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(tool) failed")
    }
}
#endif
