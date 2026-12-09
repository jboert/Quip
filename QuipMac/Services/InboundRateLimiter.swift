import Foundation

/// How many messages a second one connected client may send before the Mac
/// stops reading them.
///
/// Two budgets, because dictation audio is not like the rest. Until
/// 2026-12-09 there was one budget of 10 messages a second for everything,
/// and a message over it was dropped with no log line. Remote dictation sends
/// its audio as 100 ms chunks: 10 a second for as long as the button is held,
/// plus the half second of pre-roll as a burst of 5 at the press, plus the
/// `stt_state`, `phone_log` and heartbeat messages around it. That does not
/// fit in 10.
///
/// What is measured and what is not. All 20 dictations in `whisper.log`
/// between the Mac build of 2026-12-08T22:52Z and this change received 0.3 to
/// 1.0 s less audio than a simulator run with no limit delivers for the same
/// press length; with the old limit applied the simulator run loses audio the
/// same way (`PTTRapidPressHarnessTests`). So this limit is the LIKELY cause of
/// the Mac's text missing words (27 characters where the phone heard 41) and
/// of some `purged … reason=no-final-chunk` lines. It was never observed on
/// the live Mac, because the drops were not logged, and at least two purges
/// were a different fault (the socket was lost mid-press).
///
/// Audio gets its own budget, large enough for back-to-back presses. Drops
/// are reported through `Verdict.dropReport` so they can be logged, at most
/// `maxReportedDropsPerWindow` a second for each budget.
struct InboundRateLimiter {

    enum Kind: Equatable {
        case audioChunk
        case other
    }

    enum Verdict: Equatable {
        case allow
        /// Over the budget, and one of the first few drops of this window:
        /// worth a log line.
        case dropReport
        /// Over the budget; this window has already reported its share.
        case drop

        var isAllowed: Bool { self == .allow }
    }

    /// Everything that is not audio. 10 until 2026-12-09; 20 because the
    /// messages a dictation needs outside its audio (`stt_state`, `send_text`,
    /// `phone_log`, heartbeat acks, the next press's `stt_state`) come to about
    /// 8 at a rapid-press boundary by reading the phone's code, and a dropped
    /// `send_text` is a dictation that is never typed. Not measured.
    static let maxMessagesPerSecond = 20
    /// Log lines a second for each budget: enough to name `send_text` when it
    /// is dropped right after `stt_state`, too few to flood the log.
    static let maxReportedDropsPerWindow = 3
    /// 10 a second while speaking, a burst of 5 at each press, and a second
    /// press can begin while the one before is still sending its tail. 60 is
    /// several times the most a real dictation produces and still bounds a
    /// client that floods.
    static let maxAudioChunksPerSecond = 60

    private struct Window {
        var start = Date.distantPast
        var count = 0
        var reportedDrops = 0

        mutating func admit(limit: Int, now: Date) -> Verdict {
            let elapsed = now.timeIntervalSince(start)
            // `elapsed < 0`: the wall clock was set back. Without this the
            // window would stay shut until the clock caught up again.
            if elapsed >= 1.0 || elapsed < 0 {
                start = now
                count = 1
                reportedDrops = 0
                return .allow
            }
            count += 1
            if count <= limit { return .allow }
            if reportedDrops >= InboundRateLimiter.maxReportedDropsPerWindow { return .drop }
            reportedDrops += 1
            return .dropReport
        }
    }

    private var audio = Window()
    private var other = Window()

    /// A message type as it may be written to a log. The type comes from the
    /// peer, so it is cut to 40 characters and to the characters real types
    /// use; anything else (spaces, quotes, line breaks) becomes `?`.
    static func logSafe(type: String?) -> String {
        guard let type, !type.isEmpty else { return "unknown" }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        return String(type.prefix(40).map { allowed.contains($0) ? $0 : "?" })
    }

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
