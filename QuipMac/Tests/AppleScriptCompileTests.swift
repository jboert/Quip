import AppKit
import XCTest
@testable import Quip

/// The AppleScript sources Quip sends must at least COMPILE. They are otherwise
/// only compared as text or swapped for an injected runner, so a syntax error
/// would ship green and break every iTerm2 send after a restart.
///
/// COMPILE ONLY: `compileAndReturnError` never sends an Apple event, so
/// nothing here runs a script, touches a window or needs Automation consent.
/// Never add `executeAndReturnError` or `osascript` to this file.
///
/// Skip rule (same reason as ITermVerbSmokeTests): compiling a `tell` that
/// names an app which is not installed raises OSA's modal "Where is ...?"
/// picker, and on CI nobody answers it, so the job hangs. Each test therefore
/// skips from `setUpWithError` (a `try?` would swallow the skip) unless the
/// app resolves WITHOUT launching it.
final class AppleScriptCompileTests: XCTestCase {

    private func installed(_ bundleId: String) -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) != nil
    }

    /// Compile `source`; returns the error dictionary, or nil when it compiled.
    private func compileError(_ source: String) -> NSDictionary? {
        guard let script = NSAppleScript(source: source) else {
            return ["NSAppleScriptErrorMessage": "NSAppleScript(source:) returned nil"]
        }
        var error: NSDictionary?
        _ = script.compileAndReturnError(&error)
        return error
    }

    private func assertCompiles(_ source: String, _ what: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        let error = compileError(source)
        XCTAssertNil(error, "\(what) does not compile: \(error ?? [:])", file: file, line: line)
    }

    // MARK: - iTerm2 (skipped where it is not installed)

    func test_iterm2SessionFetchScript_compiles() throws {
        try XCTSkipUnless(installed(TerminalApp.iterm2.bundleIdentifier),
                          "iTerm2 is not installed; compiling its tell would raise a modal picker")
        assertCompiles(WindowManager.iterm2SessionFetchScript, "iTerm2 session-fetch script")
    }

    func test_sidebarSpawnScript_iterm2_compiles() throws {
        try XCTSkipUnless(installed(TerminalApp.iterm2.bundleIdentifier),
                          "iTerm2 is not installed; compiling its tell would raise a modal picker")
        let source = try XCTUnwrap(WindowListSidebar.spawnTerminalScript(
            app: .iterm2, scriptSafeCommand: "cd \\\"/tmp/example dir\\\""))
        assertCompiles(source, "iTerm2 sidebar spawn script")
    }

    // MARK: - Terminal.app (always installed)

    func test_sidebarSpawnScript_terminal_compiles() throws {
        try XCTSkipUnless(installed(TerminalApp.terminal.bundleIdentifier),
                          "Terminal.app is not installed; compiling its tell would raise a modal picker")
        let source = try XCTUnwrap(WindowListSidebar.spawnTerminalScript(
            app: .terminal, scriptSafeCommand: "cd \\\"/tmp/example dir\\\""))
        assertCompiles(source, "Terminal sidebar spawn script")
    }

    // MARK: - Negative control

    /// Proves the check can fail: a `tell` with no `end tell`, addressed to
    /// Finder (always installed, so no picker).
    func test_brokenSource_failsToCompile() throws {
        try XCTSkipUnless(installed("com.apple.finder"), "Finder not resolvable")
        let error = compileError("""
        tell application id "com.apple.finder"
            activate
        """)
        XCTAssertNotNil(error, "a tell block with no `end tell` must not compile")
    }
}
