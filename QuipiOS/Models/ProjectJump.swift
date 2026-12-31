import Foundation

enum ProjectJump {
    static func title(_ window: WindowState) -> String {
        let project = window.project?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return project.isEmpty ? window.displayTitle : project
    }

    static func matches(_ windows: [WindowState], query: String) -> [WindowState] {
        let prefix = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return windows.filter {
            $0.enabled && !$0.isTarget &&
            (prefix.isEmpty || title($0).range(of: prefix, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil)
        }
    }

    // Called only for new keystrokes, never in response to a layout refresh.
    static func uniqueMatch(_ windows: [WindowState], query: String) -> WindowState? {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let results = matches(windows, query: query)
        return results.count == 1 ? results.first : nil
    }
}
