import SwiftUI

struct ProjectJumpSheet: View {
    let windows: [WindowState]
    @State var query: String
    let select: (String) -> Void
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let results = ProjectJump.matches(windows, query: query)
        NavigationStack {
            VStack(spacing: 0) {
                TextField("Type the first letter", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focused)
                    .padding(.horizontal)
                    .onChange(of: query) { old, new in
                        guard new.count > old.count,
                              let match = ProjectJump.uniqueMatch(windows, query: new) else { return }
                        select(match.id)
                    }
                    .onSubmit {
                        if results.count == 1, let match = results.first { select(match.id) }
                    }
                if results.isEmpty {
                    ContentUnavailableView("No matching open project", systemImage: "magnifyingglass")
                } else {
                    List(results) { window in
                        Button { select(window.id) } label: {
                            VStack(alignment: .leading) {
                                Text(ProjectJump.title(window)).font(.headline)
                                Text("\(window.app) · #\(window.id.split(separator: ".").last ?? "") · \(window.name)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .tint(.primary)
                    }
                    .listStyle(.plain)
                    .scrollDismissesKeyboard(.interactively)
                }
            }
            .navigationTitle("Jump to project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear { focused = true }
        }
    }
}
