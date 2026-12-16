#if os(macOS)
import XCTest
import CoreGraphics
@testable import Quip

/// Regression: iTerm2 windows with duplicate titles used to collapse onto a
/// single sessionId, silently routing all text/keystrokes to one window.
/// Keying the map by window bounds instead of title disambiguates them.
@MainActor
final class WindowManagerSessionIdTests: XCTestCase {

    private func makeIterm2Window(id: String, name: String, windowNumber: CGWindowID, bounds: CGRect) -> ManagedWindow {
        ManagedWindow(
            id: id,
            name: name,
            app: "iTerm2",
            subtitle: "",
            bundleId: "com.googlecode.iterm2",
            icon: nil,
            isEnabled: true,
            assignedColor: "#F5A623",
            pid: 1,
            windowNumber: windowNumber,
            bounds: bounds,
            iterm2SessionId: nil,
            iterm2Tty: nil
        )
    }

    func testApplySessionIdsDisambiguatesWindowsWithDuplicateTitles() {
        let wm = WindowManager()
        let boundsA = CGRect(x: 0, y: 0, width: 800, height: 600)
        let boundsB = CGRect(x: 900, y: 0, width: 800, height: 600)

        wm.windows = [
            makeIterm2Window(id: "com.googlecode.iterm2.101",
                             name: "claude — ~/Projects/Quip",
                             windowNumber: 101, bounds: boundsA),
            makeIterm2Window(id: "com.googlecode.iterm2.102",
                             name: "claude — ~/Projects/Quip",
                             windowNumber: 102, bounds: boundsB)
        ]

        wm.applyIterm2SessionIds([
            WindowManager.Iterm2SessionInfo(windowNumber: 0, bounds:boundsA, uuid: "UUID-A", tty: "ttys001"),
            WindowManager.Iterm2SessionInfo(windowNumber: 0, bounds:boundsB, uuid: "UUID-B", tty: "ttys002")
        ])

        XCTAssertEqual(wm.windows[0].iterm2SessionId, "UUID-A",
                       "Window at boundsA must get UUID-A even though title collides")
        XCTAssertEqual(wm.windows[1].iterm2SessionId, "UUID-B",
                       "Window at boundsB must get UUID-B — title is identical to window A")
    }

    func testApplySessionIdsSkipsUnmatchedWindows() {
        let wm = WindowManager()
        let boundsInList = CGRect(x: 0, y: 0, width: 800, height: 600)
        let boundsOrphan = CGRect(x: 10_000, y: 10_000, width: 800, height: 600)

        wm.windows = [
            makeIterm2Window(id: "com.googlecode.iterm2.999",
                             name: "orphan",
                             windowNumber: 999, bounds: boundsOrphan)
        ]

        wm.applyIterm2SessionIds([
            WindowManager.Iterm2SessionInfo(windowNumber: 0, bounds:boundsInList, uuid: "UUID-X", tty: "ttys003")
        ])

        XCTAssertNil(wm.windows[0].iterm2SessionId,
                     "A window far from every known session must not inherit a random UUID")
    }

    func testNeedsIterm2SessionIdRefreshFlagsNewWindows() {
        let wm = WindowManager()
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)

        var withId = makeIterm2Window(id: "com.googlecode.iterm2.10",
                                      name: "a", windowNumber: 10, bounds: bounds)
        withId.iterm2SessionId = "UUID-ALREADY-SET"
        wm.windows = [withId]
        XCTAssertFalse(wm.needsIterm2SessionIdRefresh,
                       "No refresh needed when every iTerm2 window already has a UUID")

