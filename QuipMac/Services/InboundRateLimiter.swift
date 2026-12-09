import Foundation

/// How many messages a second one connected client may send before the Mac
/// stops reading them.
///
/// Two budgets, because dictation audio is not like the rest. Until
/// 2026-12-09 there was one budget of 10 messages a second for everything,
/// and a message over it was dropped with no log line. Remote dictation sends
/// its audio as 100 ms chunks: 10 a second for as long as the button is held,
/// plus the half second of pre-roll as a burst of 5 at the press, plus the
/// `stt_state`, `phone_log` and heartbeat messages around it. So every
/// dictation lost audio, most of it in the first second (the Mac's text was
/// missing the first words: 27 characters where the phone heard 41), and
/// sometimes the chunk dropped was the final one, which left the Mac holding
/// audio it never transcribed (`purged … reason=no-final-chunk`) and the
/// phone waiting 8 s.
///
/// Audio gets its own budget, large enough for back-to-back presses. The
/// budget for everything else is unchanged. A drop is reported once per
/// window through `Verdict.dropFirstInWindow`, so it can be logged without
/// one line per dropped message.
struct InboundRateLimiter {

    enum Kind: Equatable {
        case audioChunk
        case other
    }

    enum Verdict: Equatable {
        case allow
        /// Over the budget; the first drop of this kind in this window.
        case dropFirstInWindow
        /// Over the budget; a drop in this window was already reported.
        case drop

        var isAllowed: Bool { self == .allow }
    }

    static let maxMessagesPerSecond = 10
    /// 10 a second while speaking, a burst of 5 at each press, and a second
    /// press can begin while the one before is still sending its tail. 60 is
    /// several times the most a real dictation produces and still bounds a
    /// client that floods.
    static let maxAudioChunksPerSecond = 60

    private struct Window {
        var start = Date.distantPast
        var count = 0
        var reportedDrop = false

        mutating func admit(limit: Int, now: Date) -> Verdict {
            if now.timeIntervalSince(start) >= 1.0 {
                start = now
                count = 1
                reportedDrop = false
                return .allow
            }
            count += 1
            if count <= limit { return .allow }
            if reportedDrop { return .drop }
            reportedDrop = true
            return .dropFirstInWindow
        }
    }

    private var audio = Window()
    private var other = Window()

    static func kind(ofMessageType type: String?) -> Kind {
        type == "audio_chunk" ? .audioChunk : .other
    }

    mutating func admit(_ kind: Kind, now: Date = Date()) -> Verdict {
        switch kind {
        case .audioChunk: return audio.admit(limit: Self.maxAudioChunksPerSecond, now: now)
        case .other: return other.admit(limit: Self.maxMessagesPerSecond, now: now)
        }
    }
}
