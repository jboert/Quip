import Foundation

/// The one place in Quip that is allowed to run an `NSAppleScript`.
///
/// `NSAppleScript` is not thread-safe: the OSA component behind it keeps the
/// AppleScript parser and lexer in process-wide shared state, and every
/// `executeAndReturnError` compiles the source first (so even "just running" a
/// script mutates that state). Quip used to drive it from three contexts at
/// once — the window-subtitle/session poll on a global utility queue, the
/// Claude-mode poll on its own queue, and keystroke injection on main. Two
/// 2-second timers on different queues overlap constantly, and a compile racing
/// another compile tears the shared lexer: `EXC_BAD_ACCESS` inside
/// `TASLexer::EndUse()` (crash of 2026-07-12).
///
/// Serializing every execution through one queue removes the race at its
/// source. The FIFO ordering is also what the multi-keystroke paths (e.g. the
/// smart-answer multi-select sequence) already assume.
///
/// Serialization does NOT license blocking the main thread on the queue, and the
/// first cut of this file did exactly that (`queue.sync` from the @MainActor
/// injection paths). A serial queue is strict FIFO, so main then waited out
/// every script already on it: one `readContent` per tracked window every 2s,
/// plus a subtitle fetch the code itself documents as taking 1-3 seconds — and,
/// in the worst case, an in-flight script parked on an unresponsive iTerm2 or on
/// the first-run "Quip wants to control iTerm2" consent dialog, which holds the
/// queue for the whole AppleEvent timeout. The menu bar froze and macOS marked
/// Quip "Not Responding". `offMain` is the fix: main-actor callers await, they
/// do not block. The scripts themselves still run one at a time, on `queue`,
/// which is the property the whole file exists for.
enum AppleScriptRunner {
    /// Serial by construction — no `.concurrent` attribute. `.userInitiated` so
    /// a keystroke injection waiting behind a poll isn't starved.
    ///
    /// EVERY `NSAppleScript` execution in the app happens here, and nothing else
    /// may execute one. A second queue would be a second compile.
    private static let queue = DispatchQueue(label: "quip.applescript", qos: .userInitiated)

    /// Where an `offMain` caller's *wait* is parked.
    ///
    /// It cannot be `queue`: the work submitted here calls `run`, which is
    /// `queue.sync`, and dispatching `sync` onto the queue you are already
    /// running on deadlocks. This queue never touches `NSAppleScript` — it only
    /// blocks until `queue` has finished a script — so it cannot put a second
    /// compile in flight. Serial, so a burst of taps parks one thread rather
    /// than one thread each.
    private static let waiters = DispatchQueue(label: "quip.applescript.waiter", qos: .userInitiated)

    /// Scripts submitted through `offMain` — i.e. user-initiated ones, since
    /// that is the only path the @MainActor call sites take — that haven't
    /// finished yet. The background pollers read this and yield.
    ///
    /// A keystroke is latency-critical (someone is holding a phone, waiting for
    /// it) and a 2s mode poll is not, but a serial queue has no notion of
    /// priority: whatever is already enqueued runs first. The only way to keep a
    /// poll out of a keystroke's way is for the poll not to enqueue, so it asks.
    nonisolated private static let pendingLock = NSLock()
    nonisolated(unsafe) private static var pendingUserScripts = 0

