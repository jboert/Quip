import XCTest
@testable import Quip

/// Q-93: the sidebar's New terminal addresses each app by bundle id.
@MainActor
final class SpawnTerminalScriptTests: XCTestCase {

    func testSpawnTerminalScriptTerminalByBundleId() throws {
        let script = try XCTUnwrap(WindowListSidebar.spawnTerminalScript(
            app: .terminal, scriptSafeCommand: "cd /x"))
        XCTAssertTrue(script.contains("tell application id \"com.apple.Terminal\""))
        XCTAssertTrue(script.contains("do script \"cd /x\""))
        XCTAssertFalse(script.contains("tell application \""))
    }

    func testSpawnTerminalScriptItermByBundleId() throws {
        let script = try XCTUnwrap(WindowListSidebar.spawnTerminalScript(
            app: .iterm2, scriptSafeCommand: "cd /x"))
        XCTAssertTrue(script.contains("tell application id \"com.googlecode.iterm2\""))
        XCTAssertTrue(script.contains("write text \"cd /x\""))
        XCTAssertFalse(script.contains("tell application \""))
    }

    func testSpawnTerminalScriptNilForClaudeDesktop() {
        XCTAssertNil(WindowListSidebar.spawnTerminalScript(app: .claudeDesktop, scriptSafeCommand: "x"))
    }
}
