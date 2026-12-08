// WindowManager.swift
// QuipMac — Window enumeration, arrangement, and display management
// Uses CGWindowList + AXUIElement APIs for window control

import AppKit
import Observation
import CoreGraphics
import ApplicationServices

// MARK: - Models

/// Represents a window managed by Quip.
/// `@unchecked Sendable`: `icon: NSImage?` is technically not Sendable, but
/// every read/write happens on the MainActor (see the comment on `icon`).
/// The unchecked conformance avoids cascading actor-isolation churn through
/// callers that already pass `ManagedWindow` across actor boundaries.
struct ManagedWindow: Identifiable, @unchecked Sendable {
    let id: String                // Unique identifier (bundleId + windowNumber)
    let name: String              // Window title
    let app: String               // Application name
    var subtitle: String          // Directory basename for display (secondary info)
    /// Full working-directory path for this terminal window (iTerm2 only),
    /// captured from iTerm's `path` session variable. `subtitle` is its
    /// basename; this is the whole path so a swrm project root can be matched
    /// exactly (US-006/US-007). nil for Terminal.app (no shell-var access).
    var cwdPath: String?
    let bundleId: String          // Application bundle identifier
    let icon: NSImage?            // App icon (non-Sendable but only used on MainActor)
    var isEnabled: Bool           // Whether this window participates in layouts
    var assignedColor: String     // Hex color from palette
    let pid: pid_t                // Process ID
    let windowNumber: CGWindowID  // CG window number
    var bounds: CGRect            // Current window frame
    var iterm2SessionId: String?
    /// The tty device attached to this iTerm2 session, e.g. "ttys009".
    /// Lets us find the actual shell PID for this specific window —
    /// otherwise every iTerm2 window shares the app's PID and the
    /// per-window process-tree walk in TerminalStateDetector sees one
    /// conflated blob of "all Claudes" instead of this window's Claude.
    var iterm2Tty: String?
    /// True when the window's bounds center falls inside some currently-
    /// connected NSScreen. Populated fresh on every snapshot refresh —
    /// CG's `.optionOnScreenOnly` is not reliable for windows parked on
    /// inactive Spaces or disconnected monitors, so we re-check here.
    var isOnVisibleScreen: Bool = true

    /// Which display this window sits on (`DisplayInfo.id`), by center point.
    /// Populated on every snapshot refresh alongside `isOnVisibleScreen`, and
    /// shipped to the phone on `WindowState.displayID` so it can group windows
    /// by screen. nil only when no display is known yet (first tick).
    var displayID: String?
    /// Mission Control Space containing this window, when the system metadata
    /// can identify it. Nil is a safe fallback on unsupported macOS versions.
    var spaceID: String?

    /// Whether this window is hosted by a terminal emulator Quip supports
    /// (Terminal.app or iTerm2). Used for auto-grouping in the sidebar.
    var isTerminal: Bool {
        bundleId == TerminalApp.terminal.bundleIdentifier
            || bundleId == TerminalApp.iterm2.bundleIdentifier
    }

    /// Whether this window is eligible to be the "target" half of a QA mode pair.
    /// Derived from `targetKind` so there's one source of truth for the
    /// classification — `targetKind` defines the value space, `isTarget`
    /// is just the "any kind" boolean.
    var isTarget: Bool { targetKind != nil }

    /// Wire-format target classification. Surfaced on `WindowState.targetKind`
    /// so the phone's QA mode picker can filter without re-deriving from
    /// bundleId. Values must stay in sync with the phone-side picker's filter
    /// (see `QAPairPickerSheet`). v1: `"simulator"` or `nil`.
    /// v2: extend the switch with `"browser_localhost"` for browsers pointed
    /// at `localhost:<port>` (requires URL extraction beyond bundleId).
    var targetKind: String? {
        switch bundleId {
        case "com.apple.iphonesimulator": return "simulator"
        default: return nil
        }
    }

    /// Convert to shared WindowState for protocol messages.
    /// Frame is normalized to 0-1 relative to the given screen bounds.
    func toWindowState(state: String = "neutral", screenBounds: CGRect? = nil, isThinking: Bool = false, claudeMode: String? = nil, cliKind: CLIKind? = nil, isPinned: Bool = false, isMinimized: Bool = false) -> WindowState {
        let frame: WindowFrame
        if let screen = screenBounds, screen.width > 0, screen.height > 0 {
            frame = WindowFrame(
                x: (bounds.origin.x - screen.origin.x) / screen.width,
                y: (bounds.origin.y - screen.origin.y) / screen.height,
                width: bounds.width / screen.width,
                height: bounds.height / screen.height
            )
        } else {
            frame = WindowFrame(
                x: bounds.origin.x,
                y: bounds.origin.y,
                width: bounds.width,
                height: bounds.height
            )
        }
        return WindowState(
            id: id,
            name: name,
            app: app,
            folder: subtitle.isEmpty ? nil : subtitle,
            enabled: isEnabled,
            frame: frame,
            state: state,
            color: assignedColor,
            isThinking: isThinking,
            claudeMode: claudeMode,
            cliKind: cliKind,
            targetKind: targetKind,
            displayID: displayID,
            spaceID: spaceID,
            isPinned: isPinned,
            isMinimized: isMinimized,
            project: ProjectName.resolve(cwd: cwdPath)
        )
    }
}

// MARK: - WindowManager

/// Append one line to `injection.log` about the iTerm2 session map. Append-only,
/// failures swallowed — same contract as the injector's own appender.
///
/// It shares the injector's file on purpose: someone reading that file is
/// already chasing "iTerm2 session not yet mapped", and a fetch that keeps
/// failing is the reason the mappings behind those sends went stale.
fileprivate func appendSessionMapLog(_ message: String) {
    let line = "\(Date().ISO8601Format()) \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    let path = LogPaths.injectionPath
    QuipLog.append(data, to: path)
}

@MainActor
@Observable
final class WindowManager {

    /// Health of AX access, keyed per pid — see `focusWindow`. A revoked
    /// Accessibility grant fails EVERY focus request, so this reports the first
    /// failure per app and then stays quiet until it changes or recovers.
    /// `nonisolated` so the gate isn't pinned to the main actor; the gate does
    /// its own locking (same pattern as `KeystrokeInjector.captureGate`).
    nonisolated private static let axFocusGate = LogTransitionGate<pid_t>()
    /// Focus requests whose AX match failed, keyed by WINDOW id rather than by
    /// pid: one window of an app can be unmatchable while its siblings resolve
    /// fine, and keying on the pid would let the first failure silence the rest.
    nonisolated private static let axMatchGate = LogTransitionGate<String>()

    // Rich, vibrant color palette for window identification
    static let colorPalette: [String] = WindowColor.palette

    /// All currently tracked windows
    var windows: [ManagedWindow] = []

    /// Custom ordering of window IDs — preserved across refreshes
    var customOrder: [String] = []

    /// Whether the user has placed the windows themselves — a sidebar or
    /// preview drag, a chevron, or a wand tap. Until they do, the list is kept
    /// in screen order (`WindowScreenOrder`) and re-sorts as windows move, so
    /// the sidebar reads like the desk looks. The moment they choose an order,
    /// that order is theirs and nothing re-sorts under them.
    ///
    /// Persisted: a pinned order that silently unpinned itself on relaunch
    /// would be the same surprise in the other direction.
    var usesManualOrder: Bool {
        get { defaults.bool(forKey: Self.manualOrderKey) }
        set { defaults.set(newValue, forKey: Self.manualOrderKey) }
    }
    static let manualOrderKey = "windowOrderIsManual"

    /// Windows the user pinned to the top of the list. Survives every re-sort
    /// — screen order, a drag, a wand tap — because a pin answers "keep this
    /// where I can see it", not "put the list in this order".
    ///
    /// Persisted. The ids carry a CoreGraphics window number, so a pin follows
    /// the window it was made on and does NOT transfer to a window reopened in
    /// its place; that is the honest behaviour, since nothing in the id says
    /// the new window is the same work.
    private(set) var pinnedWindowIDs: Set<String> = []
    static let pinnedKey = "pinnedWindowIDs"

    func togglePin(_ id: String) {
        if pinnedWindowIDs.contains(id) {
            pinnedWindowIDs.remove(id)
        } else {
            // A new pin lines up after the pins already there, like a browser
            // tab, so the first pin is first and the newest is last of the
            // group (Q-58). Placed before the float so `apply` keeps it there.
            let placed = WindowPinOrder.placingNewPin(id, in: windows.map(\.id), pinned: pinnedWindowIDs)
            var byID: [String: ManagedWindow] = [:]
            for window in windows { byID[window.id] = window }
            windows = placed.compactMap { byID[$0] }
            pinnedWindowIDs.insert(id)
        }
        defaults.set(Array(pinnedWindowIDs), forKey: Self.pinnedKey)
        applyPinsToCurrentOrder()
    }

    func isPinned(_ id: String) -> Bool { pinnedWindowIDs.contains(id) }

    /// Colors the user chose for windows, by window id. Persisted, and keyed
    /// the same way as pins: a choice follows the window it was made on and
    /// is applied again when that window is first seen after a relaunch.
    private(set) var colorOverrides: [String: String] = [:]
    static let colorOverridesKey = "windowColorOverrides"

    /// Set the color `id` is drawn in, or clear the user's choice with nil.
    /// Clearing gives the window back its remembered automatic color
    /// (`autoColors`, US-010) unless a window it must stay distinct from now
    /// shows it, else a color no other window is using (US-009). A value that
    /// is not a hex color is ignored.
    func setColor(_ id: String, hex: String?) {
        if let hex {
            guard let color = WindowColor.normalized(hex) else { return }
            colorOverrides[id] = color
        } else {
            colorOverrides.removeValue(forKey: id)
        }
        defaults.set(colorOverrides, forKey: Self.colorOverridesKey)
        let index = windows.firstIndex(where: { $0.id == id })
        // A window inside its vanish grace takes the change too, or it would
        // come back in the color it left with.
        guard index != nil || vanished[id] != nil else { return }
        let color: String
        if let picked = colorOverrides[id] {
            color = picked
        } else {
            let inUse = colorsInUse(excluding: id)
            let avoid = Self.colorsToAvoid(all: inUse.all, shown: inUse.shown)
            if let remembered = autoColors[id], !avoid.contains(remembered) {
                color = remembered
            } else {
                color = assignColor(avoiding: avoid)
                rememberAutoColor(color, for: id, at: clock())
            }
            persistAutoColors()
        }
        if let index {
            windows[index].assignedColor = color
        } else {
            vanished[id]?.window.assignedColor = color
        }
    }

    /// Re-float the pins over whatever order the list is in now. Called on a
    /// pin change so the row moves under the click, and after every snapshot so
    /// a re-sort cannot bury a pinned window.
    ///
    /// `previous` is the order to take held windows' slots from (US-010): a
    /// window inside its vanish grace is not in `windows`, but keeps its id in
    /// `customOrder` at the index it had, so it comes back to the same place.
    private func applyPinsToCurrentOrder(keepingHeldSlotsFrom previous: [String]? = nil) {
        let before = previous ?? customOrder
        let order = WindowPinOrder.apply(windows.map(\.id), pinned: pinnedWindowIDs)
        var byID: [String: ManagedWindow] = [:]
        byID.reserveCapacity(windows.count)
        for window in windows { byID[window.id] = window }
        windows = order.compactMap { byID[$0] }
        customOrder = Self.reinserting(Set(vanished.keys), from: before, into: order)
    }

    /// `order` with each id of `held` put back at the index it had in
    /// `previous`, lowest index first, so a held window keeps its slot. An id
    /// `previous` never listed is not added.
    nonisolated static func reinserting(_ held: Set<String>, from previous: [String],
                                        into order: [String]) -> [String] {
        guard !held.isEmpty else { return order }
        let present = Set(order)
        var result = order
        for (index, id) in previous.enumerated() where held.contains(id) && !present.contains(id) {
            result.insert(id, at: min(index, result.count))
        }
        return result
    }

    /// Reading-order rank: terminals first, then anything else the phone can
    /// target (simulators), then the rest. Mirrors the sidebar's row grouping.
    nonisolated static func screenOrderTier(_ window: ManagedWindow) -> Int {
        if window.isTerminal { return 0 }
        if window.isTarget { return 1 }
        return 2
    }

    /// The snapshot in reading order. Pure input for `WindowScreenOrder`: every
    /// window is placed by its own bounds and by the origin of the display it
    /// sits on, so windows group by monitor before they order within one.
    nonisolated static func screenOrder(_ windows: [ManagedWindow],
                                        displays: [(id: String, isPrimary: Bool, rect: DisplayRect)]) -> [String] {
        var originByDisplay: [String: (x: Double, y: Double)] = [:]
        for display in displays {
            originByDisplay[display.id] = (x: Double(display.rect.x), y: Double(display.rect.y))
        }
        let items = windows.map { window -> WindowScreenOrder.Item in
            // A window whose display is unknown (first tick, or a centre in the
            // gap between mismatched monitors) is placed by its own origin
            // rather than dropped.
            let origin = window.displayID.flatMap { originByDisplay[$0] }
                ?? (x: Double(window.bounds.origin.x), y: Double(window.bounds.origin.y))
            return WindowScreenOrder.Item(
                id: window.id,
                tier: screenOrderTier(window),
                displayX: origin.x,
                displayY: origin.y,
                x: Double(window.bounds.origin.x),
                y: Double(window.bounds.origin.y),
                height: Double(window.bounds.height)
            )
        }
        return WindowScreenOrder.order(items)
    }

