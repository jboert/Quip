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
    }

    /// The Mac's text when it sent any; otherwise the phone's own captions.
    /// An empty Mac text is a timeout, an error, or a transcript the Mac
    /// withheld (silence), and the captions stand in. If nobody spoke the
    /// captions are empty too and nothing is typed.
    static func choose(macText: String, captions: String) -> Choice {
        macText.isEmpty ? Choice(raw: captions, usedWhisper: false)
                        : Choice(raw: macText, usedWhisper: true)
    }

    /// Lengths only, never the words. `caption_chars` is what the phone's own
    /// recognizer had for the same press: far above `whisper_chars` means the
    /// Mac got less audio than the phone heard; `caption_chars=0` beside a
    /// non-empty `whisper_chars` is the Mac hearing words the phone did not.
    /// `late=1`: a newer press had already begun when this one resolved.
    static func logLine(whisperChars: Int, captionChars: Int, usedWhisper: Bool,
                        finalChars: Int, late: Bool) -> String {
        "ptt stop path=remote whisper_chars=\(whisperChars) caption_chars=\(captionChars)"
            + " used=\(usedWhisper ? "whisper" : "captions") chars=\(finalChars)"
            + (late ? " late=1" : "")
    }
}
