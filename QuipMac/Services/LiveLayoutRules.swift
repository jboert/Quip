// LiveLayoutRules.swift
// QuipMac — Pure rules for live two-way sync between the layout preview and
// the real windows (docs/superpowers/specs/2026-12-11-mac-live-layout-sync-design.md).
//
// Nothing here touches Accessibility, NSScreen or SwiftUI, so every rule is
// unit-testable without moving a real window.

import CoreGraphics
import Foundation

enum LiveLayoutRules {
    /// The per-window frames an Arrange press should keep. With Live on they
    /// are seeded from where the windows already are, so keeping them made
    /// Arrange re-apply the current (possibly jammed) placement and move
    /// nothing; Arrange then means "lay out by the selected layout". With
    /// Live off they are the user's own hand-dragged plan and stay.
    static func framesForArrange(customFrames: [String: NormalizedRect],
                                 isLive: Bool) -> [String: NormalizedRect] {
        isLive ? [:] : customFrames
    }

    /// What a click on a layout tab means. While the preview no longer
    /// matches the mode, no tab shows as selected, so a click on the mode the
    /// state already holds would change nothing and lay out nothing; it is a
    /// re-apply instead.
    enum ModePick: Equatable {
        case switchTo(LayoutMode)
        case reapply
    }

    static func pick(_ picked: LayoutMode, current: LayoutMode) -> ModePick {
        picked == current ? .reapply : .switchTo(picked)
    }

    /// How far (normalized, per edge) a window may sit from its layout slot
    /// and still count as in it. iTerm snaps to its cell grid and apps keep
    /// minimum sizes, so the read-back frame is rarely exact; 0.01 is about
    /// 14 pt on a 1440 pt display, well under a visible re-arrangement.
    static let modeMatchTolerance = 0.01

    static func rectsMatch(_ a: NormalizedRect, _ b: NormalizedRect,
                           tolerance: Double = modeMatchTolerance) -> Bool {
        abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
            && abs((a.x + a.width) - (b.x + b.width)) <= tolerance
            && abs((a.y + a.height) - (b.y + b.height)) <= tolerance
    }

    /// A tile dropped on empty space: same size, origin shifted by the drag
    /// (in normalized units), kept on the display.
    static func moved(_ rect: NormalizedRect, dx: Double, dy: Double) -> NormalizedRect {
        var r = rect
        r.x = min(max(rect.x + dx, 0), max(1 - rect.width, 0))
        r.y = min(max(rect.y + dy, 0), max(1 - rect.height, 0))
        return r
    }

    /// A real frame within this many points of a target, on every edge, is
    /// "the same frame". Starting point from the spec; tune on hardware.
    static let edgeTolerance: CGFloat = 2
    /// How long an applied frame is remembered as Quip's own.
    static let echoWindow: TimeInterval = 1.5
    /// Delay between the AX write and reading the window's real frame back.
    static let readBackDelay: Duration = .milliseconds(300)
    /// Quiet time after the last move/resize notification before a frame
    /// counts as settled.
    static let settleDelay: Duration = .milliseconds(250)

    // MARK: - Coordinates

    /// The rect a display's layout lives in, in the global top-left-origin
    /// space CG and Accessibility speak. Both directions (frame → CG for an
    /// apply, CG → frame for a screen move) go through this one rect, so a
    /// round trip lands where it started. `displayFrame` is the display's
    /// `NSScreen` frame (or `visibleFrame`), `primaryFrame` the primary
    /// display's full `NSScreen` frame, which the flip is measured from.
    static func layoutRect(displayFrame: CGRect, primaryFrame: CGRect) -> CGRect {
        WindowManager.cgRect(forDisplayFrame: displayFrame, primaryFrame: primaryFrame)
    }

    /// A normalized preview rect as a real frame inside `area`.
    static func cgRect(_ rect: NormalizedRect, in area: CGRect) -> CGRect {
        rect.toCGRect(in: area)
    }

    /// Inverse of `cgRect(_:in:)`. nil for a degenerate area.
    static func normalized(_ frame: CGRect, in area: CGRect) -> NormalizedRect? {
        guard area.width > 0, area.height > 0 else { return nil }
        return NormalizedRect(
            x: (frame.minX - area.minX) / area.width,
            y: (frame.minY - area.minY) / area.height,
            width: frame.width / area.width,
            height: frame.height / area.height
        )
    }

    /// True when every edge of `a` is within `tolerance` points of `b`.
    static func edgesMatch(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = edgeTolerance) -> Bool {
        abs(a.minX - b.minX) <= tolerance && abs(a.minY - b.minY) <= tolerance
            && abs(a.maxX - b.maxX) <= tolerance && abs(a.maxY - b.maxY) <= tolerance
    }

    /// Which display a real frame belongs to, by centre point. Same rule (and
    /// same function) the window snapshot uses to stamp `ManagedWindow.displayID`.
    static func displayID(for frame: CGRect,
                          displays: [(id: String, isPrimary: Bool, rect: DisplayRect)]) -> String? {
        DisplayGeometry.displayID(
            forWindow: DisplayRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
            displays: displays
        )
    }

