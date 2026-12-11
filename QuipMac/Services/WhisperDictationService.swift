import Foundation
#if canImport(WhisperKit)
import WhisperKit
#endif

/// Whisper models to try at setup, best first. large-v3 turbo (v20240930,
/// 626 MB quantized) is far stronger on jargon than small.en. small.en is
/// last because every existing install already has it on disk, so a failed
/// or offline turbo download still ends in a working model.
enum WhisperModelLadder {
    static let models = [
        "openai_whisper-large-v3-v20240930_626MB",
        "openai_whisper-small.en",
    ]
}

/// Abstraction so `WhisperDictationService` can be unit-tested without a
/// real WhisperKit instance.
protocol WhisperTranscriber: Sendable {
    func transcribe(audioArray: [Float]) async throws -> String
}

#if canImport(WhisperKit)
final class WhisperKitTranscriber: WhisperTranscriber, @unchecked Sendable {
    private let kit: WhisperKit
    init(kit: WhisperKit) { self.kit = kit }
    func transcribe(audioArray: [Float]) async throws -> String {
        let results: [TranscriptionResult] = try await kit.transcribe(
            audioArray: audioArray, decodeOptions: Self.decodeOptions())
        return results.map(\.text).joined(separator: " ")
    }

    /// The options every remote dictation is decoded with.
    ///
    /// No `promptTokens`. Until 2026-12-08 the decode was seeded with the Quip
    /// vocabulary (`QuipDictationVocabulary.promptTokens`), and the Mac's
    /// transcript came back empty for 2660 of 2741 remote dictations
    /// (`phone.log`, `used=captions` against `used=whisper`); the phone typed
    /// its own captions instead.
    ///
    /// What was measured, on this Mac, WhisperKit 0.18.0, large-v3 turbo, a
    /// 6 s sentence spoken by `say`: no prompt, 107 characters in 1.1 s; the
    /// 126-token vocabulary, its last 20 tokens, a one-sentence prompt, and
    /// each of those with the fallback thresholds off or timestamps off:
    /// 0 characters, one empty segment, every time.
    ///
    /// What that does not explain: of the 81 real dictations Whisper did
    /// answer, 73 were not the first after a launch, so they had the prompt
    /// (the first one ran without it, because the tokenizer was not loaded
    /// yet). So a prompt empties the transcript for synthetic speech always
    /// and for real speech nearly always, not always; why some got through is
    /// not known. And not every empty one was the prompt: the first dictation
    /// after a launch had no prompt and usually failed anyway, on the model
    /// load (`kitConfig`).
    ///
    /// Jargon is still corrected: the phone's corrector rewrites the final
    /// transcript. If a later WhisperKit decodes with a prompt again, prove it
    /// with `WhisperLiveDecodeTests` before putting the prompt back.
    ///
    /// English is forced: large-v3 is multilingual, and a short or noisy clip
    /// could otherwise be decoded as another language.
    static func decodeOptions() -> DecodingOptions {
        DecodingOptions(language: "en", detectLanguage: false)
    }

    /// How the app builds WhisperKit, shared with the live test so the two
    /// cannot drift.
    ///
    /// `load: true` is the point. WhisperKit 0.18.0 loads at init only when a
    /// `modelFolder` is passed; given a model name and a download base it
    /// returns with nothing loaded, and the first transcription then loads
    /// the model and the tokenizer inside the phone's 8 s wait. That load was
    /// 1.7 s here with CoreML's compiled copy cached and 97 s without. Loaded
    /// at init, the wait is spent before the Mac says it is ready, while the
    /// phone is still using its own recognizer.
    ///
    /// `downloadBase` also places the tokenizer (WhisperKit falls back to
    /// `~/Documents/huggingface` without it).
    static func kitConfig(model: String,
                          downloadBase: URL,
                          modelFolder: String? = nil,
                          download: Bool = true) -> WhisperKitConfig {
        WhisperKitConfig(model: model,
                         downloadBase: downloadBase,
                         modelFolder: modelFolder,
                         load: true,
                         download: download)
    }
}
#endif

/// Mac-side: per-PTT-session PCM buffering + Whisper transcription. One
/// instance per running Quip process.
final class WhisperDictationService: @unchecked Sendable {

    struct SessionBuffer {
        var samples: [Float] = []
        var lastTouched: Date = Date()
        /// When this session's first chunk arrived, and how many have.
        var firstChunkAt: Date = Date()
        var chunks = 0
    }

    private let transcriber: WhisperTranscriber
    private let send: (Any) -> Void
    private let log: @Sendable (String) -> Void
    private let staleWindow: TimeInterval
    private let queue = DispatchQueue(label: "com.quip.whisper.mac")
    private var sessions: [UUID: SessionBuffer] = [:]

