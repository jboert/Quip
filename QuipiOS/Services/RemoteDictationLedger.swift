import Foundation

/// The remote dictation presses that were released and are still waiting for
/// the Mac's transcript.
///
/// Why this exists: the Mac answers about a second after the release. Until
/// 2026-12-08 the service kept ONE remote session, so a new press inside that
/// second replaced it. The Mac's transcript for the earlier press then had
/// nowhere to go, its session was freed before its safety timeout could
/// fire, and the completion that types the text was never called: the
/// dictation vanished with no log line. Seen live on 2026-12-08 at 23:08:23Z:
/// the Mac logged a transcript of 84 characters, the phone logged a new press
/// in the same second, and nothing was typed.
///
/// Each released press is kept here by its session id until it resolves, with
/// the captions heard during THAT press (a new press clears the shared caption
/// text). So every release ends in exactly one completion, whatever is pressed
/// next.
@MainActor
final class RemoteDictationLedger {

    private var awaiting: [UUID: RemoteSpeechSession] = [:]
    private var captions: [UUID: String] = [:]

    /// Presses released and not yet resolved.
    var awaitingCount: Int { awaiting.count }

    /// A new press began. Caption text for a press that was never released
    /// (the app went away mid-press) is dropped here, so it cannot pile up.
    func beginPress(_ id: UUID) {
        captions = captions.filter { awaiting[$0.key] != nil }
        captions[id] = ""
    }

    /// The phone's own recognizer heard `text` during press `id`.
    func noteCaption(_ text: String, for id: UUID) {
        guard captions[id] != nil else { return }
        captions[id] = text
    }

    /// The press was released. Finishes the upload and waits for the Mac;
    /// `completion` gets the Mac's text (empty on a timeout or an error) and
    /// the captions heard during this press. Called exactly once.
    func release(_ session: RemoteSpeechSession,
                 completion: @escaping @MainActor (_ macText: String, _ captions: String) -> Void) {
        let id = session.sessionId
        awaiting[id] = session
        Task { @MainActor [weak self] in
            await session.stop { [weak self] text in
                // The session calls this from the main actor (`@MainActor`
                // class); the closure type just does not say so.
                MainActor.assumeIsolated {
                    let heard = self?.captions.removeValue(forKey: id) ?? ""
                    self?.awaiting[id] = nil
                    completion(text, heard)
                }
            }
        }
    }

    /// Hands a transcript from the Mac to the released press it belongs to.
    /// False when no released press has that id.
    @discardableResult
    func route(sessionId: UUID, text: String, error: String?) -> Bool {
        guard let session = awaiting[sessionId] else { return false }
        session.handleTranscript(sessionId: sessionId, text: text, error: error)
        return true
    }
}

/// What a finished remote dictation types, and its `phone.log` line.
enum RemoteDictationOutcome {

    struct Choice: Equatable {
        let raw: String
        let usedWhisper: Bool
        /// Why the captions were used although the Mac sent text; nil otherwise.
        var why: String? = nil
    }

    /// The phone's captions being this many characters longer than the Mac's
    /// text means the Mac did not get all of the speech.
    ///
    /// Measured 2026-12-09 on the first dictations logged with both lengths:
    /// when the two agree the captions are ONE SHORTER than the Mac's text
    /// (24 against 25, 48 against 49: Whisper adds the full stop). When the
    /// Mac missed the start of the press they were 7, 8, 14 and 16 longer
    /// (41/34, 44/36, 41/27, and 16 against a lone "."). 5 sits between.
    static let clippedMargin = 5

    /// The Mac's text, unless it sent none or it clearly heard less than the
    /// phone did.
    ///
    /// - Empty Mac text is a timeout, an error, or a transcript the Mac
    ///   withheld (silence): the captions stand in. If nobody spoke the
    ///   captions are empty too and nothing is typed.
    /// - Captions longer than the Mac's text by `clippedMargin` or more: the
    ///   Mac's audio was cut short (seen at the start of a press), and a
    ///   complete sentence from the phone's recognizer beats a clipped one
    ///   from Whisper. The cost is Whisper's spelling for that dictation, and
    ///   for one where the captions are longer only because they spell out
    ///   numbers. Either way it is what was typed before the Mac's Whisper
    ///   worked at all.
    static func choose(macText: String, captions: String) -> Choice {
        if macText.isEmpty {
            return Choice(raw: captions, usedWhisper: false)
        }
        if captions.count - macText.count >= clippedMargin {
            return Choice(raw: captions, usedWhisper: false, why: "mac-shorter")
        }
        return Choice(raw: macText, usedWhisper: true)
    }