    // MARK: - Read-back

    /// The frame the preview should show after an apply, or nil when the
    /// window took the target (within tolerance) or could not be read. An app
    /// that refused the exact size (minimum size, iTerm's cell snapping) is
    /// shown as it really is.
    static func readBackCorrection(target: CGRect, actual: CGRect?) -> CGRect? {
        guard let actual, !edgesMatch(actual, target) else { return nil }
        return actual
    }

    // MARK: - Screen → preview

    /// Fold one settled real frame into `customFrames`. nil means no change.
    ///
    /// - A window now on another display loses its entry (it leaves this
    ///   display's preview).
    /// - A window whose entry already shows this frame is left alone, so an
    ///   echo that slipped past the guard writes nothing.
    /// - Otherwise its entry becomes the real frame. Order is never touched.
    static func applyingScreenFrame(id: String,
                                    frame: CGRect,
                                    displayID: String?,
                                    selectedDisplayID: String,
                                    area: CGRect,
                                    customFrames: [String: NormalizedRect]) -> [String: NormalizedRect]? {
        var next = customFrames
        guard displayID == selectedDisplayID else {
            guard next.removeValue(forKey: id) != nil else { return nil }
            return next
        }
        if let existing = next[id], edgesMatch(cgRect(existing, in: area), frame) { return nil }
        guard let rect = normalized(frame, in: area) else { return nil }
        next[id] = rect
        return next
    }

    /// Give every listed window without an entry one taken from its real
    /// bounds. With Live on the preview is drawn from where windows are, not
    /// from their order. nil when nothing was missing.
    static func seeding(_ windows: [(id: String, bounds: CGRect)],
                        area: CGRect,
                        customFrames: [String: NormalizedRect]) -> [String: NormalizedRect]? {
        var next = customFrames
        var changed = false
        for window in windows where next[window.id] == nil {
            guard window.bounds.width > 0, window.bounds.height > 0,
                  let rect = normalized(window.bounds, in: area) else { continue }
            next[window.id] = rect
            changed = true
        }
        return changed ? next : nil
    }

    // MARK: - Preview → screen

    /// A live reorder trades the two windows' rects. Frames are keyed by id,
    /// so swapping the order alone would leave two custom-framed windows where
    /// they were.
    static func swappingRects(_ a: String, _ b: String,
                              effective: [String: NormalizedRect],
                              customFrames: [String: NormalizedRect]) -> [String: NormalizedRect] {
        var next = customFrames
        guard let rectA = effective[a], let rectB = effective[b] else { return next }
        next[a] = rectB
        next[b] = rectA
        return next
    }
}

// MARK: - Loop guard

/// Remembers the frames Quip itself just asked for, so the move/resize
/// notifications they cause are not read back as user moves (spec G4).
///
/// Only preview-initiated applies register here. Phone and menu-bar arranges
/// do not: their results are meant to flow into the preview as ordinary
/// screen moves.
struct LayoutEchoGuard {
    private struct Entry {
        /// The target, plus what the app snapped it to on read-back.
        var frames: [CGRect]
        var deadline: Date
        /// False until read-back has run. Until then every notification for
        /// the window is Quip's own: the window is still on its way to the
        /// target and the user cannot be dragging it (their mouse is in the
        /// preview, where the apply came from).
        var readBack: Bool
    }

    private var entries: [String: Entry] = [:]
    let window: TimeInterval

    init(window: TimeInterval = LiveLayoutRules.echoWindow) {
        self.window = window
    }

    mutating func expect(_ id: String, frame: CGRect, now: Date) {
        entries[id] = Entry(frames: [frame], deadline: now.addingTimeInterval(window), readBack: false)
    }

    /// Read-back ran: also accept what the app really did, and keep accepting
    /// for a full window from now (the AX write may have been slow).
    mutating func noteReadBack(_ id: String, actual: CGRect?, now: Date) {
        var entry = entries[id] ?? Entry(frames: [], deadline: now, readBack: true)
        if let actual { entry.frames.append(actual) }
        entry.readBack = true
        entry.deadline = max(entry.deadline, now.addingTimeInterval(window))
        entries[id] = entry
    }

    /// True when `frame` for `id` is Quip's own move and must be consumed.
    mutating func isEcho(_ id: String, frame: CGRect, now: Date) -> Bool {
        prune(now: now)
        guard let entry = entries[id] else { return false }
        if !entry.readBack { return true }
        return entry.frames.contains { LiveLayoutRules.edgesMatch($0, frame) }
    }

    /// True while `id` has an apply in flight or just finished. The 2.0 s poll
    /// fallback skips such windows: its snapshot can be older than the apply.
    mutating func isGuarded(_ id: String, now: Date) -> Bool {
        prune(now: now)
        return entries[id] != nil
    }

    private mutating func prune(now: Date) {
        // An entry still waiting for read-back stays: read-back always runs
        // and refreshes it.
        entries = entries.filter { !$0.value.readBack || $0.value.deadline > now }
    }
}