        wm.windows.append(makeIterm2Window(id: "com.googlecode.iterm2.11",
                                           name: "b", windowNumber: 11, bounds: bounds))
        XCTAssertTrue(wm.needsIterm2SessionIdRefresh,
                      "A freshly-discovered iTerm2 window with nil UUID must trigger a refresh")
    }

    func testNeedsIterm2SessionIdRefreshIgnoresNonIterm2Windows() {
        let wm = WindowManager()
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        // A Terminal.app window legitimately has no iterm2SessionId — it must
        // not drag us into refreshing iTerm2 session IDs every tick.
        var terminalWindow = makeIterm2Window(id: "com.apple.Terminal.5",
                                              name: "bash",
                                              windowNumber: 5,
                                              bounds: bounds)
        let mirrored = ManagedWindow(
            id: terminalWindow.id,
            name: terminalWindow.name,
            app: "Terminal",
            subtitle: terminalWindow.subtitle,
            bundleId: "com.apple.Terminal",
            icon: nil,
            isEnabled: true,
            assignedColor: terminalWindow.assignedColor,
            pid: terminalWindow.pid,
            windowNumber: terminalWindow.windowNumber,
            bounds: terminalWindow.bounds,
            iterm2SessionId: nil,
            iterm2Tty: nil
        )
        _ = terminalWindow // silence unused
        wm.windows = [mirrored]
        XCTAssertFalse(wm.needsIterm2SessionIdRefresh,
                       "Terminal.app windows legitimately have nil iterm2SessionId")
    }

    func testApplySessionIdsHandlesMinorBoundsDrift() {
        // iTerm2 AppleScript bounds and CG window bounds can differ by a few pixels
        // (title bar, shadow). Matching must tolerate that drift.
        let wm = WindowManager()
        let cgBounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        let applescriptBounds = CGRect(x: 103, y: 98, width: 800, height: 600)

        wm.windows = [
            makeIterm2Window(id: "com.googlecode.iterm2.42",
                             name: "w", windowNumber: 42, bounds: cgBounds)
        ]

        wm.applyIterm2SessionIds([
            WindowManager.Iterm2SessionInfo(windowNumber: 0, bounds:applescriptBounds, uuid: "UUID-CLOSE", tty: "ttys004")
        ])

        XCTAssertEqual(wm.windows[0].iterm2SessionId, "UUID-CLOSE",
                       "Bounds within a few pixels should still match")
    }

    func testApplySessionIdsJoinsByExactWindowId() {
        // Pass 1: a session reporting a windowNumber that matches a tracked window
        // is assigned by exact id — regardless of bounds. This is the fix for
        // windows whose AppleScript bounds drift past the match tolerance
        // (moved/resized/multi-monitor) yet still need their session resolved.
        let wm = WindowManager()
        let cgBounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let farBounds = CGRect(x: 50_000, y: 50_000, width: 100, height: 100)

        wm.windows = [
            makeIterm2Window(id: "com.googlecode.iterm2.27318",
                             name: "claude", windowNumber: 27318, bounds: cgBounds)
        ]

        // Session bounds are nowhere near the window's — only the windowNumber
        // matches. Pass 1 must still resolve it (bounds match would never fire).
        wm.applyIterm2SessionIds([
            WindowManager.Iterm2SessionInfo(windowNumber: 27318, bounds: farBounds,
                                            uuid: "UUID-EXACT", tty: "ttys005")
        ])

        XCTAssertEqual(wm.windows[0].iterm2SessionId, "UUID-EXACT",
                       "Exact window-id join must win even when bounds are far apart")
        XCTAssertEqual(wm.windows[0].iterm2Tty, "ttys005")
    }
    // MARK: - A failed AppleScript must not wipe good mappings

    /// Regression (2026-09-11): one failed AppleEvent unmapped every iTerm2
    /// window at once, and every phone `send_text` then came back
    /// "iTerm2 session not yet mapped for window …" until a later fetch
    /// happened to succeed.
    ///
    /// `fetchIterm2SessionIds()` collapsed "AppleScript failed" and "no iTerm2
    /// windows exist" into the same empty array, and `applyIterm2SessionIds`
    /// opens by clearing every mapping before re-matching. A busy iTerm2 (nine
    /// windows, several agents churning) times the AppleEvent out routinely, so
    /// this fired in normal use. The last good mapping is a better answer than
    /// no mapping: keep it and let the next fetch correct it.
    func testFailedFetchKeepsPreviousSessionMappings() {
        let wm = WindowManager()
        let bounds = CGRect(x: 824, y: 30, width: 466, height: 1329)

        wm.windows = [
            makeIterm2Window(id: "com.googlecode.iterm2.808",
                             name: "claude", windowNumber: 808, bounds: bounds)
        ]

        wm.applyIterm2SessionFetch(.ok([
            WindowManager.Iterm2SessionInfo(windowNumber: 808, bounds: bounds,
                                            uuid: "UUID-808", tty: "ttys008")
        ], unreadableWindows: []))
        XCTAssertEqual(wm.windows[0].iterm2SessionId, "UUID-808", "precondition")

        wm.applyIterm2SessionFetch(.failed(reason: "applescript: timed out"))

        XCTAssertEqual(wm.windows[0].iterm2SessionId, "UUID-808",
                       "A failed AppleScript must leave the last good mapping alone")
        XCTAssertEqual(wm.windows[0].iterm2Tty, "ttys008",
                       "The tty rides with the session id and must survive too")
    }

    /// The other half of the contract: a fetch that genuinely saw no iTerm2
    /// windows (iTerm quit, last window closed) still clears. Without this the
    /// "keep the last good mapping" rule would pin a dead session id forever
    /// and text would be injected into a window that no longer exists.
    func testGenuinelyEmptyFetchStillClearsMappings() {
        let wm = WindowManager()
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)

        wm.windows = [
            makeIterm2Window(id: "com.googlecode.iterm2.808",
                             name: "claude", windowNumber: 808, bounds: bounds)
        ]

        wm.applyIterm2SessionFetch(.ok([
            WindowManager.Iterm2SessionInfo(windowNumber: 808, bounds: bounds,
                                            uuid: "UUID-808", tty: "ttys008")
        ], unreadableWindows: []))
        XCTAssertEqual(wm.windows[0].iterm2SessionId, "UUID-808", "precondition")

        wm.applyIterm2SessionFetch(.ok([], unreadableWindows: []))

        XCTAssertNil(wm.windows[0].iterm2SessionId,
                     "An empty-but-successful fetch means iTerm2 has no windows — clear")
        XCTAssertNil(wm.windows[0].iterm2Tty)
    }

    /// The same bug at per-window scale, which the `.failed` guard does not
    /// reach. The fetch script wraps each window in `try … end try`; a window
    /// whose `current session` throws (hotkey window, AppleEvent timeout on a
    /// busy iTerm2, window mid-close) produces no row, and a missing row used to
    /// read as "this window has no session" and clear it. One window failing
    /// must not unmap it, and must not disturb the windows that read fine.
    func testUnreadableWindowKeepsItsMappingWhileOthersRefresh() {
        let wm = WindowManager()
        let boundsA = CGRect(x: 0, y: 0, width: 800, height: 600)
        let boundsB = CGRect(x: 900, y: 0, width: 800, height: 600)

        wm.windows = [
            makeIterm2Window(id: "com.googlecode.iterm2.808",
                             name: "claude", windowNumber: 808, bounds: boundsA),
            makeIterm2Window(id: "com.googlecode.iterm2.246",
                             name: "codex", windowNumber: 246, bounds: boundsB)
        ]

        wm.applyIterm2SessionFetch(.ok([
            WindowManager.Iterm2SessionInfo(windowNumber: 808, bounds: boundsA,
                                            uuid: "UUID-808", tty: "ttys008"),
            WindowManager.Iterm2SessionInfo(windowNumber: 246, bounds: boundsB,
                                            uuid: "UUID-246", tty: "ttys006")
        ], unreadableWindows: []))
        XCTAssertEqual(wm.windows[0].iterm2SessionId, "UUID-808", "precondition")
        XCTAssertEqual(wm.windows[1].iterm2SessionId, "UUID-246", "precondition")

        // 246 threw; 808 read fine and its session was recreated.
        wm.applyIterm2SessionFetch(.ok([
            WindowManager.Iterm2SessionInfo(windowNumber: 808, bounds: boundsA,
                                            uuid: "UUID-808-NEW", tty: "ttys009")
        ], unreadableWindows: [246]))

        XCTAssertEqual(wm.windows[0].iterm2SessionId, "UUID-808-NEW",
                       "A window that read fine still takes the fresh id")
        XCTAssertEqual(wm.windows[0].iterm2Tty, "ttys009")
        XCTAssertEqual(wm.windows[1].iterm2SessionId, "UUID-246",
                       "A window the fetch could not read is not an unmapped window")
        XCTAssertEqual(wm.windows[1].iterm2Tty, "ttys006")
    }

    /// A preserved window holds its uuid against the bounds fallback: two iTerm2
    /// windows at the same size and position (stacked, or one just moved onto
    /// the other) would otherwise let Pass 2 hand the surviving session to the
    /// wrong window while its real owner sat unread.
    func testPreservedWindowsUuidCannotBeClaimedByAnotherWindow() {
        let wm = WindowManager()
        let shared = CGRect(x: 100, y: 100, width: 800, height: 600)

        wm.windows = [
            makeIterm2Window(id: "com.googlecode.iterm2.808",
                             name: "claude", windowNumber: 808, bounds: shared),
            makeIterm2Window(id: "com.googlecode.iterm2.246",
                             name: "codex", windowNumber: 246, bounds: shared)
        ]

        wm.applyIterm2SessionFetch(.ok([
            WindowManager.Iterm2SessionInfo(windowNumber: 246, bounds: shared,
                                            uuid: "UUID-246", tty: "ttys006")
        ], unreadableWindows: []))
        XCTAssertEqual(wm.windows[1].iterm2SessionId, "UUID-246", "precondition")

        // 246 is now unreadable, and the fetch reports UUID-246 against a
        // *different* window number that shares its bounds.
        wm.applyIterm2SessionFetch(.ok([
            WindowManager.Iterm2SessionInfo(windowNumber: 999, bounds: shared,
                                            uuid: "UUID-246", tty: "ttys006")
        ], unreadableWindows: [246]))

        XCTAssertEqual(wm.windows[1].iterm2SessionId, "UUID-246",
                       "The unread window keeps its own session")
        XCTAssertNil(wm.windows[0].iterm2SessionId,
                     "A uuid held by a preserved window must not be re-claimed")
    }

    // MARK: - A failed fetch says why

    /// 2026-12-07/08: the fetch failed 18,346 and then 29,280 times in a row
    /// (26 hours, every phone send dropped) and each logged line read only
    /// `SESSION_FETCH failed streak=N`. The AppleScript error was thrown away
    /// one call above the log, so the cause is still not known: nothing on
    /// disk tells a revoked Automation grant from a script that would not
    /// compile.
    func testFailedFetchLineCarriesTheReason() {
        XCTAssertEqual(
            WindowManager.sessionFetchFailureLine(
                streak: 30,
                reason: "applescript: Expected end of line but found identifier."),
            "SESSION_FETCH failed streak=30 action=kept-last-good-mapping "
            + "reason=\"applescript: Expected end of line but found identifier.\"")
    }

    /// The reason is the last field and the only quoted one, so a reader that
    /// splits on spaces still finds `streak=` and `action=` where they were.
    /// An AppleScript error can carry quotes and newlines; neither may end the
    /// field early or start a second line.
    func testFailedFetchLineEscapesTheReason() {
        let line = WindowManager.sessionFetchFailureLine(
            streak: 1, reason: "applescript: Can't get \"x\".\nDROPPED op=forged")
        XCTAssertEqual(
            line,
            "SESSION_FETCH failed streak=1 action=kept-last-good-mapping "
            + "reason=\"applescript: Can't get \\\"x\\\".\\nDROPPED op=forged\"")
        XCTAssertFalse(line.contains("\n"), "one failure is one line")
    }

    func testFailedFetchLineWithoutAReasonKeepsItsOldShape() {
        XCTAssertEqual(
            WindowManager.sessionFetchFailureLine(streak: 60, reason: ""),
            "SESSION_FETCH failed streak=60 action=kept-last-good-mapping")
    }

    // MARK: - iTerm2 session script output parser (Q-93)

    func testParseOkRows() {
        let out = "COUNT\t1\n7\t0,0,10,20\tUUID-7\t/dev/ttys007\n"
        guard case .ok(let s, let u, let e) = WindowManager.parseIterm2SessionOutput(out) else { return XCTFail() }
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s[0].windowNumber, 7)
        XCTAssertEqual(s[0].bounds, CGRect(x: 0, y: 0, width: 10, height: 20))
        XCTAssertTrue(u.isEmpty && e.isEmpty)
    }

    func testParseErrorWithWidKeepsWindowUnreadableWithAndWithoutNumber() {
        guard case .ok(_, let u1, let e1) = WindowManager.parseIterm2SessionOutput("COUNT\t1\nERROR\t9\n")
        else { return XCTFail() }
        XCTAssertEqual(u1, [9]); XCTAssertTrue(e1.isEmpty)
        guard case .ok(_, let u2, let e2) = WindowManager.parseIterm2SessionOutput("COUNT\t1\nERROR\t9\t-1728\n")
        else { return XCTFail() }
        XCTAssertEqual(u2, [9]); XCTAssertEqual(e2, [9: -1728])
    }

    func testParseErrorWithoutUsableIdFailsAndCarriesNumber() {
        guard case .failed(let reason) = WindowManager.parseIterm2SessionOutput("COUNT\t2\nERROR\t-1\t-1728\n")
        else { return XCTFail() }
        XCTAssertEqual(reason, "window-without-id error=-1728")
        guard case .failed(let bare) = WindowManager.parseIterm2SessionOutput("COUNT\t2\nERROR\t-1\n")
        else { return XCTFail() }
        XCTAssertEqual(bare, "window-without-id error=unknown")
    }

    func testParseCountZeroIsOkEmptyAndCountWithNoRowsFails() {
        guard case .ok(let s, let u, _) = WindowManager.parseIterm2SessionOutput("COUNT\t0\n") else { return XCTFail() }
        XCTAssertTrue(s.isEmpty && u.isEmpty)
        guard case .failed = WindowManager.parseIterm2SessionOutput("COUNT\t3\n") else { return XCTFail() }
    }

    func testPartialLineKeepsBareUnreadableTokenAndAddsErrorsField() {
        XCTAssertEqual(
            WindowManager.sessionFetchPartialLine(unreadable: [9, 12], errorNumbers: [:]),
            "SESSION_FETCH partial unreadable=9,12 action=kept-their-mappings")
        XCTAssertEqual(
            WindowManager.sessionFetchPartialLine(unreadable: [9, 12], errorNumbers: [12: -1728, 9: -10000]),
            "SESSION_FETCH partial unreadable=9,12 errors=9:-10000,12:-1728 action=kept-their-mappings")
    }
}
#endif
