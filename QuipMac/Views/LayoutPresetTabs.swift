// LayoutPresetTabs.swift
// QuipMac — Layout mode selector with segmented control and custom template picker

import SwiftUI

struct LayoutPresetTabs: View {
    @Binding var selectedMode: LayoutMode
    @Binding var selectedTemplate: CustomLayoutTemplate
    @Binding var isDragToResizeEnabled: Bool
    @Binding var isLiveSyncEnabled: Bool
    /// False while the preview no longer looks like `selectedMode` (Live on,
    /// a real window moved by hand): no segment is highlighted, so the
    /// picker does not claim a layout the screen is not in.
    var showsModeSelected: Bool = true
    /// A click on the mode `selectedMode` already holds while it shows as
    /// unselected: lay the windows out by it again.
    var onReapplyMode: () -> Void = {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Optional so "none highlighted" can be drawn. Writes go through
    /// `LiveLayoutRules.pick`: a same-mode click would not change
    /// `selectedMode`, so nothing would observe it.
    private var pickerSelection: Binding<LayoutMode?> {
        Binding(
            get: { showsModeSelected ? selectedMode : nil },
            set: { picked in
                guard let picked else { return }
                switch LiveLayoutRules.pick(picked, current: selectedMode) {
                case .reapply: onReapplyMode()
                case .switchTo(let mode): selectedMode = mode
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                // Primary mode selector
                Picker("Layout", selection: pickerSelection) {
                    ForEach(LayoutMode.allCases) { mode in
                        Label(mode.label, systemImage: mode.icon)
                            .tag(Optional(mode))
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help(showsModeSelected
                      ? "How the windows are laid out"
                      : "Windows were moved by hand. Pick a layout to lay them out again.")

                if !showsModeSelected {
                    Text("Moved by hand")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Windows moved by hand; no layout selected")
                }

                // Live sync. On this always-visible row rather than beside
                // Drag to Resize, which only shows in Custom mode: Live
                // matters in every mode. Labelled, not icon-only: the bare
                // icon was not recognisable as a switch (owner, 2026-12-11:
                // "what is live … how to turn that on").
                Toggle(isOn: $isLiveSyncEnabled) {
                    Label("Live", systemImage: "arrow.triangle.2.circlepath")
                        .labelStyle(.titleAndIcon)
                }
                .toggleStyle(.button)
                .accessibilityLabel("Live sync with real windows")
                .help(isLiveSyncEnabled
                      ? "Live: the preview and the real windows move together. Click to plan without moving windows."
                      : "Not live: changes here wait for Arrange. Click to move windows as you edit.")
            }

            // Custom mode sub-options
            if selectedMode == .custom {
                HStack(spacing: 12) {
                    Picker("Template", selection: $selectedTemplate) {
                        ForEach(CustomLayoutTemplate.allCases) { template in
                            Text(template.rawValue).tag(template)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220)

                    Divider()
                        .frame(height: 18)

                    Toggle(isOn: $isDragToResizeEnabled) {
                        Label("Drag to Resize", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption)
                    }
                    .toggleStyle(.checkbox)
                }
                .padding(.horizontal, 2)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(MotionPolicy.animation(.spring(duration: 0.3), reduceMotion: reduceMotion),
                   value: selectedMode)
    }
}