    /// True while a user-initiated script is queued or running. A poller that
    /// sees this should skip the rest of its pass — it runs again in 2s, and the
    /// person waiting on the keystroke does not.
    static var isUserScriptPending: Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return pendingUserScripts > 0
    }

    /// Extracted values, not the live descriptor: `NSAppleEventDescriptor` is
    /// not `Sendable` and has no business escaping the queue that produced it —
    /// and `offMain` carries this across a continuation.
    struct Output: Sendable {
        let stringValue: String?
        let booleanValue: Bool
        /// The human-readable AppleScript error, if the script failed.
        let errorMessage: String?
        /// Its number (-1743 not authorized, -2741 compile, -1712 timeout…),
        /// when AppleScript gave one. The message is localized; this is not.
        var errorNumber: Int? = nil

        var failed: Bool { errorMessage != nil }
    }

    /// Compile and run `source`, blocking the caller until it finishes.
    ///
    /// OFF-MAIN CALLERS ONLY. On the main thread this blocks behind the entire
    /// queue, not just its own script — see the type comment for what that costs.
    /// A @MainActor caller wants `offMain`.
    ///
    /// `cached: true` compiles `source` once and reuses the compiled script on
    /// later calls. Pass it from polling paths (window lists, subtitles,
    /// content reads): on macOS 27 the AppleScript parser occasionally faults
    /// inside `UASEndTellScope1` while compiling, and the in-process exception
    /// handler resumes the faulting instruction forever — a thread pegged at
    /// 100% holding AppleScript's global lock, so every later script blocks and
    /// Quip hangs for good. Polls that recompiled several times a second made
    /// that rare fault certain within minutes. Don't pass it for scripts that
    /// embed user text: each one would be a new cache entry.
    static func run(_ source: String, cached: Bool = false) -> Output {
        queue.sync { execute(source, cached: cached) }
    }

    /// Await, off the main thread, work that runs AppleScript through `run`.
    ///
    /// This moves the *waiting*, not the *running*: `body` still reaches
    /// `NSAppleScript` through the one serial queue, so two scripts still cannot
    /// compile at once. What changes is that a phone `send_text` no longer parks
    /// the main thread behind five queued mode polls (or behind a consent dialog
    /// nobody has answered yet) with the UI frozen the whole time.
    /// `run` for a @MainActor caller with nothing to wrap: awaits instead of
    /// blocking, same serial queue underneath.
    static func runOffMain(_ source: String) async -> Output {
        await offMain { run(source) }
    }

    static func offMain<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        beginUserScript()
        let value: T = await withCheckedContinuation { continuation in
            waiters.async {
                continuation.resume(returning: body())
            }
        }
        endUserScript()
        return value
    }

    private static func beginUserScript() {
        pendingLock.lock()
        pendingUserScripts += 1
        pendingLock.unlock()
    }

    private static func endUserScript() {
        pendingLock.lock()
        pendingUserScripts -= 1
        pendingLock.unlock()
    }

    /// The most executions ever seen inside `execute` at the same time. It must
    /// be 1, forever: 2 means two compiles raced and the shared lexer is torn
    /// (`TASLexer::EndUse()`). Measured rather than merely argued, and left in
    /// release builds — the whole file rests on this one invariant, and an
    /// invariant nobody checks is an invariant that quietly stops holding. Two
    /// locked increments against a 50-500ms AppleEvent is free.
    nonisolated(unsafe) private static var executing = 0
    nonisolated(unsafe) private static var peak = 0

    static var peakConcurrentExecutions: Int {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return peak
    }

    /// Compiled scripts for `run(_:cached: true)`. Only touched inside
    /// `execute`, i.e. on `queue`, so it needs no lock of its own.
    nonisolated(unsafe) private static var compiledScripts: [String: NSAppleScript] = [:]

    /// The only `NSAppleScript` execution in the process. Callers reach it
    /// through `run`, which is what confines it to `queue`.
    private static func execute(_ source: String, cached: Bool) -> Output {
        enterExecution()
        defer { exitExecution() }
        // One pool per script. `executeAndReturnError` autoreleases the result
        // descriptor and every string copied out of it (a pane read is ~70 KB,
        // several copies each), and `queue.sync` runs this on the CALLER's
        // thread. A poll thread that never goes idle never drains its pool: on
        // 2026-12-08 that was 330 MB a minute, 4.9 GB in a quarter of an hour.
        // `Output` holds Swift values only, so nothing here outlives the pool.
        return autoreleasepool { executeInPool(source, cached: cached) }
    }

    private static func executeInPool(_ source: String, cached: Bool) -> Output {
        let script: NSAppleScript
        if cached, let hit = compiledScripts[source] {
            script = hit
        } else {
            guard let fresh = NSAppleScript(source: source) else {
                return Output(stringValue: nil, booleanValue: false,
                              errorMessage: "Failed to create NSAppleScript")
            }
            if cached {
                var compileError: NSDictionary?
                guard fresh.compileAndReturnError(&compileError) else {
                    let message = compileError?[NSAppleScript.errorMessage] as? String
                    return Output(stringValue: nil, booleanValue: false,
                                  errorMessage: message ?? "AppleScript compile failed",
                                  errorNumber: compileError?[NSAppleScript.errorNumber] as? Int)
                }
                // Sources embed window ids; cap growth as windows come and go.
                if compiledScripts.count >= 64 { compiledScripts.removeAll() }
                compiledScripts[source] = fresh
            }
            script = fresh
        }
        var error: NSDictionary?
        let descriptor: NSAppleEventDescriptor? = script.executeAndReturnError(&error)
        let message: String? = error.map {
            $0[NSAppleScript.errorMessage] as? String ?? "Unknown AppleScript error"
        }
        return Output(stringValue: descriptor?.stringValue,
                      booleanValue: descriptor?.booleanValue ?? false,
                      errorMessage: message,
                      errorNumber: error?[NSAppleScript.errorNumber] as? Int)
    }

    private static func enterExecution() {
        pendingLock.lock()
        executing += 1
        peak = max(peak, executing)
        pendingLock.unlock()
    }

    private static func exitExecution() {
        pendingLock.lock()
        executing -= 1
        pendingLock.unlock()
    }
}
