import XCTest
@testable import Quip

final class ProjectJumpTests: XCTestCase {
    private func window(_ id: String, _ project: String?, folder: String? = nil,
                        enabled: Bool = true, target: String? = nil, minimized: Bool = false) -> WindowState {
        WindowState(id: id, name: "Shell", app: "iTerm2", folder: folder, enabled: enabled,
                    frame: WindowFrame(x: 0, y: 0, width: 1, height: 1),
                    state: "neutral", color: "#ffffff", targetKind: target,
                    isMinimized: minimized, project: project)
    }

    func testLetterUsesRootProjectEvenInsideSubfolder() {
        let windows = [window("1", "Creative", folder: "src"), window("2", "Arc", folder: "Creative")]
        XCTAssertEqual(ProjectJump.uniqueMatch(windows, query: "c")?.id, "1")
        XCTAssertEqual(ProjectJump.uniqueMatch(windows, query: "C")?.id, "1")
        XCTAssertNil(ProjectJump.uniqueMatch(windows, query: "r"))
    }

    func testAmbiguityKeepsPhoneOrderUntilMoreLetters() {
        let windows = [window("2", "Calendar"), window("1", "Creative")]
        XCTAssertNil(ProjectJump.uniqueMatch(windows, query: "c"))
        XCTAssertEqual(ProjectJump.matches(windows, query: "C").map(\.id), ["2", "1"])
        XCTAssertEqual(ProjectJump.uniqueMatch(windows, query: "Cr")?.id, "1")
        XCTAssertNil(ProjectJump.uniqueMatch([window("1", "Creative"), window("2", "Creative")], query: "Creative"))
    }

    func testFallbackAndEmptyQuery() {
        let windows = [window("1", nil, folder: "Creative"), window("2", " ")]
        XCTAssertEqual(ProjectJump.uniqueMatch(windows, query: "c")?.id, "1")
        XCTAssertEqual(ProjectJump.uniqueMatch(windows, query: "s")?.id, "2")
        XCTAssertNil(ProjectJump.uniqueMatch([windows[0]], query: " "))
        XCTAssertEqual(ProjectJump.matches(windows, query: ""), windows)
    }

    func testMinimizedEligibleButDisabledAndQATargetsExcluded() {
        let windows = [window("1", "Creative", minimized: true), window("2", "Camera", enabled: false),
                       window("3", "Clone", target: "simulator")]
        XCTAssertEqual(ProjectJump.uniqueMatch(windows, query: "c")?.id, "1")
    }
}
