import SwiftUI
import WhisperKit
import Network

// WhisperKit (upstream) doesn't declare Sendable conformance. Swift 6 strict
// concurrency then rejects sending an awaited WhisperKit instance back into
// MainActor. We only touch the kit on main, so the @unchecked vouches are
// sound; revisit if WhisperKit ships proper actor-aware annotations.
extension WhisperKit: @unchecked Sendable {}

/// Append a line to `LogPaths.pushPath`. Used to debug "I didn't get
/// a notification" — print()/NSLog can't be seen by the user when the
/// app is launched via `open`, but this file is trivial to `tail -f`.
/// Mirrors the helper inside PushNotificationService.
fileprivate func appendPushDiagnostic(_ message: String) {
    let line = "\(Date().ISO8601Format()) \(message)\n"
    if let data = line.data(using: .utf8) {
        let path = LogPaths.pushPath
        QuipLog.append(data, to: path)
    }
}

/// Append one line to ~/Library/Logs/Quip/latency.log. Same shape as
/// appendPushDiagnostic — kept separate so a slow disk-write on either
/// path doesn't entangle with the other. Lines are space-separated key=value
/// so `awk -F= '/processing_ms/ {sum+=$NF; n++} END{print sum/n}'` is enough
/// to compute a rolling average from the shell.
fileprivate func appendLatency(_ message: String) {
    let line = "\(Date().ISO8601Format()) \(message)\n"
    if let data = line.data(using: .utf8) {
        let path = LogPaths.latencyPath
        QuipLog.append(data, to: path)
    }
}

/// Append one line to ~/Library/Logs/Quip/whisper.log. Same shape as
/// appendPushDiagnostic. Exists because the WhisperKit init failure path used
/// to write nothing anywhere: the reason lived only in `whisperStatusStore` and
/// the phone's banner, so `log show`, stdout and every Quip log file were all
/// silent and a relaunch destroyed the only copy.
fileprivate func appendWhisperDiagnostic(_ message: String) {
    let line = "\(Date().ISO8601Format()) \(message)\n"
    if let data = line.data(using: .utf8) {
        let path = LogPaths.whisperPath
        QuipLog.append(data, to: path)
    }
}

/// Append `phone_log` lines to ~/Library/Logs/Quip/phone.log. Formatting
/// (stamping, flattening, caps) lives in `PhoneLogSink`.
fileprivate func appendPhoneLog(_ lines: [String]) {
    let text = PhoneLogSink.format(lines, at: Date())
    guard !text.isEmpty, let data = text.data(using: .utf8) else { return }
    let path = LogPaths.phonePath
    QuipLog.append(data, to: path)
}

/// Append one structured line per image upload pipeline event. This is the
/// companion to latency.log for the `image_upload` event slice.
fileprivate func appendImageUploadDiagnostic(_ message: String) {
    let line = "\(Date().ISO8601Format()) \(message)\n"
    if let data = line.data(using: .utf8) {
        let path = LogPaths.imageUploadPath
        QuipLog.append(data, to: path)
    }
}

fileprivate func imageUploadLogValue(_ value: String) -> String {
    value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r")
}

/// Stable id for the resizable Settings window (a regular Window scene, not
/// the stock Settings scene — see the scene definition for why).
let quipSettingsWindowID = "quip-settings"

/// Menu item that opens the Settings window and binds ⌘, to it. Replaces the
/// stock `.appSettings` command group, which would target the removed Settings
/// scene.
private struct SettingsMenuButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Settings…") { openWindow(id: quipSettingsWindowID) }
            .keyboardShortcut(",", modifiers: .command)
    }
}

/// What a settle-window content read actually produced.
///
/// `readContent` deliberately separates "the AppleScript errored" (nil) from
/// "the buffer is empty" (""), and `waitForStableContent` used to throw that
/// away with `?? ""` on both read lines — so a stale session id, a revoked
/// Automation grant, and a genuinely quiet terminal all ended as the same
/// `TTS DROPPED … suspect a revoked Automation/Accessibility grant` line.
///
/// That misdiagnosis has real cost: the 2026-09-11 burst that logged this for
/// windows 246, 247 and 808 in the same second was the session-unmapping bug
/// (see `Iterm2SessionFetch`), not a permissions problem, and the message sent
/// the reader to System Settings instead of the session map.
enum ContentSettleOutcome: Sendable, Equatable {
    /// Content settled and is non-empty.
    case stable(String)
    /// An iTerm2 window with no session id — there is nothing to target. The
    /// unmapped-window case, not a permissions problem.
    case noSessionId
    /// Every read across the settle window returned nil: the AppleScript
    /// itself failed. A revoked Automation/Accessibility grant is the usual
    /// cause.
    case unreadable
    /// The script ran fine, but the session id we hold is not in iTerm2's
    /// session tree any more — the session was recreated under us. Distinct
    /// from `.noSessionId` (we never had one) and, crucially, from `.empty`:
    /// the iTerm2 read script used to return "" for this, so a window we could
    /// not read at all was reported as a quiet agent. Self-healable.
    case sessionGone
    /// Reads succeeded; the buffer was genuinely empty the whole time. The
    /// agent really did stay quiet.
    case empty

    /// Classify the end of a settle window. Pure, so the three-way split is
    /// testable without AppleScript.
    ///
    /// `anyReadSucceeded` means at least one `readContent` returned non-nil —
    /// including a successful read of an empty buffer, which is exactly the
    /// distinction the `?? ""` collapse destroyed.
    /// `sessionGone` outranks `unreadable` when the content is empty: it is the
    /// more specific, and the actionable, diagnosis.
    static func atDeadline(finalContent: String, anyReadSucceeded: Bool,
                           sessionGone: Bool = false) -> ContentSettleOutcome {
        if !finalContent.isEmpty { return .stable(finalContent) }
        if sessionGone { return .sessionGone }
        return anyReadSucceeded ? .empty : .unreadable
    }
}

@main
struct QuipMacApp: App {
    @NSApplicationDelegateAdaptor(QuipAppDelegate.self) private var appDelegate
    @State private var windowManager = WindowManager()
    /// The main window's layout and its live sync with the real windows;
    /// app-wide so the preview stays true while that window is closed.
    @State private var layoutState = LayoutState()
    @State private var liveLayoutSync = LiveLayoutSync()
    @State private var webSocketServer = WebSocketServer()
    @State private var bonjourAdvertiser = BonjourAdvertiser()
    @State private var terminalStateDetector = TerminalStateDetector()
    @State private var claudeModeDetector = ClaudeModeDetector()
    /// Which windows are producing output, for the sidebar wand's "most active"
    /// sort. Fed by the mode poll's buffer reads — no extra AppleScript.
    @State private var outputActivity = OutputActivityTracker()
    @State private var terminalColorManager = TerminalColorManager()
    @State private var keystrokeInjector = KeystrokeInjector()
    private let imageUploadHandler = ImageUploadHandler.defaultProduction()
    /// Serial queue for off-main pasteText injection. SERIAL (not the concurrent
    /// global pool) so back-to-back presses keep their order and never race the
    /// shared NSPasteboard snapshot/restore — while still running off the main
    /// actor so the ~0.5s AppleScript doesn't block main / starve the WS keepalive.
    private static let pasteInjectQueue = DispatchQueue(label: "com.quip.mac.paste-inject", qos: .userInitiated)
    /// Gate for the 2s window poll (see `startServicesOnce`). The poll's
    /// AppleScript can outlast the timer's own period, and every script in the
    /// app now shares one serial queue, so a stacked-up poll would sit in front
    /// of the next keystroke injection. Set on main, cleared on main — but a
    /// captured local can't cross into the @Sendable global-queue closure under
    /// Swift 6, so it lives here behind a lock (same shape as
    /// `KeystrokeInjector.clipboardLock`).
    private static let pollGateLock = NSLock()
    nonisolated(unsafe) private static var windowPollInFlight = false

    /// Claim the poll slot. Returns false when a poll is still running, in
    /// which case this tick should be skipped entirely.
    private static func beginWindowPoll() -> Bool {
        pollGateLock.lock()
        defer { pollGateLock.unlock() }
        if windowPollInFlight { return false }
        windowPollInFlight = true
        return true
    }

    private static func endWindowPoll() {
        pollGateLock.lock()
        defer { pollGateLock.unlock() }
        windowPollInFlight = false
    }
    @State private var tunnel = CloudflareTunnel()
    @State private var tailscale = TailscaleService()
    @State private var pinManager = PINManager()
    @State private var connectionLog = ConnectionLog()
    @State private var promptLibrary = PromptLibrary()
    @State private var vibeCutSyncService = VibeCutSyncService()
    /// Q-87: files Claude opened (reported by `quip-claude-hook`), sent to phones.
    @State private var claudePreviewService = ClaudePreviewService()
    @State private var claudeHookSwitch = ClaudeHookSwitch()
    @State private var pushNotificationService = PushNotificationService()
    @State private var swrmProjectStore = SwrmProjectStore()
    @State private var swrmStoryCoordinator = SwrmStoryCoordinator()
    @State private var whisperService: WhisperDictationService?
    @State private var whisperStatusStore = WhisperStatusStore()
    @State private var whisperReaper: Timer?
    /// Retry bookkeeping for `setupWhisper`. It used to run exactly once at
    /// launch, so any throw — including a transient one — latched
    /// `.failed` for the whole process lifetime and every PTT press silently
    /// fell back to on-device SFSpeech until the user happened to relaunch.
    @State private var whisperRetryTimer: Timer?
    @State private var whisperAttempt: Int = 0
    @State private var whisperSetupInFlight: Bool = false
    @AppStorage("networkMode") private var networkModeRaw: String = NetworkMode.cloudflareTunnel.rawValue

    private var networkMode: NetworkMode {
        NetworkMode(rawValue: networkModeRaw) ?? .cloudflareTunnel
    }
    @State private var outputHighWaterMarks: [String: String] = [:]
    @State private var ttsGeneration: [String: Int] = [:]
    /// Windows where Claude is actively thinking (detected from terminal content)
    @State private var thinkingWindows: Set<String> = []
    // (review #1) In-flight + queued iTerm2 session resolves, keyed by windowId,
    // so concurrent taps on an unresolved window run in tap order behind ONE
    // fetch instead of racing multiple background fetchIterm2SessionIds calls.
    @State private var iterm2ResolveInFlight: Set<String> = []
    @State private var pendingIterm2Resolves: [String: [PendingResolve]] = [:]
    /// One session-map heal at a time. A stale id is discovered by whichever
    /// poll happens to touch the window, and those run every 2s across every
    /// tracked window — without this, one dead session would queue a fetch per
    /// poll per window onto the single AppleScript queue, in front of the
    /// keystrokes the user is waiting on.
    @State private var iterm2SessionHealInFlight = false
/// (#6) Per-window timestamp of the last `waiting_for_input` scrape, so
/// rapid waiting↔thinking↔waiting bursts don't AppleScript-storm. Cached
/// options/fingerprint reused inside `recentScrapeTTL`.
@State private var lastWaitingScrapeAt: [String: Date] = [:]
@State private var cachedWaitingScrape: [String: (options: [Int]?, isYesNo: Bool, fingerprint: String?, preview: String?, labels: [Int: String]?)] = [:]
private static let recentScrapeTTL: TimeInterval = 0.75
    /// First-seen-offscreen timestamp keyed by "<connId>:<windowId>". Drives
    /// the 5s grace period before emitting `qa_pair_lost { reason: "window_offscreen" }`.
    @State private var qaPairOffscreenSince: [String: Date] = [:]
    /// Per-connection throttle for the broadcast_filter log line. Logs at most
    /// once per 5s OR when the filtered window count changes — whichever
    /// comes first — so qa-mode.log doesn't flood with one-line-per-tick.
    @State private var lastQAFilterLogAt: [ObjectIdentifier: (Date, Int)] = [:]
    /// Last window the phone client selected — only this one gets TTS synthesis
    @State private var clientSelectedWindowId: String? = nil
    /// Carries the phone's selection across restarts of this app, so pushes
    /// for the selected window do not stop until the phone is opened again.
    @State private var phoneSelectionMemory = PhoneSelectionMemory()
    @State private var loggedDroppedSelection = false
    /// Windows that must see a "busy" state (Claude processing) before the next
    /// waiting_for_input can fire TTS. Set when STT is received, cleared when
    /// we see Claude actually start processing. Prevents stale-response readback.
    @State private var pendingInputForWindow: Set<String> = []
    /// Terminal content snapshot at the moment STT was sent, per window.
    /// Used to verify Claude has actually written something new before firing TTS.
    @State private var sttBaselineContent: [String: String] = [:]
    /// Throttle request_content to at most once per 5 seconds per window.
    @State private var lastContentRequestTime: [String: Date] = [:]
    /// Last Claude response marker text we spoke per window. Used to dedupe
    /// repeated triggers where the raw terminal content changed slightly
    /// (cursor, prompt line) but the actual response is the same.
    @State private var lastSpokenMarker: [String: String] = [:]
    /// Per-window TTS session id. Persists across delta chunks within a single
    /// response turn so the phone queues them instead of cancelling earlier
    /// chunks. Cleared on new user input so the next response gets a fresh id,
    /// which does interrupt any leftover audio from the prior response.
    @State private var ttsSessionIds: [String: String] = [:]
    private let kokoroTTS = KokoroTTS()
    private let permissionProbe = PermissionProbeService()
    /// Last broadcast snapshot — keeps the 5s timer from re-sending unchanged
    /// status every tick. Phone gets fresh status on every client auth anyway.
    @State private var lastPermissionsSnapshot: MacPermissionsMessage? = nil
    /// Same snapshot exposed as @Observable so MenuBarExtra + MenuBarView read
    /// the current grant state without piping it through the wire envelope.
    /// (wishlist §22 — Mac-side surface for missing perms.)
    @State private var permissionsStore = MacPermissionsStore()
    /// Window IDs already claimed by a `selectNewWindowAfterSpawn` poller.
    /// Lets concurrent spawns (e.g. three rapid duplicates) each pick a
    /// distinct new window instead of all racing to the same one
    /// (wishlist §23 race A). Pruned every poll tick to stay bounded.
    @State private var claimedSpawnedIds: Set<String> = []
    /// Dedupe table for idempotent phone-originated messages
    /// (wishlist §27). Phone-side double-tap or future
    /// retry-on-reconnect sends the same `messageId: UUID`; first
    /// arrival processes, second is silently dropped.
    private let messageDedupe = MessageDedupeTable()
    /// Last frontmost windowId we broadcast so the 400ms poller can skip
    /// no-op sends. `nil` is also a valid value (no tracked window
    /// frontmost), so a separate "have we ever sent" flag is needed —
    /// otherwise the first broadcast at launch is suppressed when the
    /// frontmost happens to be untracked. (wishlist §B16.)
    @State private var lastBroadcastFrontmostWindowId: String? = nil

    /// True while an off-main frontmost AX probe is outstanding. Suppresses
    /// the next 0.4s tick so a wedged foreign app can't let probes pile up.
    @State private var frontmostProbeInFlight = false
    @State private var hasBroadcastFrontmostOnce: Bool = false

    var body: some Scene {
        // Start services at launch whether or not a window opens (see
        // LaunchHook). Deferred a turn so the state it writes is never written
        // while SwiftUI is evaluating this body. Registered here, not in init():
        // a copy of `self` captured in init holds @State that SwiftUI never
        // installed, so every write through it is dropped — including the
        // `servicesStarted` guard and the state the service handlers update.
        let _ = QuipAppDelegate.launchHook.register {
            Task { @MainActor in startServicesOnce() }
        }
        WindowGroup {
            MainWindow()
                .environment(windowManager)
                .environment(layoutState)
                .environment(liveLayoutSync)
                .environment(webSocketServer)
                .environment(bonjourAdvertiser)
                .environment(terminalStateDetector)
                .environment(outputActivity)
                .environment(terminalColorManager)
                .environment(keystrokeInjector)
                .environment(tunnel)
                .environment(tailscale)
                .onAppear { startServicesOnce() }
                .onChange(of: networkModeRaw) { _, _ in
                    applyNetworkMode()
                    // Advertise LAN Bonjour in ALL modes now, including Tailscale.
                    // The TXT record carries this Mac's deviceID, so a phone that
                    // already knows this Mac folds the discovered LAN URL into its
                    // existing row instead of creating a second backend — no
                    // dual-socket flap. Gives the phone the LAN path pre-auth so
                    // it can reach us over LAN when the Tailscale relay is down.
                    // startAdvertising() is idempotent.
                    bonjourAdvertiser.startAdvertising()
                }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 960, height: 640)
        .commands {
            // We moved Settings off the stock `Settings {}` scene (it can't
            // resize vertically) to a regular Window. Rebind the standard
            // Settings menu item + ⌘, to open that window instead.
            CommandGroup(replacing: .appSettings) { SettingsMenuButton() }
            // Q-90: ⌘Q asks the same question as Stop Quip… in the menu bar.
            CommandGroup(replacing: .appTermination) {
                Button(ReliabilityStop.menuTitle) { ReliabilityStop.quitOrStop() }
                    .keyboardShortcut("q")
            }
        }

        MenuBarExtra("Quip",
                     systemImage: (permissionsStore.anyDenied
                                   || permissionsStore.permissionsNeedAttention)
                        ? "exclamationmark.triangle.fill"
                        : "waveform.circle.fill") {
            MenuBarView()
                .environment(windowManager)
                .environment(webSocketServer)
                .environment(bonjourAdvertiser)
                .environment(tunnel)
                .environment(tailscale)
                .environment(connectionLog)
                .environment(permissionsStore)
                .environment(pushNotificationService)
                .onAppear { startServicesOnce() }
        }
        .menuBarExtraStyle(.window)

        // A regular Window, NOT the `Settings {}` scene. The Settings scene's
        // window hard-clamps its height to the content's fitting size — no
        // amount of frame(maxHeight:.infinity) or NSWindow tweaking makes it
        // resize vertically (verified: it pins at ~548pt while the main
        // WindowGroup window resizes freely). A normal Window honors
        // .contentMinSize, so long tabs (Notifications test-push results,
        // Connection) can grow instead of overflowing off-screen. ⌘, is rebound
        // to open it via the replaced .appSettings command below.
        Window("Settings", id: quipSettingsWindowID) {
            SettingsView()
                .environment(permissionsStore)
                .environment(windowManager)
                .environment(webSocketServer)
                .environment(bonjourAdvertiser)
                .environment(tunnel)
                .environment(tailscale)
                .environment(pinManager)
                .environment(connectionLog)
                .environment(pushNotificationService)
                .environment(whisperStatusStore)
                .environment(promptLibrary)
                .environment(vibeCutSyncService)
                .environment(swrmProjectStore)
                .environment(claudeHookSwitch)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 720, height: 600)
    }

    @State private var servicesStarted = false

    /// Held for the process lifetime. Dropping it would hand the session to a
    /// second Quip while this one is still running — see SingleInstanceGuard.
    nonisolated(unsafe) private static var instanceLock: InstanceLock?