    /// Lengths and counts only, never the words. `caption_chars` is what the
    /// phone's own recognizer had for the same press. `sent`/`unsent` count
    /// this press's audio chunks: handed to the socket, or dropped because
    /// the client had no socket at that moment; compare `sent` with `chunks=`
    /// on the Mac's `transcribe` line. `failed=N` (only when N > 0): chunks
    /// counted in `sent` whose send failed afterwards, so they never left.
    /// `final=lost`: the final chunk could not be sent, so the press
    /// resolved at once from the captions instead of waiting 8 s. `why=mac-shorter`: the Mac sent text but the
    /// captions were clearly longer, so they were used. `late=1`: a newer
    /// press had already begun when this one resolved.
    static func logLine(whisperChars: Int, captionChars: Int, choice: Choice,
                        finalChars: Int, sent: Int, unsent: Int, late: Bool,
                        failed: Int = 0, final: RemoteChunkCount.Final = .sent) -> String {
        "ptt stop path=remote whisper_chars=\(whisperChars) caption_chars=\(captionChars)"
            + " used=\(choice.usedWhisper ? "whisper" : "captions") chars=\(finalChars)"
            + " sent=\(sent) unsent=\(unsent)"
            + (failed > 0 ? " failed=\(failed)" : "")
            + (final == .sent ? "" : " final=\(final.rawValue)")
            + (choice.why.map { " why=\($0)" } ?? "")
            + (late ? " late=1" : "")
    }
}

/// How many of one press's audio chunks reached the socket, and what became
/// of its final chunk.
@MainActor
final class RemoteChunkCount {
    enum Final: String { case sent, lost }
    var sent = 0
    var unsent = 0
    /// Handed to the socket, then failed (counted in `sent` as well).
    var failed = 0
    var final: Final = .sent
}

/// Sends one press's audio chunks, and ends the press at once when its final
/// chunk cannot be sent.
///
/// Why. The Mac transcribes a press only when its final chunk arrives
/// (`isFinal`). The phone sends a press on the connection it began on, and
/// that connection can go away mid-press (a socket reset; the Mac closing the
/// older of two connections, `dedup: dropping older connection`). Then the
/// final chunk was lost, the Mac purged the audio 30 s later (`purged …
/// reason=no-final-chunk`), and the phone waited its full 8 s before typing
/// its captions. Now a final chunk that finds no socket, or fails after it
/// was handed over, resolves the press at once (`finalLost`), from the
/// captions (`final=lost` on `ptt stop`).
///
/// Not done: sending it on another connection. The phone's other client is
/// usually a different Mac (two connections to one Mac are reaped), which
/// would transcribe a lone final chunk and could type that (reviewer's read
/// of `af52993`, 2026-12-09).
@MainActor
enum RemoteChunkDelivery {
    static func send(_ chunk: AudioChunkMessage,
                     primary: WebSocketClient,
                     count: RemoteChunkCount,
                     finalLost: @escaping @MainActor () -> Void) {
        let onSendError: @Sendable () -> Void = {
            Task { @MainActor in
                count.failed += 1
                if chunk.isFinal { markFinalLost(count: count, finalLost: finalLost) }
            }
        }
        if primary.sendAudioChunk(chunk, onSendError: onSendError) {
            count.sent += 1
            return
        }
        count.unsent += 1
        if chunk.isFinal { markFinalLost(count: count, finalLost: finalLost) }
    }

    /// Once per press. When the press already resolved (a late send error
    /// after the 8 s timeout), `finalLost` finds nothing in the ledger.
    private static func markFinalLost(count: RemoteChunkCount, finalLost: @MainActor () -> Void) {
        guard count.final == .sent else { return }
        count.final = .lost
        finalLost()
    }
}