    /// iTerm2 session UUIDs the user explicitly attached from the phone's
    /// "scan existing sessions" flow. Persisted to UserDefaults so the
    /// attachment survives Quip restarts. On every snapshot apply, any
    /// CG window whose iterm2SessionId is in this set gets auto-enabled —
    /// that's how "I attached this yesterday" becomes "it's back in my
    /// picker today" without any phone round-trip.
    private(set) var attachedSessionIds: Set<String> = []
    private static let attachedSessionIdsKey = "attachedITermSessionIds"

    /// The ids of the windows the user enabled, with when, so a window comes
    /// back enabled after a Quip relaunch or reinstall. Before this the flag
    /// lived only in memory: with "Mirror desktop terminals" off, every
    /// relaunch emptied the phone's grid ("No windows") until each window was
    /// enabled again by hand (2026-10-27). An id is bundle id plus CG window
    /// number, which lives as long as the terminal window does — the pins and
    /// the color memory already rely on that. Kept only within one boot: CG
    /// window numbers restart after a reboot, so a stale id could name a
    /// different window. An iTerm2 window attached by session is remembered
    /// by `attachedSessionIds` instead, which does survive a reboot.
    @ObservationIgnored private var enabledWindowIDs: [String: Date] = [:]
    static let enabledWindowIDsKey = "windowEnabledIDs"
    static let enabledWindowIDsBootKey = "windowEnabledIDsBoot"
    /// At most this many ids are remembered, least recently enabled dropped first.
    nonisolated static let enabledWindowMaxCount = 200
    /// Saved and current boot times this close apart are the same boot.
    nonisolated static let bootTimeTolerance: TimeInterval = 5
    /// When this Mac booted; the enabled memory is keyed to it.
    private let bootTime: Date

    /// Available displays
    var displays: [DisplayInfo] = []

    /// Mission Control Spaces discovered from the read-only system metadata.
    /// Empty means macOS did not expose a usable catalog this tick.
    private(set) var spaces: [SpaceState] = []

    // Next color index for assignment
    private var colorIndex: Int = 0

    // MARK: - Vanished windows and remembered colors (US-010)

    /// A tracked window that went missing from a snapshot, held so that a
    /// one-tick absence has no lasting effect.
    struct VanishedWindow {
        /// The window as it was last seen: color, enabled flag, iTerm2 session,
        /// subtitle and cwd come back from here if it returns.
        var window: ManagedWindow
        /// When it first went missing.
        let since: Date
        /// How many snapshots it has been missing from.
        var absentSnapshots: Int
    }

    /// Windows missing from recent snapshots, by id. `windows` holds live
    /// windows only, so the phone never shows a window that is gone; a held
    /// window keeps its id in `customOrder`. Observed live on 2026-10-07: one
    /// iTerm2 window dropped out of a single snapshot while the owner closed
    /// others, and came back as a new window at the end of the list, disabled,
    /// with another window's color.
    @ObservationIgnored private(set) var vanished: [String: VanishedWindow] = [:]

    /// How long a missing window is held: five 2 s snapshots.
    static let vanishGrace: TimeInterval = 10

    /// Every window's automatic color, by window id, so it survives a Mac
    /// restart and a reset to automatic. Persisted beside `colorOverrides`.
    @ObservationIgnored private(set) var autoColors: [String: String] = [:]
    /// When each `autoColors` id was last in a snapshot.
    @ObservationIgnored private var autoColorLastSeen: [String: Date] = [:]
    @ObservationIgnored private var autoColorsDirty = false
    @ObservationIgnored private var autoColorsPersistedAt: Date?
    static let autoColorsKey = "windowAutoColors"
    static let autoColorsLastSeenKey = "windowAutoColorsLastSeen"
    /// An id unseen this long is forgotten; a missing snapshot never is.
    nonisolated static let autoColorMaxAge: TimeInterval = 24 * 60 * 60
    /// At most this many ids are remembered, least recently seen dropped first.
    nonisolated static let autoColorMaxCount = 200
    /// Last-seen times alone are written at most this often; a new or changed
    /// color is written at once.
    static let autoColorSeenPersistInterval: TimeInterval = 5 * 60

    /// `window_returned` lines are written at most this often.
    static let windowReturnedLogInterval: TimeInterval = 30
    @ObservationIgnored private var windowReturnedLoggedAt: Date?
    @ObservationIgnored private var windowReturnedSuppressed = 0

    // MARK: - Init / Attached Session Persistence

    /// Where the user's window choices persist: manual order, pins, picked and
    /// automatic colors, and attached iTerm2 sessions.
    private let defaults: UserDefaults

    /// The time source for the vanish grace and the color memory.
    private let clock: () -> Date

    /// `.standard` in the app. Under XCTest a throwaway suite: the Mac suite is
    /// app-hosted with the real bundle id, so `.standard` there IS the owner's
    /// com.quip.mac domain. Order tests set `windowOrderIsManual`, which the
    /// running app reads on every snapshot, and a snapshot in a test could
    /// clear it again; color tests removed and rewrote `windowColorOverrides`.
    nonisolated static var defaultStore: UserDefaults { TestSafeDefaults.store("windows") }

    init(defaults: UserDefaults = WindowManager.defaultStore, clock: @escaping () -> Date = Date.init,
         bootTime: Date = WindowManager.systemBootTime()) {
        self.defaults = defaults
        self.clock = clock
        self.bootTime = bootTime
        pinnedWindowIDs = Set(defaults.stringArray(forKey: Self.pinnedKey) ?? [])
        colorOverrides = defaults.dictionary(forKey: Self.colorOverridesKey) as? [String: String] ?? [:]
        loadAutoColors()
        loadAttachedSessionIds()
        loadEnabledWindowIDs()
    }