    private func startServicesOnce() {
        guard !servicesStarted else { return }
        servicesStarted = true

        // Under XCTest the app is only a TEST HOST — it must not bind the WS port,
        // spawn cloudflared, start tailers, or register login items. Starting the
        // real stack hung every suite run: cloudflared dies instantly in CI, its
        // 3s auto-restart loop spins on the main path, and the test runner times
        // out "before establishing connection" (1058 restart lines in one 30-min
        // cancelled job). Unit tests build their own objects; they need none of this.
        if SingleInstanceGuard.isRunningTests { return }

        // Q-90: a copy the owner opened has already handed its launch to
        // launchd in QuipAppDelegate.applicationWillFinishLaunching.

        // Refuse to be the second Quip. The login item and CrashRecoveryAgent's
        // LaunchAgent both start us at login and neither knows about the other,
        // so without this the user gets two menu-bar icons and two servers
        // fighting over port 8765. Runs before the server binds.
        if !SingleInstanceGuard.isRunningTests {
            switch SingleInstanceGuard.claim(at: SingleInstanceGuard.defaultLockURL) {
            case .acquired(let lock):
                Self.instanceLock = lock
                // Q-90: the watchdog's heartbeat, and no App Nap.
                QuipHeartbeat.shared.start()
                ReliabilityCrashLoopNotice.showIfPending()
            case .alreadyRunning:
                QuipLog.write(severity: .info, subsystem: "launch",
                              message: "another Quip already owns this login session — quitting this copy",
                              to: LogPaths.webSocketPath)
                // Hand the user to the Quip that won, then exit 0. The zero
                // matters: the LaunchAgent's KeepAlive is SuccessfulExit=false,
                // so a clean exit is what stops launchd relaunching us forever.
                NSApp.terminate(nil)
                return
            case .unavailable(let reason):
                // Fail open — a duplicate instance beats not launching at all.
                QuipLog.write(severity: .warn, subsystem: "launch",
                              message: "single-instance lock unavailable (\(reason)); starting anyway",
                              to: LogPaths.webSocketPath)
            }
        }

        // One-time migration from legacy localOnlyMode bool to networkMode enum.
        // `migrateNetworkModeIfNeeded` writes directly to UserDefaults; @AppStorage
        // reads that value fresh on the next access. We intentionally do NOT
        // re-assign through `networkModeRaw` — that would risk firing the
        // `.onChange(of: networkModeRaw)` handler and double-calling
        // `applyNetworkMode()`. The explicit call below is the single source
        // of truth for initial-mode startup.
        _ = migrateNetworkModeIfNeeded()

        webSocketServer.pinManager = pinManager
        webSocketServer.connectionLog = connectionLog
        // Secure default: unset toggle -> require PIN (resolveRequirePIN). The old
        // bool(forKey:) read treated "never touched Settings" as an opt-out.
        let requirePIN = WebSocketServer.resolveRequirePIN(
            stored: UserDefaults.standard.object(forKey: "requirePINForLocal") as? Bool)
        webSocketServer.requireAuth = requirePIN

        // swrm board integration: route every tailer's events through the
        // coordinator, which applies the "story started" trigger and fans out
        // the phone card (US-004) + APNs push (US-005) + terminal inject (US-007).
        // Tailers start live on add (US-002); start-at-launch for persisted
        // roots + first-launch cursor seed is US-008.
        swrmStoryCoordinator.webSocketServer = webSocketServer
        swrmStoryCoordinator.pushNotificationService = pushNotificationService
        swrmStoryCoordinator.windowManager = windowManager
        swrmStoryCoordinator.keystrokeInjector = keystrokeInjector
        swrmProjectStore.onTailerEvents = { [swrmStoryCoordinator] tailer, events in
            swrmStoryCoordinator.handle(tailer: tailer, events: events)
        }
        // US-008: start a tailer for every persisted root now (US-002 only
        // starts them live on add). Each fresh root seeds its cursor to the end
        // of its current log inside start(), so configuring a project doesn't
        // replay historical moves as a card/push/inject storm.
        swrmProjectStore.startAll()
        // Stop every tailer on quit so the fs-watch fds + poll timers release
        // cleanly. willTerminateNotification posts on NotificationCenter.default
        // (unlike the NSWorkspace notifications used elsewhere in this method).
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                swrmProjectStore.stopAll()
            }
        }
        // Q-90: the phone hears a Reliability settings change at once.
        NotificationCenter.default.addObserver(
            forName: .quipReliabilityChanged, object: nil, queue: .main
        ) { [self] _ in
            MainActor.assumeIsolated { broadcastReliabilityStatus() }
        }
        // Q-90: Stop Quip… tells the phones before Quip goes, so they say
        // "stopped" rather than "restarting".
        NotificationCenter.default.addObserver(
            forName: .quipStopping, object: nil, queue: .main
        ) { [self] _ in
            MainActor.assumeIsolated {
                let a = ReliabilityPrefs.agents()
                webSocketServer.broadcast(ReliabilityStatusMessage(
                    watching: false, afterQuit: a.keepAliveAlways, watchdog: a.watchdog, stopped: true))
            }
        }

        // CRITICAL: register the message + auth callbacks BEFORE
        // start(). On a no-PIN-required Mac the listener becomes ready
        // and incoming connections immediately auto-authenticate via
        // the no-PIN path in WebSocketServer. That path fires
        // onClientAuthenticated?(); if we set the callback AFTER
        // start() then a phone reconnecting in the millisecond window
        // gets ignored and never receives the welcome broadcasts
        // (layout / permissions / prompt_library). Symptom on the
        // user side: phone shows "0 on Mac" / "Waiting for Mac…"
        // after a Mac restart.
        webSocketServer.onMessageReceived = { [self] data in
            DispatchQueue.main.async {
                self.handleIncomingMessage(data)
            }
        }

        webSocketServer.onMessageWithConnection = { [self] data, connection in
            // A frame with no readable `type` is a genuinely malformed message
            // (truncated, wrong encoding, schema drift) — not an ordinary
            // "message we don't handle", which is what `default: break` below
            // is for. It is REPORTED upstream, once per connection, by the §B17
            // sink in WebSocketServer.receiveMessage; logging it again here
            // would fire for every malformed frame (600/min at the per-client
            // rate limit) and undo that deliberate suppression.
            guard let type = MessageCoder.messageType(from: data) else { return }
            switch type {
            // Phone asked to pin or unpin. The Mac owns the pin set — it is
            // what orders the list both peers see — so the phone asks and the
            // next broadcast carries the order this produced.
            case "set_pin":
                if let msg = MessageCoder.decode(SetPinMessage.self, from: data) {
                    DispatchQueue.main.async {
                        if self.windowManager.isPinned(msg.windowId) != msg.pinned {
                            self.windowManager.togglePin(msg.windowId)
                        }
                        self.broadcastLayout()
                    }
                }
            // Phone chose a color for a window (or cleared its choice). The
            // Mac owns colors for the same reason it owns pins.
            case "set_color":
                if let msg = MessageCoder.decode(SetColorMessage.self, from: data) {
                    DispatchQueue.main.async {
                        self.windowManager.setColor(msg.windowId, hex: msg.color)
                        self.broadcastLayout()
                    }
                }
            case "set_qa_pair":
                if let msg = MessageCoder.decode(SetQAPairMessage.self, from: data) {
                    DispatchQueue.main.async {
                        self.applySetQAPair(msg, connection: connection)
                    }
                }
            case "clear_qa_pair":
                DispatchQueue.main.async {
                    self.applyClearQAPair(connection: connection)
                }
            // Handled HERE, where the originating connection is known, because
            // the reply must go back to that one connection only. It used to
            // live in `handleIncomingMessage` and `broadcast` the snapshot, so
            // every connected phone received whichever device had just
            // authenticated — and lost its own settings to it (US-014).
            case "preferences_request":
                if let msg = MessageCoder.decode(PreferenceRequestMessage.self, from: data) {
                    DispatchQueue.main.async {
                        self.applyPreferencesRequest(msg, connection: connection)
                    }
                }
            // Q-85: the phone's Prompts hub asks whether VibeCut changed since
            // the last sync. Per connection: only the asker wants the answer.
            case "vibecut_status_request":
                DispatchQueue.main.async {
                    Task { @MainActor in
                        let answered = await self.vibeCutSyncService.probeFreshness()
                        self.webSocketServer.sendToClient(
                            self.vibeCutSyncService.statusMessage(freshness: answered),
                            connection: connection)
                    }
                }
            // Q-87: the full image goes to the phone that asked, not everyone.
            // (Tunnel clients never reach here: WebSocketServer refuses the type.)
            case "claude_preview_request":
                if let msg = MessageCoder.decode(ClaudePreviewRequestMessage.self, from: data) {
                    DispatchQueue.main.async {
                        self.sendClaudePreviewImage(id: msg.id, connection: connection)
                    }
                }
            default:
                break
            }
        }

        webSocketServer.localOnlyPromptIDs = { [self] in
            PromptPrivacy.localOnlyIDs(promptLibrary.entries)
        }

        webSocketServer.onClientAuthenticated = { [self] in
            DispatchQueue.main.async {
                self.broadcastLayout()
                self.broadcastPermissions(force: true)
                // Q-86: name this build to the phone. No per-phone data, so
                // a broadcast is fine; the other phones already have it.
                self.webSocketServer.broadcast(MacBuildMessage(
                    stamp: BuildInfo.current, deviceID: WebSocketServer.deviceID()))
                self.broadcastWhisperStatus()
                self.broadcastReliabilityStatus()
                self.broadcastClaudePreviews()
                // Push the prompt-library catalog so a fresh phone sees
                // the user's saved prompts without waiting for the next
                // file-system change. (wishlist §57)
                let entries = self.promptLibrary.entries
                NSLog("[QuipMacApp] onClientAuthenticated -> broadcasting prompt_library: %d prompts", entries.count)
                self.webSocketServer.broadcastPromptLibrary(entries)
                // (wishlist §B16.) Send the current frontmost so a
                // freshly-authenticated phone with "Auto" enabled
                // doesn't wait up to 400ms for the timer to catch up.
                // Force re-send by clearing the dedupe sentinel.
                self.hasBroadcastFrontmostOnce = false
                self.broadcastFrontmostIfChanged()
            }
        }

        webSocketServer.start()

        // Q-87: files Claude opens on the Mac, reported by the Claude Code hook
        // the Settings switch installs. Reports wait in the inbox until read.
        claudePreviewService.windowsProvider = { [windowManager] in windowManager.windows }
        claudePreviewService.onChange = { [self] in broadcastClaudePreviews() }
        claudeHookSwitch.onChange = { [self] in broadcastClaudePreviews() }
        claudePreviewService.start()
        claudeHookSwitch.applyDefault()

        // Prompt library — watch ~/Library/Application Support/Quip/prompts/
        // and broadcast catalog changes to every authenticated client.
        // Phone uses the catalog to render a "Prompts" sheet; tap fires
        // paste_prompt back, the Mac then sendText's the body into the
        // currently-targeted iTerm window. (wishlist §57)
        promptLibrary.onChange = { [self] entries in
            self.webSocketServer.broadcastPromptLibrary(entries)
        }
        promptLibrary.start()

        // Apply current network mode (starts tunnel or Tailscale as needed).
        applyNetworkMode()

        // Small delay to let WebSocket listener reach .ready before advertising.
        // Advertise in ALL modes, including Tailscale: the TXT record carries this
        // Mac's deviceID, so a phone that already knows this Mac folds the LAN URL
        // into its existing row rather than spawning a second backend (no
        // dual-socket flap). This hands the phone the LAN path pre-auth, so it can
        // reach us over LAN even when the Tailscale relay can't complete auth.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            bonjourAdvertiser.startAdvertising()
        }

        // Re-detect Tailscale whenever another app activates — cheap way to
        // pick up the case where the user opened the Tailscale app while Quip
        // was already running and hadn't yet logged in.
        // NOTE: NSWorkspace notifications post through its OWN notification
        // center, NOT `NotificationCenter.default`. Registering on `.default`
        // would silently no-op.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                if networkMode == .tailscale {
                    tailscale.refresh()
                }
                // (wishlist §B16.) Frontmost-app change → broadcast the
                // matching ManagedWindow.id so phones with the "Auto"
                // pref enabled retarget without a manual tap. Within-app
                // window switches (e.g. iTerm A → iTerm B) don't fire
                // this notification — the 400ms timer below covers those.
                self.broadcastFrontmostIfChanged()
            }
        }

        // (wishlist §B16.) Within-app window-switch poller. NSWorkspace's
        // didActivateApplicationNotification only fires on cross-app
        // changes; cycling between two iTerm windows or two Claude
        // Desktop windows would otherwise leave the phone targeting the
        // last-broadcast window. 400ms is fast enough to feel
        // instantaneous and the diff check inside
        // `broadcastFrontmostIfChanged` keeps the wire silent during
        // steady state. .common mode so it keeps firing while a menu /
        // popover (MenuBarExtra) is being tracked.
        let frontmostTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { _ in
            DispatchQueue.main.async {
                self.broadcastFrontmostIfChanged()
            }
        }
        RunLoop.main.add(frontmostTimer, forMode: .common)

        Task { await setupWhisper() }

        // Q-21. The detector infers "waiting for input" from CPU alone, and an
        // agent blocked on an LLM stream burns ~0% CPU, so it cannot tell a
        // prompt from a turn in progress. Before it raises the badge it reads
        // the pane twice and requires that nothing moved; this is what gives it
        // something to read. Runs on main — `windowManager` is MainActor — and
        // returns a closure that owns its metadata by value so the detector can
        // run it off main without touching the window list.
        terminalStateDetector.makePaneReader = { [self] windowId in
            guard let window = windowManager.windows.first(where: { $0.id == windowId }) else {
                return nil
            }
            let termApp = terminalAppForWindow(window)
            let windowNumber = window.windowNumber
            let sessionId = window.iterm2SessionId
            let injector = keystrokeInjector
            return {
                injector.readContent(
                    terminalApp: termApp,
                    cgWindowNumber: windowNumber,
                    iterm2SessionId: sessionId)
            }
        }

        terminalStateDetector.onStateTransition = { [self] windowId, oldState, newState in
            appendPushDiagnostic("state \(oldState.rawValue)→\(newState.rawValue) for \(windowId) (selected=\(clientSelectedWindowId ?? "nil"))")
            webSocketServer.broadcast(StateChangeMessage(windowId: windowId, state: newState.rawValue))

            // Clear the pending-input flag as soon as we see Claude actually become busy.
            if newState == .neutral && pendingInputForWindow.contains(windowId) {
                pendingInputForWindow.remove(windowId)
                KokoroTTSDebug.log("pendingInput cleared for \(windowId) — Claude is processing")
            }
            // Q-56 — a queued push for this window is dropped (a blip, not a
            // prompt); a pushed prompt starts its worked-for clock.
            if oldState == .waitingForInput, newState != .waitingForInput {
                pushNotificationService.windowLeftWaiting(windowId)
            }

            if newState == .waitingForInput {
                thinkingWindows.remove(windowId)

                // Diagnostic so we can see what's blocking pushes when
                // the phone says "I didn't get a notification." Three
                // common cases: (a) no window selected, (b) a different
                // window is selected, (c) no registered devices yet.
                let diag = "waiting_for_input for \(windowId) — clientSelectedWindowId=\(clientSelectedWindowId ?? "nil"), devices=\(pushNotificationService.devices.count)"
                NSLog("[Quip] %@", diag)
                appendPushDiagnostic(diag)

                // (wishlist §15.) Always fire — per-device "selected only
                // vs all windows" filter now lives inside
                // notifyWaitingForInput so two phones attached to the
                // same Mac can have different policies. Safe to call when
                // no devices are registered; it's a no-op in that case.
                let window = windowManager.windows.first(where: { $0.id == windowId })
                let windowName = window?.name ?? "Terminal"
                // subtitle = directory basename (e.g. "Quip", "credit-unions")
                // via fetchSubtitles/applySubtitles. That's the project.
                let project = window?.subtitle
                // Q-60: the alert's subtitle names who is asking.
                let agentName = PushNotificationService.agentName(for: terminalStateDetector.windowCLIKind[windowId])

                // (§3.2) When a push could actually fire, scrape the prompt so
                // the notification can show the right one-tap answer actions
                // and carry a fingerprint for Mac re-validation. AppleScript
                // read is backgrounded so we don't jank the main thread on a
                // state transition; we hop back to main to fire the push.
                if !pushNotificationService.devices.isEmpty,
                   let window, window.isTerminal {
                    // (#6) Debounce: if we scraped this window within
                    // `recentScrapeTTL`, reuse the cached options/fingerprint
                    // instead of running another AppleScript. Avoids storming
                    // during rapid waiting↔thinking oscillations.
                    let now = Date()
                    if let last = lastWaitingScrapeAt[windowId],
                       now.timeIntervalSince(last) < Self.recentScrapeTTL,
                       let cached = cachedWaitingScrape[windowId] {
                        pushNotificationService.notifyWaitingForInput(
                            windowId: windowId, windowName: windowName, projectName: project,
                            attentionCount: 1, selectedWindowId: clientSelectedWindowId,
                            options: cached.options, isYesNo: cached.isYesNo,
                            promptFingerprint: cached.fingerprint, promptPreview: cached.preview,
                            optionLabels: cached.labels, agentName: agentName
                        )
                    } else {
                        let wn = window.windowNumber
                        let termApp = terminalAppForWindow(window)
                        let sessionId = window.iterm2SessionId
                        DispatchQueue.global(qos: .userInitiated).async { [keystrokeInjector, pushNotificationService] in
                            let content = keystrokeInjector.readContent(
                                terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: sessionId
                            ) ?? ""
                            // Same rule as the phone's chips: never offer the
                            // widget's free-text row as a notification action.
                            let options = NumberedPromptDetector.answerableOptions(in: content)
                            let isYesNo = NumberedPromptDetector.detectYesNo(in: content)
                            let fingerprint = NumberedPromptDetector.fingerprint(in: content)
                            // Q-56 — the question line, shown only to phones
                            // that opted into prompt text.
                            let preview = PromptPreview.line(in: content).map(SecretRedactor.redact)
                            // Q-57 — what each numbered button means. Both
                            // lines leave the Mac through APNs, so they pass
                            // the same redaction as terminal content.
                            let labels = NumberedPromptDetector.optionLabels(in: content)?
                                .mapValues(SecretRedactor.redact)
                            DispatchQueue.main.async {
                                self.lastWaitingScrapeAt[windowId] = Date()
                                self.cachedWaitingScrape[windowId] = (options, isYesNo, fingerprint, preview, labels)
                                pushNotificationService.notifyWaitingForInput(
                                    windowId: windowId, windowName: windowName, projectName: project,
                                    attentionCount: 1, selectedWindowId: clientSelectedWindowId,
                                    options: options, isYesNo: isYesNo, promptFingerprint: fingerprint,
                                    promptPreview: preview, optionLabels: labels, agentName: agentName
                                )
                            }
                        }
                    }
                } else {
                    pushNotificationService.notifyWaitingForInput(
                        windowId: windowId,
                        windowName: windowName,
                        projectName: project,
                        attentionCount: 1,
                        selectedWindowId: clientSelectedWindowId,
                        agentName: agentName
                    )
                }

                if pendingInputForWindow.contains(windowId) {
                    KokoroTTSDebug.log("TTS suppressed: \(windowId) still pending input response")
                    return
                }
                triggerTTSFor(windowId: windowId)
            }
        }

        terminalStateDetector.startMonitoring()
        // Mode detector needs to re-broadcast whenever a window flips mode so
        // iOS clients see plan/autoAccept toggles land within one poll cycle.
        claudeModeDetector.onModeChange = { [self] _, _, _ in
            broadcastLayout()
        }
        claudeModeDetector.onContentRead = { [outputActivity] windowId, content in
            outputActivity.record(windowId: windowId, content: content)
        }
        claudeModeDetector.startMonitoring(keystrokeInjector: keystrokeInjector)
        windowManager.refreshDisplays()
        windowManager.refreshWindowList()
        liveLayoutSync.attach(windowManager: windowManager, layoutState: layoutState)
        syncTrackedWindows()
        // One-time Accessibility prompt at launch. Without this, the phone's
        // arrange button used to fire the dialog on every tap — Spammed until
        // the user granted or manually denied in System Settings.
        windowManager.promptForAccessibilityIfNeeded()

        // No Kokoro pre-warm here: the daemon holds ~400 MB, and most sessions
        // have no phone with TTS on. It's pre-warmed from `preferences_snapshot`
        // when a phone reports TTS enabled, and stops itself after going idle.

        var subtitleCounter = 0
        // The AppleScript fetches below can block for 1-3 seconds — longer than
        // this timer's own 2s period. They used to pile onto the *concurrent*
        // global pool, so a slow tick got a second (and third) fetch compiling
        // AppleScript alongside it. Every script in the app now shares one
        // serial queue (AppleScriptRunner), which makes that safe but not free:
        // a backlog of polls would sit in front of the next keystroke
        // injection. Skip a tick outright while the previous one is still in
        // flight — the in-flight pass broadcasts when it lands.
        Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            // Timer fires on the main runloop (we scheduled it from main), so
            // assumeIsolated is sound. Swift 6 types the closure as @Sendable
            // and won't let us touch MainActor state without an explicit hop.
            MainActor.assumeIsolated {
                guard Self.beginWindowPoll() else { return }
                // Read on main so we can use @MainActor state; the expensive
                // AppleScript/CG calls run off-main below. subtitleCounter
                // stays on main so it isn't shared into the @Sendable global
                // queue closure.
                let forceSessionFetch = windowManager.needsIterm2SessionIdRefresh
                subtitleCounter += 1
                let needSubtitles = subtitleCounter >= 5
                if needSubtitles { subtitleCounter = 0 }
                DispatchQueue.global(qos: .utility).async {
                    let snapshot = WindowManager.fetchWindowList()
                    let subtitles = needSubtitles ? WindowManager.fetchSubtitles() : nil
                    // Fetch session IDs on the subtitle cycle OR whenever the
                    // Mac side has any iTerm2 window still missing a UUID.
                    // Without the latter, a new window can route keystrokes to
                    // the wrong pane for up to the full 10s subtitle-cycle gap.
                    let shouldFetchSessions = subtitles != nil || forceSessionFetch
                    let fetch = shouldFetchSessions ? WindowManager.fetchIterm2SessionIds() : nil
                    DispatchQueue.main.async {
                        Self.endWindowPoll()
                        windowManager.applyWindowSnapshot(snapshot)
                        if let subtitles { windowManager.applySubtitles(subtitles) }
                        if let fetch { windowManager.applyIterm2SessionFetch(fetch) }
                        // After session IDs are matched, re-enable anything the
                        // user attached in a prior run so the window is in the
                        // picker again without a round-trip.
                        windowManager.enableAttachedWindows()
                        self.syncTrackedWindows()
                        validateQAPairs()
                        broadcastLayout()
                        claudePreviewService.refreshDesktopWindows(windowManager.windows)
                    }
                }
            }
        }

        // Re-probe TCC perms every 5s and only broadcast when the snapshot
        // actually changes — keeps the wire quiet during steady state but the
        // phone gets a near-real-time green/red flip when the user grants or
        // revokes a permission. Auth-time broadcast (force=true) covers the
        // first-connection case.
        let permsTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in
            DispatchQueue.main.async {
                self.broadcastPermissions(force: false)
            }
        }
        // .common mode so the timer keeps firing while the user is tracking
        // a menu/popover (MenuBarExtra). Default mode would pause it.
        RunLoop.main.add(permsTimer, forMode: .common)

        // Re-probe immediately on wake from sleep. macOS frequently revokes
        // TCC grants across sleep/wake and beta-update cycles; the 5s timer
        // would catch it eventually but the wake notification gives a hard
        // edge so the menubar warning glyph + phone red-dot flip the moment
        // the user comes back. (wishlist §22 — startup self-test for perms.)
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                self.broadcastPermissions(force: false)
            }
        }

        // Initial broadcast so the snapshot exists before the first phone
        // client authenticates — keeps the timer's "skip on equality" path
        // from suppressing the very first send.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            self.broadcastPermissions(force: true) {
            // Rebuild-aware re-grant nudge (US-002, GH #33). Every `QuipMac/`
            // rebuild bumps the binary's cdhash, and macOS TCC revokes
            // Accessibility / Screen Recording / Automation on the change even
            // with our stable signing — so a fresh install frequently lands with
            // a grant silently denied. The OLD code reacted by FORCE-OPENING the
            // Screen Recording pane on EVERY launch a probe came back false,
            // including steady-state launches that merely lost a grant to a
            // beta-OS hiccup — yanking the user into System Settings unbidden.
            // Instead: only when we can tell we were just rebuilt (cdhash changed
            // since last launch) AND a permission actually preflights false, raise
            // the quiet `permissionsNeedAttention` signal that lights the menubar
            // glyph + 'Fix Permissions…' (US-003). We NEVER open a pane on launch
            // — the user re-grants on their own terms. This runs in the
            // `then:` callback, i.e. after the off-main probe has landed and
            // `permissionsStore` holds the fresh snapshot.
            // `didCodeIdentityChangeSinceLastLaunch` has a store side effect, so
            // call it exactly once per launch.
            if CodeIdentity.didCodeIdentityChangeSinceLastLaunch(),
               self.permissionsStore.deniedCount > 0 {
                self.permissionsStore.permissionsNeedAttention = true
            }
            }
        }
    }

    /// Probe + broadcast permissions. `force` skips the equality check (used at
    /// client-auth time so a freshly-connected phone always gets the current state).
    ///
    /// The probe runs off main — `AEDeterminePermissionToAutomateTarget` blocks
    /// on an Apple Events round-trip to iTerm2 and tccd, and froze the UI for
    /// 6.3 seconds when it ran inline here (`Quip_2026-07-30-091540.hang`).
    /// `then` runs on main after the snapshot has been applied, for callers
    /// that used to rely on the probe having completed synchronously.
    @MainActor
    private func broadcastPermissions(force: Bool, then: (@MainActor () -> Void)? = nil) {
        permissionProbe.refresh { snapshot in
            applyPermissionsSnapshot(snapshot, force: force)
            then?()
        }
    }

    @MainActor
    private func applyPermissionsSnapshot(_ snapshot: MacPermissionsMessage, force: Bool) {
        // Keep the quiet attention signal (US-002) truthful as grants change
        // mid-session, WITHOUT ever opening a pane: a grant dropped (denied count
        // rose vs the last snapshot) lights it; everything re-granted clears it so
        // the menubar glyph can't get stuck. A constant denial leaves it as-is —
        // a steady-state launch with an already-missing grant but an unchanged
        // cdhash stays silent (the launch path gates the first raise on a rebuild;
        // `lastPermissionsSnapshot` is nil on that first force:true probe, so the
        // rise check below is skipped for the baseline).
        if snapshot.deniedCount == 0 {
            permissionsStore.permissionsNeedAttention = false
        } else if let previous = lastPermissionsSnapshot,
                  snapshot.deniedCount > previous.deniedCount {
            permissionsStore.permissionsNeedAttention = true
        }
        permissionsStore.snapshot = snapshot
        if !force, snapshot == lastPermissionsSnapshot { return }
        lastPermissionsSnapshot = snapshot
        webSocketServer.broadcast(snapshot)
    }

    /// Q-87: the list of files Claude opened, plus the switch state, to every
    /// phone. Tunnel clients get an empty list with state "remote": the files
    /// stay on the owner's own network.
    @MainActor
    private func broadcastClaudePreviews() {
        webSocketServer.broadcast(
            ClaudePreviewsMessage(state: claudeHookSwitch.wireValue, items: claudePreviewService.items),
            tunnelVersion: ClaudePreviewsMessage(state: "remote", items: []))
    }

    @MainActor
    private func sendClaudePreviewImage(id: String, connection: NWConnection) {
        guard !webSocketServer.isTunnelClient(connection) else { return }
        let path = claudePreviewService.path(for: id)
        Task {
            let message = await Task.detached {
                guard let path else {
                    return ClaudePreviewImageMessage(id: id, format: "jpeg", data: "", pixelWidth: 0, pixelHeight: 0,
                                                     error: "This preview is no longer on the Mac")
                }
                return ClaudePreviewImages.fullImage(path: path, id: id)
            }.value
            webSocketServer.sendToClient(message, connection: connection)
        }
    }

    /// Open the right `x-apple.systempreferences:` URL for the requested pane.
    /// Triggered by the phone tapping a red ❌ row in its perm strip.
    @MainActor
    private func openSettingsPane(_ pane: MacSettingsPane) {
        guard let url = pane.systemSettingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    /// Switch between Cloudflare tunnel, Tailscale, and local-only based on
    /// the current `networkMode`. Safe to call repeatedly — each branch is
    /// idempotent on its own dependencies.
    @MainActor
    private func applyNetworkMode() {
        let requirePIN = WebSocketServer.resolveRequirePIN(
            stored: UserDefaults.standard.object(forKey: "requirePINForLocal") as? Bool)
        webSocketServer.requireAuth = requirePIN

        switch networkMode {
        case .cloudflareTunnel:
            tailscale.stop()
            tunnel.webSocketServer = webSocketServer
            tunnel.start()
        case .tailscale:
            tunnel.stop()
            tailscale.refresh()
        case .localOnly:
            tunnel.stop()
            tailscale.stop()
        }
    }

    /// Poll terminal content until it differs meaningfully from the STT baseline,
    /// indicating Claude has written a response. Fires TTS when detected, or times out.
    @MainActor
    private func schedulePendingInputResponseCheck(windowId: String, attempt: Int) {
        // Poll every 0.2s, give up after 300 attempts (60 seconds total)
        let maxAttempts = 300
        guard attempt < maxAttempts else {
            KokoroTTSDebug.log("pendingInput response check timed out for \(windowId)")
            pendingInputForWindow.remove(windowId)
            sttBaselineContent.removeValue(forKey: windowId)
            return
        }
        guard pendingInputForWindow.contains(windowId) else {
            // Flag was cleared by another path (state transition saw Claude go busy)
            return
        }

        // Grab what we need from main-actor state, then do the heavy
        // readContent call on a background thread so main stays responsive.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            guard pendingInputForWindow.contains(windowId) else { return }
            guard let window = windowManager.windows.first(where: { $0.id == windowId }) else {
                schedulePendingInputResponseCheck(windowId: windowId, attempt: attempt + 1)
                return
            }
            let termApp = terminalAppForWindow(window)
            let wn = window.windowNumber
            let baseline = sttBaselineContent[windowId] ?? ""

            DispatchQueue.global(qos: .userInitiated).async { [keystrokeInjector] in
                let current = keystrokeInjector.readContent(terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId) ?? ""
                let baselineLast = self.lastResponseMarkerText(in: baseline)
                let currentLast = self.lastResponseMarkerText(in: current)

                DispatchQueue.main.async { [self] in
                    guard pendingInputForWindow.contains(windowId) else { return }
                    let currentState = terminalStateDetector.windowStates[windowId] ?? .neutral

                    if attempt % 4 == 0 {
                        KokoroTTSDebug.log("poll[\(attempt)] \(windowId): lastMarker changed=\(baselineLast != currentLast), state=\(currentState.rawValue), content=\(current.count) bytes")
                    }

                    if baselineLast != currentLast && !currentLast.isEmpty && currentState == .waitingForInput {
                        KokoroTTSDebug.log("pendingInput: detected new response for \(windowId), firing TTS")
                        pendingInputForWindow.remove(windowId)
                        sttBaselineContent.removeValue(forKey: windowId)
                        triggerTTSFor(windowId: windowId, skipStableWait: true)
                    } else {
                        schedulePendingInputResponseCheck(windowId: windowId, attempt: attempt + 1)
                    }
                }
            }
        }
    }

    /// One phrase naming why a `ContentRead` produced nothing, for log lines
    /// that need to say which of the two failures happened. `.ok` never reaches
    /// here; it is spelled out rather than crashed on so a logger can't take a
    /// caller down.
    private nonisolated static func readFailureReason(_ read: KeystrokeInjector.ContentRead) -> String {
        switch read {
        case .ok: return "the read actually succeeded"
        case .failed: return "the content read failed (suspect a revoked Automation/Accessibility grant)"
        case .sessionGone: return "the iTerm2 session id is not in iTerm's session tree (stale session map, NOT permissions)"
        case .appNotRunning: return "the terminal app is not running, so there was nothing to read (NOT permissions)"
        }
    }

    /// Return the text of the LAST Claude Code response marker (⏺ prose line),
    /// or empty string if none found. Used to detect when a new response has been added.
    private nonisolated func lastResponseMarkerText(in text: String) -> String {
        var lastText = ""
        for line in text.split(separator: "\n") {
            let stripped = line.trimmingCharacters(in: .whitespaces)
            guard stripped.hasPrefix("⏺") else { continue }
            let rest = String(stripped.dropFirst()).trimmingCharacters(in: .whitespaces)
            if rest.range(of: #"^[A-Z][A-Za-z]*\("#, options: .regularExpression) != nil { continue }
            lastText = rest
        }
        return lastText
    }

    /// Read terminal content for the given window, compute delta, synthesize TTS audio,
    /// and stream chunks to connected clients. Called from state transitions and from
    /// the pendingInput polling path.
    /// `skipStableWait` bypasses the content-stability poll — use when caller has already
    /// verified the response is present (e.g. the pending-input polling path).
    @MainActor
    private func triggerTTSFor(windowId: String, skipStableWait: Bool = false) {
        guard let window = windowManager.windows.first(where: { $0.id == windowId }) else {
            // Usually benign — the window closed between the state transition
            // and this call. But it also fires when the snapshot is merely
            // stale, and then a response that should have been spoken is lost
            // for good with nothing recorded. Cheap to say, and it is the line
            // that distinguishes "you closed it" from "we lost track of it".
            KokoroTTSDebug.log("TTS DROPPED for \(windowId): window id no longer in the snapshot "
                               + "(closed, or the snapshot has not caught up yet)")
            return
        }
        let termApp = terminalAppForWindow(window)
        let wn = window.windowNumber
        let name = window.name

        let processContent: @Sendable (String) -> Void = { content in
            DispatchQueue.main.async { [self] in
                doTriggerTTSBody(windowId: windowId, name: name, content: content)
            }
        }
        // Hops to the main actor, so the background read path never touches
        // @State directly.
        let healSessionMap: @Sendable () -> Void = {
            Task { @MainActor [self] in
                healIterm2SessionMap(triggeredBy: windowId)
            }
        }

        if skipStableWait {
            let sessionId = window.iterm2SessionId
            DispatchQueue.global(qos: .userInitiated).async { [keystrokeInjector] in
                let value = keystrokeInjector.readContentDetailed(terminalApp: termApp,
                                                                  cgWindowNumber: wn,
                                                                  iterm2SessionId: sessionId)
                guard case .ok(let content) = value, !content.isEmpty else {
                    // Was a silent return. Same four-way split as the settle
                    // path, so this shortcut cannot hide a broken read either.
                    let why: String
                    switch value {
                    case .sessionGone:
                        why = sessionId == nil
                            ? "no iTerm2 session id for this window (stale session map, NOT permissions)"
                            : "the iTerm2 session id no longer resolves — the session was recreated "
                              + "(stale session map, NOT permissions)"
                    case .failed:
                        why = "the content read failed"
                    case .appNotRunning:
                        why = "the terminal app is not running, so there was nothing to read"
                    case .ok:
                        why = "reads succeeded but the buffer was empty"
                    }
                    KokoroTTSDebug.log("TTS DROPPED for \(windowId) on the skip-stable-wait path: \(why).")
                    if case .sessionGone = value, sessionId != nil { healSessionMap() }
                    return
                }
                processContent(content)
            }
            return
        }

        waitForStableContent(termApp: termApp, windowNumber: wn, iterm2SessionId: window.iterm2SessionId) { outcome in
            switch outcome {
            case .stable(let content):
                DispatchQueue.main.async { [self] in
                    doTriggerTTSBody(windowId: windowId, name: name, content: content)
                }
            case .noSessionId:
                // The window is tracked but unmapped. Points at the session map,
                // NOT at permissions — the distinction this message used to get
                // wrong, and the one that cost a session of debugging.
                KokoroTTSDebug.log(
                    "TTS DROPPED for \(windowId): no iTerm2 session id for this window, so there "
                    + "was nothing to read. The session map is stale or was cleared — see "
                    + "injection.log for sends failing the same way. This is NOT a permissions problem."
                )
            case .sessionGone:
                // The id we hold is not in iTerm2's session tree any more. Before
                // the sentinel this arrived as `.empty` and was reported as a
                // quiet agent — the same misdiagnosis, pointed the other way.
                KokoroTTSDebug.log(
                    "TTS DROPPED for \(windowId): the iTerm2 session id no longer resolves — the "
                    + "session was recreated under us, so there was nothing to read. Refreshing the "
                    + "session map; see injection.log for sends failing the same way. This is NOT a "
                    + "permissions problem."
                )
                DispatchQueue.main.async { [self] in
                    healIterm2SessionMap(triggeredBy: windowId)
                }
            case .unreadable:
                KokoroTTSDebug.log(
                    "TTS DROPPED for \(windowId): every content read across the settle window "
                    + "failed — we could not look, as distinct from the agent staying quiet. "
                    + "Suspect a revoked Automation/Accessibility grant or a closed window."
                )
            case .empty:
                // Reads worked and the buffer really was empty. Benign, and
                // deliberately logged at all so the file distinguishes a quiet
                // agent from a broken read rather than leaving both as silence.
                KokoroTTSDebug.log(
                    "TTS skipped for \(windowId): reads succeeded but the buffer stayed empty — "
                    + "the agent had nothing to say."
                )
            }
        }
    }

    @MainActor
    private func doTriggerTTSBody(windowId: String, name: String, content: String) {
            let delta = computeDelta(windowId: windowId, newContent: content)
            outputHighWaterMarks[windowId] = content
            guard !delta.isEmpty else { return }

            // Dedupe: if the last ⏺ response marker in the content matches
            // what we already spoke for this window, skip. Catches the case
            // where cursor/prompt changes cause a non-empty delta but the
            // actual Claude response is unchanged.
            let currentMarker = lastResponseMarkerText(in: content)
            if !currentMarker.isEmpty && lastSpokenMarker[windowId] == currentMarker {
                KokoroTTSDebug.log("doTriggerTTSBody skipped — marker unchanged for \(windowId)")
                return
            }
            lastSpokenMarker[windowId] = currentMarker

            webSocketServer.broadcast(OutputDeltaMessage(windowId: windowId, windowName: name, text: delta, isFinal: true))

            let gen = (ttsGeneration[windowId] ?? 0) + 1
            ttsGeneration[windowId] = gen

            // Bumping `gen` above already cancels any in-flight synth for this
            // window; now skip starting a new one when no phone will play it.
            guard anyConnectedPhoneWantsTTS() else {
                KokoroTTSDebug.log("synth skipped — no connected phone has TTS on")
                return
            }

            let wid = windowId
            let wname = name
            let sessionId: String
            if let existing = ttsSessionIds[windowId] {
                sessionId = existing
            } else {
                sessionId = UUID().uuidString
                ttsSessionIds[windowId] = sessionId
            }
            var sequence = 0

            let checkStale: @Sendable () -> Bool = {
                var isLatest = false
                DispatchQueue.main.sync {
                    isLatest = (ttsGeneration[wid] ?? 0) == gen
                }
                return isLatest
            }

            kokoroTTS.synthesize(delta, shouldProceed: checkStale, onChunk: { [webSocketServer] wavChunk in
                DispatchQueue.main.async {
                    guard (ttsGeneration[wid] ?? 0) == gen else {
                        KokoroTTSDebug.log("DROPPED mid-stream chunk for stale gen=\(gen)")
                        return
                    }
                    let b64 = wavChunk.base64EncodedString()
                    webSocketServer.broadcast(TTSAudioMessage(
                        windowId: wid, windowName: wname,
                        sessionId: sessionId, sequence: sequence, isFinal: false,
                        audioBase64: b64
                    ))
                    KokoroTTSDebug.log("BROADCAST chunk \(sequence) session=\(sessionId.prefix(8)) \(b64.count) b64")
                    sequence += 1
                }
            }, onComplete: { [webSocketServer] in
                DispatchQueue.main.async {
                    guard (ttsGeneration[wid] ?? 0) == gen else { return }
                    webSocketServer.broadcast(TTSAudioMessage(
                        windowId: wid, windowName: wname,
                        sessionId: sessionId, sequence: sequence, isFinal: true,
                        audioBase64: ""
                    ))
                    KokoroTTSDebug.log("BROADCAST final marker session=\(sessionId.prefix(8))")
                }
            })
    }

    @MainActor
    private func applySetQAPair(_ msg: SetQAPairMessage, connection: NWConnection) {
        // Validate ids exist in the current snapshot. Reject (and notify)
        // if either is missing — this is the catches-stale-IDs path on
        // reconnect-after-Mac-restart.
        let knownIds = Set(windowManager.windows.map(\.id))
        if !knownIds.contains(msg.targetId) {
            self.qaModeLog("set_qa_pair rejected: targetId=\(msg.targetId) missing")
            self.sendQAPairLost(missingId: msg.targetId, reason: QAPairLostMessage.Reason.connectionReset, to: connection)
            return
        }
        if !knownIds.contains(msg.terminalId) {
            self.qaModeLog("set_qa_pair rejected: terminalId=\(msg.terminalId) missing")
            self.sendQAPairLost(missingId: msg.terminalId, reason: QAPairLostMessage.Reason.connectionReset, to: connection)
            return
        }
        webSocketServer.setQAPair(targetId: msg.targetId, terminalId: msg.terminalId, for: connection)
        self.qaModeLog("set_qa_pair connId=\(ObjectIdentifier(connection)) target=\(msg.targetId) terminal=\(msg.terminalId)")
        // Push an immediate filtered update so the phone doesn't have to
        // wait for the next snapshot tick to switch into QA layout.
        self.broadcastLayout()
    }

    @MainActor
    private func applyClearQAPair(connection: NWConnection) {
        webSocketServer.clearQAPair(for: connection)
        self.qaModeLog("clear_qa_pair connId=\(ObjectIdentifier(connection))")
        self.broadcastLayout()
    }

    /// Send `qa_pair_lost` to a single connection (not a broadcast — only the
    /// affected client should exit QA mode). Caller logs separately.
    private func sendQAPairLost(missingId: String, reason: String, to connection: NWConnection) {
        let msg = QAPairLostMessage(missingId: missingId, reason: reason)
        webSocketServer.sendToClient(msg, connection: connection)
    }

    private func qaModeLog(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(msg)\n"
        let path = LogPaths.qaModePath
        QuipLog.append(Data(line.utf8), to: path)
        print("[QAMode] \(msg)")
    }

    @MainActor
    private func validateQAPairs() {
        let knownIds = Set(windowManager.windows.map(\.id))
        for (connection, pair) in webSocketServer.qaPairSnapshot() {
            // Closed-window path: id no longer in snapshot.
            if !knownIds.contains(pair.0) {
                qaModeLog("qa_pair_lost connId=\(ObjectIdentifier(connection)) missing=\(pair.0) reason=\(QAPairLostMessage.Reason.windowClosed)")
                sendQAPairLost(missingId: pair.0, reason: QAPairLostMessage.Reason.windowClosed, to: connection)
                webSocketServer.clearQAPair(for: connection)
                qaPairOffscreenSince = qaPairOffscreenSince.filter { !$0.key.hasPrefix("\(ObjectIdentifier(connection)):") }
                continue
            }
            if !knownIds.contains(pair.1) {
                qaModeLog("qa_pair_lost connId=\(ObjectIdentifier(connection)) missing=\(pair.1) reason=\(QAPairLostMessage.Reason.windowClosed)")
                sendQAPairLost(missingId: pair.1, reason: QAPairLostMessage.Reason.windowClosed, to: connection)
                webSocketServer.clearQAPair(for: connection)
                qaPairOffscreenSince = qaPairOffscreenSince.filter { !$0.key.hasPrefix("\(ObjectIdentifier(connection)):") }
                continue
            }

            // Off-screen >5s path: bookkeep first-seen, expire after 5s.
            // Iterate WITHOUT `break` so both ids' timestamps stay maintained
            // even when the first triggers — the loop fires `qa_pair_lost`
            // for the first stale id only (one message is enough — phone
            // exits QA mode either way), then purges all entries for the
            // affected connection so leftover timestamps don't outlive the pair.
            let offscreenIds = windowManager.windows
                .filter { (pair.0 == $0.id || pair.1 == $0.id) && !$0.isOnVisibleScreen }
                .map(\.id)
            let now = Date()
            var pairCleared = false
            for id in offscreenIds {
                let key = "\(ObjectIdentifier(connection)):\(id)"
                let since = qaPairOffscreenSince[key] ?? now
                qaPairOffscreenSince[key] = since
                if !pairCleared, now.timeIntervalSince(since) >= 5.0 {
                    qaModeLog("qa_pair_lost connId=\(ObjectIdentifier(connection)) missing=\(id) reason=\(QAPairLostMessage.Reason.windowOffscreen)")
                    sendQAPairLost(missingId: id, reason: QAPairLostMessage.Reason.windowOffscreen, to: connection)
                    webSocketServer.clearQAPair(for: connection)
                    pairCleared = true
                }
            }
            if pairCleared {
                // Pair is gone — purge ALL offscreen-since entries for this
                // connection so the second id's timestamp doesn't leak.
                let prefix = "\(ObjectIdentifier(connection)):"
                qaPairOffscreenSince = qaPairOffscreenSince.filter { !$0.key.hasPrefix(prefix) }
                continue
            }
            // Reset clocks for any pair-id that returned on-screen.
            let onscreen = windowManager.windows.filter {
                (pair.0 == $0.id || pair.1 == $0.id) && $0.isOnVisibleScreen
            }.map(\.id)
            for id in onscreen {
                qaPairOffscreenSince.removeValue(forKey: "\(ObjectIdentifier(connection)):\(id)")
            }
        }
    }

    @MainActor
    private func broadcastLayout() {
        guard webSocketServer.hasConnectedClients else { return }
        let geometry = buildDisplayGeometry()
        let mirrorDesktop = UserDefaults.standard.bool(forKey: "mirrorDesktop")
        let mirrorAllApps = UserDefaults.standard.bool(forKey: "mirrorAllApps")
        let monitor = geometry.primaryName
        let aspect = geometry.primaryAspect
        let allWindows = windowManager.windows

        // Fast path: no client is in QA mode → encode once, broadcast as before.
        if !webSocketServer.anyQAPairActive {
            let visible = WindowManager.windowsForBroadcast(allWindows, mirrorDesktop: mirrorDesktop,
                                                        mirrorAllApps: mirrorAllApps)
            let states = stateize(visible, geometry: geometry)
            let update = LayoutUpdate(monitor: monitor, screenAspect: aspect, windows: states,
                                      displays: geometry.displays, spanAspect: geometry.spanAspect,
                                      spaces: geometry.spaces)
            webSocketServer.broadcast(update)
            broadcastProjectDirectories()
            return
        }

        // Per-client path: at least one phone is in QA mode. Build each
        // client's LayoutUpdate with its own filter so QA-paired phones
        // get exactly two windows and non-QA phones get the unfiltered list.
        webSocketServer.forEachAuthenticatedClientWithQAPair { connection, pair in
            let visible = WindowManager.windowsForBroadcast(
                allWindows, mirrorDesktop: mirrorDesktop,
                mirrorAllApps: mirrorAllApps, qaPair: pair
            )
            let states = self.stateize(visible, geometry: geometry)
            let update = LayoutUpdate(monitor: monitor, screenAspect: aspect, windows: states,
                                      displays: geometry.displays, spanAspect: geometry.spanAspect,
                                      spaces: geometry.spaces)
            self.webSocketServer.sendToClient(update, connection: connection)
            if let p = pair {
                _ = p
                let key = ObjectIdentifier(connection)
                let now = Date()
                let prev = self.lastQAFilterLogAt[key]
                if prev == nil || prev!.1 != visible.count || now.timeIntervalSince(prev!.0) >= 5.0 {
                    self.qaModeLog("broadcast_filter connId=\(key) in=\(allWindows.count) out=\(visible.count)")
                    self.lastQAFilterLogAt[key] = (now, visible.count)
                }
            }
        }
        // Tunnel broadcasters can't have per-connection QA pair state, so
        // they always receive the unfiltered LayoutUpdate. Build it once and
        // push.
        let unfilteredVisible = WindowManager.windowsForBroadcast(allWindows, mirrorDesktop: mirrorDesktop,
                                                        mirrorAllApps: mirrorAllApps)
        let unfilteredStates = stateize(unfilteredVisible, geometry: geometry)
        let unfilteredUpdate = LayoutUpdate(monitor: monitor, screenAspect: aspect, windows: unfilteredStates,
                                            displays: geometry.displays, spanAspect: geometry.spanAspect,
                                            spaces: geometry.spaces)
        webSocketServer.broadcastTunnelsOnly(unfilteredUpdate)
        broadcastProjectDirectories()
    }

    /// Everything the broadcast path needs to know about the desk's displays,
    /// computed once per tick. Built by `buildDisplayGeometry()`.
    struct DisplayGeometrySnapshot {
        /// Wire-format displays, in enumeration order (primary first).
        let displays: [DisplayState]
        /// CG-space rect per display id — what window frames normalize against.
        let cgRects: [String: CGRect]
        /// The primary display's CG rect. Fallback for a window whose display
        /// id is unknown (nil `displayID` on the first tick, or a monitor
        /// unplugged between the snapshot and this broadcast).
        let primaryRect: CGRect
        let primaryName: String
        let primaryAspect: Double?
        /// width / height of the union of all displays.
        let spanAspect: Double?
        let spaces: [SpaceState]
    }

    /// Snapshot the display topology for one broadcast.
    ///
    /// Every window is normalized against ITS OWN display, and each display
    /// carries its position inside the desktop span. Normalizing everything
    /// against one screen is what put second-monitor windows at x > 1 (off the
    /// phone's canvas entirely) and made the whole grid jump whenever focus
    /// moved to the other monitor.
    @MainActor
    private func buildDisplayGeometry() -> DisplayGeometrySnapshot {
        let displays = windowManager.displays
        let primary = displays.first(where: { $0.isPrimary }) ?? displays.first
        let fallbackRect = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let primaryRect = primary.map { windowManager.cgFrame(for: $0) } ?? fallbackRect

        var cgRects: [String: CGRect] = [:]
        var rects: [DisplayRect] = []
        for display in displays {
            let cg = windowManager.cgFrame(for: display)
            cgRects[display.id] = cg
            rects.append(DisplayRect(x: cg.origin.x, y: cg.origin.y,
                                     width: cg.width, height: cg.height))
        }
        let span = DisplayGeometry.span(of: rects)
        let states: [DisplayState] = displays.enumerated().map { index, display in
            let rect = rects[index]
            return DisplayState(
                id: display.id,
                name: display.name,
                isPrimary: display.isPrimary,
                aspect: DisplayGeometry.aspect(of: rect),
                spanFrame: DisplayGeometry.spanFrame(of: rect, in: span)
            )
        }
        return DisplayGeometrySnapshot(
            displays: states,
            cgRects: cgRects,
            primaryRect: primaryRect,
            primaryName: primary?.name ?? "Display 1",
            primaryAspect: primaryRect.height > 0 ? Double(primaryRect.width / primaryRect.height) : nil,
            spanAspect: DisplayGeometry.spanAspect(of: span),
            spaces: windowManager.spaces
        )
    }

    /// Build the `WindowState` array from a filtered `ManagedWindow` slice.
    /// Pulled out so the QA-mode per-client path doesn't duplicate the loop.
    private func stateize(_ windows: [ManagedWindow], geometry: DisplayGeometrySnapshot) -> [WindowState] {
        windows.map { window in
            // Normalize against the window's own display, falling back to the
            // primary so an unknown display id degrades to the old behavior
            // rather than emitting a zeroed frame.
            let bounds = window.displayID.flatMap { geometry.cgRects[$0] } ?? geometry.primaryRect
            return window.toWindowState(
                state: terminalStateDetector.windowStates[window.id]?.rawValue ?? "neutral",
                screenBounds: bounds,
                isThinking: thinkingWindows.contains(window.id),
                claudeMode: claudeModeDetector.windowModes[window.id]?.rawValue,
                cliKind: terminalStateDetector.windowCLIKind[window.id],
                isPinned: windowManager.isPinned(window.id),
                isMinimized: windowManager.isMinimized(window)
            )
        }
    }

    // This whole function runs on the 2.0s window-poll timer (every
    // broadcastLayout calls it), so both failure sites below are hit ~43,000
    // times a day while a cause persists — an undecodable blob, or a root on an
    // unmounted volume / a deleted folder / a TCC-restricted path (~/Documents,
    // ~/Desktop, iCloud Drive) that throws on EVERY tick, permanently. Report
    // each distinct condition once and stay quiet until it CHANGES. The root
    // gate is keyed per root: one broken root must not silence (or forge a
    // recovery for) a different one.
    nonisolated private static let projectDecodeGate = LogTransitionGate<String>()
    nonisolated private static let projectRootGate = LogTransitionGate<String>()

    private func broadcastProjectDirectories() {
        let data = UserDefaults.standard.data(forKey: "projectDirectories") ?? Data()
        var roots: [String] = []
        // Empty = never configured (ordinary, stay quiet). Non-empty and
        // undecodable = the user's configured roots silently vanish from the
        // phone's spawn picker, which reads to them as "the feature is broken".
        var decodeFailure: String?
        if !data.isEmpty {
            do {
                roots = try JSONDecoder().decode([String].self, from: data)
            } catch {
                decodeFailure = "\(data.count) bytes that don't decode as [String]: \(error)"
            }
        }
        switch Self.projectDecodeGate.evaluate("projectDirectories", cause: decodeFailure) {
        case .report:
            QuipLog.write(
                severity: .error, subsystem: "prefs",
                message: "projectDirectories failed to decode — the phone will be told there "
                       + "are no project directories: \(decodeFailure ?? "")",
                to: LogPaths.webSocketPath
            )
        case .reportRecovery:
            QuipLog.write(severity: .info, subsystem: "prefs",
                          message: "projectDirectories is readable again",
                          to: LogPaths.webSocketPath)
        case .stayQuiet:
            break
        }
        guard !roots.isEmpty else { return }
        // Expand each configured root to its immediate subdirectories so the
        // phone shows individual projects, not just the parent folder.
        var projects: [String] = []
        let fm = FileManager.default
        for root in roots {
            var rootFailure: String?
            do {
                let children = try fm.contentsOfDirectory(atPath: root)
                for child in children.sorted() where !child.hasPrefix(".") {
                    let full = (root as NSString).appendingPathComponent(child)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue {
                        projects.append(full)
                    }
                }
            } catch {
                // This root was explicitly configured by the user, so failing to
                // read it is never ordinary — it moved, was deleted, or we lack
                // permission. It used to just disappear from the broadcast list.
                rootFailure = error.localizedDescription
            }
            switch Self.projectRootGate.evaluate(root, cause: rootFailure) {
            case .report:
                QuipLog.write(
                    severity: .warn, subsystem: "prefs",
                    message: "configured project root is unreadable, skipping it: "
                           + "\(root) — \(rootFailure ?? "")",
                    to: LogPaths.webSocketPath
                )
            case .reportRecovery:
                QuipLog.write(severity: .info, subsystem: "prefs",
                              message: "configured project root is readable again: \(root)",
                              to: LogPaths.webSocketPath)
            case .stayQuiet:
                break
            }
        }
        guard !projects.isEmpty else { return }
        webSocketServer.broadcast(ProjectDirectoriesMessage(directories: projects))
    }

    @MainActor
    private func handleIncomingMessage(_ data: Data) {
        // Diagnostic: log every incoming WebSocket payload size so we can see
        // whether large image_upload frames are arriving at all.
        if data.count > 1024 {
            print("[Quip] incoming frame: size=\(data.count) bytes")
        }
        guard let type = MessageCoder.messageType(from: data) else {
            print("[Quip] handleIncomingMessage: unparseable message, size=\(data.count)")
            return
        }

        switch type {
        case "select_window":
            if let msg = MessageCoder.decode(SelectWindowMessage.self, from: data) {
                appendPushDiagnostic("select_window: \(msg.windowId)")

                // Stop watching the previously selected window — unless it's also
                // user-enabled, in which case syncTrackedWindows owns it.
                if let previous = clientSelectedWindowId, previous != msg.windowId {
                    let stillEnabled = windowManager.windows.first(where: { $0.id == previous })?.isEnabled ?? false
                    if !stillEnabled {
                        terminalStateDetector.untrackWindow(previous)
                    }
                }

                clientSelectedWindowId = msg.windowId
                windowManager.focusWindow(msg.windowId)

                // Start watching the new selection so waiting_for_input fires → push.
                // Without this, the detector only polls `isEnabled` windows and
                // never sees state changes on a phone-selected window.
                if let window = windowManager.windows.first(where: { $0.id == msg.windowId }),
                   terminalStateDetector.trackedWindows[msg.windowId] == nil {
                    let pid = shellPidForWindow(window)
                    terminalStateDetector.trackWindow(msg.windowId, shellPid: pid, tty: window.iterm2Tty)
                }
            }

        case "send_text":
            if let msg = MessageCoder.decode(SendTextMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] send_text DEDUPED messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                AuditLogger.log(messageType: "send_text", clientIdentifier: "ws-client", textContent: msg.text)
                // tRecv = the moment the WS handler decoded the message.
                // tStart = right before we kick AppleScript / paste; the
                // async-resolve + focusDelay overhead lives in (tStart - tRecv).
                // tEnd = right after the inject closure returns. AppleScript
                // is synchronous, so this is the actual "text landed" instant.
                let tRecv = Date()
                ensureITermSessionResolved(for: msg.windowId, onMissing: {
                    // US-115 — a gone window fails this request by id, so a
                    // broadcast marks that one target instead of waiting.
                    self.webSocketServer.broadcast(ErrorMessage(reason: "Window no longer exists", messageId: msg.messageId))
                }) { window in
                    let termApp = self.terminalAppForWindow(window)
                    let name = window.name
                    let wn = window.windowNumber
                    // GH I follow-up — branch by detected CLI:
                    // - Codex CLI's interactive composer ignores PTY-typed
                    //   bytes from `write text` (sendText's path); it only
                    //   accepts macOS paste events. PTT transcripts vanished
                    //   silently before this branch.
                    // - Claude Code reads stdin in raw mode + echoes typed
                    //   chars; `write text` works fine (and the
                    //   character-id 13 CR fires submit reliably).
                    // - Default (.shell / unknown / nil) preserves the
                    //   pre-Story-I behavior.
                    // Re-classify before routing ONLY when the cache is
                    // ambiguous. PTT into a Codex/Grok pane silently vanished
                    // for months because a stale `.shell` cache (dead/unresolved
                    // shell PID → empty children → classifyCLI returns `.shell`)
                    // routed voice down the `sendText` PTY-write path, which
                    // Codex's/Grok's composer drops on the floor.
                    //
                    // But the just-in-time refresh runs a synchronous `ps -ax`
                    // (~250ms on a busy Mac) — paying that on EVERY press
                    // regressed the common Claude path from ~75ms to ~350ms
                    // (snappy → ok). So gate it: a *positive* cached kind
                    // (codex/grok/claude/cursor) is trustworthy because
                    // `classifyCLI` matches the agents BEFORE the node/claude
                    // fallback, so a live agent never hides behind `.shell`
                    // once any poll has seen it. Only `.shell` (or nil) is
                    // ambiguous enough to warrant the re-classify, which also
                    // re-resolves a respawned shell PID via the stable TTY.
                    // image_upload stays unconditional (rare + already slow).
                    // (Accepted gap: codex/grok launched into a pane cached as
                    // .claude within one poll gap still routes sendText for that
                    // press; empirically unobserved across a day of presses —
                    // classify.log/latency cached_cli will surface it if real.)
                    let (cachedCliKind, cliKind) = self.routingCLIKind(for: msg.windowId)
                    // Diagnostic: log tracked PID + tty so post-mortem can
                    // tell stale-PID respawn from genuine "no codex running"
                    // when cliKind=shell but an agent CLI is visible on screen.
                    let trackedPid = self.terminalStateDetector.trackedWindows[msg.windowId] ?? 0
                    let trackedTty = self.terminalStateDetector.trackedTty[msg.windowId] ?? "<none>"
                    let delay = KeystrokeInjector.focusDelay(
                        path: .sendText, terminalApp: termApp,
                        iterm2SessionId: window.iterm2SessionId
                    )
                    let isGenericApp = !self.isFirstClassHost(window)
                    // US-116 — a broadcast (`raiseWindow: false`) does not flash
                    // every iTerm2 window; Terminal.app, Claude Desktop and
                    // generic apps still need the raise.
                    if WindowRaisePolicy.shouldRaise(requested: msg.raiseWindow, terminalApp: termApp,
                                                     isGenericApp: isGenericApp,
                                                     cgWindowNumber: window.windowNumber) {
                        self.windowManager.focusWindow(msg.windowId)
                    }
                    // US-008 — multi-line text into a terminal never runs line by
                    // line: a shell gets one pasted block and no Return, and an
                    // agent CLI in Terminal.app a paste with Return only at the
                    // end. A generic app keeps today's routing; the policy speaks
                    // for terminals only (and `.pasteText` would target Terminal).
                    let decision = isGenericApp
                        ? (route: TextInjectionRoute.choose(cliKind: cliKind, terminalApp: termApp),
                           pressReturn: msg.pressReturn)
                        : MultiLineSendPolicy.decide(text: msg.text, cliKind: cliKind,
                                                     terminalApp: termApp, pressReturn: msg.pressReturn)
                    let route = decision.route
                    let sendBody = isGenericApp ? msg.text : MultiLineSendPolicy.normalizedText(msg.text)
                    let sendReturn = decision.pressReturn
                    let multilineGuard = MultiLineSendPolicy.latencySuffix(
                        requestedReturn: msg.pressReturn, decidedReturn: sendReturn, text: msg.text)
                    if sendReturn { self.thinkingWindows.insert(msg.windowId) }
                    // `let`, not a mutated `var`: this string is captured by the
                    // @Sendable latency-logging closure below, and Swift 6 rejects
                    // sending a mutable local into it.
                    let routingPath = isGenericApp ? "genericApp" : route.rawValue
                    let inject: @MainActor () async -> KeystrokeInjector.InjectionResult
                    if isGenericApp {
                        // Generic app (Slack, Xcode, a browser…). System Events
                        // types into THIS pid — before this branch the text went
                        // to `process "Terminal"`, because terminalAppForWindow
                        // answers `.terminal` for every unrecognized bundle id.
                        let pid = window.pid
                        let appName = window.app
                        NSLog("[Quip] send_text routing: genericApp (app=%@, pid=%d, window=%@)",
                              appName, pid, msg.windowId)
                        inject = {
                            await self.keystrokeInjector.sendTextToApp(sendBody,
                                                                      to: msg.windowId,
                                                                      pressReturn: sendReturn,
                                                                      pid: pid,
                                                                      appName: appName)
                        }
                    } else if route == .pasteText {
                        NSLog("[Quip] send_text routing: pasteText (cliKind=%@, term=%@, window=%@)", cliKind.rawValue, termApp.rawValue, msg.windowId)
                        inject = {
                            await self.keystrokeInjector.pasteText(sendBody,
                                                                   to: msg.windowId,
                                                                   pressReturn: sendReturn,
                                                                   terminalApp: termApp,
                                                                   iterm2SessionId: window.iterm2SessionId,
                                                                   cgWindowNumber: wn)
                        }
                    } else {
                        NSLog("[Quip] send_text routing: sendText (cliKind=%@, term=%@, window=%@)", cliKind.rawValue, termApp.rawValue, msg.windowId)
                        inject = {
                            await self.keystrokeInjector.sendText(sendBody,
                                                                  to: msg.windowId,
                                                                  pressReturn: sendReturn,
                                                                  terminalApp: termApp,
                                                                  windowName: name,
                                                                  cgWindowNumber: wn,
                                                                  iterm2SessionId: window.iterm2SessionId)
                        }
                    }
                    if route == .pasteText {
                        // Codex/Grok pasteText AppleScript: run OFF the main
                        // actor. On a busy main thread its Apple Event reply-wait
                        // inflated from ~0.5s to ~2.5s AND blocked main the whole
                        // time, starving the WS keepalive (a cause of the phone
                        // connection resets). pasteText is nonisolated + stateless,
                        // so the background closure captures only the Sendable
                        // injector + value locals; the main hop (matching the
                        // line-660 readContent precedent) does self-heal / log /
                        // broadcast against main-actor state.
                        let ksi = self.keystrokeInjector
                        let text = sendBody
                        let wid = msg.windowId
                        let pr = sendReturn
                        let requestedReturn = msg.pressReturn
                        let sid = window.iterm2SessionId
                        let mid = msg.messageId
                        let textLen = msg.text.count
                        let runOffMain: () -> Void = {
                            let tStart = Date()
                            Self.pasteInjectQueue.async {
                                let primary = ksi.pasteText(text, to: wid, pressReturn: pr,
                                                            terminalApp: termApp, iterm2SessionId: sid,
                                                            cgWindowNumber: wn)
                                Task { @MainActor [self] in
                                    var result = primary
                                    var selfHealed = false
                                    if Self.shouldSelfHealStaleSession(result: result, terminalApp: termApp) {
                                        let fetch = await AppleScriptRunner.offMain { WindowManager.fetchIterm2SessionIds() }
                                        self.windowManager.applyIterm2SessionFetch(fetch)
                                        if let refreshed = self.windowManager.windows.first(where: { $0.id == wid }),
                                           let newId = refreshed.iterm2SessionId, newId != sid {
                                            NSLog("[Quip] send_text self-heal: refreshed iTerm2 session id for %@", wid)
                                            selfHealed = true
                                            result = await self.keystrokeInjector.pasteText(text, to: wid, pressReturn: pr,
                                                                                            terminalApp: termApp, iterm2SessionId: newId,
                                                                                            cgWindowNumber: wn)
                                        }
                                    }
                                    let injectMs = Int(Date().timeIntervalSince(tStart) * 1000)
                                    let totalMs = Int(Date().timeIntervalSince(tRecv) * 1000)
                                    let rid = mid?.uuidString.prefix(8) ?? "nil"
                                    appendLatency("send_text rid=\(rid) path=\(routingPath) cli=\(cliKind.rawValue) cached_cli=\(cachedCliKind.rawValue) term=\(termApp.rawValue) success=\(result.success ? 1 : 0) text_len=\(textLen) press_return=\(requestedReturn ? 1 : 0) inject_ms=\(injectMs) total_ms=\(totalMs) tracked_pid=\(trackedPid) tty=\(trackedTty) self_heal=\(selfHealed ? 1 : 0)\(multilineGuard)")
                                    let replies = InjectionReply.messages(result: result, messageId: mid, injectMs: injectMs,
                                                                          totalMs: totalMs, path: routingPath,
                                                                          failurePrefix: "Text send failed")
                                    if let error = replies.error { self.webSocketServer.broadcast(error) }
                                    if let ack = replies.ack { self.webSocketServer.broadcast(ack) }
                                }
                            }
                        }
                        if delay == 0 {
                            runOffMain()
                        } else {
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { runOffMain() }
                        }
                    } else {
                        // sendText (Claude, ~0.2s): stays on main — but AWAITS the
                        // script instead of blocking on the shared AppleScript
                        // queue behind however many mode polls are already on it.
                        let injectAndLog: @MainActor () async -> Void = {
                            let tStart = Date()
                            var result = await inject()
                            var selfHealed = false
                            if Self.shouldSelfHealStaleSession(result: result, terminalApp: termApp) {
                                let fetch = await AppleScriptRunner.offMain { WindowManager.fetchIterm2SessionIds() }
                                self.windowManager.applyIterm2SessionFetch(fetch)
                                if let refreshed = self.windowManager.windows.first(where: { $0.id == msg.windowId }),
                                   let newId = refreshed.iterm2SessionId, newId != window.iterm2SessionId {
                                    NSLog("[Quip] send_text self-heal: refreshed iTerm2 session id for %@", msg.windowId)
                                    selfHealed = true
                                    result = await self.keystrokeInjector.sendText(sendBody, to: msg.windowId, pressReturn: sendReturn, terminalApp: termApp, windowName: name, cgWindowNumber: wn, iterm2SessionId: newId)
                                }
                            }
                            let injectMs = Int(Date().timeIntervalSince(tStart) * 1000)
                            let totalMs = Int(Date().timeIntervalSince(tRecv) * 1000)
                            let rid = msg.messageId?.uuidString.prefix(8) ?? "nil"
                            appendLatency("send_text rid=\(rid) path=\(routingPath) cli=\(cliKind.rawValue) cached_cli=\(cachedCliKind.rawValue) term=\(termApp.rawValue) success=\(result.success ? 1 : 0) text_len=\(msg.text.count) press_return=\(msg.pressReturn ? 1 : 0) inject_ms=\(injectMs) total_ms=\(totalMs) tracked_pid=\(trackedPid) tty=\(trackedTty) self_heal=\(selfHealed ? 1 : 0)\(multilineGuard)")
                            let replies = InjectionReply.messages(result: result, messageId: msg.messageId, injectMs: injectMs,
                                                                  totalMs: totalMs, path: routingPath,
                                                                  failurePrefix: "Text send failed")
                            if let error = replies.error { self.webSocketServer.broadcast(error) }
                            if let ack = replies.ack { self.webSocketServer.broadcast(ack) }
                        }
                        if delay == 0 {
                            Task { await injectAndLog() }
                        } else {
                            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                                Task { await injectAndLog() }
                            }
                        }
                    }
                }
            }

        case "image_upload":
            if let msg = MessageCoder.decode(ImageUploadMessage.self, from: data) {
                let uploadId = String(msg.imageId.prefix(8))
                let tRecv = Date()
                AuditLogger.log(messageType: "image_upload", clientIdentifier: "ws-client", textContent: msg.filename)
                appendImageUploadDiagnostic("recv id=\(uploadId) window=\(msg.windowId) filename=\"\(imageUploadLogValue(msg.filename))\" mime=\"\(imageUploadLogValue(msg.mimeType))\" frame_bytes=\(data.count) b64_len=\(msg.data.count)")

                // Resolve target window first — fail fast, don't write the file if it's gone.
                guard windowManager.windows.contains(where: { $0.id == msg.windowId }) else {
                    let known = windowManager.windows.map { $0.id }
                    print("[Quip] image_upload DROPPED: unknown windowId=\(msg.windowId). Known windows: \(known)")
                    appendImageUploadDiagnostic("error id=\(uploadId) stage=resolve_window reason=unknown_window known_count=\(known.count)")
                    webSocketServer.broadcast(ImageUploadErrorMessage(imageId: msg.imageId, reason: "unknown window"))
                    return
                }

                // Write to disk.
                let savedURL: URL
                do {
                    savedURL = try imageUploadHandler.save(message: msg)
                    appendImageUploadDiagnostic("saved id=\(uploadId) path=\"\(imageUploadLogValue(savedURL.path))\"")
                } catch {
                    print("[Quip] image_upload failed: \(error)")
                    let reason: String
                    switch error {
                    case ImageUploadHandlerError.invalidBase64:
                        reason = "invalid image data"
                    case ImageUploadHandlerError.invalidPath:
                        reason = "invalid filename"
                    case ImageUploadHandlerError.writeFailed:
                        reason = "could not save image"
                    default:
                        reason = "upload failed"
                    }
                    appendImageUploadDiagnostic("error id=\(uploadId) stage=save reason=\"\(imageUploadLogValue(reason))\" detail=\"\(imageUploadLogValue(String(describing: error)))\"")
                    webSocketServer.broadcast(ImageUploadErrorMessage(imageId: msg.imageId, reason: reason))
                    return
                }

                ensureITermSessionResolved(for: msg.windowId, onMissing: {
                    appendImageUploadDiagnostic("error id=\(uploadId) stage=resolve_session reason=window_closed_mid_action")
                    self.webSocketServer.broadcast(ImageUploadErrorMessage(imageId: msg.imageId, reason: "window closed mid-action"))
                }) { window in
                    let termApp = self.terminalAppForWindow(window)
                    self.windowManager.focusWindow(msg.windowId)
                    let name = window.name
                    let wn = window.windowNumber
                    // GH I — branch by detected CLI:
                    // - Codex CLI's interactive composer accepts pasted IMAGE
                    //   bytes via Cmd+V; typing the path doesn't attach the
                    //   image, just leaves a literal string.
                    // - Grok's text composer uses the paste path for prompts,
                    //   but image attachment support is not verified yet.
                    // - Claude Code accepts a typed absolute path inline.
                    // - Default (.shell / unknown / nil) falls through to the
                    //   path-typing behavior — same as before this branch
                    //   existed, so a window we can't classify still works as
                    //   before.
                    let cachedCliKind = self.terminalStateDetector.windowCLIKind[msg.windowId] ?? .shell
                    let cliKind = self.terminalStateDetector.refreshCLIKind(for: msg.windowId)
                    let delay = KeystrokeInjector.focusDelay(
                        path: .sendText, terminalApp: termApp,
                        iterm2SessionId: window.iterm2SessionId
                    )
                    let finishInjection: @MainActor () async -> Void = {
                        let tStart = Date()
                        let imageRoute = Self.imageInjectionRoute(cliKind: cliKind, terminalApp: termApp)
                        let route = imageRoute.rawValue
                        let doInject: @MainActor (String?) async -> KeystrokeInjector.InjectionResult = { sessionId in
                            // Generic app: no PTY to type a path into and no
                            // terminal AppleScript vocabulary, so pasted bytes
                            // are the only route. Put the image on the
                            // clipboard, then Cmd+V into THAT pid.
                            if !self.isFirstClassHost(window) {
                                return await self.keystrokeInjector.pasteImageToApp(
                                    at: savedURL, to: msg.windowId,
                                    pid: window.pid, appName: window.app
                                )
                            }
                            switch imageRoute {
                            case .pasteImage:
                                return await self.keystrokeInjector.pasteImage(
                                    at: savedURL, to: msg.windowId,
                                    terminalApp: termApp, iterm2SessionId: sessionId
                                )
                            case .sendTextPath:
                                // Cursor's TUI takes a typed absolute path like
                                // Claude Code (not pasted bytes like Codex).
                                // Grok prompt text uses clipboard paste, but image
                                // attachment is not yet known to support pasted bytes.
                                // Verify on-device; move to the .codex branch if
                                // Cursor/Grok needs clipboard image paste instead.
                                let textToInject = savedURL.path + " "
                                return await self.keystrokeInjector.sendText(
                                    textToInject, to: msg.windowId, pressReturn: false,
                                    terminalApp: termApp, windowName: name, cgWindowNumber: wn,
                                    iterm2SessionId: sessionId
                                )
                            }
                        }
                        var result = await doInject(window.iterm2SessionId)
                        var selfHealed = false
                        if Self.shouldSelfHealStaleSession(result: result, terminalApp: termApp) {
                            let fetch = await AppleScriptRunner.offMain { WindowManager.fetchIterm2SessionIds() }
                            self.windowManager.applyIterm2SessionFetch(fetch)
                            if let refreshed = self.windowManager.windows.first(where: { $0.id == msg.windowId }),
                               let newId = refreshed.iterm2SessionId,
                               newId != window.iterm2SessionId {
                                selfHealed = true
                                result = await doInject(newId)
                            }
                        }
                        let injectMs = Int(Date().timeIntervalSince(tStart) * 1000)
                        let totalMs = Int(Date().timeIntervalSince(tRecv) * 1000)
                        if result.success {
                            // "injected", not "delivered": AppleScript returned
                            // without error, which tells us the keystroke/paste
                            // was dispatched — NOT that the target app consumed
                            // it. Claiming delivery here once made a working
                            // upload indistinguishable from a broken one.
                            print("[Quip] image_upload: injected into windowId=\(msg.windowId) cli=\(cliKind.rawValue) (app consumption unconfirmed)")
                            appendImageUploadDiagnostic("injected id=\(uploadId) route=\(route) cli=\(cliKind.rawValue) cached_cli=\(cachedCliKind.rawValue) term=\(termApp.rawValue) inject_ms=\(injectMs) total_ms=\(totalMs) self_heal=\(selfHealed ? 1 : 0)")
                            self.webSocketServer.broadcast(ImageUploadAckMessage(imageId: msg.imageId, savedPath: savedURL.path))
                        } else {
                            let err = result.error ?? "couldn't deliver image"
                            print("[Quip] image_upload injection FAILED for windowId=\(msg.windowId) cli=\(cliKind.rawValue): \(err)")
                            appendImageUploadDiagnostic("error id=\(uploadId) stage=inject route=\(route) cli=\(cliKind.rawValue) cached_cli=\(cachedCliKind.rawValue) term=\(termApp.rawValue) inject_ms=\(injectMs) total_ms=\(totalMs) self_heal=\(selfHealed ? 1 : 0) reason=\"\(imageUploadLogValue(err))\"")
                            self.webSocketServer.broadcast(ImageUploadErrorMessage(imageId: msg.imageId, reason: err))
                        }
                    }
                    if delay == 0 {
                        Task { await finishInjection() }
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            Task { await finishInjection() }
                        }
                    }
                }
            }

        case "quick_action":
            if let msg = MessageCoder.decode(QuickActionMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] quick_action DEDUPED action=\(msg.action) messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                AuditLogger.log(messageType: "quick_action", clientIdentifier: "ws-client", textContent: msg.action)
                print("[Quip] quick_action: action=\(msg.action) windowId=\(msg.windowId)")
                // (wishlist §15 v2.) Phone-initiated test fire of the
                // waiting_for_input push pipeline. Bypasses the
                // window-id existence check (msg.windowId is empty
                // for this case) and routes straight into the same
                // notifyWaitingForInput path a real state transition
                // would. Lets the user verify the entire stack —
                // APNs delivery, category registration, action
                // buttons — without waiting for Claude to actually
                // ask a question.
                if msg.action == "test_push" {
                    // Synthetic per-tap windowId so the 30s
                    // (windowId, device) debounce can't suppress
                    // back-to-back tests, and to bypass the
                    // "selected window only" per-device gate by
                    // making selectedWindowId == windowId. The id
                    // is opaque — never lands in the visible list,
                    // so tap-to-deep-link will fall through to the
                    // app's default open behavior. Audit + print so
                    // we can see in push.log that the request
                    // arrived even when the gate would have dropped
                    // a real one.
                    let testId = "test-\(UUID().uuidString)"
                    print("[Quip] test_push received from phone — firing notifyWaitingForInput synthetic id=\(testId)")
                    appendPushDiagnostic("test_push fired synthetic id=\(testId), devices=\(pushNotificationService.devices.count)")
                    pushNotificationService.notifyWaitingForInput(
                        windowId: testId,
                        windowName: "Test",
                        projectName: "Quip",
                        attentionCount: 1,
                        selectedWindowId: testId,
                        options: [1, 2, 3], promptFingerprint: "test",
                        promptPreview: "This is what a prompt's question looks like",
                        optionLabels: [1: "Yes", 2: "Yes, don't ask again", 3: "No"],
                        agentName: "Claude",
                        immediate: true
                    )
                    break
                }
                ensureITermSessionResolved(for: msg.windowId) { window in
                    self.thinkingWindows.insert(msg.windowId)
                    self.handleQuickAction(msg.action, for: window, promptFingerprint: msg.promptFingerprint)
                }
            }
        case "stt_started":
            if let msg = MessageCoder.decode(STTStateMessage.self, from: data) {
                clientSelectedWindowId = msg.windowId
                pendingInputForWindow.insert(msg.windowId)
                thinkingWindows.insert(msg.windowId)
                // New user input → next response is a new turn, so rotate the
                // TTS session id. That interrupts any lingering audio from the
                // prior answer on the phone.
                ttsSessionIds.removeValue(forKey: msg.windowId)
                lastSpokenMarker.removeValue(forKey: msg.windowId)

                let wid = msg.windowId
                terminalStateDetector.setSTTActive(for: wid)
                if let window = windowManager.windows.first(where: { $0.id == wid }) {
                    terminalColorManager.updateColor(for: wid, state: .sttActive, terminalApp: terminalAppForWindow(window))
                }
                webSocketServer.broadcast(StateChangeMessage(windowId: wid, state: "stt_active"))

                // Snapshot terminal content on a background thread so main stays responsive.
                // Also update the high water mark so the next TTS delta only includes
                // content written AFTER the STT was sent — prevents replaying old responses.
                if let window = windowManager.windows.first(where: { $0.id == wid }) {
                    let termApp = terminalAppForWindow(window)
                    let wn = window.windowNumber
                    let sessionId = window.iterm2SessionId
                    DispatchQueue.global(qos: .userInitiated).async { [keystrokeInjector] in
                        let read = keystrokeInjector.readContentDetailed(terminalApp: termApp,
                                                                        cgWindowNumber: wn,
                                                                        iterm2SessionId: sessionId)
                        DispatchQueue.main.async { [self] in
                            // A failed read must NOT become an empty baseline. The
                            // high-water mark is what keeps the next TTS delta to
                            // content written after this point; seeding it with ""
                            // makes `computeDelta` measure against nothing and speak
                            // up to 25 lines that predate the send — the exact replay
                            // the mark exists to prevent. Leaving the previous mark in
                            // place is the conservative answer: at worst the next
                            // delta is measured from slightly older content.
                            guard case .ok(let content) = read else {
                                KokoroTTSDebug.log(
                                    "stt baseline NOT updated for \(wid): \(Self.readFailureReason(read)). "
                                    + "Keeping the previous high-water mark rather than replaying old output."
                                )
                                schedulePendingInputResponseCheck(windowId: wid, attempt: 0)
                                return
                            }
                            sttBaselineContent[wid] = content
                            outputHighWaterMarks[wid] = content
                            schedulePendingInputResponseCheck(windowId: wid, attempt: 0)
                        }
                    }
                } else {
                    schedulePendingInputResponseCheck(windowId: wid, attempt: 0)
                }
            }
        case "stt_ended":
            if let msg = MessageCoder.decode(STTStateMessage.self, from: data) {
                terminalStateDetector.clearSTTState(for: msg.windowId)
                if let window = windowManager.windows.first(where: { $0.id == msg.windowId }) {
                    terminalColorManager.updateColor(for: msg.windowId, state: .neutral, terminalApp: terminalAppForWindow(window))
                }
            }
        case "request_content":
            if let msg = MessageCoder.decode(RequestContentMessage.self, from: data) {
                let now = Date()
                if let last = lastContentRequestTime[msg.windowId],
                   now.timeIntervalSince(last) < 0.5 {
                    break
                }
                lastContentRequestTime[msg.windowId] = now

                if let window = windowManager.windows.first(where: { $0.id == msg.windowId }) {
                    let wn = window.windowNumber
                    let wid = msg.windowId
                    let isTerminal = window.isTerminal
                    let termApp = terminalAppForWindow(window)
                    let sessionId = window.iterm2SessionId
                    DispatchQueue.global(qos: .userInitiated).async { [keystrokeInjector, webSocketServer] in
                        let redacted: String
                        if isTerminal {
                            // readContent is the canonical form: trailing blank
                            // padding already dropped and secrets already
                            // redacted, so the phone and the Mac's own detectors
                            // reason over identical bytes (see readContent).
                            // Full scrollback for the phone (GH #37): Terminal.app's
                            // default read is the visible screen only.
                            let read = keystrokeInjector.readContentDetailed(terminalApp: termApp,
                                                                            cgWindowNumber: wn,
                                                                            iterm2SessionId: sessionId,
                                                                            fullHistory: true)
                            // A failed read used to ship "" and the phone drew an
                            // empty terminal — indistinguishable from a window that
                            // genuinely has nothing in it, and with no hint that
                            // anything went wrong. Say so instead, in the pane, where
                            // the person looking at the blank screen actually is.
                            switch read {
                            case .ok(let content):
                                redacted = TerminalContentWindow.tail(TerminalContentWindow.tidy(content))
                            case .failed:
                                KokoroTTSDebug.log("request_content read failed for \(wid)")
                                redacted = "[Quip could not read this window — check Automation/Accessibility permissions for Quip]"
                            case .appNotRunning:
                                KokoroTTSDebug.log("request_content terminal app not running for \(wid)")
                                redacted = "[Quip could not read this window: \(termApp.rawValue) is not running on the Mac]"
                            case .sessionGone:
                                KokoroTTSDebug.log("request_content session gone for \(wid)")
                                redacted = "[Quip lost track of this iTerm2 session — it should recover on its own in a moment]"
                            }
                        } else {
                            redacted = "[non-terminal window — screenshot requires Screen Recording permission for Quip]"
                        }
                        let screenshot = keystrokeInjector.captureWindowScreenshot(cgWindowNumber: wn)
                        // URLs for the iOS tap-to-open tray. Extract from the
                        // redacted text so SecretRedactor's scrubbing is
                        // respected — we never ship a URL we also redacted
                        // from the visible content.
                        let urls = TerminalURLExtractor.extract(from: redacted)
                        // Ghost text for the phone — computed on the same
                        // scrape the phone renders, so what it draws and what
                        // its accept button does both match what is on screen.
                        // Shipped whole (typed prefix + suggestion) rather than
                        // as a flag: the phone renders it inline and echoes the
                        // accepted line back into its compose field.
                        let autosuggest = isTerminal
                            ? AutosuggestDetector.inputLine(in: redacted).map {
                                TerminalAutosuggest(typed: $0.typed, suggestion: $0.suggestion)
                              }
                            : nil
                        DispatchQueue.main.async {
                            webSocketServer.broadcast(TerminalContentMessage(windowId: wid, content: redacted, screenshot: screenshot, urls: urls, autosuggest: autosuggest))
                        }
                    }
                }
            }

        case "duplicate_window":
            if let msg = MessageCoder.decode(DuplicateWindowMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] duplicate_window DEDUPED messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                print("[Quip] duplicate_window: sourceWindowId=\(msg.sourceWindowId)")
                if let source = windowManager.windows.first(where: { $0.id == msg.sourceWindowId }) {
                    // subtitle is documented as "Directory path or secondary info" in
                    // WindowManager.swift — so it might be empty, or it might be
                    // non-path text like "idle". Only treat it as a directory if it
                    // looks like one. Fall back to $HOME otherwise.
                    let rawSubtitle = source.subtitle
                    let looksLikePath = rawSubtitle.hasPrefix("/") || rawSubtitle.hasPrefix("~")
                    let dir: String
                    if looksLikePath {
                        dir = rawSubtitle
                    } else {
                        dir = NSHomeDirectory()
                        if !rawSubtitle.isEmpty {
                            print("[Quip] duplicate_window: subtitle \"\(rawSubtitle)\" is not a path, falling back to $HOME")
                        }
                    }
                    let termApp = spawnTerminalApp(for: msg.agent, source: source)
                    let cmd = spawnCommand(for: msg.agent)
                    let knownIds = Set(windowManager.windows.map(\.id))
                    Task { await keystrokeInjector.spawnWindow(in: dir, command: cmd, terminalApp: termApp) }
                    // WindowManager's auto-refresh (~1 second) picks up the new window.
                    // When it does, switch the phone's selection to the new window so
                    // the user sees what they just spawned instead of the old card.
                    selectNewWindowAfterSpawn(knownIds: knownIds, attempt: 0)
                } else {
                    let known = windowManager.windows.map { $0.id }
                    print("[Quip] duplicate_window DROPPED: unknown source windowId=\(msg.sourceWindowId). Known: \(known)")
                    webSocketServer.broadcast(ErrorMessage(reason: "Source window no longer exists"))
                }
            }

        case "minimize_window":
            if let msg = MessageCoder.decode(MinimizeWindowMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] minimize_window DEDUPED messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                print("[Quip] minimize_window: windowId=\(msg.windowId)")
                switch windowManager.minimizeWindow(msg.windowId) {
                case .minimized:
                    // The phone's tray lists it from this layout on.
                    broadcastLayout()
                case .windowGone:
                    webSocketServer.broadcast(ErrorMessage(reason: "Window no longer exists", messageId: msg.messageId))
                case let .failed(name, detail):
                    webSocketServer.broadcast(ErrorMessage(
                        reason: "Could not minimize \(name) — \(detail) (see websocket.log)",
                        messageId: msg.messageId))
                }
            }

        case "close_window":
            if let msg = MessageCoder.decode(CloseWindowMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] close_window DEDUPED messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                print("[Quip] close_window: windowId=\(msg.windowId)")
                if let window = windowManager.windows.first(where: { $0.id == msg.windowId }) {
                    let termApp = terminalAppForWindow(window)
                    let name = window.name
                    Task { await keystrokeInjector.closeWindow(windowName: name, terminalApp: termApp) }
                    // WindowManager's auto-refresh removes the closed window from the list.
                } else {
                    let known = windowManager.windows.map { $0.id }
                    print("[Quip] close_window DROPPED: unknown windowId=\(msg.windowId). Known: \(known)")
                    webSocketServer.broadcast(ErrorMessage(reason: "Window no longer exists"))
                }
            }

        case "spawn_window":
            if let msg = MessageCoder.decode(SpawnWindowMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] spawn_window DEDUPED messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                print("[Quip] spawn_window: directory=\(msg.directory) agent=\(msg.agent?.rawValue ?? "default")")
                let cmd = spawnCommand(for: msg.agent)
                let knownIds = Set(windowManager.windows.map(\.id))
                let dir = msg.directory
                Task { await keystrokeInjector.spawnWindow(in: dir, command: cmd, terminalApp: .iterm2) }
                selectNewWindowAfterSpawn(knownIds: knownIds, attempt: 0)
            }

        case "arrange_windows":
            if let msg = MessageCoder.decode(ArrangeWindowsMessage.self, from: data) {
                print("[Quip] arrange_windows: layout=\(msg.layout.rawValue)")
                handleArrangeWindows(layout: msg.layout)
            } else {
                // GH #20: enum decode failed → log loud + send error back so
                // a phone-side typo / future unknown layout isn't silent.
                let raw = String(data: data, encoding: .utf8) ?? "<non-utf8>"
                print("[Quip] arrange_windows: decode failed for payload=\(raw)")
                webSocketServer.broadcast(ErrorMessage(reason: "Unknown arrangement layout in arrange_windows payload"))
            }

        case "scan_iterm_windows":
            handleScanITermWindows()

        case "request_diagnostics":
            handleRequestDiagnostics()

        case "phone_log":
            if let msg = MessageCoder.decode(PhoneLogMessage.self, from: data) {
                appendPhoneLog(msg.lines)
            }

        case "request_log_tail":
            if let msg = MessageCoder.decode(RequestLogTailMessage.self, from: data) {
                handleRequestLogTail(msg)
            }

        case "paste_prompt":
            if let msg = MessageCoder.decode(PastePromptMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] paste_prompt DEDUPED messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                handlePastePrompt(msg)
            }

        case "put_prompt":
            if let msg = MessageCoder.decode(PutPromptMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] put_prompt DEDUPED messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                let savedURL = promptLibrary.put(id: msg.id, label: msg.label, body: msg.body,
                                                 tags: msg.tags, targetAgent: msg.targetAgent, description: msg.description)
                // put() rescans and rebroadcasts immediately; watcher still
                // covers external file edits. Ack lets the phone keep the
                // editor open until the disk write has really happened.
                if let messageId = msg.messageId {
                    webSocketServer.broadcast(PutPromptAckMessage(
                        messageId: messageId,
                        id: msg.id,
                        success: savedURL != nil,
                        error: savedURL == nil ? "Prompt could not be saved on the Mac." : nil
                    ))
                }
            }

        case "delete_prompt":
            if let msg = MessageCoder.decode(DeletePromptMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] delete_prompt DEDUPED messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                let deleted = promptLibrary.delete(id: msg.id)
                if let messageId = msg.messageId {
                    webSocketServer.broadcast(DeletePromptAckMessage(
                        messageId: messageId,
                        id: msg.id,
                        success: deleted,
                        error: deleted ? nil : "Prompt could not be deleted on the Mac."
                    ))
                }
            }

        case "sync_vibecut":
            if let msg = MessageCoder.decode(SyncVibeCutMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] sync_vibecut DEDUPED messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                handleSyncVibeCut(msg)
            }

        case "register_push_device":
            if let msg = MessageCoder.decode(RegisterPushDeviceMessage.self, from: data) {
                appendPushDiagnostic("register_push_device: \(msg.deviceToken.prefix(8)) env=\(msg.environment)")
                pushNotificationService.registerDevice(token: msg.deviceToken, environment: msg.environment,
                                                       bundleId: msg.bundleId)
            }

        case "push_preferences":
            if let msg = MessageCoder.decode(PushPreferencesMessage.self, from: data) {
                let prefs = DevicePushPreferences(
                    paused: msg.paused,
                    quietHoursStart: msg.quietHoursStart,
                    quietHoursEnd: msg.quietHoursEnd,
                    sound: msg.sound,
                    foregroundBanner: msg.foregroundBanner,
                    // Older iOS clients omit this field — decode to nil,
                    // default to true here so existing phones keep getting
                    // banners until they upgrade.
                    bannerEnabled: msg.bannerEnabled ?? true,
                    timeZone: msg.timeZone,
                    // (wishlist §15.) Defaults false → "selected only" so
                    // older clients keep the prior behavior.
                    notifyAllWindows: msg.notifyAllWindows ?? false,
                    showPromptText: msg.showPromptText ?? false
                )
                pushNotificationService.updatePreferences(forDevice: msg.deviceToken, prefs: prefs)
                print("[Quip] push_preferences updated: paused=\(msg.paused) sound=\(msg.sound) qh=\(msg.quietHoursStart?.description ?? "nil")-\(msg.quietHoursEnd?.description ?? "nil") tz=\(msg.timeZone ?? "nil") allWindows=\(msg.notifyAllWindows ?? false) promptText=\(msg.showPromptText ?? false) device=\(msg.deviceToken.prefix(8))")
            }

        case "attach_iterm_window":
            if let msg = MessageCoder.decode(AttachITermWindowMessage.self, from: data) {
                if messageDedupe.checkAndRecord(msg.messageId) {
                    print("[Quip] attach_iterm_window DEDUPED messageId=\(msg.messageId?.uuidString ?? "nil")")
                    break
                }
                print("[Quip] attach_iterm_window: windowNumber=\(msg.windowNumber) sessionId=\(msg.sessionId)")
                handleAttachITermWindow(windowNumber: msg.windowNumber, sessionId: msg.sessionId)
            }

        // Phone is uploading its current preference snapshot for backup.
        // Stored in UserDefaults under a per-device key so two phones can
        // each have their own backup against this Mac.
        case "preferences_snapshot":
            if let msg = MessageCoder.decode(PreferenceSnapshotMessage.self, from: data) {
                let key = phonePrefsKey(deviceID: msg.deviceID)
                do {
                    let encoded = try JSONEncoder().encode(msg.preferences)
                    UserDefaults.standard.set(encoded, forKey: key)
                    print("[Quip] preferences_snapshot stored for device \(msg.deviceID.prefix(8))")
                    // Pre-warm only once a phone actually wants speech.
                    if msg.preferences.ttsEnabled == true {
                        kokoroTTS.preload()
                    }
                } catch {
                    // The phone believes its settings are backed up the moment
                    // it sends this. If the encode fails we store nothing and
                    // say nothing — and the loss only surfaces later, as a wiped
                    // config after a reinstall.
                    QuipLog.write(
                        severity: .error, subsystem: "prefs",
                        message: "preferences_snapshot NOT stored for device "
                               + "\(msg.deviceID.prefix(8)) — encode failed: \(error). "
                               + "This phone's settings are not backed up.",
                        to: LogPaths.webSocketPath
                    )
                }
            }

        // "preferences_request" is handled in `onMessageWithConnection`: the
        // reply is addressed to the one connection that asked (US-014).

        case "claude_preview_dismiss":
            if let msg = MessageCoder.decode(ClaudePreviewDismissMessage.self, from: data),
               let id = UUID(uuidString: msg.id) {
                claudePreviewService.dismiss(id: id, closeOnDesktop: msg.closeOnDesktop)
            }

        case "reliability_turn_on":
            ReliabilityTurnOn.apply(source: "phone")

        case "set_claude_previews":
            if let msg = MessageCoder.decode(SetClaudePreviewsMessage.self, from: data) {
                claudeHookSwitch.set(msg.enabled, source: "phone")
            }

        case "open_mac_settings_pane":
            if let msg = MessageCoder.decode(OpenMacSettingsPaneMessage.self, from: data) {
                print("[Quip] open_mac_settings_pane: \(msg.pane.rawValue)")
                openSettingsPane(msg.pane)
            }

        case "audio_chunk":
            // A dropped audio chunk is invisible by construction: dictation just
            // produces a short/empty transcript and the user reports "PTT does
            // nothing". Say so instead — but ONCE PER PTT SESSION. Schema drift
            // fails every chunk in the stream, so an unthrottled line here means
            // one press floods the log and every later press repeats it.
            let msg: AudioChunkMessage
            do {
                msg = try JSONDecoder().decode(AudioChunkMessage.self, from: data)
            } catch {
                reportAudioChunkDecodeFailure(data: data, error: error)
                break
            }
            // Clear this session's failure state (which is what bounds the gate)
            // without emitting a line: chunks decoding again mid-session is not
            // news, and an ".info recovered" here would be pure noise.
            _ = Self.audioChunkGate.evaluate(msg.sessionId.uuidString, cause: nil)
            if let whisperService {
                whisperService.ingest(msg)
            } else if msg.seq == 0 {
                // No service: WhisperKit is still loading or its setup failed.
                // The audio is dropped here, and until 2026-12-08 silently.
                let state: String
                switch whisperStatusStore.state {
                case .preparing: state = "preparing"
                case .downloading: state = "downloading"
                case .ready: state = "ready"
                case .failed: state = "failed"
                }
                appendWhisperDiagnostic(
                    WhisperDictationService.noServiceLogLine(sessionId: msg.sessionId, state: state))
            }

        default:
            break
        }
    }

    /// Keyed by PTT session so a schema-drifted stream — which fails on every
    /// one of its chunks — costs exactly one line per press, not one per chunk.
    nonisolated private static let audioChunkGate = LogTransitionGate<String>()

    /// The chunk didn't decode, so `sessionId` has to be dug out of the raw JSON
    /// leniently. A frame too broken to yield even that is keyed as "unknown",
    /// which still collapses a flood of identically-broken frames into one line.
    private func reportAudioChunkDecodeFailure(data: Data, error: Error) {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let session = (object?["sessionId"] as? String) ?? "unknown"
        // The cause must hold nothing that varies chunk-to-chunk — `data.count`
        // in here would make every chunk of one drifted stream compare unequal
        // and defeat the dedup entirely. `"\(error)"` has the same effect for a
        // truly malformed frame: JSONDecoder reports that as `dataCorrupted`,
        // which renders the JSONSerialization NSError underneath it, and an
        // NSError's userInfo prints in unstable key order. `StableCause` keys on
        // the fault's shape, which is stable for every DecodingError case.
        let cause = StableCause.text(for: error)
        guard Self.audioChunkGate.evaluate(session, cause: cause) == .report else { return }
        QuipLog.write(
            severity: .error, subsystem: "ws",
            message: "audio_chunk failed to decode (\(data.count) bytes) — dictation audio "
                   + "dropped for session \(session.prefix(8)): \(cause). Further identical "
                   + "failures in this session are suppressed.",
            to: LogPaths.webSocketPath
        )
    }

    /// UserDefaults key under which a given phone's preferences snapshot
    /// lives. Per-device so a household with two phones doesn't collide.
    private func phonePrefsKey(deviceID: String) -> String {
        "phonePrefs.\(deviceID)"
    }

    /// True when at least one authenticated phone has TTS switched on, per the
    /// `preferences_snapshot` it last synced (sent on every settings change).
    /// Phones default TTS off and drop `tts_audio` when it's off, so
    /// synthesizing for nobody just burns CPU and grows the Kokoro daemon.
    /// A client with no `device_identity` yet (older phone) counts as wanting
    /// TTS — the pre-gate behavior. No stored snapshot = phone default (off).
    @MainActor
    private func anyConnectedPhoneWantsTTS() -> Bool {
        webSocketServer.connectedClients.contains { client in
            guard client.isAuthenticated else { return false }
            guard let deviceID = client.deviceID else { return true }
            guard let blob = UserDefaults.standard.data(forKey: phonePrefsKey(deviceID: deviceID)),
                  let prefs = try? JSONDecoder().decode(PreferencesSnapshot.self, from: blob)
            else { return false }
            return prefs.ttsEnabled == true
        }
    }

    /// Phone (typically right after authenticating from a fresh install) is
    /// asking for any backup we have. Always respond — if no backup exists we
    /// send an empty snapshot so the phone knows to stop waiting.
    ///
    /// The reply goes to `connection` and nowhere else. Broadcasting it (the
    /// old shape) delivered the requesting device's settings to every
    /// connected phone, which then applied them over its own (US-014).
    @MainActor
    private func applyPreferencesRequest(_ msg: PreferenceRequestMessage, connection: NWConnection) {
        let blob = UserDefaults.standard.data(forKey: phonePrefsKey(deviceID: msg.deviceID))
        let reply = PreferenceRestoreRouting.reply(for: msg.deviceID, blob: blob)
        // Two very different states used to collapse into one branch — and
        // into one LIE. "No backup exists" is ordinary (fresh pairing). "A
        // backup exists but won't decode" means we're about to hand the phone
        // defaults and silently wipe its real settings — yet the old code
        // logged "no backup for device" for BOTH. Schema drift on
        // PreferencesSnapshot lands squarely here.
        switch reply.outcome {
        case .restored:
            print("[Quip] preferences_request: restoring snapshot for device \(msg.deviceID.prefix(8))")
        case .noBackup:
            print("[Quip] preferences_request: no backup for device \(msg.deviceID.prefix(8))")
        case .undecodable(let bytes, let error):
            QuipLog.write(
                severity: .error, subsystem: "prefs",
                message: "preferences_request: a backup EXISTS for device "
                       + "\(msg.deviceID.prefix(8)) (\(bytes) bytes) but failed to "
                       + "decode: \(error). Sending defaults — this phone's saved "
                       + "settings are being silently replaced.",
                to: LogPaths.webSocketPath
            )
        }
        webSocketServer.sendToClient(reply.message, connection: connection)
    }

    @MainActor
    private func setupWhisper() async {
        // @MainActor on the function keeps WhisperKit (non-Sendable) pinned to
        // main throughout — Swift 6 strict concurrency rejected the previous
        // form because `try await WhisperKit(...)` was nonisolated and the
        // result couldn't be sent back into MainActor.run.
        guard !whisperSetupInFlight else {
            appendWhisperDiagnostic("setup skipped — already in flight")
            return
        }
        whisperSetupInFlight = true
        defer { whisperSetupInFlight = false }

        whisperAttempt += 1
        appendWhisperDiagnostic("setup attempt=\(whisperAttempt) state=preparing")

        self.whisperStatusStore.state = .preparing
        self.broadcastWhisperStatus()

        #if canImport(WhisperKit)
        do {
            // WhisperKit isn't declared Sendable upstream, so Swift 6 refuses
            // to send the awaited result back into MainActor. The Sendable
            // shim below (file-scope) tells the compiler we vouch for it —
            // we only ever touch the kit on main from here on.
            //
            // Download the CoreML model into Application Support rather than
            // WhisperKit's default (~/Documents). On Macs with iCloud "Desktop
            // & Documents" sync, ~/Documents gets offloaded and the model files
            // are evicted to dataless placeholders — so WhisperKit fails at
            // launch with "model not found. please check the model or repo" and
            // the phone falls back to local dictation. Application Support is
            // never iCloud-synced, so the model stays resident.
            let modelBase = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Quip", isDirectory: true)
            try? FileManager.default.createDirectory(at: modelBase, withIntermediateDirectories: true)
            // Best model first (see `WhisperModelLadder`): large-v3 turbo, then
            // small.en, which is already on disk. base was dropped earlier for
            // mangling jargon (audit.log 2026-07-10 — "codex", model names,
            // inverted negations). One-shot decode at PTT release, so a bigger
            // model costs latency per utterance, not per chunk.
            appendWhisperDiagnostic("downloadBase=\(modelBase.path)")
            var loaded: WhisperKit?
            var lastError: Error?
            for name in WhisperModelLadder.models {
                do {
                    // Loads the model here, not at the first dictation: see
                    // `WhisperKitTranscriber.kitConfig`.
                    let loadStart = Date()
                    loaded = try await WhisperKit(
                        WhisperKitTranscriber.kitConfig(model: name, downloadBase: modelBase))
                    appendWhisperDiagnostic("model=\(name) loaded "
                        + "load_ms=\(Int((Date().timeIntervalSince(loadStart) * 1000).rounded()))")
                    break
                } catch {
                    lastError = error
                    appendWhisperDiagnostic("model=\(name) failed error=\(error)")
                }
            }
            guard let kit = loaded else {
                throw lastError ?? CocoaError(.featureUnsupported)
            }
            let transcriber = WhisperKitTranscriber(kit: kit)
            self.whisperService = WhisperDictationService(
                transcriber: transcriber,
                log: { appendWhisperDiagnostic($0) }
            ) { msg in
                // Hop back to Main to use the existing broadcast helper.
                DispatchQueue.main.async {
                    if let m = msg as? TranscriptResultMessage {
                        self.webSocketServer.broadcast(m)
                    }
                }
            }
            self.whisperStatusStore.state = .ready
            self.broadcastWhisperStatus()
            self.startWhisperReaper()
            self.whisperRetryTimer?.invalidate()
            self.whisperRetryTimer = nil
            appendWhisperDiagnostic("state=ready attempt=\(whisperAttempt)")
        } catch {
            // Log BOTH forms. `localizedDescription` is what the phone banner
            // shows and is often just "The operation couldn't be completed";
            // the interpolated error carries the concrete enum case, which is
            // the part that actually names the cause.
            appendWhisperDiagnostic("state=failed attempt=\(whisperAttempt) "
                + "error=\(error) localized=\(error.localizedDescription)")
            self.whisperStatusStore.state = .failed(message: error.localizedDescription)
            self.broadcastWhisperStatus()
            self.scheduleWhisperRetry()
        }
        #else
        appendWhisperDiagnostic("state=failed — WhisperKit not compiled in (canImport false)")
        self.whisperStatusStore.state = .failed(message: "WhisperKit not available")
        self.broadcastWhisperStatus()
        #endif
    }

    /// Backoff schedule for `setupWhisper` retries, in seconds. Capped rather
    /// than unbounded: if it has not come up within ~4 minutes the cause is
    /// structural (missing model, bad config) and hammering it will not help,
    /// but whisper.log will by then hold one line per attempt.
    private static let whisperRetryDelays: [TimeInterval] = [5, 15, 45, 120]

    @MainActor
    private func scheduleWhisperRetry() {
        whisperRetryTimer?.invalidate()
        whisperRetryTimer = nil

        let idx = whisperAttempt - 1
        guard idx < Self.whisperRetryDelays.count else {
            appendWhisperDiagnostic("giving up after \(whisperAttempt) attempts — "
                + "state stays .failed until relaunch")
            return
        }
        let delay = Self.whisperRetryDelays[idx]
        appendWhisperDiagnostic("retry scheduled in \(Int(delay))s")

        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            Task { @MainActor in await self.setupWhisper() }
        }
        RunLoop.main.add(timer, forMode: .common)
        whisperRetryTimer = timer
    }

    private func broadcastWhisperStatus() {
        webSocketServer.broadcast(WhisperStatusMessage(state: whisperStatusStore.state))
    }

    /// Q-90: whether launchd will bring this Quip back. Reading the agent
    /// runs launchctl, so it happens off the main thread.
    private func broadcastReliabilityStatus() {
        let launchedAt = QuipHeartbeat.shared.startedAt
        let server = webSocketServer
        DispatchQueue.global(qos: .utility).async {
            let status = ReliabilityReport.current(launchedAt: launchedAt)
            DispatchQueue.main.async { server.broadcast(status) }
        }
    }

    private func startWhisperReaper() {
        whisperReaper?.invalidate()
        whisperReaper = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { _ in
            DispatchQueue.main.async {
                self.whisperService?.purgeStaleSessions()
            }
        }
    }

    /// Enumerate every iTerm2 window (not just Quip-tracked ones), tag each
    /// with whether Quip is already tracking it, and broadcast the list so
    /// the phone's "attach existing" sheet can populate.
    @MainActor
    private func handleScanITermWindows() {
        // AppleScript enumeration can take 200-500ms on a busy Mac — push
        // off-main so we don't freeze the UI, then hop back to classify.
        Task.detached {
            let descriptors = WindowManager.fetchAllITermWindows()
            await MainActor.run {
                // Prune attached-session UUIDs that iTerm no longer knows
                // about. Only do this when iTerm returned at least one window
                // so a transient "iTerm not running" state doesn't wipe
                // persistence.
                let liveSessionIds = Set(descriptors.map(\.sessionId))
                self.windowManager.reconcileAttachedSessions(withLiveSessionIds: liveSessionIds)
                // After the prune, so a closed session cannot read as tracked.
                let trackedSessionIds = WindowManager.trackedITermSessionIds(
                    windows: self.windowManager.windows,
                    attached: self.windowManager.attachedSessionIds)
                let infos: [ITermWindowInfo] = descriptors.map { d in
                    ITermWindowInfo(
                        windowNumber: Int(d.windowNumber),
                        title: d.title,
                        sessionId: d.sessionId,
                        cwd: d.cwd,
                        isAlreadyTracked: trackedSessionIds.contains(d.sessionId),
                        isMiniaturized: d.isMiniaturized
                    )
                }
                print("[Quip] scan_iterm_windows: returning \(infos.count) windows (\(infos.filter(\.isAlreadyTracked).count) already tracked)")
                self.webSocketServer.broadcast(ITermWindowListMessage(windows: infos))
            }
        }
    }

    /// User picked a row in the scan sheet. Re-verify the window still
    /// exists (could've closed between scan and tap), promote it to a
    /// Quip-tracked window by enabling the matching ManagedWindow, persist
    /// the sessionId so the attachment survives Quip restarts, and
    /// Phone tapped a prompt — look up the body and inject it into the
    /// requested window via the existing keystrokeInjector path. Mirrors the
    /// Agent-aware `send_text` branch: Codex/Grok in iTerm2 need a real paste
    /// event while Claude/shell sessions still use the direct sendText path,
    /// and multi-line text follows `MultiLineSendPolicy` (US-008).
    /// pressReturn defaults to false so the user can review before submitting.
    /// (wishlist §57)
    @MainActor
    private func handlePastePrompt(_ msg: PastePromptMessage) {
        guard let template = promptLibrary.body(for: msg.id), !template.isEmpty else {
            print("[Quip] paste_prompt: unknown prompt id=\(msg.id)")
            // US-115 — was silent; a broadcast target waited out its deadline.
            webSocketServer.broadcast(ErrorMessage(reason: "Prompt paste failed: no prompt \"\(msg.id)\" on this Mac",
                                                   messageId: msg.messageId))
            return
        }
        let tRecv = Date()
        ensureITermSessionResolved(for: msg.windowId, onMissing: {
            self.webSocketServer.broadcast(ErrorMessage(reason: "Window no longer exists", messageId: msg.messageId))
        }) { window in
            let termApp = self.terminalAppForWindow(window)
            // Re-classified when the cache says `.shell`, as send_text does: a
            // stale `.shell` for a Claude window in iTerm2 made the multi-line
            // policy paste a prompt with no Return where it used to submit.
            let (cachedCliKind, cliKind) = self.routingCLIKind(for: msg.windowId)
            // Q-34b — fill {{name}} placeholders from this window, only when
            // the prompt asks for {{clipboard}}. An unfilled name stays literal.
            // The clipboard comes through the injector: in a broadcast an
            // earlier target's paste may already hold the pasteboard, and the
            // user's text is then the burst's snapshot, not what is live.
            let values = PromptVariables.values(
                for: template, folder: window.subtitle, windowName: window.name,
                agent: cliKind.rawValue, cwd: window.cwdPath, now: Date(),
                clipboard: { KeystrokeInjector.userClipboardString() })
            let (body, unresolved) = PromptTemplate.expand(template, values: values)
            if !unresolved.isEmpty {
                appendLatency("paste_prompt unresolved_vars=\(unresolved.joined(separator: ",")) prompt_id=\(msg.id)")
            }
            // US-116 — see send_text: a broadcast does not raise iTerm2 windows.
            if WindowRaisePolicy.shouldRaise(requested: msg.raiseWindow, terminalApp: termApp, isGenericApp: false,
                                             cgWindowNumber: window.windowNumber) {
                self.windowManager.focusWindow(msg.windowId)
            }
            // US-008 — a multi-line prompt (a {{clipboard}} of several lines,
            // say) never runs line by line in a shell, and never submits after
            // its first line in Terminal.app. The clipboard was read above,
            // before a paste route borrows it.
            let decision = MultiLineSendPolicy.decide(text: body, cliKind: cliKind,
                                                      terminalApp: termApp, pressReturn: msg.pressReturn)
            let route = decision.route
            let pasteBody = MultiLineSendPolicy.normalizedText(body)
            let multilineGuard = MultiLineSendPolicy.latencySuffix(
                requestedReturn: msg.pressReturn, decidedReturn: decision.pressReturn, text: body)
            let doInject: @MainActor (String?) async -> KeystrokeInjector.InjectionResult = { sessionId in
                if route == .pasteText {
                    return await self.keystrokeInjector.pasteText(
                        pasteBody, to: msg.windowId, pressReturn: decision.pressReturn,
                        terminalApp: termApp, iterm2SessionId: sessionId,
                        cgWindowNumber: window.windowNumber)
                } else {
                    return await self.keystrokeInjector.sendText(
                        pasteBody, to: msg.windowId, pressReturn: decision.pressReturn,
                        terminalApp: termApp, windowName: window.name,
                        cgWindowNumber: window.windowNumber, iterm2SessionId: sessionId)
                }
            }
            NSLog("[Quip] paste_prompt routing: %@ (cliKind=%@, term=%@, window=%@)",
                  route.rawValue, cliKind.rawValue, termApp.rawValue, msg.windowId)
            Task { @MainActor in
                let tStart = Date()
                var result = await doInject(window.iterm2SessionId)
                // (#1) Same self-heal as send_text: stale iTerm2 session id → refresh + retry once.
                var selfHealed = false
                if Self.shouldSelfHealStaleSession(result: result, terminalApp: termApp) {
                    let fetch = await AppleScriptRunner.offMain { WindowManager.fetchIterm2SessionIds() }
                    self.windowManager.applyIterm2SessionFetch(fetch)
                    if let refreshed = self.windowManager.windows.first(where: { $0.id == msg.windowId }),
                       let newId = refreshed.iterm2SessionId, newId != window.iterm2SessionId {
                        NSLog("[Quip] paste_prompt self-heal: refreshed iTerm2 session id for %@", msg.windowId)
                        selfHealed = true
                        result = await doInject(newId)
                    }
                }
                let injectMs = Int(Date().timeIntervalSince(tStart) * 1000)
                let totalMs = Int(Date().timeIntervalSince(tRecv) * 1000)
                let rid = msg.messageId?.uuidString.prefix(8) ?? "nil"
                appendLatency("paste_prompt rid=\(rid) path=\(route.rawValue) cli=\(cliKind.rawValue) cached_cli=\(cachedCliKind.rawValue) term=\(termApp.rawValue) success=\(result.success ? 1 : 0) prompt_id=\(msg.id) inject_ms=\(injectMs) total_ms=\(totalMs) self_heal=\(selfHealed ? 1 : 0)\(multilineGuard)")
                if !result.success {
                    print("[Quip] paste_prompt FAILED: \(result.error ?? "unknown")")
                }
                // US-115 — a paste is acked like a send_text, and a failure
                // names the request, so a broadcast can settle each target.
                let replies = InjectionReply.messages(result: result, messageId: msg.messageId, injectMs: injectMs,
                                                      totalMs: totalMs, path: route.rawValue,
                                                      failurePrefix: "Prompt paste failed")
                if let error = replies.error { self.webSocketServer.broadcast(error) }
                if let ack = replies.ack { self.webSocketServer.broadcast(ack) }
            }
        }
    }

    /// The CLI kind `send_text` and `paste_prompt` pick a route by, with the
    /// cached kind it started from (both go to latency.log). Why only `.shell`
    /// is re-classified is explained where `send_text` calls this.
    @MainActor
    private func routingCLIKind(for windowId: String) -> (cached: CLIKind, chosen: CLIKind) {
        let cached = terminalStateDetector.windowCLIKind[windowId]
        let chosen = Self.routingCLIKind(cached: cached) {
            terminalStateDetector.refreshCLIKind(for: windowId)
        }
        return (cached ?? .shell, chosen)
    }

    /// Pure half of `routingCLIKind(for:)`: a cached agent kind is trusted, and
    /// `.shell` or no kind at all is re-classified.
    nonisolated static func routingCLIKind(cached: CLIKind?, reclassify: () -> CLIKind) -> CLIKind {
        guard let cached, cached != .shell else { return reclassify() }
        return cached
    }

    /// Phone tapped "Sync from VibeCut". The read/map/replace pipeline lives in
    /// VibeCutSyncService (shared with the Settings → Prompts "Sync Now"
    /// button); this handler only adds the wire ack. `replaceVibeCutSet` fires
    /// the single `prompt_library` broadcast that refreshes the phone's catalog.
    /// One-way only; a failed or empty read leaves the inherited set untouched.
    @MainActor
    private func handleSyncVibeCut(_ msg: SyncVibeCutMessage) {
        let messageId = msg.messageId ?? UUID()
        Task { @MainActor in
            let (outcome, answered) = await vibeCutSyncService.sync(into: promptLibrary, trigger: "phone")
            if let error = outcome.error {
                print("[Quip] sync_vibecut: \(error) (\(outcome.skipped) skipped)")
            } else {
                print("[Quip] sync_vibecut: wrote \(outcome.synced) prompts (\(outcome.skipped) skipped, \(outcome.skippedPacks) pack files unreadable)")
            }
            self.webSocketServer.broadcast(SyncVibeCutAckMessage(
                messageId: messageId, syncedCount: outcome.synced,
                skippedCount: outcome.skipped, skippedPacks: outcome.skippedPacks,
                error: outcome.error,
                freshness: VibeCutSyncService.wire(answered).rawValue))
        }
    }

    /// Phone asked for the Mac's diagnostic log bundle. Build the zip on a
    /// detached task (zip can be 100-500ms), then base64-encode it back
    /// over the WebSocket as a `DiagnosticsBundleMessage`. Capped at
    /// 4 MiB pre-base64 so the round-trip stays comfortably under the
    /// 16 MiB WebSocket payload limit; oversize bundles set `errorReason`
    /// and the phone shows a "use Mac-side share button instead" hint.
    @MainActor
    private func handleRequestDiagnostics() {
        let cap = 4 * 1024 * 1024  // 4 MiB pre-base64
        Task.detached {
            do {
                let zipURL = try DiagnosticsBundle.makeZip(maxBytes: cap)
                defer { try? FileManager.default.removeItem(at: zipURL) }
                let zipData = try Data(contentsOf: zipURL)
                let base64 = zipData.base64EncodedString()
                let msg = DiagnosticsBundleMessage(
                    filename: zipURL.lastPathComponent,
                    sizeBytes: zipData.count,
                    data: base64
                )
                await MainActor.run {
                    self.webSocketServer.broadcast(msg)
                }
            } catch DiagnosticsBundleError.overSizeCap(let actual, let cap) {
                let msg = DiagnosticsBundleMessage(
                    filename: "",
                    sizeBytes: actual,
                    data: nil,
                    errorReason: "Logs too large (\(actual / 1_000_000) MB > \(cap / 1_000_000) MB cap). Use Mac-side share button."
                )
                await MainActor.run { self.webSocketServer.broadcast(msg) }
            } catch {
                let msg = DiagnosticsBundleMessage(
                    filename: "",
                    sizeBytes: 0,
                    data: nil,
                    errorReason: "Bundle failed: \(error.localizedDescription)"
                )
                await MainActor.run { self.webSocketServer.broadcast(msg) }
            }
        }
    }

    /// Phone asked for a tail snapshot of the three log files (text only,
    /// no zip). Read the last `bytesPerFile` bytes (clamped to 64 KiB max
    /// per file so a misbehaving phone can't pull whole logs), concatenate
    /// with `=== <filename> ===` headers, send back as a single
    /// `LogTailMessage`. Auto-fired by the iOS Connection diagnostics
    /// sheet on appear, so the user sees recent events without tapping
    /// the heavier "Get Mac logs" zip path.
    @MainActor
    private func handleRequestLogTail(_ msg: RequestLogTailMessage) {
        let perFileCap = min(max(msg.bytesPerFile, 1024), 64 * 1024)
        Task.detached {
            let logDir = LogPaths.directory
            let files = ["websocket.log", "push.log", "kokoro.log"]
            var combined = ""
            for name in files {
                let url = logDir.appendingPathComponent(name)
                guard let data = try? Data(contentsOf: url) else {
                    combined += "=== \(name) ===\n(missing or unreadable)\n\n"
                    continue
                }
                let tailStart = max(0, data.count - perFileCap)
                let tail = data.subdata(in: tailStart..<data.count)
                let text = String(data: tail, encoding: .utf8) ?? ""
                combined += "=== \(name) (\(data.count) bytes total, showing last \(tail.count)) ===\n"
                combined += text
                if !text.hasSuffix("\n") { combined += "\n" }
                combined += "\n"
            }
            let captured = ISO8601DateFormatter().string(from: Date())
            let response = LogTailMessage(
                text: combined,
                totalBytes: combined.utf8.count,
                capturedAt: captured
            )
            await MainActor.run { self.webSocketServer.broadcast(response) }
        }
    }

    /// broadcast a fresh layout so the phone's picker refreshes.
    @MainActor
    private func handleAttachITermWindow(windowNumber: Int, sessionId: String) {
        Task.detached {
            let descriptors = WindowManager.fetchAllITermWindows()
            // Capture the minimized flag on the target so we know whether we
            // need to un-minimize. CG's `.optionOnScreenOnly` scan excludes
            // minimized windows, so without un-minimizing first the attach
            // path can't find a ManagedWindow to enable.
            let target = descriptors.first { Int($0.windowNumber) == windowNumber && $0.sessionId == sessionId }
            if target?.isMiniaturized == true {
                print("[Quip] attach_iterm_window: target is minimized, un-minimizing first")
                _ = WindowManager.unminimizeITermWindow(windowNumber: windowNumber)
                // iTerm2 needs a moment to redraw the window on-screen before
                // the next CG snapshot will see it.
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            await self.finishAttachITermWindow(sessionId: sessionId, found: target != nil)
        }
    }

    /// Main-actor half of `handleAttachITermWindow`. A `@MainActor` method rather
    /// than a `MainActor.run` block because it has to AWAIT the session-id refresh
    /// (AppleScript), and `MainActor.run` takes a synchronous body.
    @MainActor
    private func finishAttachITermWindow(sessionId: String, found: Bool) async {
        guard found else {
            print("[Quip] attach_iterm_window DROPPED: window closed between scan and attach")
            webSocketServer.broadcast(ErrorMessage(reason: "Window no longer exists"))
            return
        }

        // Persist FIRST so the enable sticks even if the CG snapshot
        // hasn't matched this sessionId to a ManagedWindow yet.
        windowManager.markSessionAttached(sessionId: sessionId)

        // Force a fresh scan + session ID match so the ManagedWindow
        // for this iTerm window is populated and flagged enabled.
        windowManager.refreshWindowList()
        await windowManager.refreshIterm2SessionIds()

        if let target = windowManager.windows.first(where: { $0.iterm2SessionId == sessionId }) {
            windowManager.toggleWindow(target.id, enabled: true)
            print("[Quip] attach_iterm_window: promoted \(target.id) (sessionId=\(sessionId))")
        } else {
            // sessionId persisted — next snapshot will enable it.
            print("[Quip] attach_iterm_window: sessionId=\(sessionId) not yet in CG window list; will enable on next snapshot")
        }
        broadcastLayout()
    }

    /// Drives the "arrange horizontally/vertically" command coming from the
    /// phone. Mirrors MenuBarView's local "Arrange Windows" path: filter to
    /// enabled windows, pick the main display, hand over to LayoutCalculator
    /// + WindowManager.arrangeWindows. Layout enum is total so the
    /// switch in `LayoutMode.from(arrangeLayout:)` is exhaustive — no
    /// "unknown" path here. Decode-time rejection of unknown wire
    /// values lives in MessageCoder.decode (returns nil → caller logs).
    @MainActor
    private func handleArrangeWindows(layout: ArrangeLayout) {
        let mode = LayoutMode.from(arrangeLayout: layout)
        let enabled = windowManager.windows.filter(\.isEnabled)
        guard !enabled.isEmpty else {
            webSocketServer.broadcast(ErrorMessage(reason: "No enabled windows to arrange"))
            return
        }
        guard let display = windowManager.displays.first(where: { $0.isPrimary })
                ?? windowManager.displays.first else {
            webSocketServer.broadcast(ErrorMessage(reason: "No display available"))
            return
        }
        let frames = LayoutCalculator.calculate(mode: mode, windowCount: enabled.count)
        // `display.frame` is NSScreen space (bottom-left origin); the
        // Accessibility calls behind arrangeWindows are top-left origin. They
        // coincide only for the primary display, so a secondary display's rect
        // MUST be flipped through `cgFrame(for:)` or the windows land in the
        // primary's coordinate space.
        // `apply` flips through `layoutRect(for:area:)`; `.full` keeps the
        // phone's arrange on the display's whole frame, as before.
        var targetFrames: [String: NormalizedRect] = [:]
        for (index, window) in enabled.enumerated() where index < frames.count {
            targetFrames[window.id] = frames[index]
        }
        if !windowManager.apply(frames: targetFrames, on: display, area: .full, reason: .phone) {
            webSocketServer.broadcast(ErrorMessage(reason: "Grant Accessibility access to Quip in System Settings"))
            // Pop the Settings pane directly to the Accessibility list so the
            // user can grant in one click instead of hunting for it. Without
            // this, the error toast shows up every time they tap arrange with
            // no obvious way to fix it.
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// After spawning a window via duplicate_window, poll WindowManager for the
    /// newly-detected window id and tell the phone to switch its selection to
    /// it. Polls every 250ms for up to 3 seconds. WindowManager's own scan runs
    /// roughly every second, so the new window typically shows up within 1-2
    /// polls. Gives up silently if nothing new appears in the time budget.
    @MainActor
    private func selectNewWindowAfterSpawn(knownIds: Set<String>, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            // Force a window list refresh so we don't wait for the 2-second timer
            windowManager.refreshWindowList()
            let currentIds = Set(windowManager.windows.map(\.id))
            // Wishlist §23 race A: when three spawns fire inside ~2s, all three
            // pollers run with the same `knownIds` baseline and `subtracting`
            // returns OVERLAPPING new-id sets — every poller would race to
            // pick the same just-discovered window. SpawnedWindowPicker
            // excludes ids an earlier poller already claimed so each spawn
            // ends up selecting a distinct window (and the LAST spawn wins
            // the active-selection bid, which is what the user expects).
            let candidates = windowManager.windows.map {
                SpawnedWindowPicker.Candidate(id: $0.id, isTerminal: $0.isTerminal)
            }
            let pick = SpawnedWindowPicker.pick(
                currentIds: currentIds,
                knownIds: knownIds,
                claimed: claimedSpawnedIds,
                candidates: candidates
            )
            if let newId = pick.pickedId {
                claimedSpawnedIds.insert(newId)
                print("[Quip] spawn: new window detected \(newId), enabling + switching selection")
                windowManager.toggleWindow(newId, enabled: true)
                clientSelectedWindowId = newId
                windowManager.focusWindow(newId)
                broadcastLayout()
                webSocketServer.broadcast(SelectWindowMessage(windowId: newId))
            } else if attempt < 12 {
                selectNewWindowAfterSpawn(knownIds: knownIds, attempt: attempt + 1)
            } else {
                print("[Quip] duplicate_window: no new window detected after 3s, skipping auto-select")
            }
            // Drop claims for ids the WindowManager no longer knows about so
            // the set can't grow unbounded across long sessions.
            claimedSpawnedIds.formIntersection(currentIds)
        }
    }

    /// True when an injection failure looks like a stale iTerm2 session id (the
    /// session was recreated under the same window, so the cached id no longer
    /// matches). On hit, the caller should refresh the session-id map and
    /// retry the injection once before reporting failure to the phone.
    /// Inject text via `KeystrokeInjector.sendText` with the (#1) self-heal:
    /// if iTerm2 reports the cached session id was "not found", refresh the
    /// session-id map and retry once. Fire-and-forget — used by
    /// handleQuickAction's answer cases (press_y / press_n / select_N) plus
    /// press_return / clear_terminal / restart_claude.
    @MainActor
    private func injectQuickActionSendText(_ text: String, to wid: String, pressReturn: Bool,
                                           terminalApp: TerminalApp, windowName: String,
                                           cgWindowNumber: CGWindowID,
                                           iterm2SessionId: String?) async {
        var r = await keystrokeInjector.sendText(text, to: wid, pressReturn: pressReturn,
                                                 terminalApp: terminalApp, windowName: windowName,
                                                 cgWindowNumber: cgWindowNumber,
                                                 iterm2SessionId: iterm2SessionId)
        if QuipMacApp.shouldSelfHealStaleSession(result: r, terminalApp: terminalApp) {
            let fetch = await AppleScriptRunner.offMain { WindowManager.fetchIterm2SessionIds() }
            windowManager.applyIterm2SessionFetch(fetch)
            if let refreshed = windowManager.windows.first(where: { $0.id == wid }),
               let newId = refreshed.iterm2SessionId, newId != iterm2SessionId {
                NSLog("[Quip] quick_action self-heal: refreshed iTerm2 session id for %@", wid)
                r = await keystrokeInjector.sendText(text, to: wid, pressReturn: pressReturn,
                                                     terminalApp: terminalApp, windowName: windowName,
                                                     cgWindowNumber: cgWindowNumber,
                                                     iterm2SessionId: newId)
            }
        }
        if !r.success {
            webSocketServer.broadcast(ErrorMessage(reason: "Quick action failed: \(r.error ?? "unknown")"))
        }
    }

    nonisolated static func shouldSelfHealStaleSession(result: KeystrokeInjector.InjectionResult,
                                                       terminalApp: TerminalApp) -> Bool {
        guard !result.success, terminalApp == .iterm2 else { return false }
        // A quit app is not a stale session: refreshing ids or resending would
        // only launch it (Q-98).
        if result.kind == .appNotRunning { return false }
        // Prefer the structured kind (set by classifyAppleScriptError); fall
        // back to string for error paths that don't classify yet. (#4)
        if result.kind == .sessionNotFound { return true }
        return (result.error ?? "").localizedCaseInsensitiveContains("not found")
    }

    /// One-tap answer actions eligible for §3.2 prompt re-validation.
    nonisolated static func isAnswerAction(_ action: String) -> Bool {
        action == "press_y" || action == "press_n"
            || selectedOptionNumber(from: action) != nil
            || selectedOptionNumbers(from: action) != nil
            || answerTextToken(from: action) != nil
    }

    /// Parse a WORD answer to an inline bracketed prompt: `answer_text:all` →
    /// "all". Charset + length sanity here (defense-in-depth); the real gate is
    /// `answerStillValid`, which only injects a token the live prompt offers.
    /// Returns nil for any other action. (§18.3)
    nonisolated static func answerTextToken(from action: String) -> String? {
        let prefix = "answer_text:"
        guard action.hasPrefix(prefix) else { return nil }
        let raw = String(action.dropFirst(prefix.count))
        guard !raw.isEmpty, raw.count <= NumberedPromptDetector.inlineTokenMaxLength,
              raw.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." })
        else { return nil }
        return raw
    }

    /// Parse the shared dynamic in-app prompt action format. The wire string
    /// stays `select_N`, but N is not hard-coded to 1...9 so the phone can
    /// render and answer every detected numbered option.
    nonisolated static func selectedOptionNumber(from action: String) -> Int? {
        let prefix = "select_"
        guard action.hasPrefix(prefix) else { return nil }
        let raw = action.dropFirst(prefix.count)
        guard !raw.isEmpty,
              raw.allSatisfy(\.isNumber),
              let n = Int(raw),
              n >= 1,
              n <= NumberedPromptDetector.maxOptionNumber else {
            return nil
        }
        return n
    }

    /// Parse a MULTI-SELECT submit: `select_multi:1,3` → `[1, 3]`. The phone
    /// accumulates checkbox picks locally and sends them as one comma-separated
    /// submit. Returns nil for any other action or malformed payload. (§18.2)
    nonisolated static func selectedOptionNumbers(from action: String) -> [Int]? {
        let prefix = "select_multi:"
        guard action.hasPrefix(prefix) else { return nil }
        let raw = action.dropFirst(prefix.count)
        guard !raw.isEmpty else { return nil }
        var nums: [Int] = []
        for part in raw.split(separator: ",") {
            guard let n = Int(part), n >= 1, n <= NumberedPromptDetector.maxOptionNumber else { return nil }
            nums.append(n)
        }
        return nums.isEmpty ? nil : nums
    }

    /// Interactive checkbox multi-select is now driven by the Shared
    /// `MultiSelectSync.keystrokes(desired:liveContent:)` decision function,
    /// which diffs the phone's desired FINAL selection against the widget's
    /// live PRE-CHECKED set (US-004) — replacing the old
    /// `multiSelectChoreography(picks:)` that assumed an all-unchecked start at
    /// cursor option 1 and could flip an already-correct box the wrong way.

    /// Alternate strategy: press each pick's DIGIT to toggle it, then Return —
    /// for Ink widgets that support digit-toggle. Built + tested but NOT the
    /// shipped path (a digit that SUBMITS instead of toggling can't be safely
    /// probed at runtime); swap in once confirmed live on the target widget.
    /// Pure.
    nonisolated static func multiSelectDigitKeys(picks: [Int]) -> [String] {
        let sorted = picks.sorted()
        guard !sorted.isEmpty else { return [] }
        return sorted.map(String.init) + ["return"]
    }

    /// Pure decision: may we inject `action` given the prompt the phone saw
    /// (`expectedFingerprint`) versus what's on screen now (`liveContent`)?
    /// True only if the live prompt still hashes to the same value (and, for
    /// `select_N`, that N is still an offered option). Guards against
    /// answering a prompt the agent already moved past. (§3.2)
    nonisolated static func answerStillValid(action: String, expectedFingerprint: String,
                                             liveContent: String) -> Bool {
        guard let live = NumberedPromptDetector.fingerprint(in: liveContent),
              live == expectedFingerprint else {
            return false
        }
        // For a multi-select submit, every picked option must still be offered.
        // Deliberately the WIDE `detect`, not `answerableOptions`: a phone still
        // running an older build offers the free-text row as a chip, and a pick
        // of it should keep behaving as it does today rather than turn into a
        // confusing "Prompt changed — not sent".
        if let ns = selectedOptionNumbers(from: action) {
            guard let offered = NumberedPromptDetector.detect(in: liveContent) else { return false }
            return ns.allSatisfy { offered.contains($0) }
        }
        // For a word answer to an inline bracketed prompt, the token must still
        // be an offered option. (§18.3)
        if let tok = answerTextToken(from: action) {
            return NumberedPromptDetector.detectInlineOptions(in: liveContent)?.contains(tok) ?? false
        }
        // For a numbered answer, confirm N is still offered — as a line-prefixed
        // numbered option OR a digit token in an inline bracketed prompt. (§18.3)
        if let n = selectedOptionNumber(from: action) {
            if NumberedPromptDetector.detect(in: liveContent)?.contains(n) ?? false { return true }
            return NumberedPromptDetector.detectInlineOptions(in: liveContent)?.contains(String(n)) ?? false
        }
        return true  // press_y / press_n — fingerprint match is sufficient
    }

    /// How an uploaded image reaches a terminal window.
    enum ImageInjectionRoute: String {
        /// Put the image bytes on the clipboard and Cmd+V them in.
        case pasteImage
        /// Type the saved file's absolute path into the composer.
        case sendTextPath
    }

    /// Pure decision: clipboard-paste the image, or type its path?
    ///
    /// Codex's composer takes pasted image BYTES, which is why it got its own
    /// branch. But that route runs through `pasteImage`, and `pasteImage` can
    /// only drive iTerm2 — under Terminal.app it returned "Terminal.app does not
    /// accept pasted images" and the upload just failed, with the phone showing
    /// an error for a picture that had already been saved to disk.
    ///
    /// Measured on codex-cli 0.146.0: given a bare absolute path, Codex reads
    /// the file itself ("Viewed Image └ …/quip-test-image.png" → it described
    /// the picture). So Terminal.app + Codex falls back to the same typed-path
    /// route every other CLI uses instead of hard-failing. iTerm2 + Codex keeps
    /// pasting real bytes — that path is proven, and it attaches the image
    /// rather than relying on the model choosing to open the file.
    nonisolated static func imageInjectionRoute(cliKind: CLIKind,
                                                terminalApp: TerminalApp) -> ImageInjectionRoute {
        guard cliKind == .codex, terminalApp == .iterm2 else { return .sendTextPath }
        return .pasteImage
    }

    /// Pure decision: after typing a single option's digit (with NO Return),
    /// does the screen still need a Return?
    ///
    /// Interactive pickers act on the digit the moment it lands — a live probe
    /// had "2" answer Claude's single-select outright and "3" pick a model in
    /// Codex's `/model` AND advance to its next step — so an unconditional
    /// Return would answer whatever came next (it was quietly confirming Codex's
    /// default reasoning level). Return is warranted in exactly two cases:
    ///
    ///  • the same prompt is still on screen (`expectedFingerprint` still
    ///    matches) — a menu that wants the digit typed and entered;
    ///  • Claude's review step is up, which the user's tap already committed to.
    nonisolated static func shouldPressReturnAfterPick(liveContent: String,
                                                       expectedFingerprint: String) -> Bool {
        if NumberedPromptDetector.fingerprint(in: liveContent) == expectedFingerprint { return true }
        return NumberedPromptDetector.isSubmitConfirmPrompt(in: liveContent)
    }

    /// Re-scrape the window (background, AppleScript), and inject the answer
    /// only if `answerStillValid`; otherwise tell the phone the prompt
    /// changed. (§3.2)
    @MainActor
    private func revalidateAnswer(_ action: String, for window: ManagedWindow,
                                  expectedFingerprint: String) {
        let termApp = terminalAppForWindow(window)
        let wn = window.windowNumber
        let wname = window.name
        let wid = window.id
        let sessionId = window.iterm2SessionId
        let isTerminal = window.isTerminal
        guard let text: String = {
            switch action {
            case "press_y": return "y"
            case "press_n": return "n"
            default:
                if let ns = Self.selectedOptionNumbers(from: action), !ns.isEmpty {
                    // Multi-select: Claude's checkbox menu is model-emitted TEXT
                    // (verified on a live prompt — the user answers by typing
                    // their picks, e.g. "1, 3"). Type the picks as ONE
                    // comma-separated reply + one Return. NOT separate digit
                    // keystrokes — the input buffer would read "1"+"3" as the
                    // single number "13". (§18.2)
                    return ns.map(String.init).joined(separator: ", ")
                }
                // Inline bracketed word answer (§18.3) — type the chosen token
                // (`all` / `none` / `pick` / a branch name) + Return. Validated
                // against the live offered options in answerStillValid above.
                if let tok = Self.answerTextToken(from: action) {
                    return tok
                }
                if let n = Self.selectedOptionNumber(from: action) {
                    return String(n)
                }
                return nil
            }
        }() else { return }
        DispatchQueue.global(qos: .userInitiated).async { [keystrokeInjector, webSocketServer, windowManager] in
            // Reads target the exact window on both terminals now (Terminal.app
            // by CGWindowID, iTerm2 by session id), so what gets validated here
            // is the same window `focusWindow` raises below before injecting.
            let read: KeystrokeInjector.ContentRead = isTerminal
                ? keystrokeInjector.readContentDetailed(terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: sessionId)
                : .ok("")
            // Refusing to inject on a failed read is the right call — but it used
            // to arrive at the phone as "Prompt changed", which blames the prompt
            // for a screen we could not read. Same refusal, honest reason.
            if case .ok = read {} else {
                KokoroTTSDebug.log("answer revalidation skipped for \(wid): \(Self.readFailureReason(read))")
            }
            let content: String = { if case .ok(let c) = read { return c } else { return "" } }()
            let ok = Self.answerStillValid(action: action, expectedFingerprint: expectedFingerprint, liveContent: content)
            // #3 — re-fire a fresh push with the now-current options so the
            // user just taps again. Recompute now (still on bg) so the main
            // hop has them ready.
            let freshOptions = NumberedPromptDetector.answerableOptions(in: content)
            let freshIsYesNo = NumberedPromptDetector.detectYesNo(in: content)
            let freshFingerprint = NumberedPromptDetector.fingerprint(in: content)
            // Multi-select into Claude's INTERACTIVE checkbox widget must be
            // answered with keystrokes (space/arrow/Return), not typed text —
            // typing into the widget does nothing and the prompt never advances.
            let multiPicks = Self.selectedOptionNumbers(from: action)
            let interactiveMulti = multiPicks != nil
                && NumberedPromptDetector.isInteractiveMultiSelect(in: content)
            DispatchQueue.main.async {
                guard ok else {
                    print("[Quip] one-tap answer DROPPED (prompt changed): action=\(action) window=\(wid)")
                    webSocketServer.broadcast(ErrorMessage(reason: "Prompt changed — not sent"))
                    // Re-fire with fresh options when a numbered/y-n prompt is
                    // still on screen — closes the loop instead of dead-ending. (#3)
                    if freshFingerprint != nil, let win = windowManager.windows.first(where: { $0.id == wid }) {
                        self.pushNotificationService.notifyWaitingForInput(
                            windowId: wid, windowName: win.name, projectName: win.subtitle,
                            attentionCount: 1, selectedWindowId: self.clientSelectedWindowId,
                            options: freshOptions, isYesNo: freshIsYesNo,
                            promptFingerprint: freshFingerprint
                        )
                    }
                    return
                }
                // Q-89: Yes / No into an arrow menu — walk to the row.
                if action == "press_y" || action == "press_n" {
                    let answer: ArrowMenu.Answer = action == "press_y" ? .yes : .no
                    let plan = ArrowMenu.plan(answer, content: content, agentCLI: self.isAgentCLI(wid))
                    self.applyYesNoPlan(plan, answer: answer, windowId: wid,
                                        windowName: wname, sessionId: sessionId, termApp: termApp,
                                        cgWindowNumber: wn)
                    return
                }
                windowManager.focusWindow(wid)
                let delay = KeystrokeInjector.focusDelay(path: .quickAction, terminalApp: termApp,
                                                         iterm2SessionId: sessionId)
                // Interactive checkbox widget → space-toggle each pick + Return,
                // paced so the Ink TUI registers each key. NOT typed text.
                if interactiveMulti, let picks = multiPicks {
                    // Diff the desired FINAL selection against what the widget
                    // already PRE-CHECKED (live content) so we only toggle the
                    // boxes that differ — never flipping an already-correct box
                    // the wrong way. Replaces the old raw-toggle-from-empty
                    // choreography. (US-004)
                    let keys = MultiSelectSync.keystrokes(desired: Set(picks), liveContent: content)
                    let fire: () -> Void = {
                        Task { @MainActor in
                            await self.injectKeystrokeSequence(keys, to: wid, sessionId: sessionId,
                                                               termApp: termApp, cgWindowNumber: wn)
                            // Claude Code answers Submit with a review step
                            // ("Ready to submit your answers? ❯ 1. Submit
                            // answers / 2. Cancel"). The user already committed
                            // by tapping Submit on the phone, so finish it —
                            // but only after SEEING that screen, never by
                            // firing a blind extra Return.
                            await self.confirmSubmitIfShown(windowId: wid, sessionId: sessionId,
                                                            termApp: termApp, cgWindowNumber: wn,
                                                            isTerminal: isTerminal)
                        }
                    }
                    if delay == 0 { fire() }
                    else { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { fire() } }
                    return
                }
                // An INTERACTIVE picker (one carrying a cursor marker) acts on the
                // digit the instant it arrives — verified live on both dialects:
                // typing "2" into Claude's single-select answered the question
                // outright, and typing "3" into Codex's `/model` picker selected
                // that model AND advanced to its next step. An unconditional
                // trailing Return therefore lands in whatever screen came next,
                // where it silently confirmed Codex's default reasoning level.
                // So: type the digit alone here, then decide what (if anything)
                // still needs a Return by LOOKING at the screen.
                let interactivePick = Self.selectedOptionNumber(from: action) != nil
                    && NumberedPromptDetector.cursorOption(in: content) != nil
                let doInject: @MainActor (String?) async -> KeystrokeInjector.InjectionResult = { sid in
                    await keystrokeInjector.sendText(text, to: wid, pressReturn: !interactivePick,
                                                     terminalApp: termApp,
                                                     windowName: wname, cgWindowNumber: wn, iterm2SessionId: sid)
                }
                let injectWithSelfHeal: @MainActor () async -> Void = {
                    var r = await doInject(sessionId)
                    // (#1) Self-heal: stale iTerm2 session id → refresh + retry once.
                    if QuipMacApp.shouldSelfHealStaleSession(result: r, terminalApp: termApp) {
                        let fetch = await AppleScriptRunner.offMain { WindowManager.fetchIterm2SessionIds() }
                        windowManager.applyIterm2SessionFetch(fetch)
                        if let refreshed = windowManager.windows.first(where: { $0.id == wid }),
                           let newId = refreshed.iterm2SessionId, newId != sessionId {
                            NSLog("[Quip] revalidateAnswer self-heal: refreshed iTerm2 session id for %@", wid)
                            r = await doInject(newId)
                        }
                    }
                    if !r.success {
                        let reason = r.error ?? "unknown injection failure"
                        webSocketServer.broadcast(ErrorMessage(reason: "One-tap answer failed: \(reason)"))
                        return
                    }
                    if interactivePick {
                        await self.commitPickIfNeeded(windowId: wid, sessionId: sessionId,
                                                      termApp: termApp, cgWindowNumber: wn,
                                                      isTerminal: isTerminal,
                                                      expectedFingerprint: expectedFingerprint)
                    }
                }
                if delay == 0 { Task { await injectWithSelfHeal() } }
                else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        Task { await injectWithSelfHeal() }
                    }
                }
            }
        }
    }

    /// Send a paced sequence of keystrokes (e.g. the multi-select choreography
    /// "down/space/…/return") into a terminal window, one key at a time with a
    /// small gap so the Ink TUI registers each before the next. Aborts + reports
    /// if any key fails to inject.
    ///
    /// Sequential `await`s in one task, so ordering is guaranteed: the widget
    /// toggles in the order `MultiSelectSync` computed them or not at all. (The
    /// gap now sits BETWEEN completions rather than between scheduled starts —
    /// same choreography, and it can no longer compress if a key runs slow.)
    /// Finish a single-option pick after the digit was typed WITHOUT a Return.
    /// Re-reads the screen and presses Return only when it still needs one:
    ///
    ///  • the same prompt is still up (its fingerprint is unchanged) — a menu
    ///    that wants the digit typed and entered, so commit it;
    ///  • Claude's review step appeared — commit that.
    ///
    /// Anything else means the digit already answered (both interactive dialects
    /// act on it immediately) and a Return here would answer the NEXT prompt.
    @MainActor
    private func commitPickIfNeeded(windowId: String, sessionId: String?,
                                    termApp: TerminalApp, cgWindowNumber: CGWindowID,
                                    isTerminal: Bool, expectedFingerprint: String) async {
        guard isTerminal else { return }
        guard let content = await readContentOffMain(termApp: termApp, cgWindowNumber: cgWindowNumber,
                                                     sessionId: sessionId),
              Self.shouldPressReturnAfterPick(liveContent: content,
                                              expectedFingerprint: expectedFingerprint) else { return }
        _ = await keystrokeInjector.sendKeystroke("return", to: windowId, terminalApp: termApp,
                                                  cgWindowNumber: cgWindowNumber, iterm2SessionId: sessionId)
    }

    /// Re-read a terminal window's live content after giving the TUI a beat to
    /// repaint. AppleScript stays off the main thread.
    @MainActor
    private func readContentOffMain(termApp: TerminalApp, cgWindowNumber: CGWindowID,
                                    sessionId: String?) async -> String? {
        try? await Task.sleep(nanoseconds: 500_000_000)
        let injector = keystrokeInjector
        return await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: injector.readContent(terminalApp: termApp,
                                                            cgWindowNumber: cgWindowNumber,
                                                            iterm2SessionId: sessionId))
            }
        }
    }

    /// Re-read the window and, if it now shows the multi-select review step with
    /// the cursor on "Submit answers", press Return once to commit. Reads on a
    /// background queue (AppleScript off the main thread) and no-ops for any
    /// other screen — a mis-timed Return here would answer whatever prompt
    /// happened to be up. (§18.2)
    @MainActor
    private func confirmSubmitIfShown(windowId: String, sessionId: String?,
                                      termApp: TerminalApp, cgWindowNumber: CGWindowID,
                                      isTerminal: Bool) async {
        guard isTerminal else { return }
        // The review screen replaces the widget one render after Return, so the
        // read waits a beat (readContentOffMain) before looking.
        guard let content = await readContentOffMain(termApp: termApp, cgWindowNumber: cgWindowNumber,
                                                     sessionId: sessionId),
              NumberedPromptDetector.isSubmitConfirmPrompt(in: content) else { return }
        _ = await keystrokeInjector.sendKeystroke("return", to: windowId, terminalApp: termApp,
                                                  cgWindowNumber: cgWindowNumber, iterm2SessionId: sessionId)
    }

    @MainActor
    private func injectKeystrokeSequence(_ keys: [String],
                                         to windowId: String, sessionId: String?,
                                         termApp: TerminalApp, cgWindowNumber: CGWindowID,
                                         gap: TimeInterval = 0.12) async {
        for (index, key) in keys.enumerated() {
            if index > 0 {
                try? await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000))
            }
            let r = await keystrokeInjector.sendKeystroke(key, to: windowId, terminalApp: termApp,
                                                          cgWindowNumber: cgWindowNumber, iterm2SessionId: sessionId)
            guard r.success else {
                webSocketServer.broadcast(ErrorMessage(reason: "Key '\(key)' failed: \(r.error ?? "unknown")"))
                return
            }
        }
    }

    /// Q-89: Yes / No without a prompt fingerprint. Reads the window first: a
    /// menu with a Yes/No row is answered with arrows + Return (a typed `y`
    /// does nothing there); a menu without the asked-for row gets nothing and
    /// an error; anything else gets `y` / `n` + Return, as before.
    @MainActor
    private func answerYesNo(_ answer: ArrowMenu.Answer, for window: ManagedWindow) {
        let termApp = terminalAppForWindow(window)
        let wn = window.windowNumber
        let wname = window.name
        let wid = window.id
        let sessionId = window.iterm2SessionId
        let isTerminal = window.isTerminal
        let agentCLI = isAgentCLI(wid)
        DispatchQueue.global(qos: .userInitiated).async { [keystrokeInjector] in
            let read: KeystrokeInjector.ContentRead = isTerminal
                ? keystrokeInjector.readContentDetailed(terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: sessionId)
                : .ok("")
            let content: String = { if case .ok(let c) = read { return c } else { return "" } }()
            let plan = ArrowMenu.plan(answer, content: content, agentCLI: agentCLI)
            DispatchQueue.main.async {
                self.applyYesNoPlan(plan, answer: answer, windowId: wid, windowName: wname,
                                    sessionId: sessionId, termApp: termApp, cgWindowNumber: wn)
            }
        }
    }

    /// Arrows are only for agent CLIs: in a shell, ↑ + Return re-runs history.
    @MainActor
    private func isAgentCLI(_ windowId: String) -> Bool {
        guard let kind = terminalStateDetector.windowCLIKind[windowId] else { return false }
        return kind != .shell
    }

    @MainActor
    private func applyYesNoPlan(_ plan: ArrowMenu.Plan, answer: ArrowMenu.Answer, windowId wid: String,
                                windowName wname: String, sessionId: String?,
                                termApp: TerminalApp, cgWindowNumber wn: CGWindowID) {
        let word = answer == .yes ? "Yes" : "No"
        if case .noMatchingRow = plan {
            webSocketServer.broadcast(ErrorMessage(reason: "No \"\(word)\" on screen — not sent"))
            return
        }
        windowManager.focusWindow(wid)
        let delay = KeystrokeInjector.focusDelay(path: .quickAction, terminalApp: termApp, iterm2SessionId: sessionId)
        let fire: () -> Void = {
            Task { @MainActor in
                if case .keys(let keys) = plan {
                    await self.injectKeystrokeSequence(keys, to: wid, sessionId: sessionId,
                                                       termApp: termApp, cgWindowNumber: wn)
                } else {
                    await self.injectQuickActionSendText(answer == .yes ? "y" : "n", to: wid, pressReturn: true,
                                                         terminalApp: termApp, windowName: wname,
                                                         cgWindowNumber: wn, iterm2SessionId: sessionId)
                }
            }
        }
        if delay == 0 { fire() } else { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { fire() } }
    }

    @MainActor
    private func handleQuickAction(_ action: String, for window: ManagedWindow,
                                   promptFingerprint: String? = nil) {
        // §3.2 — re-validate one-tap answers carrying a fingerprint before
        // injecting. nil fingerprint (older phones / in-app non-Labs taps /
        // non-answer actions) falls straight through to the legacy path.
        if let fp = promptFingerprint, Self.isAnswerAction(action) {
            revalidateAnswer(action, for: window, expectedFingerprint: fp)
            return
        }
        let termApp = terminalAppForWindow(window)
        let wid = window.id
        let wn = window.windowNumber
        let wname = window.name
        // Focus the target window first so keystrokes land in the right place
        if action != "toggle_enabled" {
            windowManager.focusWindow(wid)
        }
        // A generic app (Slack, Xcode, a browser…) has no PTY and no
        // AppleScript terminal vocabulary. Route the keys that still make
        // sense through System Events on ITS pid, and refuse the shell-only
        // verbs out loud — the alternative is typing "/clear" into a chat box.
        if !isFirstClassHost(window), action != "toggle_enabled" {
            if let key = Self.genericAppQuickActionKeys[action] {
                let pid = window.pid
                let app = window.app
                Task { @MainActor in
                    let r = await self.keystrokeInjector.sendKeystrokeToApp(
                        key, to: wid, pid: pid, appName: app)
                    if !r.success {
                        self.webSocketServer.broadcast(
                            ErrorMessage(reason: "\(app): \(r.error ?? "keystroke failed")"))
                    }
                }
            } else {
                webSocketServer.broadcast(
                    ErrorMessage(reason: "\(window.app) is not a terminal — '\(action)' needs a terminal window"))
            }
            return
        }
        // 200ms lets windowManager.focusWindow's AX raise propagate before the
        // keystroke AppleScript fires — but only when we're falling back to
        // the front-window/System-Events path. When iTerm2 session-write has
        // a real session UUID, the keystroke targets the session directly and
        // can fire immediately. Skipping the 200ms there is the single biggest
        // button-latency win.
        let injectionDelay = KeystrokeInjector.focusDelay(
            path: .quickAction, terminalApp: termApp,
            iterm2SessionId: window.iterm2SessionId
        )
        // Every injection below is AppleScript, and every one of them is now
        // awaited rather than run inline: a quick action must not park the main
        // thread on the shared serial queue (see `AppleScriptRunner`). The delay
        // still schedules on main, so the focus-raise settling time is unchanged.
        let runAfterDelay: (@escaping @MainActor () async -> Void) -> Void = { work in
            if injectionDelay == 0 { Task { await work() } }
            else {
                DispatchQueue.main.asyncAfter(deadline: .now() + injectionDelay) {
                    Task { await work() }
                }
            }
        }
        if let selectedOption = Self.selectedOptionNumber(from: action) {
            runAfterDelay {
                await self.injectQuickActionSendText(String(selectedOption), to: wid, pressReturn: true,
                                                     terminalApp: termApp, windowName: wname,
                                                     cgWindowNumber: wn,
                                                     iterm2SessionId: window.iterm2SessionId)
            }
            return
        }
        switch action {
        case "press_return":
            // Use sendText's direct iTerm2/Terminal AppleScript path (empty text
            // + newline) rather than System Events keystroke. Volume-PTT uses the
            // same path reliably; the System Events path races the AX raise and
            // drops Return on iTerm2 when multiple windows are open.
            runAfterDelay {
                await self.injectQuickActionSendText("", to: wid, pressReturn: true, terminalApp: termApp, windowName: wname, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        case "press_ctrl_c":
            runAfterDelay {
                await keystrokeInjector.sendKeystroke("ctrl+c", to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        case "press_ctrl_d":
            runAfterDelay {
                await keystrokeInjector.sendKeystroke("ctrl+d", to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        case "press_escape":
            runAfterDelay {
                await keystrokeInjector.sendKeystroke("escape", to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        case "press_tab":
            runAfterDelay {
                await keystrokeInjector.sendKeystroke("tab", to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        // Q-89: walk a menu that has no numbers to type.
        case "press_up", "press_down":
            let key = action == "press_up" ? "up" : "down"
            runAfterDelay {
                await keystrokeInjector.sendKeystroke(key, to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        case "press_right":
            // Legacy wire name, current semantics: re-scrape the live buffer,
            // then use Tab for a marker-only agent placeholder (for example
            // `› Ask Codex to do anything`) or Right-arrow for a shell ghost
            // completion. A tap that raced the screen must inject neither.
            let sessionId = window.iterm2SessionId
            let isTerminal = window.isTerminal
            DispatchQueue.global(qos: .userInitiated).async { [keystrokeInjector] in
                let read: KeystrokeInjector.ContentRead = isTerminal
                    ? keystrokeInjector.readContentDetailed(terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: sessionId)
                    : .ok("")
                let content: String = { if case .ok(let c) = read { return c } else { return "" } }()
                guard let acceptanceKey = AutosuggestDetector.acceptanceKey(liveContent: content) else {
                    // "no autosuggestion" and "we could not read the screen" are
                    // different facts, and `print` reaches neither ~/Library/Logs/
                    // Quip nor the unified log — so this used to be recorded
                    // nowhere at all.
                    if case .ok = read {
                        KokoroTTSDebug.log("press_right DROPPED for \(wid): no autosuggestion on screen at inject time")
                    } else {
                        KokoroTTSDebug.log("press_right DROPPED for \(wid): \(Self.readFailureReason(read))")
                    }
                    return
                }
                // Only the DROP was recorded, so a press_right that reached
                // the Mac and injected left no trace anywhere — which made
                // "the button does nothing" impossible to split into "never
                // arrived", "arrived and was dropped" and "arrived, injected,
                // and the app ignored the key".
                KokoroTTSDebug.log("press_right accepted for \(wid): injecting \(acceptanceKey)")
                DispatchQueue.main.async {
                    let fire: () -> Void = {
                        Task { @MainActor in
                            let result = await keystrokeInjector.sendKeystroke(acceptanceKey, to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: sessionId)
                            KokoroTTSDebug.log("press_right injected \(acceptanceKey) for \(wid): success=\(result.success ? 1 : 0)"
                                               + (result.error.map { " error=\($0)" } ?? ""))
                        }
                    }
                    if injectionDelay == 0 { fire() }
                    else { DispatchQueue.main.asyncAfter(deadline: .now() + injectionDelay) { fire() } }
                }
            }
        case "press_backspace":
            runAfterDelay {
                await keystrokeInjector.sendKeystroke("backspace", to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        case "press_shift_tab":
            // Single Shift+Tab press — manual override / fallback when the
            // detected mode is unreliable. set_*_mode actions below use
            // detected mode to compute exact press count.
            runAfterDelay {
                await keystrokeInjector.sendKeystroke("shift+tab", to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        case "set_plan_mode":
            cycleClaudeMode(to: .plan, for: window)
        case "set_auto_accept_mode":
            cycleClaudeMode(to: .autoAccept, for: window)
        case "set_normal_mode":
            cycleClaudeMode(to: .normal, for: window)
        // Ctrl+U — readline "kill to start of line." Wipes the current
        // prompt input in one keystroke instead of holding backspace.
        case "clear_input":
            runAfterDelay {
                await keystrokeInjector.sendKeystroke("ctrl+u", to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        case "press_y":
            answerYesNo(.yes, for: window)
        // §38 scrollback navigation (iTerm2-only). Phone scrolls; Mac
        // sends the iTerm2 menu shortcut for the corresponding action.
        // Scrollback state lives on the Mac side — the next screenshot
        // capture will reflect the scrolled viewport, no extra plumbing.
        case "scroll_page_up", "scroll_page_down", "scroll_top", "scroll_bottom":
            guard termApp == .iterm2 else {
                webSocketServer.broadcast(ErrorMessage(reason: "Scrollback only supported in iTerm2 windows"))
                break
            }
            let dir: KeystrokeInjector.ScrollDirection = {
                switch action {
                case "scroll_page_up":   return .pageUp
                case "scroll_page_down": return .pageDown
                case "scroll_top":       return .top
                default:                 return .bottom // scroll_bottom
                }
            }()
            runAfterDelay {
                await keystrokeInjector.iterm2Scroll(dir, to: wid, iterm2SessionId: window.iterm2SessionId)
            }
        case "press_n":
            answerYesNo(.no, for: window)
        case "clear_terminal":
            runAfterDelay {
                await self.injectQuickActionSendText("/clear", to: wid, pressReturn: true, terminalApp: termApp, windowName: wname, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        case "restart_claude":
            runAfterDelay {
                await keystrokeInjector.sendKeystroke("ctrl+c", to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
                // 0.5s for the interrupted shell to get its prompt back before
                // `claude` is typed at it.
                try? await Task.sleep(nanoseconds: 500_000_000)
                await self.injectQuickActionSendText("claude", to: wid, pressReturn: true, terminalApp: termApp, windowName: wname, cgWindowNumber: wn, iterm2SessionId: window.iterm2SessionId)
            }
        case "toggle_enabled":
            let newEnabled = !window.isEnabled
            windowManager.toggleWindow(window.id, enabled: newEnabled)
            // If the user is turning off a window that was previously attached,
            // also drop it from the persistent attached set — otherwise the
            // next snapshot's `enableAttachedWindows()` will re-enable it and
            // the toggle "doesn't stick." Turning ON doesn't add to the set;
            // only the explicit Attach Existing flow promotes a sessionId.
            if !newEnabled, let sid = window.iterm2SessionId {
                windowManager.markSessionDetached(sessionId: sid)
            }
        default: break
        }
    }

    /// Send the right number of Shift+Tab presses to land Claude Code on `target`
    /// in the cycle (normal → autoAccept → plan → normal). When the current mode
    /// is unknown (detector hasn't found an indicator yet, or it's been pruned),
    /// we send ZERO presses and broadcast an `ErrorMessage` to the phone — better
    /// than blind-pressing and ending up in the wrong mode. The phone-side toast
    /// tells the user to use the manual `press_shift_tab` action instead.
    @MainActor
    private func cycleClaudeMode(to target: ClaudeMode, for window: ManagedWindow) {
        // The mode scanner only emits a positive value for plan / autoAccept
        // (those have visible indicator strings). Normal mode has no indicator,
        // so the detector returns nil for it — same nil value it returns when
        // Claude isn't running at all. Disambiguate via `windowsWithClaudeProcess`:
        // if Claude IS running and no indicator was found, the window is in normal
        // mode by elimination. Without this fallback the plan-mode button refused
        // to press whenever the user was starting from a fresh normal-mode prompt.
        let detected = claudeModeDetector.windowModes[window.id]
        let claudeRunning = terminalStateDetector.windowsWithClaudeProcess.contains(window.id)
        let current: ClaudeMode
        if let detected {
            current = detected
        } else if claudeRunning {
            current = .normal
        } else {
            let err = ErrorMessage(reason: "Claude doesn't appear to be running in \(window.name) — start it (`claude`) or press Shift+Tab manually.")
            webSocketServer.broadcast(err)
            return
        }

        let presses = ClaudeMode.shiftTabPresses(from: current, to: target)
        if presses == 0 { return }

        let termApp = terminalAppForWindow(window)
        let wid = window.id
        let wn = window.windowNumber
        let sid = window.iterm2SessionId

        // Stagger the presses by 80ms so Claude Code's TUI has time to redraw
        // between each Shift+Tab. Without the gap, tightly-coupled presses can
        // get coalesced and the cycle indicator skips a step. One task with
        // sequential awaits, so press N+1 can't overtake press N (each press is
        // an AppleScript that main now awaits rather than blocks on).
        Task { @MainActor [keystrokeInjector] in
            for i in 0..<presses {
                if i > 0 { try? await Task.sleep(nanoseconds: 80_000_000) }
                await keystrokeInjector.sendKeystroke("shift+tab", to: wid, terminalApp: termApp, cgWindowNumber: wn, iterm2SessionId: sid)
            }
        }
    }

    /// Auto-track enabled terminal windows with the state detector
    /// Poll the terminal until its content is unchanged across two reads, indicating
    /// Claude has finished streaming tokens. Waits up to `maxWaitSeconds` total.
    /// Completion fires on main with the stable content, or nil if timeout.
    @MainActor
    private func waitForStableContent(termApp: TerminalApp, windowNumber: CGWindowID,
                                      iterm2SessionId: String? = nil,
                                      pollInterval: TimeInterval = 0.2,
                                      maxWaitSeconds: TimeInterval = 2.5,
                                      completion: @Sendable @escaping (ContentSettleOutcome) -> Void) {
        // An iTerm2 window with no session id has nothing to target: every read
        // would return nil and we would spend the full settle window proving it.
        // Answer immediately, and name the real cause.
        if termApp == .iterm2 && iterm2SessionId == nil {
            DispatchQueue.main.async { completion(.noSessionId) }
            return
        }
        // Run the heavy AppleScript reads on a background thread so they
        // don't block main and starve tunnel message delivery.
        DispatchQueue.global(qos: .userInitiated).async { [keystrokeInjector] in
            let deadline = Date().addingTimeInterval(maxWaitSeconds)
            // Tracked rather than inferred from the content: a successful read
            // of an empty buffer is NOT a failed read, and conflating the two is
            // the whole reason this type exists. `readContentDetailed` is what
            // keeps a stale session id out of both buckets.
            var anyReadSucceeded = false
            var lastReadWasSessionGone = false
            func read() -> String {
                switch keystrokeInjector.readContentDetailed(terminalApp: termApp,
                                                             cgWindowNumber: windowNumber,
                                                             iterm2SessionId: iterm2SessionId) {
                case .ok(let content):
                    anyReadSucceeded = true
                    lastReadWasSessionGone = false
                    return content
                case .sessionGone:
                    // Only the LAST read decides: a session that came back
                    // (self-heal landed mid-window) must not be reported gone.
                    lastReadWasSessionGone = true
                    return ""
                case .failed, .appNotRunning:
                    lastReadWasSessionGone = false
                    return ""
                }
            }

            var previous = read()

            while true {
                Thread.sleep(forTimeInterval: pollInterval)
                let current = read()
                if current == previous && !current.isEmpty {
                    DispatchQueue.main.async { completion(.stable(current)) }
                    return
                }
                if Date() >= deadline {
                    let outcome = ContentSettleOutcome.atDeadline(finalContent: current,
                                                                 anyReadSucceeded: anyReadSucceeded,
                                                                 sessionGone: lastReadWasSessionGone)
                    DispatchQueue.main.async { completion(outcome) }
                    return
                }
                previous = current
            }
        }
    }

    /// Compute what's new since last TTS. Returns empty if nothing changed.
    /// On first call for a window (no high-water mark), seeds the mark and returns empty
    /// so we don't read back old content from before the app started.
    @MainActor
    private func computeDelta(windowId: String, newContent: String) -> String {
        guard let previous = outputHighWaterMarks[windowId] else {
            // First time seeing this window — seed the mark, don't TTS old content
            return ""
        }
        // If content hasn't changed, nothing to speak
        if newContent == previous { return "" }
        // Take the last 25 lines — the Python filter handles stripping UI chrome
        let newLines = newContent.components(separatedBy: "\n")
        return Array(newLines.suffix(25)).joined(separator: "\n")
    }

    /// One queued resolve waiting behind an in-flight iTerm2 session refresh
    /// for the same windowId. (review #1)
    private struct PendingResolve {
        let perform: @MainActor @Sendable (ManagedWindow) -> Void
        let onMissing: (@MainActor @Sendable () -> Void)?
    }

    /// Ensure the window's iTerm2 session UUID is resolved before we
    /// fire keystroke/text injection. When the Mac just launched (or an
    /// iTerm2 window was created a split-second ago), `iterm2SessionId`
    /// is still nil because the AppleScript that matches session UUIDs
    /// to CG bounds runs on the subtitle-refresh cycle, not on window
    /// discovery. Without this guard the phone sees a red toast like
    /// "iTerm2 session not yet mapped for window …" for the first
    /// handful of seconds after launch. This kicks a one-shot session
    /// refresh off-main and retries the injection with the freshly
    /// resolved window. For Terminal.app or already-mapped windows the
    /// callback runs synchronously on main with zero latency.
    ///
    /// This also centralizes the window existence-check (callers no longer
    /// pre-guard) and serializes concurrent resolves for the same windowId so
    /// a burst of taps can't reorder behind racing background fetches.
    /// (review #1/#2/#3/#6/#8)
    @MainActor
    private func ensureITermSessionResolved(
        for windowId: String,
        onMissing: (@MainActor @Sendable () -> Void)? = nil,
        perform: @escaping @MainActor @Sendable (ManagedWindow) -> Void
    ) {
        guard let window = windowManager.windows.first(where: { $0.id == windowId }) else {
            reportResolveMiss(windowId, stage: "before resolve", onMissing: onMissing)
            return
        }
        let needsResolve = window.bundleId == TerminalApp.iterm2.bundleIdentifier
            && window.iterm2SessionId == nil
        if !needsResolve {
            perform(window)
            return
        }
        // (review #1/#8) Coalesce concurrent resolves for the SAME window: if a
        // refresh is already in flight, queue this action behind it in tap order
        // rather than kicking a second racing fetch whose completion could land
        // out of order.
        if iterm2ResolveInFlight.contains(windowId) {
            pendingIterm2Resolves[windowId, default: []].append(
                PendingResolve(perform: perform, onMissing: onMissing))
            return
        }
        iterm2ResolveInFlight.insert(windowId)
        DispatchQueue.global(qos: .userInitiated).async {
            let fetch = WindowManager.fetchIterm2SessionIds()
            Task { @MainActor in
                // A `.failed` fetch is dropped rather than applied, so this
                // heal path can no longer be the thing that unmaps the window
                // it was called to resolve.
                self.windowManager.applyIterm2SessionFetch(fetch)
                self.iterm2ResolveInFlight.remove(windowId)
                let queued = self.pendingIterm2Resolves.removeValue(forKey: windowId) ?? []
                guard let refreshed = self.windowManager.windows.first(where: { $0.id == windowId }) else {
                    self.reportResolveMiss(windowId, stage: "during session-id refresh", onMissing: onMissing)
                    for p in queued {
                        self.reportResolveMiss(windowId, stage: "during session-id refresh", onMissing: p.onMissing)
                    }
                    return
                }
                perform(refreshed)
                for p in queued { p.perform(refreshed) }
            }
        }
    }

    /// Refresh the iTerm2 session map after a read discovered a stale id.
    ///
    /// `ensureITermSessionResolved` only covers windows whose id is *nil* — a
    /// window that still holds a non-nil id that no longer resolves never
    /// reaches it, so before this the map stayed stale until some unrelated poll
    /// happened to correct it. Fetch failures are dropped by
    /// `applyIterm2SessionFetch`, so a heal can never be the thing that unmaps
    /// the window it was called to fix.
    ///
    /// Coalesced: one fetch in flight at a time, app-wide. The fetch reads every
    /// iTerm2 window anyway, so a second one would learn nothing new while
    /// sitting in front of the user's next keystroke on the AppleScript queue.
    @MainActor
    private func healIterm2SessionMap(triggeredBy windowId: String) {
        guard !iterm2SessionHealInFlight else { return }
        iterm2SessionHealInFlight = true
        Task { @MainActor in
            defer { iterm2SessionHealInFlight = false }
            await windowManager.refreshIterm2SessionIds()
            let healed = windowManager.windows.first(where: { $0.id == windowId })?.iterm2SessionId
            KokoroTTSDebug.log("iTerm2 session map refreshed after a stale id on \(windowId) — "
                               + "now \(healed ?? "still unmapped").")
        }
    }

    /// Centralized "window no longer exists" feedback for the resolver. Default
    /// broadcasts ErrorMessage("Window no longer exists"); callers needing a
    /// different message type (e.g. image_upload's ImageUploadErrorMessage) pass
    /// an `onMissing` override. (review #3/#6)
    @MainActor
    private func reportResolveMiss(_ windowId: String, stage: String,
                                   onMissing: (@MainActor @Sendable () -> Void)?) {
        let known = windowManager.windows.map { $0.id }
        print("[Quip] ensureITermSessionResolved: window \(windowId) gone \(stage). Known windows: \(known)")
        if let onMissing {
            onMissing()
        } else {
            webSocketServer.broadcast(ErrorMessage(reason: "Window no longer exists"))
        }
    }

    /// Pick the PID the state detector should watch for this window.
    /// For iTerm2 we look up the session's tty and resolve it to the
    /// actual shell PID — iTerm2 shells reparent to launchd, so the
    /// window's own pid (kCGWindowOwnerPID = iTerm app PID) is useless;
    /// all iTerm windows would share the same process tree and state
    /// transitions would conflate across every Claude session.
    /// For Terminal.app the window pid still points into the terminal,
    /// which is good enough — fall through.
    @MainActor
    private func shellPidForWindow(_ window: ManagedWindow) -> pid_t {
        if window.bundleId == TerminalApp.iterm2.bundleIdentifier,
           let tty = window.iterm2Tty,
           !tty.isEmpty,
           let shellPid = TerminalStateDetector.shellPidForTTY(tty) {
            return shellPid
        }
        return window.pid
    }

    private func syncTrackedWindows() {
        let terminalBundleIds: Set<String> = [
            TerminalApp.terminal.bundleIdentifier,
            TerminalApp.iterm2.bundleIdentifier
        ]
        let enabledTerminals = windowManager.windows.filter {
            $0.isEnabled && terminalBundleIds.contains($0.bundleId)
        }
        // Track new windows
        for window in enabledTerminals {
            if terminalStateDetector.trackedWindows[window.id] == nil {
                let pid = shellPidForWindow(window)
                terminalStateDetector.trackWindow(window.id, shellPid: pid, tty: window.iterm2Tty)
            }
        }
        // The selection is memory-only on the phone's side of the wire: after a
        // restart of this app it is nil and every push skips
        // `selection_mismatch`. Take back the one remembered from before the
        // restart, once, if that window of that process is still here. Not a
        // `select_window`: nothing is raised or focused on the Mac.
        let remembered = phoneSelectionMemory.reconcile(
            current: clientSelectedWindowId,
            windows: Dictionary(windowManager.windows.map { ($0.id, $0.pid) },
                                uniquingKeysWith: { first, _ in first }))
        if remembered != clientSelectedWindowId {
            appendPushDiagnostic("clientSelectedWindowId restored after restart — \(remembered ?? "nil")")
            clientSelectedWindowId = remembered
        }
        if let dropped = phoneSelectionMemory.droppedCandidate, !loggedDroppedSelection {
            loggedDroppedSelection = true
            appendPushDiagnostic("clientSelectedWindowId not restored after restart — \(dropped)")
        }
        // Also ensure the phone-selected window is tracked, even if not
        // user-enabled — otherwise the detector never polls it and
        // waiting_for_input pushes silently drop.
        if let selected = clientSelectedWindowId,
           let window = windowManager.windows.first(where: { $0.id == selected }),
           terminalStateDetector.trackedWindows[selected] == nil {
            let pid = shellPidForWindow(window)
            terminalStateDetector.trackWindow(selected, shellPid: pid, tty: window.iterm2Tty)
        }
        // Untrack removed/disabled windows — but preserve the selected one.
        let enabledIds = Set(enabledTerminals.map(\.id))
        for windowId in terminalStateDetector.trackedWindows.keys {
            if !enabledIds.contains(windowId) && windowId != clientSelectedWindowId {
                terminalStateDetector.untrackWindow(windowId)
            }
        }

        // Mirror the tracked-window set into the mode detector. It polls the
        // iTerm buffer via AppleScript so the set must include app/windowNumber/
        // sessionId for each window; otherwise the detector can't target its reads.
        var modeTracked: [ClaudeModeDetector.TrackedWindow] = []
        let trackedIds = Set(terminalStateDetector.trackedWindows.keys)
        for window in windowManager.windows where trackedIds.contains(window.id) {
            modeTracked.append(.init(
                windowId: window.id,
                terminalApp: terminalAppForWindow(window),
                windowNumber: window.windowNumber,
                iterm2SessionId: window.iterm2SessionId
            ))
        }
        claudeModeDetector.setTrackedWindows(modeTracked)

        // Prune per-window state for windows that no longer exist at all.
        // Without this, dicts like outputHighWaterMarks and sttBaselineContent
        // (each value holds tens of KB of terminal content) accumulate entries
        // for long-dead windows over the app's lifetime.
        let allCurrentIds = Set(windowManager.windows.map(\.id))
        outputHighWaterMarks = outputHighWaterMarks.filter { allCurrentIds.contains($0.key) }
        lastSpokenMarker = lastSpokenMarker.filter { allCurrentIds.contains($0.key) }
        sttBaselineContent = sttBaselineContent.filter { allCurrentIds.contains($0.key) }
        lastContentRequestTime = lastContentRequestTime.filter { allCurrentIds.contains($0.key) }
        ttsGeneration = ttsGeneration.filter { allCurrentIds.contains($0.key) }
        ttsSessionIds = ttsSessionIds.filter { allCurrentIds.contains($0.key) }
        pendingInputForWindow = pendingInputForWindow.intersection(allCurrentIds)
        thinkingWindows = thinkingWindows.intersection(allCurrentIds)
        claudeModeDetector.windowModes = claudeModeDetector.windowModes.filter { allCurrentIds.contains($0.key) }
        outputActivity.prune(toTracked: allCurrentIds)
        if let selected = clientSelectedWindowId, !allCurrentIds.contains(selected) {
            // §7 diagnostic — selected window vanished from snapshot (iTerm
            // respawn, window close, layout swap). Phone keeps its
            // selectedWindowId pointing at the old id; it does NOT auto-resend
            // SelectWindowMessage on reconnect, so subsequent pushes report
            // clientSelectedWindowId=nil. Real fix: iOS resends on auth.
            appendPushDiagnostic("clientSelectedWindowId nilled — window \(selected) no longer in snapshot")
            clientSelectedWindowId = nil
        }
    }

    /// True when this window's host app is one Quip has a first-class
    /// AppleScript path for (iTerm2 / Terminal.app / Claude Desktop).
    ///
    /// `terminalAppForWindow` answers `.terminal` for EVERYTHING it doesn't
    /// recognize, and the `.terminal` path types into `process "Terminal"` —
    /// so before this check, dictating into a Slack or Xcode card typed the
    /// transcript into Terminal.app's shell instead. Callers branch on this
    /// and use the generic per-pid path for anything else.
    private func isFirstClassHost(_ window: ManagedWindow) -> Bool {
        KeystrokeInjector.isFirstClassHost(bundleId: window.bundleId)
    }

    /// Quick actions that mean something in an arbitrary app. The rest
    /// (`clear_terminal`, `restart_claude`, scrollback, `press_n`, …) are
    /// shell/CLI verbs and must be refused for a generic app rather than
    /// typed into it as literal text.
    private static let genericAppQuickActionKeys: [String: String] = [
        "press_return": "return",
        "press_escape": "escape",
        "press_tab": "tab",
        "press_shift_tab": "shift+tab",
        "press_up": "up",
        "press_down": "down",
        "press_left": "left",
        "press_right": "right",
        "press_backspace": "backspace",
        "press_space": "space",
    ]

    private func terminalAppForWindow(_ window: ManagedWindow) -> TerminalApp {
        switch window.bundleId {
        case TerminalApp.iterm2.bundleIdentifier: return .iterm2
        case TerminalApp.claudeDesktop.bundleIdentifier: return .claudeDesktop
        default: return .terminal
        }
    }

    /// New phone-side presets mean "open an iTerm2 session with this command".
    /// Only legacy duplicate messages preserve the source app's host.
    private func spawnTerminalApp(for agent: SpawnAgent?, source: ManagedWindow) -> TerminalApp {
        if agent != nil {
            return .iterm2
        }
        return terminalAppForWindow(source)
    }

    /// Resolve the phone's spawn preset to the command iTerm should run after
    /// `cd <dir>`. nil preserves the pre-agent-picker behavior for old clients.
    private func spawnCommand(for agent: SpawnAgent?) -> String {
        switch agent {
        case .codex:
            return "codex"
        case .grok:
            return "grok"
        case .cursor:
            return "cursor-agent"
        case .terminal:
            return ""
        case .claude, .none:
            return UserDefaults.standard.string(forKey: "spawnCommand") ?? "claude"
        }
    }

    /// Resolve the OS's currently-focused window to a ManagedWindow.id, or
    /// nil when the frontmost app is untracked or the AX query fails.
    /// Matches by (pid, nearest origin) — same pattern WindowManager uses
    /// for arrange/focus AX-window lookup.
    ///
    /// Returns nil when frontmost is e.g. Finder/Mail/Safari — the phone
    /// then leaves `selectedWindowId` alone instead of blanking it, so the
    /// user's last terminal stays the target until focus returns to a
    /// tracked window. (wishlist §B16.)
    /// One tracked window reduced to what the frontmost match needs. Plain
    /// values so the matcher can run off the MainActor.
    struct FrontmostCandidate: Sendable {
        let id: String
        let origin: CGPoint
    }

    /// Ask the Accessibility API where the frontmost app's focused window is.
    ///
    /// Two synchronous AX round-trips **into a foreign process**. If that app
    /// is wedged, each blocks until the AX timeout — seconds. Never call this
    /// on the main thread; it ran there on a 0.4s timer for the life of the
    /// app, 2.5 times a second, into whatever the user happened to have
    /// focused.
    nonisolated static func focusedWindowOrigin(pid: pid_t) -> CGPoint? {
        let appElement = AXUIElementCreateApplication(pid)
        var windowRef: CFTypeRef?
        let attrResult = AXUIElementCopyAttributeValue(
            appElement, kAXFocusedWindowAttribute as CFString, &windowRef
        )
        guard attrResult == .success, let raw = windowRef else { return nil }
        let axWindow = raw as! AXUIElement
        var posRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axWindow, kAXPositionAttribute as CFString, &posRef) == .success,
              let posValue = posRef else { return nil }
        var axPos = CGPoint.zero
        AXValueGetValue(posValue as! AXValue, .cgPoint, &axPos)
        return axPos
    }

    /// Pick the tracked window nearest the AX origin, or nil when nothing is
    /// close enough.
    ///
    /// 50pt origin tolerance — CG and AX coords are both top-left, so typical
    /// drift is sub-pixel. A larger gap means we matched the wrong window
    /// (position-tying close on overlapping windows would still pick *a*
    /// candidate, but past 50pt that's a guess and we'd rather send nil than
    /// mis-route). Pure, so the tolerance is under test.
    nonisolated static func matchFrontmost(
        origin: CGPoint?,
        candidates: [FrontmostCandidate]
    ) -> String? {
        guard let origin, !candidates.isEmpty else { return nil }
        var best: (id: String, distSq: CGFloat)? = nil
        for candidate in candidates {
            let dx = candidate.origin.x - origin.x
            let dy = candidate.origin.y - origin.y
            let d = dx * dx + dy * dy
            if best == nil || d < best!.distSq {
                best = (candidate.id, d)
            }
        }
        guard let pick = best, pick.distSq <= 2500 else { return nil }
        return pick.id
    }

    /// Resolve the OS's currently-focused window to a ManagedWindow.id and
    /// broadcast a `frontmost_changed` frame iff it differs from the last
    /// value we sent. (wishlist §B16.)
    ///
    /// The AX query runs off main. A probe still outstanding suppresses the
    /// next one, so a wedged foreign app can't let 0.4s ticks pile up.
    ///
    /// Returns nil when frontmost is e.g. Finder/Mail/Safari — the phone then
    /// leaves `selectedWindowId` alone instead of blanking it, so the user's
    /// last terminal stays the target until focus returns to a tracked window.
    private func broadcastFrontmostIfChanged() {
        guard !frontmostProbeInFlight else { return }
        guard let app = NSWorkspace.shared.frontmostApplication else {
            applyFrontmost(nil)
            return
        }
        let pid = app.processIdentifier
        let candidates = windowManager.windows
            .filter { $0.pid == pid }
            .map { FrontmostCandidate(id: $0.id, origin: $0.bounds.origin) }
        guard !candidates.isEmpty else {
            applyFrontmost(nil)
            return
        }

        frontmostProbeInFlight = true
        DispatchQueue.global(qos: .utility).async {
            let origin = Self.focusedWindowOrigin(pid: pid)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.frontmostProbeInFlight = false
                    self.applyFrontmost(Self.matchFrontmost(origin: origin, candidates: candidates))
                }
            }
        }
    }

    @MainActor
    private func applyFrontmost(_ current: String?) {
        if hasBroadcastFrontmostOnce && current == lastBroadcastFrontmostWindowId { return }
        lastBroadcastFrontmostWindowId = current
        hasBroadcastFrontmostOnce = true
        webSocketServer.broadcast(FrontmostChangedMessage(windowId: current))
    }

    // `windowIndexForWindow(_:terminalApp:)` lived here: an AX title walk plus a
    // CGWindowListCopyWindowInfo sweep, on the main thread, with zero callers
    // anywhere in the repo. Deleted rather than moved off main — dead code with
    // a live defect is still just dead code, and keeping it around means the
    // next reader has to re-derive that nothing calls it.
}
