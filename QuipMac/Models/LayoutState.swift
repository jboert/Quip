// LayoutState.swift
// QuipMac — The layout the main window's preview shows, owned by the app

import Foundation
import Observation

/// The preview's layout: mode, template, hand-placed frames and the display
/// it is for. These used to be `@State` on `MainWindow`, so they died with the
/// window; live sync (`LiveLayoutSync`) keeps the frames true to the screen
/// while the window is closed, so they live here, app-wide.
@MainActor
@Observable
final class LayoutState {
    var layoutMode: LayoutMode = .columns
    var customTemplate: CustomLayoutTemplate = .largeLeftSmallRight
    /// A window with an entry keeps that rect; the rest follow the preset.
    /// With Live on, every enabled window on the display has one, taken from
    /// where it really is.
    var customFrames: [String: NormalizedRect] = [:]
    var selectedDisplayId: String?

    /// Live two-way sync between the preview and the real windows. On by
    /// default; off is the old plan-then-Arrange behaviour.
    var isLiveSyncEnabled: Bool {
        didSet { defaults.set(isLiveSyncEnabled, forKey: Self.liveSyncKey) }
    }

    /// The window being dragged or resized in the preview right now. Screen
    /// notifications for it are ignored until the gesture ends.
    @ObservationIgnored var interactingWindowId: String?

    @ObservationIgnored private let defaults: UserDefaults
    nonisolated static let liveSyncKey = "liveLayoutSyncEnabled"

    init(defaults: UserDefaults = TestSafeDefaults.store("layout")) {
        self.defaults = defaults
        isLiveSyncEnabled = defaults.object(forKey: Self.liveSyncKey) as? Bool ?? true
    }

    // MARK: - Derived

    /// The display the preview is for: the picked one, else the primary.
    func selectedDisplay(in displays: [WindowManager.DisplayInfo]) -> WindowManager.DisplayInfo? {
        if let id = selectedDisplayId, let display = displays.first(where: { $0.id == id }) {
            return display
        }
        return displays.first(where: { $0.isPrimary }) ?? displays.first
    }

    /// The windows on the selected display, in WindowManager's order.
    /// Membership is `ManagedWindow.displayID`, stamped by the snapshot with
    /// the same CG-space rule the phone uses.
    func displayWindows(in windowManager: WindowManager) -> [ManagedWindow] {
        // With single display, skip filtering (coordinate system differences cause issues)
        guard windowManager.displays.count > 1,
              let display = selectedDisplay(in: windowManager.displays) else {
            return windowManager.windows
        }
        return windowManager.windows.filter { $0.displayID == display.id }
    }

    /// The windows that get a layout slot: enabled AND on screen. An enabled
    /// window on another desktop or minimized used to take a slot it could
    /// never fill (Accessibility cannot move it), squeezing the visible ones
    /// into the rest of the display: five windows in ten 344 pt columns on
    /// the right half of a 3440 pt display (owner, 2026-12-11).
    func enabledWindows(in windowManager: WindowManager) -> [ManagedWindow] {
        displayWindows(in: windowManager).filter { $0.isEnabled && $0.isOnVisibleScreen }
    }

    /// Frames the preview draws and Arrange uses. A window the user dragged to
    /// a size keeps that rect; the rest follow the preset. Without this the
    /// drag-to-resize toggle changed the picture and nothing else.
    func currentFrames(for enabled: [ManagedWindow]) -> [NormalizedRect] {
        let preset = presetFrames(count: enabled.count)
        guard !customFrames.isEmpty else { return preset }
        return enabled.enumerated().map { index, window in
            if let custom = customFrames[window.id] {
                return LayoutResize.clampToDisplay(custom)
            }
            return index < preset.count ? preset[index] : NormalizedRect(x: 0, y: 0, width: 1, height: 1)
        }
    }

    /// True when the preview still looks like the selected mode: every
    /// window sits in its slot (within `LiveLayoutRules.modeMatchTolerance`).
    /// With Live on the frames are where the windows really are, so after a
    /// real window was moved by hand the tab said "Columns" over a picture
    /// that was not columns (handoff 2026-12-11: "the mode picker lies").
    func previewMatchesMode(for enabled: [ManagedWindow]) -> Bool {
        guard !customFrames.isEmpty else { return true }
        let preset = presetFrames(count: enabled.count)
        let shown = currentFrames(for: enabled)
        guard preset.count == shown.count else { return false }
        return zip(preset, shown).allSatisfy { LiveLayoutRules.rectsMatch($0, $1) }
    }

    private func presetFrames(count: Int) -> [NormalizedRect] {
        switch layoutMode {
        case .custom:
            return customTemplate.frames(for: count)
        default:
            return LayoutCalculator.calculate(mode: layoutMode, windowCount: count)
        }
    }
}
