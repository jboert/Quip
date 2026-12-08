import Foundation

/// Stops the Mac from sending the phrases Whisper invents for silence.
///
/// Given a second or more of silence or faint noise, the large-v3 turbo model
/// does not return nothing: it returns a short, confident sentence. Measured
/// on this Mac 2026-12-08 with the app's own decode options: 1.5 s and 5 s of
/// digital silence, and 1.5 s of faint white noise, each came back as
/// "Thank you." (average log probability -0.13 to -0.31, no-speech
/// probability 0.000, so the model's own numbers do not tell it apart from
/// speech); 3 to 4 s of noise came back as ".".
///
/// The phone types whatever non-empty text the Mac returns in place of its
/// own captions, so without this an accidental press would type "Thank you."
/// into a terminal.
///
/// A dropped transcript is sent as an empty one, which is the phone's cue to
/// use its own captions. So if the owner really did say "thank you", the
/// captions still carry it; if nobody spoke, the captions are empty and
/// nothing is typed. The guard can therefore only cost Whisper's spelling of
/// these few phrases, never the dictation.
///
/// A closed list on purpose. "Thank you." and "." are the two measured here.
/// The rest are the ones widely reported for Whisper on silence; they were
/// not reproduced on this Mac. Add a phrase when `whisper.log` and the phone
/// show a new one, and do not loosen this into a length rule: short commands
/// ("yes", "commit it") are real dictations.
enum WhisperSilenceGuard {

    /// Compared after `normalize`: lowercased, punctuation removed.
    static let phrases: Set<String> = [
        "thank you",
        "thank you very much",
        "thank you so much",
        "thanks for watching",
        "thank you for watching",
        "you",
        "bye",
        "bye bye",
        "please subscribe",
        "subtitles by the amara org community",
    ]

    /// True for a cleaned transcript that is nothing but punctuation, or in
    /// which EVERY sentence is one of `phrases` ("Thank you.", and also
    /// "Thank you. Thank you." or "Thank you. Bye.", which a longer silence
    /// can come back as). One sentence that is not on the list makes the whole
    /// transcript real: "Thank you. Now run the tests." goes through intact.
    /// An empty transcript is not an artifact: there is nothing to drop.
    static func isSilenceArtifact(_ cleaned: String) -> Bool {
        guard !cleaned.isEmpty else { return false }
        let sentences = cleaned
            .components(separatedBy: sentenceEnds)
            .map(normalize)
            .filter { !$0.isEmpty }
        return sentences.allSatisfy { phrases.contains($0) }
    }

    private static let sentenceEnds = CharacterSet(charactersIn: ".!?…\n\r")

    /// Lowercased, every run of non-alphanumerics turned into one space.
    static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