    /// When the Mac booted, from `kern.boottime`. `.distantPast` if the sysctl
    /// fails, so such a launch neither restores nor leaves a usable memory.
    nonisolated static func systemBootTime() -> Date {
        var tv = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0, tv.tv_sec > 0 else { return .distantPast }
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec))
    }

    /// Load the enabled-window memory, only if it was written during this boot.
    private func loadEnabledWindowIDs() {
        let savedBoot = defaults.double(forKey: Self.enabledWindowIDsBootKey)
        guard abs(savedBoot - bootTime.timeIntervalSince1970) <= Self.bootTimeTolerance,
              let saved = defaults.dictionary(forKey: Self.enabledWindowIDsKey) as? [String: Double] else { return }
        enabledWindowIDs = saved.mapValues(Date.init(timeIntervalSince1970:))
        if !enabledWindowIDs.isEmpty {
            print("[WindowManager] loaded \(enabledWindowIDs.count) enabled window id(s)")
        }
    }

    private func persistEnabledWindowIDs() {
        enabledWindowIDs = Self.prunedEnabledWindowIDs(enabledWindowIDs)
        defaults.set(enabledWindowIDs.mapValues(\.timeIntervalSince1970), forKey: Self.enabledWindowIDsKey)
        defaults.set(bootTime.timeIntervalSince1970, forKey: Self.enabledWindowIDsBootKey)
    }

    /// The memory without the least recently enabled ids beyond `maxCount`
    /// (ties broken by id, so the result is deterministic). Pure / testable.
    nonisolated static func prunedEnabledWindowIDs(_ ids: [String: Date],
                                                   maxCount: Int = enabledWindowMaxCount) -> [String: Date] {
        guard ids.count > maxCount else { return ids }
        let newestFirst = ids.keys.sorted {
            let a = ids[$0]!, b = ids[$1]!
            return a != b ? a > b : $0 < $1
        }
        return newestFirst.prefix(maxCount).reduce(into: [:]) { $0[$1] = ids[$1] }
    }

    private func loadAutoColors() {
        autoColors = defaults.dictionary(forKey: Self.autoColorsKey) as? [String: String] ?? [:]
        let seen = defaults.dictionary(forKey: Self.autoColorsLastSeenKey) as? [String: Double] ?? [:]
        let now = clock()
        // An id with no recorded time counts as seen now: kept, not dropped.
        autoColorLastSeen = autoColors.keys.reduce(into: [:]) { result, id in
            result[id] = seen[id].map(Date.init(timeIntervalSince1970:)) ?? now
        }
    }

    private func rememberAutoColor(_ color: String, for id: String, at now: Date) {
        if autoColors[id] != color {
            autoColors[id] = color
            autoColorsDirty = true
        }
        autoColorLastSeen[id] = now
    }

    /// Prune, then write the color memory: at once when a color changed,
    /// otherwise at most every `autoColorSeenPersistInterval`.
    private func persistAutoColors(force: Bool = true) {
        let now = clock()
        if !force, !autoColorsDirty,
           let last = autoColorsPersistedAt, now.timeIntervalSince(last) < Self.autoColorSeenPersistInterval {
            return
        }
        let pruned = Self.prunedAutoColors(autoColors, lastSeen: autoColorLastSeen, now: now)
        autoColors = pruned.colors
        autoColorLastSeen = pruned.lastSeen
        defaults.set(autoColors, forKey: Self.autoColorsKey)
        defaults.set(autoColorLastSeen.mapValues(\.timeIntervalSince1970), forKey: Self.autoColorsLastSeenKey)
        autoColorsDirty = false
        autoColorsPersistedAt = now
    }

    /// The color memory without ids unseen for `maxAge`, and then without the
    /// least recently seen beyond `maxCount` (ties broken by id, so the result
    /// is deterministic). Absence from one snapshot never removes an id: only
    /// time and the cap do.
    nonisolated static func prunedAutoColors(_ colors: [String: String], lastSeen: [String: Date], now: Date,
                                             maxAge: TimeInterval = autoColorMaxAge,
                                             maxCount: Int = autoColorMaxCount)
        -> (colors: [String: String], lastSeen: [String: Date]) {
        var kept = colors.filter { id, _ in
            guard let seen = lastSeen[id] else { return true }
            return now.timeIntervalSince(seen) <= maxAge
        }
        if kept.count > maxCount {
            let oldestFirst = kept.keys.sorted {
                let a = lastSeen[$0] ?? now, b = lastSeen[$1] ?? now
                return a != b ? a < b : $0 < $1
            }
            for id in oldestFirst.prefix(kept.count - maxCount) { kept.removeValue(forKey: id) }
        }
        return (kept, lastSeen.filter { kept[$0.key] != nil })
    }

    /// Load the persisted attached-session UUID list from UserDefaults.
    /// Called once at init. Missing / corrupt data is treated as an empty
    /// list — we never throw since a corrupt pref shouldn't brick the app.
    private func loadAttachedSessionIds() {
        guard let arr = defaults.array(forKey: Self.attachedSessionIdsKey) as? [String] else { return }
        attachedSessionIds = Set(arr)
        if !attachedSessionIds.isEmpty {
            print("[WindowManager] loaded \(attachedSessionIds.count) attached iTerm session(s)")
        }
    }

    private func persistAttachedSessionIds() {
        defaults.set(Array(attachedSessionIds), forKey: Self.attachedSessionIdsKey)
    }

    /// Remember this iTerm session UUID as one the user has attached.
    /// Idempotent — re-attaching the same session is a no-op. The actual
    /// ManagedWindow gets enabled on the next snapshot apply (or the caller
    /// can force a refresh; see QuipMacApp.handleAttachITermWindow).
    func markSessionAttached(sessionId: String) {
        guard !sessionId.isEmpty, !attachedSessionIds.contains(sessionId) else { return }
        attachedSessionIds.insert(sessionId)
        persistAttachedSessionIds()
    }

    /// Drop a session from the attached set and persist. Future snapshots
    /// will stop auto-enabling the window. Currently-running windows stay
    /// enabled for the rest of the session (the user can toggle off). MVP
    /// has no UI for this yet, but it's here for US-006 reconciliation and
    /// for a future "stop tracking" affordance.
    func markSessionDetached(sessionId: String) {
        guard attachedSessionIds.contains(sessionId) else { return }
        attachedSessionIds.remove(sessionId)
        persistAttachedSessionIds()
    }

    // MARK: - Display Info

    struct DisplayInfo: Identifiable, Sendable, Equatable, Hashable {
        /// `CGDirectDisplayID` as a string. Stable across focus changes, app
        /// restarts, and screen reordering — an enumeration index is not, and
        /// a saved "show me the terminal screen" selection on the phone would
        /// silently re-point at the other monitor the moment displays moved.
        let id: String
        let name: String
        let frame: CGRect
        /// True for `NSScreen.screens.first` — the display CG measures window
        /// bounds from. Deliberately NOT `NSScreen.main`, which is the
        /// *focused* screen: keying off that made every coordinate conversion
        /// (and the monitor name the phone treats as Mac identity) flip the
        /// moment the user clicked the second monitor.
        let isPrimary: Bool
    }

    // MARK: - Refresh Displays

    /// Enumerate available displays from NSScreen. Index 0 is the primary.
    func refreshDisplays() {
        displays = NSScreen.screens.enumerated().map { index, screen in
            DisplayInfo(
                id: Self.displayID(of: screen, fallbackIndex: index),
                name: screen.localizedName,
                frame: screen.frame,
                isPrimary: index == 0
            )
        }
    }

    /// `CGDirectDisplayID` for a screen, as a string. Falls back to the
    /// enumeration index only when `NSScreenNumber` is missing (never observed
    /// on real hardware, but the dictionary lookup is optional).
    private static func displayID(of screen: NSScreen, fallbackIndex: Int) -> String {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        if let number = screen.deviceDescription[key] as? NSNumber {
            return "display-\(number.uint32Value)"
        }
        return "display-idx\(fallbackIndex)"
    }

    /// Every display as the pure-geometry tuple `DisplayGeometry` speaks, in CG
    /// space (top-left origin) so window bounds can be compared directly.
    /// One place builds this so the broadcast path and the per-window display
    /// assignment can never disagree about where a screen is.
    func cgDisplayRects() -> [(id: String, isPrimary: Bool, rect: DisplayRect)] {
        displays.map { display in
            let cg = cgFrame(for: display)
            return (id: display.id, isPrimary: display.isPrimary,
                    rect: DisplayRect(x: cg.origin.x, y: cg.origin.y,
                                      width: cg.width, height: cg.height))
        }
    }

    // MARK: - Refresh Window List

    /// Raw window data fetched off main — no NSImage, no state merging.
    struct RawWindowInfo: Sendable {
        let id: String
        let name: String
        let app: String
        let bundleId: String
        let pid: pid_t
        let windowNumber: CGWindowID
        let bounds: CGRect
        let spaceID: String?
    }

    /// Whether a window is currently drawn on the desk, to the precision macOS
    /// exposes without private API.
    ///
    /// This used to be presented as a DESKTOP (Mission Control Space) split —
    /// "This Desktop" vs "Other Desktops" — on the theory that
    /// `optionOnScreenOnly` is scoped to the active Space, so whatever it omits
    /// must live on another one. That theory is wrong, and the phone paid for
    /// it: `optionOnScreenOnly` means "currently composited", so a window the
    /// user MINIMIZED on the desk they are sitting at is omitted too, and got
    /// labelled as being on some other desktop. Measured on a live single-Space
    /// desk: 76 layer-0 windows, 10 on screen, 66 declared "Other Desktops" —
    /// and minimizing a Finder window flipped it from on-screen to off-screen
    /// with no Space change at all. With the phone defaulting to "This Desktop",
    /// minimizing a tracked terminal made its card disappear.
    ///
    /// Naming the Space a window actually belongs to needs
    /// `CGSCopySpacesForWindows`, which is private API. So the split now claims
    /// only what it measures — on screen vs not — and the chips are named for
    /// that. A minimized window reads as "Hidden", which is true, instead of
    /// "Other Desktops", which was not.
    struct SpaceCatalog: Sendable {
        static let currentSpaceID = "space-current"
        static let otherSpaceID = "space-other"

        let spaces: [SpaceState]
        private let byWindow: [CGWindowID: String]

        nonisolated static func read() -> SpaceCatalog {
            split(allWindows: layerZeroWindowIDs([.excludeDesktopElements]),
                  onCurrentSpace: layerZeroWindowIDs([.excludeDesktopElements,
                                                      .optionOnScreenOnly]))
        }

        /// Pure half of `read()`, so the split is testable without a
        /// WindowServer. Both entries are always reported when something is on
        /// screen; the phone drops an empty one and hides the row when only one
        /// survives (`SpaceActivity`).
        nonisolated static func split(allWindows: [CGWindowID],
                                      onCurrentSpace: [CGWindowID]) -> SpaceCatalog {
            let current = Set(onCurrentSpace)
            var byWindow: [CGWindowID: String] = [:]
            for id in allWindows {
                byWindow[id] = current.contains(id) ? currentSpaceID : otherSpaceID
            }
            var states: [SpaceState] = []
            if byWindow.values.contains(currentSpaceID) {
                states.append(SpaceState(id: currentSpaceID, name: "On Screen",
                                         isCurrent: true))
            }
            if byWindow.values.contains(otherSpaceID) {
                states.append(SpaceState(id: otherSpaceID, name: "Hidden",
                                         isCurrent: false))
            }
            return SpaceCatalog(spaces: states, byWindow: byWindow)
        }

        /// The buckets represented in an already-stamped snapshot, in the
        /// order the chips should appear.
        nonisolated static func desktops(inSnapshot raw: [RawWindowInfo]) -> [SpaceState] {
            let present = Set(raw.compactMap(\.spaceID))
            var states: [SpaceState] = []
            if present.contains(currentSpaceID) {
                states.append(SpaceState(id: currentSpaceID, name: "On Screen",
                                         isCurrent: true))
            }
            if present.contains(otherSpaceID) {
                states.append(SpaceState(id: otherSpaceID, name: "Hidden",
                                         isCurrent: false))
            }
            return states
        }

        nonisolated static func layerZeroWindowIDs(_ options: CGWindowListOption) -> [CGWindowID] {
            guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
            else { return [] }
            return list.compactMap { info in
                guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0
                else { return nil }
                return info[kCGWindowNumber as String] as? CGWindowID
            }
        }

        nonisolated func id(for windowNumber: CGWindowID) -> String? {
            byWindow[windowNumber]
        }
    }

    /// Fetch windows across all Mission Control Spaces from CG. Safe to call
    /// from any thread; inactive-Space bounds remain in global CG coordinates.
    nonisolated static func fetchWindowList() -> [RawWindowInfo] {
        // `optionOnScreenOnly` is scoped to the active Space. Omitting it is
        // the only CoreGraphics-supported way to discover windows on other
        // Spaces; their bounds remain in the global desktop coordinate space.
        let options: CGWindowListOption = [.excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var result: [RawWindowInfo] = []
        let spaces = SpaceCatalog.read()
        let systemApps: Set<String> = ["Window Server", "Control Center", "Notification Center", "SystemUIServer"]

        for info in infoList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let windowNumber = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let ownerName = info[kCGWindowOwnerName as String] as? String,
                  !systemApps.contains(ownerName) else { continue }

            let title = info[kCGWindowName as String] as? String ?? ownerName
            var bounds = CGRect.zero
            if let d = info[kCGWindowBounds as String] as? [String: Any] {
                bounds = CGRect(x: d["X"] as? CGFloat ?? 0, y: d["Y"] as? CGFloat ?? 0,
                                width: d["Width"] as? CGFloat ?? 0, height: d["Height"] as? CGFloat ?? 0)
            }
            if bounds.width < 50 || bounds.height < 50 { continue }

            let runningApp = NSRunningApplication(processIdentifier: pid)
            // XPC services and background helpers own layer-0 windows that
            // blink in and out of the snapshot — the text-cursor service, the
            // AutoFill sheet, the open/save panel service. Measured on a live
            // desk: 79 windows, 23 of them owned by `.prohibited` processes,
            // and EVERY list transition over 45s was one of those (seven
            // distinct CursorUIViewService windows, ten transitions). They are
            // what makes the list read as fickle. `.accessory` apps stay —
            // Stream Deck and HazeOver are things the user can point at.
            guard Self.isTrackableOwner(activationPolicy: runningApp?.activationPolicy) else { continue }
            let bundleId = runningApp?.bundleIdentifier ?? "unknown.\(pid)"
            let windowId = "\(bundleId).\(windowNumber)"

            result.append(RawWindowInfo(id: windowId, name: title, app: ownerName,
                                        bundleId: bundleId, pid: pid,
                                        windowNumber: windowNumber, bounds: bounds,
                                        spaceID: spaces.id(for: windowNumber)))
        }
        return result
    }

    /// Whether a window's owning process is one the user can meaningfully
    /// point at.
    ///
    /// `.prohibited` means the process has no Dock presence and cannot be
    /// activated — an XPC service or a background agent. Its windows are
    /// transient by design, so tracking them makes the list churn without ever
    /// offering anything to select. `.regular` and `.accessory` both stay: a
    /// menu-bar-only app (Stream Deck, HazeOver) is still a real target.
    ///
    /// A nil policy (the pid is gone, or `NSRunningApplication` cannot see it)
    /// fails OPEN — a window we cannot classify is still a window.
    nonisolated static func isTrackableOwner(activationPolicy: NSApplication.ActivationPolicy?) -> Bool {
        activationPolicy != .prohibited
    }

    /// Apply pre-fetched window data on main. Merges with existing state, resolves icons.
    func applyWindowSnapshot(_ raw: [RawWindowInfo]) {
        // The snapshot is the only lifecycle signal Quip gets that a pid is dead
        // to us, and `axFocusGate` MUST hear it: pids are recycled, so a gate
        // entry left behind by a quit app suppresses the FIRST focus failure of
        // whatever process later lands on the same number — the exact line the
        // gate exists to guarantee. A pid that is merely windowless for a poll
        // (every window minimized) is forgotten too; that costs at most one
        // duplicate line if it fails again, which is the harmless direction.
        Self.axFocusGate.retainOnly(Set(raw.map(\.pid)))
        // Same reasoning, per window: a closed window must not keep its failure
        // entry alive, or a future window id could inherit its silence.
        Self.axMatchGate.retainOnly(Set(raw.map(\.id)))

        // Re-enumerate displays on every snapshot. Hot-plugging the second
        // monitor mid-session used to leave `displays` stale until a Quip
        // window happened to appear (only MainWindow/MenuBarView refreshed it),
        // so a terminal moved to a just-connected screen was assigned to the
        // wrong display — or to none. NSScreen.screens is a cheap MainActor
        // read and we're already on main here.
        refreshDisplays()
        // Derive the desktop list from the snapshot rather than re-reading it.
        // `fetchWindowList` already paid for the two CoreGraphics enumerations
        // the split needs and stamped every window; reading again here would
        // double that cost on every poll tick, on the main actor.
        spaces = Self.SpaceCatalog.desktops(inSnapshot: raw)
        let displayRects = cgDisplayRects()
        let now = clock()
        let previousOrder = customOrder
        let snapshotIDs = Set(raw.map(\.id))

        // US-010 — a tracked window missing from this snapshot is held, not
        // dropped: `windows` is rebuilt from the snapshot alone, so before this a
        // single missed tick lost the window's color, enabled flag, iTerm2
        // session and list slot for good.
        for window in windows where !snapshotIDs.contains(window.id) {
            vanished[window.id] = VanishedWindow(window: window, since: now, absentSnapshots: 0)
        }
        var existingByID: [String: ManagedWindow] = [:]
        existingByID.reserveCapacity(windows.count)
        for window in windows { existingByID[window.id] = window }
        // A held window back inside its grace is rebuilt from what it was;
        // one back after it is a new window.
        var returned: [(id: String, absentSnapshots: Int)] = []
        for info in raw where existingByID[info.id] == nil {
            guard let held = vanished.removeValue(forKey: info.id) else { continue }
            if now.timeIntervalSince(held.since) <= Self.vanishGrace {
                existingByID[info.id] = held.window
                returned.append((id: info.id, absentSnapshots: held.absentSnapshots))
            }
        }
        // Still missing: forget a window whose grace ran out (its id leaves
        // `customOrder` with it), count the rest as absent once more.
        for id in Array(vanished.keys) {
            guard let held = vanished[id] else { continue }
            if now.timeIntervalSince(held.since) > Self.vanishGrace {
                vanished.removeValue(forKey: id)
            } else {
                vanished[id]?.absentSnapshots = held.absentSnapshots + 1
            }
        }

        // US-009 — a new window's automatic color is one no other window is
        // using. Collect every color this snapshot keeps (a tracked or returning
        // window keeps its own; a held window is expected back; a new one may
        // carry the user's pick) BEFORE deciding any new color, so a new window
        // cannot take the color of a window further down the list. New windows
        // start disabled, so `colorsShown` is empty at launch; a window is kept
        // apart from the enabled ones when it is enabled
        // (`recolorIfAnEnabledWindowShowsItsColor`).
        var colorsOnScreen = Set<String>()
        var colorsShown = Set<String>()
        func take(_ window: ManagedWindow) {
            colorsOnScreen.insert(window.assignedColor)
            if window.isEnabled { colorsShown.insert(window.assignedColor) }
        }
        let newIDs = raw.map(\.id).filter { existingByID[$0] == nil }
        for info in raw { if let existing = existingByID[info.id] { take(existing) } }
        for held in vanished.values { take(held.window) }
        var colorForNew: [String: String] = [:]
        for id in newIDs {
            if let picked = colorOverrides[id] {
                colorForNew[id] = picked
                colorsOnScreen.insert(picked)
            }
        }
        // US-010 — then remembered automatic colors, so a window keeps its color
        // across a restart and a fresh pick cannot take a color a window
        // remembers. A remembered color is given up only to a window it must
        // stay distinct from, as in `colorsToAvoid`. Whether the palette is full
        // is judged on every color the snapshot would show with each window in
        // its remembered color, not window by window: with more windows than
        // colors, deciding it halfway through a restart re-colored windows whose
        // only fault was sharing a color with one earlier in the list.
        let rememberedColors = newIDs.filter { colorForNew[$0] == nil }.compactMap { autoColors[$0] }
        let paletteFull = Self.firstUnusedPaletteColor(
            avoiding: colorsOnScreen.union(rememberedColors)) == nil
        for id in newIDs where colorForNew[id] == nil {
            guard let remembered = autoColors[id],
                  !(paletteFull ? colorsShown : colorsOnScreen).contains(remembered)
            else { continue }
            colorForNew[id] = remembered
            colorsOnScreen.insert(remembered)
        }
        // Then fresh ones, remembered for next time. Colors handed out earlier in
        // this loop count as shown too: two windows that appear together must
        // not share one.
        var colorsHandedOut = Set<String>()
        for id in newIDs where colorForNew[id] == nil {
            let color = assignColor(avoiding: Self.colorsToAvoid(
                all: colorsOnScreen, shown: colorsShown.union(colorsHandedOut)))
            colorForNew[id] = color
            colorsOnScreen.insert(color)
            colorsHandedOut.insert(color)
            rememberAutoColor(color, for: id, at: now)
        }

        var refreshed: [ManagedWindow] = []
        for info in raw {
            // Both rects are CG space (top-left origin) — `cgDisplayRects`
            // already flipped the NSScreen frames — so the window's own bounds
            // compare directly with no second flip.
            let windowRect = DisplayRect(x: info.bounds.origin.x, y: info.bounds.origin.y,
                                         width: info.bounds.width, height: info.bounds.height)
            let hitDisplay = displayRects.first {
                $0.rect.contains(x: windowRect.midX, y: windowRect.midY)
            }
            let onScreen = hitDisplay != nil
            // A window whose center lands in a gap between mismatched monitors
            // still gets a display (the primary) so it can't vanish from every
            // screen filter on the phone — but it is NOT counted as on-screen,
            // which is what QA-mode's offscreen detection keys off.
            let displayID = DisplayGeometry.displayID(forWindow: windowRect, displays: displayRects)

            let icon = NSRunningApplication(processIdentifier: info.pid)?.icon
            if let existing = existingByID[info.id] {
                refreshed.append(ManagedWindow(
                    id: info.id, name: info.name, app: info.app,
                    subtitle: existing.subtitle, cwdPath: existing.cwdPath,
                    bundleId: info.bundleId, icon: icon,
                    isEnabled: existing.isEnabled, assignedColor: existing.assignedColor,
                    pid: info.pid, windowNumber: info.windowNumber, bounds: info.bounds,
                    iterm2SessionId: existing.iterm2SessionId,
                    iterm2Tty: existing.iterm2Tty,
                    isOnVisibleScreen: onScreen,
                    displayID: displayID,
                    spaceID: info.spaceID
                ))
            } else {
                // A window the user enabled before a relaunch comes back
                // enabled; its color is kept apart from the other enabled
                // windows' below, once the list is built.
                refreshed.append(ManagedWindow(
                    id: info.id, name: info.name, app: info.app,
                    subtitle: "", cwdPath: nil,
                    bundleId: info.bundleId, icon: icon,
                    isEnabled: enabledWindowIDs[info.id] != nil,
                    assignedColor: colorForNew[info.id] ?? assignColor(avoiding: colorsOnScreen),
                    pid: info.pid, windowNumber: info.windowNumber, bounds: info.bounds,
                    iterm2SessionId: nil,
                    iterm2Tty: nil,
                    isOnVisibleScreen: onScreen,
                    displayID: displayID,
                    spaceID: info.spaceID
                ))
            }
        }

        if usesManualOrder, !customOrder.isEmpty {
            var refreshedByID: [String: ManagedWindow] = [:]
            refreshedByID.reserveCapacity(refreshed.count)
            for window in refreshed { refreshedByID[window.id] = window }
            var ordered: [ManagedWindow] = []
            for id in customOrder {
                if let w = refreshedByID[id] { ordered.append(w) }
            }
            var listed = Set(customOrder)
            for w in refreshed where !listed.contains(w.id) {
                ordered.append(w)
                customOrder.append(w.id)
                listed.insert(w.id)
            }
            // A held window keeps its slot; only a window gone for good leaves.
            let keptIds = snapshotIDs.union(vanished.keys)
            customOrder.removeAll { !keptIds.contains($0) }
            windows = ordered
        } else {
            // A pinned order that did not survive the relaunch is not a pin:
            // `customOrder` lives in memory only, so a stale flag would show
            // the "reset" button with nothing to reset.
            if usesManualOrder { usesManualOrder = false }
            // Nobody has placed these windows, so the desk decides: terminals
            // first, then by display, then top row before bottom, left to
            // right. Re-derived on every snapshot, so moving a window on screen
            // moves its row in the list.
            let order = Self.screenOrder(refreshed, displays: cgDisplayRects())
            var byID: [String: ManagedWindow] = [:]
            byID.reserveCapacity(refreshed.count)
            for window in refreshed { byID[window.id] = window }
            windows = order.compactMap { byID[$0] }
            customOrder = order
        }
        applyPinsToCurrentOrder(keepingHeldSlotsFrom: previousOrder)

        // Colors were dealt with every new window disabled; a new window that
        // came back enabled from memory is kept apart from the other enabled
        // windows' colors, as a toggle is.
        let restoredEnabled = Set(newIDs.filter { enabledWindowIDs[$0] != nil })
        if !restoredEnabled.isEmpty {
            var recolored = false
            for i in windows.indices where restoredEnabled.contains(windows[i].id) {
                if recolorIfAnEnabledWindowShowsItsColor(at: i) { recolored = true }
            }
            if recolored { persistAutoColors() }
        }

        for window in windows where autoColors[window.id] != nil {
            autoColorLastSeen[window.id] = now
        }
        persistAutoColors(force: false)
        logReturnedWindows(returned, at: now)
    }

    /// One `websocket.log` line when held windows came back inside their grace,
    /// at most every `windowReturnedLogInterval`; returns in between are
    /// counted into the next line. Ids only, never window titles.
    private func logReturnedWindows(_ returned: [(id: String, absentSnapshots: Int)], at now: Date) {
        guard !returned.isEmpty else { return }
        if let last = windowReturnedLoggedAt, now.timeIntervalSince(last) < Self.windowReturnedLogInterval {
            windowReturnedSuppressed += returned.count
            return
        }
        QuipLog.write(severity: .info, subsystem: "windows",
                      message: Self.windowReturnedLogLine(returned, suppressed: windowReturnedSuppressed),
                      to: LogPaths.webSocketPath)
        windowReturnedLoggedAt = now
        windowReturnedSuppressed = 0
    }

    /// Pure formatter for the `window_returned` line.
    nonisolated static func windowReturnedLogLine(_ returned: [(id: String, absentSnapshots: Int)],
                                                  suppressed: Int) -> String {
        let absent = returned.map(\.absentSnapshots).max() ?? 0
        var line: String
        if returned.count == 1 {
            line = "window_returned id=\(returned[0].id) absent_snapshots=\(absent)"
        } else {
            let shown = returned.prefix(5).map(\.id).joined(separator: ",")
            let more = returned.count > 5 ? ",+\(returned.count - 5)" : ""
            line = "window_returned count=\(returned.count) absent_snapshots=\(absent) ids=\(shown)\(more)"
        }
        if suppressed > 0 { line += " suppressed=\(suppressed)" }
        return line
    }

    /// Convenience: fetch + apply in one call (runs CG query on main — use the
    /// static fetchWindowList + applyWindowSnapshot pair for off-main usage).
    func refreshWindowList() {
        applyWindowSnapshot(Self.fetchWindowList())
    }

    // MARK: - Ordering

    /// The one place window order is written. Sidebar drags, the magic-wand
    /// sort, the per-row chevrons, and the layout-preview drag all funnel here.
    ///
    /// Before Iteration 1 there were two lists: `MainWindow.windowOrder` (what
    /// the sidebar and preview rendered) and this `customOrder` (what survived
    /// a refresh and what the phone saw). A preview drag wrote one, a sidebar
    /// drag wrote the other, and the two views disagreed about which window was
    /// arrange slot 1.
    ///
    /// `ids` may be partial or contain stale ids: unknown ids are dropped and
    /// windows the caller didn't mention keep their existing relative position
    /// at the end, so no window can fall out of the list by being forgotten.
    func setOrder(_ ids: [String]) {
        // Every placement path funnels here (drag, chevron, wand), so this is
        // the one place that has to record "the user chose this" and stop the
        // screen-order re-sort from overwriting it on the next snapshot.
        usesManualOrder = true
        let previous = customOrder
        let known = Set(windows.map(\.id))
        var next = ids.filter { known.contains($0) }
        var seen = Set(next)
        for window in windows where !seen.contains(window.id) {
            next.append(window.id)
            seen.insert(window.id)
        }
        customOrder = next

        var byID: [String: ManagedWindow] = [:]
        byID.reserveCapacity(windows.count)
        for window in windows { byID[window.id] = window }
        windows = next.compactMap { byID[$0] }
        applyPinsToCurrentOrder(keepingHeldSlotsFrom: previous)
    }

    /// Hand the order back to the desk: forget the user's placement and
    /// re-sort now, rather than waiting for the next snapshot tick so the list
    /// visibly answers the click.
    func resetToScreenOrder() {
        usesManualOrder = false
        let previous = customOrder
        let order = Self.screenOrder(windows, displays: cgDisplayRects())
        var byID: [String: ManagedWindow] = [:]
        byID.reserveCapacity(windows.count)
        for window in windows { byID[window.id] = window }
        windows = order.compactMap { byID[$0] }
        customOrder = order
        applyPinsToCurrentOrder(keepingHeldSlotsFrom: previous)
    }

    /// Move one window to sit where another currently sits, preserving the rest
    /// of the order. Used by both drag paths, which speak in positions rather
    /// than in ids.
    func swapOrder(_ id: String, with otherID: String) {
        guard let i = customOrder.firstIndex(of: id),
              let j = customOrder.firstIndex(of: otherID) else { return }
        var next = customOrder
        next.swapAt(i, j)
        setOrder(next)
    }

    // MARK: - Display Geometry

    /// Convert a display's `NSScreen` frame (bottom-left origin, y up, measured
    /// from the primary display) into the global CG / Accessibility space
    /// (top-left origin, y down, measured from the primary display's top edge).
    ///
    /// Arrange targets are handed to the Accessibility API, which is top-left
    /// origin — so a secondary display's rect has to be flipped or the windows
    /// land in the primary display's coordinate space. Pure and static so the
    /// arithmetic is testable without attaching monitors.
    static func cgRect(forDisplayFrame frame: CGRect, primaryFrame: CGRect) -> CGRect {
        CGRect(x: frame.minX,
               y: primaryFrame.maxY - frame.maxY,
               width: frame.width,
               height: frame.height)
    }

    /// `cgRect(forDisplayFrame:primaryFrame:)` against the live primary screen.
    /// Note `NSScreen.main` is the *focused* screen, not the primary — the
    /// primary is `NSScreen.screens.first`, and it is the one CG measures from.
    func cgFrame(for display: DisplayInfo) -> CGRect {
        let primary = NSScreen.screens.first?.frame ?? display.frame
        return Self.cgRect(forDisplayFrame: display.frame, primaryFrame: primary)
    }

    // MARK: - Filter by Display

    /// Returns windows whose center point falls within the given display's frame.
    /// CG window bounds use top-left origin; NSScreen uses bottom-left origin.
    /// We convert the CG Y to NSScreen coordinates for comparison.
    func windows(for display: DisplayInfo) -> [ManagedWindow] {
        // Get the total height of all screens to convert coordinates
        let totalHeight = NSScreen.screens.map { $0.frame.maxY }.max() ?? display.frame.height
        return windows.filter { window in
            // Convert CG top-left Y to NSScreen bottom-left Y
            let flippedY = totalHeight - window.bounds.midY
            let center = CGPoint(x: window.bounds.midX, y: flippedY)
            return display.frame.contains(center)
        }
    }

    // MARK: - Focus Window

    /// Which AX element a focus request resolves to, given only positions.
    ///
    /// `.none` and `.ambiguous` are first-class answers, not error paths: both
    /// were previously indistinguishable from success, because the search was a
    /// `for` loop that `break`ed on the first hit and simply ended otherwise.
    enum AXWindowMatch: Equatable {
        /// Exactly one candidate sits inside the tolerance.
        case unique(Int)
        /// Several do. Index order is the AX enumeration order.
        case ambiguous([Int])
        /// None does.
        case none
    }

    /// Match a window's CG origin against the AX elements' origins.
    ///
    /// Position alone is a FUZZY key. `focusWindow` no longer uses this —
    /// it calls `resolveAXWindow`, which adds size and title (Q-22). Kept as
    /// the position-only primitive and for its tests.
    ///
    /// The tolerance absorbs the lag between the 2.0s CG poll and the tap. It is
    /// exclusive at exactly `tolerance` points, matching the shipped `< 10`.
    nonisolated static func matchAXWindow(targetOrigin: CGPoint,
                                          candidates: [CGPoint],
                                          tolerance: CGFloat = 10) -> AXWindowMatch {
        let hits = candidates.enumerated().filter { _, origin in
            abs(origin.x - targetOrigin.x) < tolerance && abs(origin.y - targetOrigin.y) < tolerance
        }.map(\.offset)
        switch hits.count {
        case 0: return .none
        case 1: return .unique(hits[0])
        default: return .ambiguous(hits)
        }
    }

    /// What a focus request knows about the window it wants.
    struct AXFocusTarget: Equatable {
        var origin: CGPoint
        var size: CGSize
        var title: String
    }

    /// What one AX element reports. Any field can be unreadable — a window
    /// with no readable position used to fall through silently (Q-22 cause 3).
    struct AXCandidate: Equatable {
        var origin: CGPoint?
        var size: CGSize?
        var title: String?
    }

    /// Resolve a focus request to one AX element using public attributes only
    /// (Q-22, public-API route: `_AXUIElementGetWindow` is private and not used).
    ///
    /// 1. Position within `tolerance`. One hit wins.
    /// 2. Several hits share a position (Chrome 1710/1711 both at (692,56)):
    ///    narrow by size, then by exact non-empty title. What survives decides.
    /// 3. No position hit — the window moved since the poll, or its position is
    ///    unreadable: fall back to title AND size together, and only when that
    ///    identifies exactly one element.
    ///
    /// It never guesses. Still-ambiguous stays `.ambiguous`, and the caller
    /// refuses to raise rather than raise the wrong window.
    nonisolated static func resolveAXWindow(target: AXFocusTarget,
                                            candidates: [AXCandidate],
                                            tolerance: CGFloat = 10) -> AXWindowMatch {
        func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < tolerance }
        func sizeMatches(_ c: AXCandidate) -> Bool {
            guard let size = c.size else { return false }
            return near(size.width, target.size.width) && near(size.height, target.size.height)
        }
        func titleMatches(_ c: AXCandidate) -> Bool {
            !target.title.isEmpty && c.title == target.title
        }
        func verdict(_ hits: [Int]) -> AXWindowMatch {
            switch hits.count {
            case 0: return .none
            case 1: return .unique(hits[0])
            default: return .ambiguous(hits)
            }
        }

        let positional = candidates.enumerated().filter { _, c in
            guard let o = c.origin else { return false }
            return near(o.x, target.origin.x) && near(o.y, target.origin.y)
        }.map(\.offset)

        if positional.count == 1 { return .unique(positional[0]) }

        if positional.count > 1 {
            var narrowed = positional
            let bySize = narrowed.filter { sizeMatches(candidates[$0]) }
            if !bySize.isEmpty { narrowed = bySize }
            if narrowed.count > 1 {
                let byTitle = narrowed.filter { titleMatches(candidates[$0]) }
                if !byTitle.isEmpty { narrowed = byTitle }
            }
            return verdict(narrowed)
        }

        // No position hit. Identity by title + size, both required: a title
        // alone repeats (two "zsh" windows), and a size alone repeats more.
        let identity = candidates.indices.filter {
            titleMatches(candidates[$0]) && sizeMatches(candidates[$0])
        }
        return verdict(identity)
    }

    /// The window's bounds as CG reports them right now, not as of the last
    /// 2.0s poll — a window moved between the poll and the tap used to miss
    /// its own AX element (Q-22 cause 1). nil when CG no longer knows it.
    nonisolated static func liveBounds(for windowNumber: CGWindowID) -> CGRect? {
        guard let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowNumber)
                as? [[String: Any]],
              let first = info.first,
              let dict = first[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dict as CFDictionary) else { return nil }
        return rect
    }

    /// Report a focus request that could not be resolved to exactly one window.
    ///
    /// Goes to `websocket.log`, beside `focusWindow`'s existing AX-grant error,
    /// NOT to `injection.log`. `injection.log` documents a closed `kind`
    /// vocabulary for keystroke and text injection (`sessionNotFound |
    /// tccDenied | windowClosed | unknown | unclassified`) and has tests that
    /// hold it closed; a focus miss is a different operation, and filing it
    /// there would mean either widening that contract or misfiling it as
    /// `unclassified`.
    ///
    /// `cause` deliberately carries the OUTCOME only and never the candidate
    /// list — the gate dedupes on the cause string, and a list that shifts by a
    /// point per poll would compare unequal every time and defeat it.
    nonisolated private static func reportFocusMatchFailure(windowId: String, app: String,
                                                            target: CGPoint,
                                                            candidates: [CGPoint],
                                                            cause: String, detail: String) {
        guard axMatchGate.evaluate(windowId, cause: cause) == .report else { return }
        let seen = candidates.prefix(8)
            .map { "(\(Int($0.x)),\(Int($0.y)))" }
            .joined(separator: " ")
        let more = candidates.count > 8 ? " +\(candidates.count - 8) more" : ""
        QuipLog.write(
            severity: .error, subsystem: "window",
            message: "focusWindow: \(detail) window=\(windowId) app=\(app) "
                   + "wanted=(\(Int(target.x)),\(Int(target.y))) "
                   + "axPositions=[\(seen)\(more)]",
            to: LogPaths.webSocketPath
        )
    }

    /// Bring a window to front and focus it
    func focusWindow(_ windowId: String) {
        guard let window = windows.first(where: { $0.id == windowId }) else { return }
        let app = NSRunningApplication(processIdentifier: window.pid)
        // `.activateAllWindows` asks Mission Control to switch to the Space
        // owning the app when the user's macOS setting permits it. AX raise
        // then selects the exact window once that Space is active.
        app?.activate(options: [.activateAllWindows])

        guard let chosen = resolvedAXWindow(for: window) else { return }
        // A minimized window cannot be raised: `kAXRaiseAction` does nothing
        // while it sits in the Dock, so a correct match still produced no
        // visible result. Restore it first. This is the other half of reporting
        // a minimized window honestly as "Hidden" rather than as living on
        // another desktop — the card is now visible on the phone, so tapping it
        // has to work.
        AXUIElementSetAttributeValue(chosen, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementSetAttributeValue(chosen, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(chosen, kAXRaiseAction as CFString)
        // Restored on request: the phone's tray drops it on the next layout
        // instead of waiting for the snapshot to see it composited (Q-53).
        minimizedByQuip[windowId] = nil
    }

    /// Minimize a window to the Dock at the phone's request (Q-53): the
    /// inverse of the restore `focusWindow` performs. The window is matched
    /// the same way (position, size, title), so the same refusals apply:
    /// no AX access, no match, or two identical windows. Remembered in
    /// `minimizedByQuip` so the next layout can report `isMinimized`.
    /// The outcome names the cause when nothing was minimized, so the phone's
    /// toast can tell a lost Accessibility grant from an app that refused.
    @discardableResult
    func minimizeWindow(_ windowId: String) -> MinimizeOutcome {
        guard let window = windows.first(where: { $0.id == windowId }) else { return .windowGone }
        guard let chosen = resolvedAXWindow(for: window) else {
            return .failed(name: window.name, detail: "no Accessibility match")
        }
        let err = AXUIElementSetAttributeValue(chosen, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
        guard err == .success else {
            QuipLog.write(severity: .error, subsystem: "window",
                          message: "minimizeWindow: AX refused to minimize window \(windowId) (AXError \(err.rawValue))",
                          to: LogPaths.webSocketPath)
            return .failed(name: window.name, detail: "the app refused (AXError \(err.rawValue))")
        }
        let live = Set(windows.map(\.id))
        minimizedByQuip = minimizedByQuip.filter { live.contains($0.key) }
        minimizedByQuip[windowId] = Date()
        return .minimized
    }

    /// What `minimizeWindow` did. `failed` carries the window's name for the
    /// phone's toast and a short cause; the AXError itself is in websocket.log.
    enum MinimizeOutcome: Equatable {
        case minimized
        case windowGone
        case failed(name: String, detail: String)
    }

    /// Windows minimized through `minimizeWindow`, by the time it happened.
    /// The Dock is not asked: a window the user minimized on the Mac is not
    /// here, and one the user restored from the Dock leaves on its own, see
    /// `isMinimized(_:)`.
    private var minimizedByQuip: [String: Date] = [:]

    /// How long a just-minimized window may still read as composited before
    /// the snapshot catches up; within it the request is trusted.
    private static let minimizeSettleSeconds: TimeInterval = 3

    /// Whether `window` should be reported as minimized (Q-53): minimized
    /// through Quip and not composited again since. A window back on the
    /// current Space after the settle window was restored on the Mac, so it
    /// is forgotten here and reads as not minimized.
    func isMinimized(_ window: ManagedWindow) -> Bool {
        guard let since = minimizedByQuip[window.id] else { return false }
        if window.spaceID == SpaceCatalog.currentSpaceID,
           Date().timeIntervalSince(since) > Self.minimizeSettleSeconds {
            minimizedByQuip[window.id] = nil
            return false
        }
        return true
    }

    /// The AX element for `window`, matched on its live position, size and
    /// title, or nil (with a throttled log) when the match is refused.
    private func resolvedAXWindow(for window: ManagedWindow) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(window.pid)
        var windowsRef: CFTypeRef?
        let attrResult = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        guard attrResult == .success, let axWindows = windowsRef as? [AXUIElement] else {
            // Silent until now — which meant a revoked Accessibility grant made
            // every focus request do nothing at all, with the phone showing no
            // error and the Mac saying nothing. Quip loses this grant on
            // essentially every rebuild, so it is the FIRST thing to suspect.
            // `moveAndResize` below has always reported this; focus never did.
            //
            // Gated per pid: focus is user-driven but a persistent denial fails
            // every single tap, and an unthrottled line here would bury the
            // signal it exists to give.
            // Cause carries no pid — the gate keys on that, and baking it into
            // the cause would make every pid compare unequal and defeat the dedup.
            if Self.axFocusGate.evaluate(window.pid, cause: "ax-windows-failed(\(attrResult.rawValue))") == .report {
                QuipLog.write(
                    severity: .error, subsystem: "window",
                    message: "focusWindow: couldn't read AX windows for pid \(window.pid) "
                           + "(AXError \(attrResult.rawValue)) — the window will not come forward. "
                           + "Most common cause: Quip lost its Accessibility grant "
                           + "(System Settings > Privacy & Security > Accessibility).",
                    to: LogPaths.webSocketPath
                )
            }
            return nil
        }
        if Self.axFocusGate.evaluate(window.pid, cause: nil) == .reportRecovery {
            QuipLog.write(severity: .info, subsystem: "window",
                          message: "focusWindow: AX access recovered for pid \(window.pid)",
                          to: LogPaths.webSocketPath)
        }

        // Read every candidate's position, size and title ONCE, keeping the
        // element beside it, so the decision is made on the whole list rather
        // than on whichever element happened to be enumerated first. An element
        // whose position is unreadable is KEPT (origin nil): it can still be
        // identified by title + size.
        var elements: [AXUIElement] = []
        var candidates: [AXCandidate] = []
        for axWindow in axWindows {
            var candidate = AXCandidate()
            var posRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &posRef) == .success,
               let value = posRef, CFGetTypeID(value) == AXValueGetTypeID() {
                var point = CGPoint.zero
                AXValueGetValue(value as! AXValue, .cgPoint, &point)
                candidate.origin = point
            }
            var sizeRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef) == .success,
               let value = sizeRef, CFGetTypeID(value) == AXValueGetTypeID() {
                var size = CGSize.zero
                AXValueGetValue(value as! AXValue, .cgSize, &size)
                candidate.size = size
            }
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleRef) == .success {
                candidate.title = titleRef as? String
            }
            elements.append(axWindow)
            candidates.append(candidate)
        }

        let bounds = Self.liveBounds(for: window.windowNumber) ?? window.bounds
        let target = AXFocusTarget(origin: bounds.origin, size: bounds.size, title: window.name)
        let origins = candidates.compactMap(\.origin)
        let chosen: AXUIElement
        switch Self.resolveAXWindow(target: target, candidates: candidates) {
        case .unique(let index):
            chosen = elements[index]
            // This window resolved — if it had been failing, say it recovered,
            // so a log that reported a miss cannot imply it is still missing.
            if Self.axMatchGate.evaluate(window.id, cause: nil) == .reportRecovery {
                QuipLog.write(severity: .info, subsystem: "window",
                              message: "focusWindow: AX match recovered for window \(window.id)",
                              to: LogPaths.webSocketPath)
            }

        case .ambiguous(let indexes):
            // Position, size AND title all agree across several elements — two
            // genuinely identical windows. Raising the first is exactly how the
            // wrong window came forward, so refuse and say so (Q-22).
            Self.reportFocusMatchFailure(
                windowId: window.id, app: window.app, target: target.origin, candidates: origins,
                cause: "ax-match-ambiguous(\(indexes.count))",
                detail: "\(indexes.count) AX windows match on position, size and title — "
                      + "refusing to guess, so the window will NOT come forward")
            return nil

        case .none:
            Self.reportFocusMatchFailure(
                windowId: window.id, app: window.app, target: target.origin, candidates: origins,
                cause: "ax-match-none",
                detail: "no AX window matches the window's live position, or its title and "
                      + "size, so it will NOT come forward")
            return nil
        }
        return chosen
    }

    // MARK: - Arrange Windows

    /// Arrange enabled windows according to target frames.
    /// `frames` maps window IDs to their desired CGRect.
    @discardableResult
    func arrangeWindows(frames: [String: CGRect]) -> Bool {
        // Silent check — the prompting variant fires the Accessibility dialog
        // EVERY call until granted, so a phone user spamming the arrange button
        // got the dialog on every tap. The one-time prompt is done from
        // `promptForAccessibilityIfNeeded()` at app launch.
        guard AXIsProcessTrusted() else {
            print("[WindowManager] Accessibility permission not granted — skipping arrange. Grant in System Settings → Privacy & Security → Accessibility.")
            return false
        }

        print("[WindowManager] Arranging \(frames.count) windows")
        for (windowId, targetFrame) in frames {
            guard let window = windows.first(where: { $0.id == windowId }) else {
                print("[WindowManager] Window \(windowId) not found")
                continue
            }
            print("[WindowManager] Moving \(window.name) (pid=\(window.pid), wn=\(window.windowNumber)) to \(targetFrame)")
            moveAndResize(pid: window.pid, windowNumber: window.windowNumber, to: targetFrame)
        }
        // Refresh to pick up new positions after a short delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in
            self.refreshWindowList()
        }
        return true
    }

    /// Shows the Accessibility access dialog ONCE per session if the app
    /// doesn't already have permission. Call this early (e.g. from App init)
    /// so the user sees one dialog at launch, not one per arrange tap.
    func promptForAccessibilityIfNeeded() {
        if AXIsProcessTrusted() { return }
        print("[WindowManager] Accessibility not granted. Enable in System Settings → Privacy & Security → Accessibility.")
    }

    // MARK: - AXUIElement Window Control

    /// Move and resize a specific window using Accessibility API.
    /// Matches the correct AX window by comparing current position/size
    /// against the known CG bounds of the window.
    private func moveAndResize(pid: pid_t, windowNumber: CGWindowID, to frame: CGRect) {
        let appElement = AXUIElementCreateApplication(pid)

        var windowsRef: CFTypeRef?
        let attrResult = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef)
        guard attrResult == .success, let axWindows = windowsRef as? [AXUIElement] else {
            print("[WindowManager] Failed to get AX windows for pid \(pid). Check Accessibility permission.")
            return
        }

        // Find the managed window's current bounds so we can match the correct AX window
        let managedWindow = windows.first { $0.pid == pid && $0.windowNumber == windowNumber }
        let currentBounds = managedWindow?.bounds ?? .zero

        // Find the best matching AX window by comparing positions
        var bestMatch: AXUIElement?
        var bestDistance: CGFloat = .infinity

        for axWindow in axWindows {
            // Get current AX position
            var posRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &posRef) == .success,
                  let posValue = posRef else { continue }
            var axPos = CGPoint.zero
            AXValueGetValue(posValue as! AXValue, .cgPoint, &axPos)

            // Get current AX size
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axWindow, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let sizeValue = sizeRef else { continue }
            var axSize = CGSize.zero
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &axSize)

            // Distance from known CG bounds
            let dx = axPos.x - currentBounds.origin.x
            let dy = axPos.y - currentBounds.origin.y
            let dw = axSize.width - currentBounds.width
            let dh = axSize.height - currentBounds.height
            let dist = sqrt(dx*dx + dy*dy + dw*dw + dh*dh)

            if dist < bestDistance {
                bestDistance = dist
                bestMatch = axWindow
            }
        }

        // If no position match, fall back to first window
        guard let targetAXWindow = bestMatch ?? axWindows.first else { return }

        // Set position
        var position = CGPoint(x: frame.origin.x, y: frame.origin.y)
        if let posValue = AXValueCreate(.cgPoint, &position) {
            let posResult = AXUIElementSetAttributeValue(targetAXWindow, kAXPositionAttribute as CFString, posValue)
            if posResult != .success {
                print("[WindowManager] Failed to set position: \(posResult.rawValue)")
            }
        }

        // Set size
        var size = CGSize(width: frame.size.width, height: frame.size.height)
        if let sizeValue = AXValueCreate(.cgSize, &size) {
            let sizeResult = AXUIElementSetAttributeValue(targetAXWindow, kAXSizeAttribute as CFString, sizeValue)
            if sizeResult != .success {
                print("[WindowManager] Failed to set size: \(sizeResult.rawValue)")
            }
        }
    }

    // MARK: - Toggle Window

    /// Enable or disable a window for layout management. A window that becomes
    /// enabled is kept apart from the other enabled windows' colors.
    func toggleWindow(_ windowId: String, enabled: Bool) {
        guard let index = windows.firstIndex(where: { $0.id == windowId }) else { return }
        let wasEnabled = windows[index].isEnabled
        windows[index].isEnabled = enabled
        if enabled, !wasEnabled, recolorIfAnEnabledWindowShowsItsColor(at: index) {
            persistAutoColors()
        }
        if enabled {
            enabledWindowIDs[windowId] = clock()
        } else {
            enabledWindowIDs.removeValue(forKey: windowId)
        }
        persistEnabledWindowIDs()
    }

    /// A window that has just been enabled, in the color of another enabled
    /// window, gets a new automatic color: the first palette color no enabled
    /// window shows (no window at all while one is free), the rotation only
    /// when enabled windows show all ten. It is remembered as the window's
    /// automatic color; the caller persists. A user-picked color is never
    /// changed. Returns whether the window was re-colored.
    ///
    /// Needed because a snapshot deals colors while every new window is still
    /// disabled: with more than ten windows, window k+10 gets window k's color,
    /// and US-010 remembers it, so two attached iTerm2 windows ten apart showed
    /// the same color on the phone grid on every launch.
    private func recolorIfAnEnabledWindowShowsItsColor(at index: Int) -> Bool {
        let id = windows[index].id
        guard colorOverrides[id] == nil else { return false }
        let inUse = colorsInUse(excluding: id)
        guard inUse.shown.contains(windows[index].assignedColor) else { return false }
        let color = assignColor(avoiding: Self.colorsToAvoid(all: inUse.all, shown: inUse.shown))
        windows[index].assignedColor = color
        rememberAutoColor(color, for: id, at: clock())
        return true
    }

    // MARK: - Color Assignment

    /// An automatic color: the first `WindowColor.palette` color not in `used`.
    /// Only when all ten are in `used` does it fall back to the old rotation,
    /// so a window still gets a color when the palette runs out (US-009).
    private func assignColor(avoiding used: Set<String>) -> String {
        if let free = Self.firstUnusedPaletteColor(avoiding: used) { return free }
        let color = Self.colorPalette[colorIndex % Self.colorPalette.count]
        colorIndex += 1
        return color
    }

    /// Pure half of `assignColor(avoiding:)`: nil when every palette color is taken.
    nonisolated static func firstUnusedPaletteColor(avoiding used: Set<String>) -> String? {
        WindowColor.palette.first { !used.contains($0) }
    }

    /// The colors an automatic color must avoid. Every color on screen (`all`,
    /// user-picked ones included) while a palette color is still free. Once all
    /// ten are taken, which is the normal case on a desk with dozens of
    /// windows, only the enabled windows' colors (`shown`): those are the
    /// windows the phone grid and the layout preview draw, so theirs are the
    /// colors that must stay distinct. Avoiding all of them there would leave
    /// only the rotation, which is how a reset came back as another enabled
    /// window's color.
    nonisolated static func colorsToAvoid(all: Set<String>, shown: Set<String>) -> Set<String> {
        firstUnusedPaletteColor(avoiding: all) != nil ? all : shown
    }

    /// Colors of every window other than `id`, held ones included (they are
    /// expected back), and of the enabled ones among them.
    private func colorsInUse(excluding id: String) -> (all: Set<String>, shown: Set<String>) {
        var all = Set<String>()
        var shown = Set<String>()
        for window in windows + vanished.values.map(\.window) where window.id != id {
            all.insert(window.assignedColor)
            if window.isEnabled { shown.insert(window.assignedColor) }
        }
        return (all, shown)
    }

    // MARK: - Terminal Subtitles

    /// Query iTerm2 and Terminal.app for current session paths and update subtitles.
    ///
    /// `async` because the fetch is AppleScript: from the main actor it has to be
    /// awaited, never blocked on (see `AppleScriptRunner`). Off-main callers use
    /// the `fetchSubtitles` / `applySubtitles` pair directly.
    func refreshSubtitles() async {
        let subs = await AppleScriptRunner.offMain { Self.fetchSubtitles() }
        applySubtitles(subs)
    }

    /// Query iTerm2 for current session UUIDs and update `iterm2SessionId` on
    /// matching windows. `async` for the same reason as `refreshSubtitles`.
    func refreshIterm2SessionIds() async {
        let fetch = await AppleScriptRunner.offMain { Self.fetchIterm2SessionIds() }
        applyIterm2SessionFetch(fetch)
    }

    /// Filter the window list for a single client's `LayoutUpdate` broadcast.
    ///
    /// `qaPair` (if set) wins outright: only the two paired windows are
    /// returned, regardless of `mirrorDesktop` / `isEnabled` / visibility.
    /// If one half of the pair is missing from `all`, the present half still
    /// rides out — the snapshot validator emits a separate `qa_pair_lost`
    /// to drop the pair.
    ///
    /// `mirrorDesktop=true` (no pair): every visible terminal + every
    /// visible target (Simulator etc.) + every enabled non-terminal.
    ///
    /// `mirrorDesktop=false` (no pair, default): enabled windows + visible
    /// targets (Simulator etc.). Targets ride along even when disabled so
    /// QA-mode pairing is discoverable without a manual enable step.
    ///
    /// `mirrorAllApps=true` outranks both: every visible window of every app,
    /// so the phone can pick any app to dictate into.
    nonisolated static func windowsForBroadcast(
        _ all: [ManagedWindow],
        mirrorDesktop: Bool,
        mirrorAllApps: Bool = false,
        qaPair: (String, String)? = nil
    ) -> [ManagedWindow] {
        if let pair = qaPair {
            let want: Set<String> = [pair.0, pair.1]
            return all.filter { want.contains($0.id) }
        }
        // `mirrorAllApps` is the "talk to any app from the phone" mode: without
        // it a non-terminal window (Slack, Xcode, a browser) can only reach the
        // phone by being enabled by hand on the Mac, so a user who wants to
        // dictate into an app has no way to discover it from the phone at all.
        // Strictly wider than `mirrorDesktop`, so it subsumes it.
        if mirrorAllApps {
            return all.filter { $0.isOnVisibleScreen || $0.isEnabled }
        }
        if mirrorDesktop {
            return all.filter {
                (($0.isTerminal || $0.isTarget) && $0.isOnVisibleScreen) || $0.isEnabled
            }
        }
        return all.filter { $0.isEnabled || ($0.isTarget && $0.isOnVisibleScreen) }
    }

    /// True when any tracked iTerm2 window is missing its session UUID — the
    /// snapshot timer checks this to fetch session IDs immediately on the next
    /// tick instead of waiting for the subtitle cycle. Without this, a newly
    /// spawned iTerm2 window can spend up to ~10s routing its text/keystrokes
    /// to whichever iTerm2 window happens to be frontmost on the Mac, because
    /// the AppleScript fallback path targets `current session of front window`.
    var needsIterm2SessionIdRefresh: Bool {
        let iterm2BundleId = TerminalApp.iterm2.bundleIdentifier
        return windows.contains { $0.bundleId == iterm2BundleId && $0.iterm2SessionId == nil }
    }

    /// One iTerm2 window's session mapping: the window's screen bounds and the
    /// UUID of its current session. Keyed by bounds (not by title) because
    /// iTerm2 window titles are frequently duplicated across windows — same
    /// process, same cwd → same title → collision.
    struct Iterm2SessionInfo: Sendable {
        /// iTerm2's `id of w`, which equals the CGWindowID — lets us join a
        /// session to its tracked window EXACTLY instead of fuzzy-matching by
        /// bounds. 0 if an older iTerm build didn't report it.
        let windowNumber: CGWindowID
        let bounds: CGRect
        let uuid: String
        /// Tty device name (e.g. "ttys009") for this session. Used to find
        /// the per-window shell PID so state detection isn't conflated
        /// across all iTerm windows sharing the app PID.
        let tty: String
    }

    /// The outcome of one `fetchIterm2SessionIds()` pass.
    ///
    /// The distinction matters because `applyIterm2SessionIds` clears every
    /// mapping before re-matching: `.ok([])` legitimately means "iTerm2 has no
    /// windows, drop the stale ids", while `.failed` means we learned nothing
    /// and must keep what we had. Returning a bare `[]` for both is what let a
    /// single timed-out AppleEvent unmap every window at once (2026-09-11).
    enum Iterm2SessionFetch: Sendable {
        /// What the pass learned. `unreadableWindows` are the CGWindowIDs whose
        /// per-window `try` swallowed an error: the script succeeded overall, but
        /// those windows produced no row, and treating that as "this window has
        /// no session" is the same defect as `.failed` at per-window scale.
        /// Their existing mappings must be preserved, not cleared.
        ///
        /// `errorNumbers` holds the AppleScript error number the script reported
        /// for a window (e.g. -1728), where it reported one. It is evidence for
        /// the log only; nothing acts on it.
        case ok([Iterm2SessionInfo], unreadableWindows: Set<CGWindowID>,
                errorNumbers: [CGWindowID: Int] = [:])
        /// iTerm2 is not running (or has not finished launching), so NO script was
        /// sent. Deliberately neither `.ok([])` nor `.failed`: `.ok([])` clears
        /// every mapping and logs a false `recovered`, which a quit during a
        /// failure streak, or iTerm2 relaunching after an update, would trigger.
        /// `applyIterm2SessionFetch` leaves mappings, streak and log untouched.
        case notRunning
        /// The AppleScript errored — a busy iTerm2, an AppleEvent timeout, or a
        /// consent prompt nobody has answered. Not evidence about sessions.
        ///
        /// `reason` is what went wrong, for `injection.log`. It was not kept
        /// until 2026-12-08, and a fetch that failed 29,280 times in a row said
        /// nothing about why. The cause of that outage is still a guess
        /// because of it; one logged line would have settled it.
        case failed(reason: String)
    }

    /// One terminal window's directory info: the basename for display plus the
    /// full cwd path (iTerm2 only). Kept together so the off-main fetch and the
    /// on-main apply thread one value through (US-006).
    struct SubtitleInfo: Sendable {
        let subtitle: String   // basename, for display
        let cwdPath: String?   // full path; nil when unknown (e.g. empty / Terminal.app)
    }

    /// Fetch subtitles off main — runs AppleScript that can block for 1-3 seconds.
    /// Returns a dictionary of CGWindowID → directory info (basename + full path).
    ///
    /// `isRunning` and `run` are injectable so a test can prove no script is
    /// sent when iTerm2 is not running (Q-98): `tell application` LAUNCHES a
    /// target that is not running, so a 2-second poll must ask first.
    nonisolated static func fetchSubtitles(
        isRunning: (String) -> Bool = WindowManager.isAppRunning(bundleId:),
        run: (String) -> AppleScriptRunner.Output = { AppleScriptRunner.run($0, cached: true) }
    ) -> [CGWindowID: SubtitleInfo] {
        var result: [CGWindowID: SubtitleInfo] = [:]
        guard isRunning(TerminalApp.iterm2.bundleIdentifier) else { return result }

        // iTerm2 subtitles via AppleScript
        let script = """
        set output to ""
        tell application id "com.googlecode.iterm2"
            repeat with w in windows
                try
                    set wid to id of w
                    tell current session of w
                        try
                            set p to variable named "path"
                        on error
                            set p to ""
                        end try
                    end tell
                    set output to output & wid & ":" & p & linefeed
                end try
            end repeat
        end tell
        return output
        """

        let asResult = run(script)
        if !asResult.failed, let output = asResult.stringValue {
            for line in output.components(separatedBy: "\n") where !line.isEmpty {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2, let wid = Int(parts[0]) else { continue }
                let path = String(parts[1])
                result[CGWindowID(wid)] = SubtitleInfo(
                    subtitle: (path as NSString).lastPathComponent,
                    cwdPath: path.isEmpty ? nil : path
                )
            }
        }

        return result
    }

    /// Whether an app with this bundle id is running AND has finished launching.
    /// Sends no Apple event and launches nothing; safe from any thread.
    ///
    /// `isFinishedLaunching` matters: a `tell` sent while iTerm2 is still
    /// restoring its windows at login blocks the one serial AppleScript queue
    /// until the app answers.
    nonisolated static func isAppRunning(bundleId: String) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
            .contains { $0.isFinishedLaunching }
    }

    /// One iTerm2 window as seen by a full "scan all" pass — used by the
    /// phone's "attach to existing session" flow. Unlike the tracked
    /// `ManagedWindow`, this is a lightweight snapshot whose only job is to
    /// describe what's currently open so the user can pick one to promote.
    struct ITermWindowDescriptor: Sendable, Equatable {
        let windowNumber: CGWindowID
        let title: String
        let sessionId: String
        let cwd: String
        let isMiniaturized: Bool
    }

    /// Enumerate every iTerm2 window on the Mac, whether Quip is already
    /// tracking it or not. Safe to call from any thread. Returns an empty
    /// list if iTerm2 isn't running (rather than launching it).
    nonisolated static func fetchAllITermWindows() -> [ITermWindowDescriptor] {
        // Guard first so we don't auto-launch iTerm2 just to scan.
        // `is running` on the iTerm2 application object still loads the AE dictionary
        // which can spawn the app on some systems, so we route through System
        // Events' process list instead.
        let runningCheck = """
        tell application "System Events"
            return (name of processes) contains "iTerm2"
        end tell
        """
        let runResult = AppleScriptRunner.run(runningCheck, cached: true)
        guard !runResult.failed, runResult.booleanValue else { return [] }

        // Four fields per window, TAB-separated, newline between windows.
        // Matches the separator style of `fetchIterm2SessionIds` above so
        // titles and paths with punctuation can't confuse the parser. "|"
        // wouldn't be safe — cwds and titles routinely contain it.
        let script = """
        set output to ""
        tell application id "com.googlecode.iterm2"
            repeat with w in windows
                try
                    set wid to id of w
                    set mini to miniaturized of w
                    tell current session of w
                        set uid to unique id
                        set t to name
                        try
                            set p to variable named "path"
                        on error
                            set p to ""
                        end try
                    end tell
                    set output to output & wid & "\\t" & uid & "\\t" & t & "\\t" & p & "\\t" & mini & linefeed
                end try
            end repeat
        end tell
        return output
        """
        let asResult = AppleScriptRunner.run(script, cached: true)
        guard !asResult.failed, let output = asResult.stringValue else { return [] }
        return parseITermWindowList(output)
    }

    /// Pure parser — kept separate from the AppleScript runner so we can
    /// test it against fixture strings without needing iTerm2 on CI.
    nonisolated static func parseITermWindowList(_ output: String) -> [ITermWindowDescriptor] {
        var result: [ITermWindowDescriptor] = []
        for line in output.components(separatedBy: "\n") where !line.isEmpty {
            let parts = line.components(separatedBy: "\t")
            guard parts.count == 5,
                  let wid = Int(parts[0]) else { continue }
            let uuid = parts[1]
            let title = parts[2]
            let cwd = parts[3]
            // AppleScript booleans serialize as "true"/"false"; be tolerant of
            // either word in either case just in case the locale-aware
            // formatter ever hands us something different.
            let miniRaw = parts[4].lowercased()
            let mini = (miniRaw == "true")
            result.append(ITermWindowDescriptor(
                windowNumber: CGWindowID(wid),
                title: title,
                sessionId: uuid,
                cwd: cwd,
                isMiniaturized: mini
            ))
        }
        return result
    }

    /// Instance-side convenience for callers already on the main actor
    /// (e.g. the WebSocket scan-request handler in US-002). `async` so the main
    /// actor awaits the enumeration rather than blocking the UI on the shared
    /// AppleScript queue.
    func listAllITermWindows() async -> [ITermWindowDescriptor] {
        await AppleScriptRunner.offMain { Self.fetchAllITermWindows() }
    }

    /// Un-minimize an iTerm2 window and bring it to the front. Required
    /// before attaching a minimized window — CG's `.optionOnScreenOnly`
    /// excludes miniaturized windows, so without this the ManagedWindow
    /// never gets created and the phone's picker can't see it. Safe to
    /// call on a non-minimized window (no-op). Matches windows by their
    /// AppleScript `id`, which is the same number as CGWindowID.
    nonisolated static func unminimizeITermWindow(windowNumber: Int) -> Bool {
        let script = """
        tell application id "com.googlecode.iterm2"
            try
                set w to first window whose id is \(windowNumber)
                if miniaturized of w then set miniaturized of w to false
                activate
                select w
                return "ok"
            on error errMsg
                return "err:" & errMsg
            end try
        end tell
        """
        let result = AppleScriptRunner.run(script)
        if let err = result.errorMessage {
            print("[WindowManager] unminimizeITermWindow failed: \(err)")
            return false
        }
        return result.stringValue == "ok"
    }

    /// The iTerm2 session-fetch AppleScript source, reachable without sending it
    /// so a test can compile it (`fetchIterm2SessionIds` sends it). The comments
    /// explaining it are inside `fetchIterm2SessionIds`.
    nonisolated static let iterm2SessionFetchScript = """
        set output to ""
        tell application id "com.googlecode.iterm2"
            set output to "COUNT\\t" & (count of windows) & linefeed
            repeat with w in windows
                set wid to -1
                try
                    set wid to id of w
                    set {l, t, r, b} to bounds of w
                    tell current session of w
                        set uid to unique id
                        try
                            set ttyPath to tty
                        on error
                            set ttyPath to ""
                        end try
                    end tell
                    set output to output & wid & "\\t" & l & "," & t & "," & r & "," & b & "\\t" & uid & "\\t" & ttyPath & linefeed
                on error errMsg number errNum
                    set output to output & "ERROR\\t" & wid & "\\t" & errNum & linefeed
                end try
            end repeat
        end tell
        return output
        """

    ///
    /// `isRunning` / `run` are injectable for the same reason as in
    /// `fetchSubtitles`. iTerm2 not running is `.notRunning`, which is not
    /// evidence about sessions either way.
    nonisolated static func fetchIterm2SessionIds(
        isRunning: (String) -> Bool = WindowManager.isAppRunning(bundleId:),
        run: (String) -> AppleScriptRunner.Output = { AppleScriptRunner.run($0, cached: true) }
    ) -> Iterm2SessionFetch {
        guard isRunning(TerminalApp.iterm2.bundleIdentifier) else { return .notRunning }
        // bounds of w returns {left, top, right, bottom} in screen coordinates
        // with top-left origin — same as CGWindowList. We join the four with
        // commas and use TAB to separate from the UUID so titles (or UUIDs
        // containing punctuation) can't confuse the parser.
        // Leading `id of w` (== CGWindowID) is the exact join key; bounds stay
        // as a fallback for older iTerm builds. TAB-separated: wid, coords, uid, tty.
        // Per-window `try`: a single window that throws (e.g. a hotkey/utility
        // window with no `current session`, which raises -1728 "Can't get current
        // session of item N") must NOT abort the whole repeat. Without this, ONE
        // bad window makes executeAndReturnError fail → the function returns an
        // EMPTY session list → EVERY iTerm window stays unmapped and all sends
        // fail "iTerm2 session not yet mapped". Swallow + skip the bad window.
        //
        // But swallowing silently is how the SAME bug survived at per-window
        // scale: a window that threw simply produced no row, and the apply side
        // reads a missing row as "this window has no session" and clears it. So
        // the catch now REPORTS — `ERROR\t<wid>\t<errNum>` — and the caller preserves those
        // windows instead of unmapping them. `wid` is seeded before the `try` so
        // a window that fails at `id of w` reports -1, which is unattributable
        // and forces the whole pass to `.failed`. `errNum` is the AppleScript
        // error number (e.g. -1728), so the log says WHY a window was unreadable.
        //
        // The COUNT header separates "iTerm2 has no windows" (clear the stale
        // ids — correct) from "we read nothing from N windows" (keep them).
        let script = Self.iterm2SessionFetchScript

        let asResult = run(script)
        // `.failed` is NOT "no sessions" — see `Iterm2SessionFetch`. Reporting
        // it as an empty list made the caller wipe every good mapping.
        if let message = asResult.errorMessage {
            // The number first: it is what tells a revoked Automation grant
            // (-1743) from a script that would not compile (-2741) or a busy
            // iTerm2 (-1712), and unlike the message it is not localized.
            let number = asResult.errorNumber.map { "(\($0))" } ?? ""
            return .failed(reason: "applescript\(number): \(message)")
        }
        guard let output = asResult.stringValue else { return .failed(reason: "no-text-result") }
        return parseIterm2SessionOutput(output)
    }

    /// Pure parser for the `fetchIterm2SessionIds` script's output, split out so
    /// every row shape can be tested without iTerm2. An `ERROR` row has an
    /// optional third field (the AppleScript error number); older output has none.
    nonisolated static func parseIterm2SessionOutput(_ output: String) -> Iterm2SessionFetch {
        var result: [Iterm2SessionInfo] = []
        var errorNumbers: [CGWindowID: Int] = [:]

        // Windows whose row the script could not produce. Distinct from absent:
        // absent means "iTerm2 does not have this window", unreadable means "we
        // could not look at it", and only the first justifies clearing an id.
        var unreadable: Set<CGWindowID> = []
        var reportedWindowCount: Int?

        for line in output.components(separatedBy: "\n") where !line.isEmpty {
            let parts = line.components(separatedBy: "\t")
            if parts[0] == "COUNT" {
                reportedWindowCount = parts.count >= 2
                    ? Int(parts[1].trimmingCharacters(in: .whitespaces))
                    : nil
                continue
            }
            if parts[0] == "ERROR" {
                // An unattributable failure (the error hit before `id of w`) can
                // not be preserved selectively — nothing names the window to
                // spare. Keeping every mapping is the safe read of "we learned
                // nothing", which is exactly `.failed`.
                let number = parts.count >= 3
                    ? Int(parts[2].trimmingCharacters(in: .whitespaces)) : nil
                guard parts.count >= 2,
                      let wid = Int(parts[1].trimmingCharacters(in: .whitespaces)),
                      wid > 0
                else {
                    return .failed(reason: "window-without-id error=\(number.map(String.init) ?? "unknown")")
                }
                unreadable.insert(CGWindowID(wid))
                if let number { errorNumbers[CGWindowID(wid)] = number }
                continue
            }
            // wid, coords, uid required; tty optional (older iTerm).
            guard parts.count >= 3, let wid = Int(parts[0]) else { continue }
            let coords = parts[1].components(separatedBy: ",")
            guard coords.count == 4,
                  let l = Double(coords[0]), let t = Double(coords[1]),
                  let r = Double(coords[2]), let b = Double(coords[3]) else { continue }
            let bounds = CGRect(x: l, y: t, width: r - l, height: b - t)
            let uuid = parts[2]
            // iTerm returns full device path like "/dev/ttys009". Strip to just
            // "ttys009" so it matches ps's `tt` column.
            let rawTty = parts.count >= 4 ? parts[3] : ""
            let tty = rawTty.hasPrefix("/dev/") ? String(rawTty.dropFirst(5)) : rawTty
            result.append(Iterm2SessionInfo(windowNumber: CGWindowID(wid), bounds: bounds, uuid: uuid, tty: tty))
        }
        // Nothing usable, nothing named, and iTerm2 did not tell us it has zero
        // windows: we learned nothing about anything. This is the `.ok([])` that
        // used to wipe every mapping in one pass.
        if result.isEmpty && unreadable.isEmpty && reportedWindowCount != 0 {
            let count = reportedWindowCount.map(String.init) ?? "unknown"
            return .failed(reason: "no-rows window-count=\(count)")
        }
        return .ok(result, unreadableWindows: unreadable, errorNumbers: errorNumbers)
    }

    /// Apply pre-fetched subtitles to windows. Call on main.
    func applySubtitles(_ subtitles: [CGWindowID: SubtitleInfo]) {
        for (wid, info) in subtitles {
            if let index = windows.firstIndex(where: { $0.windowNumber == wid }) {
                windows[index].subtitle = info.subtitle
                windows[index].cwdPath = info.cwdPath
            }
        }
        // Terminal.app — extract from window name. The name only yields a
        // basename, so cwdPath stays nil (Terminal.app has no shell-var access);
        // downstream exact-path matching (US-007) skips these gracefully.
        for i in windows.indices where windows[i].bundleId == "com.apple.Terminal" {
            let name = windows[i].name
            if name.contains("—") {
                let parts = name.components(separatedBy: "—").map { $0.trimmingCharacters(in: .whitespaces) }
                if parts.count >= 2 {
                    let pathPart = parts[1]
                    windows[i].subtitle = (pathPart as NSString).lastPathComponent
                }
            }
        }
    }

    /// Attach each iTerm2 session UUID to the tracked window whose bounds best
    /// match its AppleScript-reported bounds. Matching by bounds (not by title)
    /// is required because iTerm2 windows routinely share titles — same
    /// command, same cwd.
    ///
    /// Why 4D distance (midX, midY, width, height) instead of just midpoint:
    /// a dev who works with several iTerm windows stacked at near-identical
    /// positions — e.g. a column of three 600-wide panes that start at the
    /// same x — has midpoints clumped within a few points of each other, so
    /// 2D midpoint matching hands the wrong UUIDs out. Width and height are
    /// what actually distinguish the windows, and folding them into the
    /// distance metric gets the right pair out of a clump.
    ///
    /// Why greedy-unique assignment: without it, two different CG windows
    /// could both nominate the same AppleScript session as their "best match"
    /// and we'd silently hand the same UUID to both — one of them then reads
    /// or types into its neighbor's pane. Claiming each UUID once prevents
    /// that collision; any window that can't find an unclaimed match within
    /// tolerance is left with a nil UUID, and the phone's read/write paths
    /// refuse to touch it until the next refresh.
    /// Reconcile the persisted attached-session list against what iTerm2
    /// currently reports. Any sessionId the user attached in a prior run
    /// that is no longer present in iTerm (session closed, Mac rebooted,
    /// etc.) gets dropped from the persistent set — otherwise we'd hold
    /// onto zombie UUIDs forever. Call this after each `listAllITermWindows`
    /// fetch in handlers where we have a fresh view of iTerm reality.
    /// Does NOT drop sessionIds when iTerm simply isn't running yet (empty
    /// list) — only when we have a list AND the id isn't in it.
    func reconcileAttachedSessions(withLiveSessionIds live: Set<String>) {
        guard !live.isEmpty else { return }
        let stale = attachedSessionIds.subtracting(live)
        guard !stale.isEmpty else { return }
        for sid in stale { attachedSessionIds.remove(sid) }
        persistAttachedSessionIds()
        print("[WindowManager] reconciled attached sessions: dropped \(stale.count) stale UUID(s): \(stale)")
    }

    /// iTerm2 session ids the phone's Attach Existing list shows as already
    /// tracked: enabled iTerm2 windows with a mapped session id, plus every
    /// session the user attached. The attached set covers the lag between an
    /// attach and the session-map pass that would map and enable its window;
    /// without it, a scan right after an attach (or after the phone relaunches)
    /// offered the window again. Pass `attached` after
    /// `reconcileAttachedSessions` has pruned sessions iTerm2 no longer has.
    nonisolated static func trackedITermSessionIds(windows: [ManagedWindow],
                                                   attached: Set<String>) -> Set<String> {
        let iterm2BundleId = TerminalApp.iterm2.bundleIdentifier
        let enabledMapped = windows
            .filter { $0.bundleId == iterm2BundleId && $0.isEnabled }
            .compactMap(\.iterm2SessionId)
        return attached.union(enabledMapped)
    }

    /// After iterm2SessionIds are applied, make sure every window whose
    /// session the user previously attached is flagged enabled. Without
    /// this, attached windows wouldn't come back enabled after a Quip
    /// restart — they'd be in the list but invisible to the default
    /// (non-mirror) picker. Call after `applyIterm2SessionIds`. A window it
    /// enables is kept apart from the other enabled windows' colors, as a
    /// toggle is.
    func enableAttachedWindows() {
        guard !attachedSessionIds.isEmpty else { return }
        var recolored = false
        for i in windows.indices where !windows[i].isEnabled {
            guard let sid = windows[i].iterm2SessionId, attachedSessionIds.contains(sid) else { continue }
            windows[i].isEnabled = true
            if recolorIfAnEnabledWindowShowsItsColor(at: i) { recolored = true }
        }
        if recolored { persistAutoColors() }
    }

    /// Consecutive `.failed` fetches. Drives the log throttle below — and it is
    /// the only reason anyone can tell a healthy session map from a frozen one.
    private(set) var failedSessionFetchStreak = 0

    /// Where session-map health lines go. An instance property so a test can
    /// capture them; the default writes to `injection.log`.
    @ObservationIgnored
    var sessionMapLogSink: (String) -> Void = { appendSessionMapLog($0) }

    /// Consecutive "iTerm2 is not running" answers while iTerm2 windows are
    /// still on screen. The two cannot both be true for long: a quit window is
    /// dropped after `vanishGrace`. If they stay true, the running check is
    /// wrong, and since `.notRunning` sends nothing and logs nothing, every
    /// send would drop as `sessionNotFound` with no line saying why: the
    /// silent total failure the `SESSION_FETCH failed` line exists to expose.
    @ObservationIgnored
    private(set) var notRunningWithWindowsStreak = 0

    /// Fetches run about every 10 s, so the third is past `vanishGrace` twice.
    private static let notRunningLogAfter = 3

    nonisolated static func sessionFetchSkippedLine(streak: Int, windows: Int) -> String {
        "SESSION_FETCH skipped streak=\(streak) reason=iterm2-reported-not-running windows-tracked=\(windows)"
    }

    private func noteNotRunningFetch() {
        let tracked = windows.filter { $0.bundleId == TerminalApp.iterm2.bundleIdentifier }.count
        guard tracked > 0 else { notRunningWithWindowsStreak = 0; return }
        notRunningWithWindowsStreak += 1
        if notRunningWithWindowsStreak == Self.notRunningLogAfter
            || notRunningWithWindowsStreak % Self.sessionFetchLogEvery == 0 {
            sessionMapLogSink(Self.sessionFetchSkippedLine(
                streak: notRunningWithWindowsStreak, windows: tracked))
        }
    }

    /// Log the first failure, then every `sessionFetchLogEvery`-th. The poll
    /// runs every 2s, so an unthrottled line per drop would bury the file it
    /// writes to within minutes of a revoked Automation grant.
    private static let sessionFetchLogEvery = 30

    /// One `SESSION_FETCH failed` line. Pure and static so the format is
    /// testable. `reason` goes last, quoted and escaped like `msg` on a
    /// `DROPPED` line, and through `SecretRedactor` (an AppleScript error can
    /// quote what it choked on).
    nonisolated static func sessionFetchFailureLine(streak: Int, reason: String) -> String {
        let line = "SESSION_FETCH failed streak=\(streak) action=kept-last-good-mapping"
        guard !reason.isEmpty else { return line }
        let safe = KeystrokeInjector.injectionLogValue(SecretRedactor.redact(reason))
        return line + " reason=\"\(safe)\""
    }

    /// One `SESSION_FETCH partial` line. `unreadable=<ids>` is a documented bare
    /// token and stays exactly as it was; the AppleScript error numbers ride in
    /// a separate `errors=<wid>:<num>,…` field after it, omitted when none.
    nonisolated static func sessionFetchPartialLine(unreadable: Set<CGWindowID>,
                                                    errorNumbers: [CGWindowID: Int]) -> String {
        let ids = unreadable.sorted().map(String.init).joined(separator: ",")
        var line = "SESSION_FETCH partial unreadable=\(ids)"
        if !errorNumbers.isEmpty {
            let pairs = errorNumbers.sorted { $0.key < $1.key }
                .map { "\($0.key):\($0.value)" }.joined(separator: ",")
            line += " errors=\(pairs)"
        }
        return line + " action=kept-their-mappings"
    }

    /// Apply a fetch outcome. A `.failed` pass is dropped on the floor: the
    /// last good mapping is a better answer than no mapping, and the poll runs
    /// again shortly. `.ok` (including `.ok([])`) is applied as truth.
    ///
    /// The drop is logged. Silently keeping the last good mapping means a
    /// persistently failing fetch — a revoked Automation grant, a wedged
    /// iTerm2 — looks exactly like a healthy system from the outside, while
    /// every send runs against ids nothing is refreshing any more.
    func applyIterm2SessionFetch(_ fetch: Iterm2SessionFetch) {
        // iTerm2 is not up: no script was sent and nothing was learned. Touch
        // nothing — not the mappings, not the failure streak, not the log. A
        // `recovered` line here would be false, and clearing would unmap windows
        // of an iTerm2 that is only relaunching.
        if case .notRunning = fetch {
            noteNotRunningFetch()
            return
        }
        notRunningWithWindowsStreak = 0
        guard case .ok(let sessions, let unreadable, let errorNumbers) = fetch else {
            var reason = ""
            if case .failed(let why) = fetch { reason = why }
            failedSessionFetchStreak += 1
            if failedSessionFetchStreak == 1
                || failedSessionFetchStreak % Self.sessionFetchLogEvery == 0 {
                sessionMapLogSink(Self.sessionFetchFailureLine(
                    streak: failedSessionFetchStreak, reason: reason))
            }
            return
        }
        if failedSessionFetchStreak > 0 {
            sessionMapLogSink("SESSION_FETCH recovered after=\(failedSessionFetchStreak)")
            failedSessionFetchStreak = 0
        }
        if !unreadable.isEmpty {
            // Not a throttled streak: this is per-pass and self-limiting, and it
            // names windows whose mapping is deliberately older than the rest.
            sessionMapLogSink(Self.sessionFetchPartialLine(
                unreadable: unreadable, errorNumbers: errorNumbers))
        }
        applyIterm2SessionIds(sessions, preserving: unreadable)
    }

    /// `preserving` names windows this pass could not read at all. They are left
    /// exactly as they were — an unread window is not an unmapped one.
    func applyIterm2SessionIds(_ sessions: [Iterm2SessionInfo],
                               preserving unreadableWindows: Set<CGWindowID> = []) {
        let iterm2BundleId = TerminalApp.iterm2.bundleIdentifier
        // Tolerance is per-dimension (midX/Y/width/height each). Summed as
        // squared distance, the effective threshold is 4 * tol^2 in 4D.
        let perDimTolerance: CGFloat = 40
        let matchToleranceSquared: CGFloat = 4 * perDimTolerance * perDimTolerance

        var claimedUUIDs: Set<String> = []

        // Clear stale assignments before re-matching this pass — except windows
        // the fetch could not read, which keep what they had. Their uuid is
        // claimed up front so a later pass can't hand it to a different window.
        for i in windows.indices where windows[i].bundleId == iterm2BundleId {
            if unreadableWindows.contains(windows[i].windowNumber) {
                if let held = windows[i].iterm2SessionId { claimedUUIDs.insert(held) }
                continue
            }
            windows[i].iterm2SessionId = nil
            windows[i].iterm2Tty = nil
        }

        // PASS 1 — exact window-id join. iTerm2's `id of w` equals the CGWindowID
        // we track as `windowNumber`, so this is a precise, bounds-independent
        // match. It's robust against the failure that left windows permanently
        // "iTerm2 session not yet mapped": a window whose AppleScript bounds drift
        // >40px from its CG bounds (moved/resized between snapshots, title-bar
        // offset, or multi-monitor coordinate skew) would never clear the bounds
        // tolerance under the old matcher. Skip sessions with windowNumber == 0
        // (older iTerm builds that didn't report an id) — those fall to Pass 2.
        let sessionByWindow: [CGWindowID: Iterm2SessionInfo] = Dictionary(
            sessions.filter { $0.windowNumber != 0 }.map { ($0.windowNumber, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for i in windows.indices
        where windows[i].bundleId == iterm2BundleId && windows[i].iterm2SessionId == nil {
            guard let s = sessionByWindow[windows[i].windowNumber],
                  !claimedUUIDs.contains(s.uuid) else { continue }
            windows[i].iterm2SessionId = s.uuid
            windows[i].iterm2Tty = s.tty.isEmpty ? nil : s.tty
            claimedUUIDs.insert(s.uuid)
        }

        // PASS 2 — bounds fallback for any iTerm window the id-join didn't cover.
        // Build (CG-window-index, best-session-index, dist²) triples, then assign
        // in ascending-distance order so the *most confident* matches claim their
        // UUIDs first. Shakier matches fall back to the next-best unclaimed
        // session or end up nil.
        struct Candidate { let windowIndex: Int; let sessionIndex: Int; let distSq: CGFloat }
        var candidates: [Candidate] = []
        for i in windows.indices
        where windows[i].bundleId == iterm2BundleId && windows[i].iterm2SessionId == nil {
            let target = windows[i].bounds
            for (sIdx, session) in sessions.enumerated() {
                let dx = session.bounds.midX - target.midX
                let dy = session.bounds.midY - target.midY
                let dw = session.bounds.width - target.width
                let dh = session.bounds.height - target.height
                let distSq = dx * dx + dy * dy + dw * dw + dh * dh
                candidates.append(Candidate(windowIndex: i, sessionIndex: sIdx, distSq: distSq))
            }
        }
        candidates.sort { $0.distSq < $1.distSq }

        for c in candidates where c.distSq <= matchToleranceSquared {
            let session = sessions[c.sessionIndex]
            if claimedUUIDs.contains(session.uuid) { continue }
            if windows[c.windowIndex].iterm2SessionId != nil { continue }
            windows[c.windowIndex].iterm2SessionId = session.uuid
            windows[c.windowIndex].iterm2Tty = session.tty.isEmpty ? nil : session.tty
            claimedUUIDs.insert(session.uuid)
        }
    }
}
