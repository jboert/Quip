import XCTest
@testable import Quip

/// Q-98: `tell application …` LAUNCHES a target that is not running, so the
/// timer-driven polls must not send a script to an app that is not up. The
/// "is it running" question and the "run this script" step are injected, so
/// these tests launch, quit and message nothing.
@MainActor
final class AppleScriptNotRunningTests: XCTestCase {

    private func ok(_ s: String) -> AppleScriptRunner.Output {
        AppleScriptRunner.Output(stringValue: s, booleanValue: false, errorMessage: nil)
    }

    // MARK: fetchSubtitles

    func testSubtitlesSendNoScriptWhenItermNotRunning() {
        var ran = 0
        let subs = WindowManager.fetchSubtitles(
            isRunning: { _ in false },
            run: { _ in ran += 1; return self.ok("1:/tmp\n") })
        XCTAssertEqual(ran, 0)
        XCTAssertTrue(subs.isEmpty)
    }

    func testSubtitlesStillRunWhenItermRunning() {
        var ran = 0
        var asked: [String] = []
        let subs = WindowManager.fetchSubtitles(
            isRunning: { asked.append($0); return true },
            run: { _ in ran += 1; return self.ok("42:/tmp/proj\n") })
        XCTAssertEqual(ran, 1)
        XCTAssertEqual(asked, ["com.googlecode.iterm2"])
        XCTAssertEqual(subs[42]?.subtitle, "proj")
    }

    // MARK: fetchIterm2SessionIds

    func testSessionIdsNotRunningIsNotRunningAndSendsNoScript() {
        var ran = 0
        let fetch = WindowManager.fetchIterm2SessionIds(
            isRunning: { _ in false },
            run: { _ in ran += 1; return self.ok("") })
        XCTAssertEqual(ran, 0)
        guard case .notRunning = fetch else {
            return XCTFail("must be .notRunning, neither .ok([]) nor .failed; got \(fetch)")
        }
    }

    func testSessionIdsStillRunWhenItermRunning() {
        var ran = 0
        let fetch = WindowManager.fetchIterm2SessionIds(
            isRunning: { _ in true },
            run: { _ in ran += 1; return self.ok("COUNT\t1\n7\t0,0,10,10\tUUID-7\t/dev/ttys007\n") })
        XCTAssertEqual(ran, 1)
        guard case .ok(let sessions, _, _) = fetch else { return XCTFail("\(fetch)") }
        XCTAssertEqual(sessions.first?.uuid, "UUID-7")
        XCTAssertEqual(sessions.first?.tty, "ttys007")
    }

    /// A quit during a failure streak must not log a false `recovered`, wipe the
    /// mappings, or reset the streak.
    func testNotRunningLeavesMappingsStreakAndLogUntouched() {
        let wm = WindowManager()
        var lines: [String] = []
        wm.sessionMapLogSink = { lines.append($0) }
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        wm.windows = [ManagedWindow(
            id: "com.googlecode.iterm2.7", name: "claude", app: "iTerm2", subtitle: "",
            bundleId: "com.googlecode.iterm2", icon: nil, isEnabled: true,
            assignedColor: "#F5A623", pid: 1, windowNumber: 7, bounds: bounds,
            iterm2SessionId: "UUID-7", iterm2Tty: "ttys007")]
        wm.applyIterm2SessionFetch(.failed(reason: "boom"))
        wm.applyIterm2SessionFetch(.failed(reason: "boom"))
        XCTAssertEqual(wm.failedSessionFetchStreak, 2)
        let before = lines

        wm.applyIterm2SessionFetch(.notRunning)

        XCTAssertEqual(lines, before, "no line, in particular no `recovered`")
        XCTAssertEqual(wm.failedSessionFetchStreak, 2)
        XCTAssertEqual(wm.windows[0].iterm2SessionId, "UUID-7")
        XCTAssertEqual(wm.windows[0].iterm2Tty, "ttys007")
    }

    /// `.notRunning` sends nothing and logs nothing. If the running check were
    /// ever wrong, every send would drop with no line saying why. iTerm2
    /// windows still on screen after three fetches is that contradiction.
    func testNotRunningWithItermWindowsStillTrackedIsLoggedOnTheThirdFetch() {
        let wm = WindowManager()
        var lines: [String] = []
        wm.sessionMapLogSink = { lines.append($0) }
        wm.windows = [ManagedWindow(
            id: "com.googlecode.iterm2.7", name: "claude", app: "iTerm2", subtitle: "",
            bundleId: "com.googlecode.iterm2", icon: nil, isEnabled: true,
            assignedColor: "#F5A623", pid: 1, windowNumber: 7,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            iterm2SessionId: "UUID-7", iterm2Tty: "ttys007")]

        wm.applyIterm2SessionFetch(.notRunning)
        wm.applyIterm2SessionFetch(.notRunning)
        XCTAssertTrue(lines.isEmpty, "a quit window is still tracked for a few seconds: not news yet")
        wm.applyIterm2SessionFetch(.notRunning)
        XCTAssertEqual(lines, ["SESSION_FETCH skipped streak=3 reason=iterm2-reported-not-running windows-tracked=1"])
        wm.applyIterm2SessionFetch(.notRunning)
        XCTAssertEqual(lines.count, 1, "throttled after the first line")
        XCTAssertEqual(wm.windows[0].iterm2SessionId, "UUID-7", "still touches no mapping")

        wm.applyIterm2SessionFetch(.ok([], unreadableWindows: []))
        XCTAssertEqual(wm.notRunningWithWindowsStreak, 0, "any real answer ends the streak")
    }