    /// `log` gets one line per transcription and one per purge that dropped
    /// audio (`whisper.log` in the app). It never gets transcript text.
    init(transcriber: WhisperTranscriber,
         staleWindow: TimeInterval = 30.0,
         log: @escaping @Sendable (String) -> Void = { _ in },
         send: @escaping (Any) -> Void) {
        self.transcriber = transcriber
        self.staleWindow = staleWindow
        self.log = log
        self.send = send
    }

    /// The phone sends 16 kHz mono (`AudioChunkMessage`).
    static let sampleRate = 16_000.0

    /// One `whisper.log` line for one finished transcription.
    ///
    /// Until 2026-12-08 the Mac wrote nothing per dictation, and `phone.log`
    /// showed Whisper returning nothing for 171 of 175 remote dictations in a
    /// week with no way to tell why: no audio arrived, the decode took longer
    /// than the phone's 8 s wait, it produced only placeholder tokens, or it
    /// threw. The four read differently here: `audio_s`, `ms`, `raw_chars`
    /// against `chars`, and `error`.
    ///
    /// Lengths only. What was said is in `audit.log` and nowhere else.
    ///
    /// `ms` is the decode, from the final chunk's arrival to the result. That
    /// is the clock the phone's 8 s wait is on: it starts its timer after it
    /// has sent the final chunk (`RemoteSpeechSession`). `recv_ms` is first
    /// chunk to final chunk, so it includes the time spent speaking: it is a
    /// slow upload only when it is well above `audio_s` × 1000.
    static func transcriptionLogLine(sessionId: UUID,
                                     sampleCount: Int,
                                     chunkCount: Int,
                                     receiving: TimeInterval,
                                     elapsed: TimeInterval,
                                     rawLength: Int?,
                                     cleanedLength: Int?,
                                     dropped: String? = nil,
                                     error: String?) -> String {
        let session = String(sessionId.uuidString.prefix(8))
        let audio = String(format: "%.1f", Double(sampleCount) / sampleRate)
        var line = "transcribe session=\(session) chunks=\(chunkCount) audio_s=\(audio)"
            + " recv_ms=\(Int((receiving * 1000).rounded()))"
            + " ms=\(Int((elapsed * 1000).rounded()))"
        if let rawLength, let cleanedLength {
            line += " raw_chars=\(rawLength) chars=\(cleanedLength)"
        }
        // A bare token from a closed set, never the words (`silence-phrase`).
        if let dropped {
            line += " dropped=\(dropped)"
        }
        if let error {
            let safe = error
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
                .replacingOccurrences(of: "\r", with: "\\r")
            line += " error=\"\(safe)\""
        }
        return line
    }

    /// The line for audio that arrived while there was no service to take it:
    /// WhisperKit still loading, or its setup failed. Written once per
    /// dictation (on the first chunk), by the caller that found no service.
    /// Without it an empty `whisper.log` could mean "no dictations" or "every
    /// dictation was dropped here".
    static func noServiceLogLine(sessionId: UUID, state: String) -> String {
        "dropped session=\(sessionId.uuidString.prefix(8)) reason=no-service state=\(state)"
    }

    /// Number of times a chunk was decoded while on the main thread.
    ///
    /// Same regression oracle as `TerminalStateDetector.mainThreadProcessSpawns`,
    /// for a different blocking primitive. `ingest` is reached from the MainActor
    /// message loop once per audio chunk of every PTT stream, so a base64 decode
    /// there is the highest-frequency main-thread block in the app. Incremented
    /// inside the decode itself so it cannot drift away from where the work
    /// actually runs; it must stay 0. `nonisolated(unsafe)` for the same reason
    /// the spawn counter is: only the main thread ever writes it, and an off-main
    /// decode — the correct case — leaves it alone.
    nonisolated(unsafe) private(set) static var mainThreadChunkDecodes = 0

    /// Test-only reset so each case starts from a known count.
    static func resetMainThreadChunkDecodeCount() {
        mainThreadChunkDecodes = 0
    }

    /// Fire-and-forget ingest. Used when the caller doesn't need to await the
    /// transcription result (the normal message-loop case).
    ///
    /// Nothing here runs on the caller's thread. Both halves of this used to:
    /// the base64 → `[Float]` decode, and a `queue.sync` that parked main behind
    /// whatever the whisper queue was already doing. `queue` is serial, so
    /// hopping onto it with `async` preserves the ordering callers rely on — a
    /// `hasBuffer` or `purgeStaleSessions` issued after this call still runs
    /// after this block, because both enter the same serial queue behind it.
    func ingest(_ chunk: AudioChunkMessage) {
        queue.async { [self] in
            append(chunk)
            if chunk.isFinal {
                Task { await finalize(sessionId: chunk.sessionId) }
            }
        }
    }

