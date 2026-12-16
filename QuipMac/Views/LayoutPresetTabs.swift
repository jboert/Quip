// LayoutPresetTabs.swift
// QuipMac — Layout mode selector with segmented control and custom template picker

import SwiftUI

struct LayoutPresetTabs: View {
    @Binding var selectedMode: LayoutMode
    @Binding var selectedTemplate: CustomLayoutTemplate
    @Binding var isDragToResizeEnabled: Bool
    @Binding var isLiveSyncEnabled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                // Primary mode selector
                Picker("Layout", selection: $selectedMode) {
                    ForEach(LayoutMode.allCases) { mode in
                        Label(mode.label, systemImage: mode.icon)
                            .tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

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