    func testNotRunningWithNoItermWindowsLogsNothingEver() {
        let wm = WindowManager()
        var lines: [String] = []
        wm.sessionMapLogSink = { lines.append($0) }
        for _ in 0..<40 { wm.applyIterm2SessionFetch(.notRunning) }
        XCTAssertTrue(lines.isEmpty, "iTerm2 quit and its windows gone is the normal case")
    }

    // MARK: readContentDetailed

    func testReadNotRunningSendsNoScriptForBothTerminals() {
        let injector = KeystrokeInjector()
        for app in [TerminalApp.iterm2, TerminalApp.terminal] {
            var ran = 0
            let read = injector.readContentDetailed(
                terminalApp: app, cgWindowNumber: 5, iterm2SessionId: "S",
                isRunning: { _ in false },
                run: { _ in ran += 1; return self.ok("x") })
            XCTAssertEqual(ran, 0, "\(app)")
            XCTAssertEqual(read, .appNotRunning, "\(app)")
        }
    }

    func testReadItermWithoutSessionIdIsNotSessionGoneWhenNotRunning() {
        // .sessionGone would drive the session-heal path.
        let read = KeystrokeInjector().readContentDetailed(
            terminalApp: .iterm2, iterm2SessionId: nil,
            isRunning: { _ in false }, run: { _ in XCTFail("no script"); return self.ok("") })
        XCTAssertEqual(read, .appNotRunning)
    }

    func testReadRunsScriptWhenRunning() {
        var scripts: [String] = []
        var asked: [String] = []
        let read = KeystrokeInjector().readContentDetailed(
            terminalApp: .terminal, cgWindowNumber: 5,
            isRunning: { asked.append($0); return true },
            run: { scripts.append($0); return self.ok("hello\n\n") })
        XCTAssertEqual(scripts.count, 1)
        XCTAssertEqual(asked, ["com.apple.Terminal"])
        XCTAssertEqual(read, .ok("hello"))
    }
}

/// Q-98, send half: a send in the seconds after the owner quits iTerm2 (before
/// the poll drops its windows) must not reopen it. Every send path refuses
/// before any script or clipboard write when the app is reported not running.
@MainActor
final class SendNotRunningTests: XCTestCase {

    private final class Asked: @unchecked Sendable { var ids: [String] = [] }

    private func injector(running: Bool, asked: Asked = Asked()) -> KeystrokeInjector {
        KeystrokeInjector(isAppRunning: { asked.ids.append($0); return running })
    }

    private func assertRefused(_ r: KeystrokeInjector.InjectionResult, _ app: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(r.success, file: file, line: line)
        XCTAssertEqual(r.kind, .appNotRunning, file: file, line: line)
        XCTAssertEqual(r.error, "\(app) is not running on the Mac, so nothing was sent", file: file, line: line)
    }

    func testSendTextRefusesForEveryHostWhenNotRunning() async {
        for app in [TerminalApp.iterm2, .terminal, .claudeDesktop] {
            let asked = Asked()
            let before = NSPasteboard.general.changeCount
            let r = await injector(running: false, asked: asked)
                .sendText("hi", to: "w", pressReturn: true, terminalApp: app, iterm2SessionId: "S")
            assertRefused(r, app.rawValue)
            XCTAssertEqual(asked.ids, [app.bundleIdentifier])
            XCTAssertEqual(NSPasteboard.general.changeCount, before, "clipboard untouched for \(app)")
        }
    }

    func testKeystrokeScrollCloseRefuseWhenItermNotRunning() async {
        let inj = injector(running: false)
        assertRefused(await inj.sendKeystroke("ctrl+c", to: "w", terminalApp: .iterm2, iterm2SessionId: "S"), "iTerm2")
        assertRefused(await inj.sendKeystroke("return", to: "w", terminalApp: .terminal), "Terminal")
        assertRefused(await inj.iterm2Scroll(.pageUp, to: "w", iterm2SessionId: "S"), "iTerm2")
        assertRefused(await inj.closeWindow(windowName: "x", terminalApp: .iterm2), "iTerm2")
    }

    func testPastesRefuseBeforeTouchingClipboard() async {
        let inj = injector(running: false)
        let before = NSPasteboard.general.changeCount
        assertRefused(await inj.pasteText("a\nb", to: "w", pressReturn: false, terminalApp: .terminal,
                                    iterm2SessionId: nil), "Terminal")
        assertRefused(await inj.pasteImage(at: URL(fileURLWithPath: "/nonexistent.png"), to: "w",
                                           terminalApp: .iterm2, iterm2SessionId: "S"), "iTerm2")
        XCTAssertEqual(NSPasteboard.general.changeCount, before)
    }

    func testRunningAppPassesThroughToTheUsualChecks() async {
        // Running, but no session id: the existing sessionNotFound refusal,
        // which sends no script either. Proves the guard lets a running app by.
        let asked = Asked()
        let r = await injector(running: true, asked: asked)
            .sendKeystroke("ctrl+c", to: "w", terminalApp: .iterm2, iterm2SessionId: nil)
        XCTAssertEqual(r.kind, .sessionNotFound)
        XCTAssertEqual(asked.ids, ["com.googlecode.iterm2"])
    }

    func testNotRunningNeverSelfHeals() {
        let r = KeystrokeInjector.InjectionResult(
            success: false, error: "iTerm2 is not running on the Mac, so nothing was sent", kind: .appNotRunning)
        XCTAssertFalse(QuipMacApp.shouldSelfHealStaleSession(result: r, terminalApp: .iterm2))
    }

    func testLogLineNamesTheKind() {
        let line = KeystrokeInjector.injectionLogLine(op: "sendText", windowId: "w", terminalApp: .iterm2,
                                                      kind: .appNotRunning, message: "m")
        XCTAssertTrue(line.contains("kind=appNotRunning"), line)
    }
}