    /// Test-only variant that awaits the finalize Task so assertions see
    /// the send-closure call. Routes through the same off-main append as
    /// `ingest` — a `queue.sync` here would decode on the caller's thread and
    /// make the tests disagree with production about where the work happens.
    func ingestAsync(_ chunk: AudioChunkMessage) async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                append(chunk)
                continuation.resume()
            }
        }
        if chunk.isFinal { await finalize(sessionId: chunk.sessionId) }
    }

    /// Decode a chunk and fold it into its session buffer.
    /// MUST be called on `queue` — it touches `sessions` unsynchronized.
    private func append(_ chunk: AudioChunkMessage) {
        let samples = Self.decodeInt16LE(base64: chunk.pcmBase64)
        var buf = sessions[chunk.sessionId] ?? SessionBuffer()
        buf.samples.append(contentsOf: samples)
        buf.lastTouched = Date()
        buf.chunks += 1
        sessions[chunk.sessionId] = buf
    }

    func hasBuffer(for sessionId: UUID) -> Bool {
        queue.sync { sessions[sessionId] != nil }
    }

    func purgeStaleSessions() {
        let dropped: (sessions: Int, samples: Int) = queue.sync {
            let cutoff = Date().addingTimeInterval(-staleWindow)
            let stale = sessions.filter { $0.value.lastTouched <= cutoff }
            sessions = sessions.filter { $0.value.lastTouched > cutoff }
            return (stale.count, stale.values.reduce(0) { $0 + $1.samples.count })
        }
        // Audio that never got its final chunk is a dictation the phone gave
        // up on: it is never transcribed, and nothing else records that.
        if dropped.sessions > 0 {
            let audio = String(format: "%.1f", Double(dropped.samples) / Self.sampleRate)
            log("purged sessions=\(dropped.sessions) audio_s=\(audio) reason=no-final-chunk")
        }
    }

    private func finalize(sessionId: UUID) async {
        let buffer: SessionBuffer = queue.sync {
            let b = sessions[sessionId] ?? SessionBuffer()
            sessions.removeValue(forKey: sessionId)
            return b
        }
        let samples = buffer.samples
        let started = Date()
        do {
            let raw = try await transcriber.transcribe(audioArray: samples)
            // WhisperKit emits placeholder tokens like `[BLANK_AUDIO]`,
            // `(silence)`, `[NO_SPEECH]` for non-speech segments. They get
            // typed verbatim into the user's terminal as garbage if we
            // ship them through. Strip before sending.
            let stripped = WhisperOutputCleaner.clean(raw)
            // Whisper answers silence with a short confident sentence
            // ("Thank you."). Sent as empty, so the phone uses its own
            // captions: see `WhisperSilenceGuard`.
            let artifact = WhisperSilenceGuard.isSilenceArtifact(stripped)
            let cleaned = artifact ? "" : stripped
            log(Self.transcriptionLogLine(sessionId: sessionId, sampleCount: samples.count,
                                          chunkCount: buffer.chunks,
                                          receiving: started.timeIntervalSince(buffer.firstChunkAt),
                                          elapsed: Date().timeIntervalSince(started),
                                          rawLength: raw.count, cleanedLength: cleaned.count,
                                          dropped: artifact ? "silence-phrase" : nil,
                                          error: nil))
            send(TranscriptResultMessage(sessionId: sessionId, text: cleaned, error: nil))
        } catch {
            log(Self.transcriptionLogLine(sessionId: sessionId, sampleCount: samples.count,
                                          chunkCount: buffer.chunks,
                                          receiving: started.timeIntervalSince(buffer.firstChunkAt),
                                          elapsed: Date().timeIntervalSince(started),
                                          rawLength: nil, cleanedLength: nil,
                                          error: error.localizedDescription))
            send(TranscriptResultMessage(sessionId: sessionId, text: "",
                                         error: error.localizedDescription))
        }
    }

    private static func decodeInt16LE(base64: String) -> [Float] {
        if Thread.isMainThread { mainThreadChunkDecodes += 1 }
        guard let data = Data(base64Encoded: base64), !data.isEmpty else { return [] }
        let count = data.count / 2
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: Int16.self).baseAddress!
            for i in 0..<count {
                out[i] = Float(p[i]) / 32767.0
            }
        }
        return out
    }
}
