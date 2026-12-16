// MainWindow.swift
// QuipMac — Top-level window view with sidebar, layout preview, and toolbars

import SwiftUI
import Darwin

struct MainWindow: View {
    @Environment(WindowManager.self) private var windowManager
    @Environment(WebSocketServer.self) private var webSocketServer
    @Environment(BonjourAdvertiser.self) private var bonjourAdvertiser
    @Environment(CloudflareTunnel.self) private var tunnel
    @Environment(TailscaleService.self) private var tailscale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(LayoutState.self) private var layoutState
    @Environment(LiveLayoutSync.self) private var liveSync

    /// The preview's spring on a layout or window-count change; none under
    /// Reduce Motion.
    private var layoutAnimation: Animation? {
        MotionPolicy.animation(.spring(duration: 0.4), reduceMotion: reduceMotion)
    }

    @AppStorage("networkMode") private var networkModeRaw: String = NetworkMode.cloudflareTunnel.rawValue

    private var networkMode: NetworkMode {
        NetworkMode(rawValue: networkModeRaw) ?? .cloudflareTunnel
    }

    private static func computeLocalWSURL() -> String {
        let port = WebSocketServer.listenPort
        var address = "localhost"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0 {
            var ptr = ifaddr
            while let ifa = ptr {
                let sa = ifa.pointee.ifa_addr.pointee
                if sa.sa_family == UInt8(AF_INET) {
                    let name = String(cString: ifa.pointee.ifa_name)
                    if name.hasPrefix("en") {
                        let addr = ifa.pointee.ifa_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                        let ip = String(cString: inet_ntoa(addr.sin_addr))
                        if ip != "127.0.0.1" {
                            address = ip
                            break
                        }
                    }
                }
                ptr = ifa.pointee.ifa_next
            }
            freeifaddrs(ifaddr)
        }
        return "ws://\(address):\(port)"
    }

    @State private var selectedWindowId: String?
    @State private var localWSURL: String = MainWindow.computeLocalWSURL()

    @State private var isDragToResizeEnabled = false
    @State private var showQRPopover = false
    /// Rendered off the main actor whenever the popover's URL changes.
    @State private var qrImage: NSImage?
    /// Non-nil while an Arrange attempt has something to say — missing
    /// permission, no enabled windows, no display.
    @State private var arrangeError: String?
    @State private var showArrangeError = false

    @AppStorage("savedPresets") private var savedPresetsData: Data = Data()
    @State private var showSaveLayoutSheet = false
    @State private var presetName = ""
    @State private var savePresetError: String?
    /// Set when applying a preset changes `layoutMode`, so the mode's
    /// `onChange` keeps the preset's frames instead of resetting them.
    @State private var presetModeBeingApplied: LayoutMode?

    // The layout lives in the app-wide `LayoutState` (live sync keeps it true
    // while this window is closed); these read and write it under the names
    // this view has always used.
    private var layoutMode: LayoutMode {
        get { layoutState.layoutMode }
        nonmutating set { layoutState.layoutMode = newValue }
    }
    private var customFrames: [String: NormalizedRect] {
        get { layoutState.customFrames }
        nonmutating set { layoutState.customFrames = newValue }
    }
    private var selectedDisplayId: String? {
        get { layoutState.selectedDisplayId }
        nonmutating set { layoutState.selectedDisplayId = newValue }
    }

    var body: some View {
        NavigationSplitView {
            WindowListSidebar(
                selectedWindowId: $selectedWindowId
            )
            .navigationSplitViewColumnWidth(min: 240, ideal: 260, max: 340)
        } detail: {
            detailContent
        }
        .toolbar {
            toolbarContent
        }
        .alert("Couldn't arrange windows", isPresented: $showArrangeError, presenting: arrangeError) { _ in
            Button("Open Accessibility Settings") {
                NSWorkspace.shared.open(ArrangeOutcome.accessibilitySettingsURL)
            }
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .sheet(isPresented: $showSaveLayoutSheet) {
            saveLayoutSheet
        }
        // A gesture cannot outlive its window; never leave a window ignored.
        .onDisappear { layoutState.interactingWindowId = nil }
        .onReceive(NotificationCenter.default.publisher(for: .quipApplyLayoutPreset)) { note in
            guard let preset = note.object as? SavedLayoutPreset else { return }
            applyPreset(preset)
        }
        .onAppear {
            liveSync.attach(windowManager: windowManager, layoutState: layoutState)
            windowManager.refreshDisplays()
            windowManager.refreshWindowList()
            localWSURL = Self.computeLocalWSURL()
            if selectedDisplayId == nil {
                selectedDisplayId = windowManager.displays.first(where: { $0.isPrimary })?.id
                    ?? windowManager.displays.first?.id
            }
        }
    }

    // MARK: - Detail Content

    @ViewBuilder
    private var detailContent: some View {
        let snapshot = layoutSnapshot
        @Bindable var layoutState = layoutState

        VStack(spacing: 0) {
            // Layout + monitor row
            HStack(spacing: 12) {
                LayoutPresetTabs(
                    selectedMode: $layoutState.layoutMode,
                    selectedTemplate: $layoutState.customTemplate,
                    isDragToResizeEnabled: $isDragToResizeEnabled,
                    isLiveSyncEnabled: $layoutState.isLiveSyncEnabled,
                    // Live off: the frames are a plan drawn in this mode, so
                    // the tab is honest. Live on: they are the real screen.
                    showsModeSelected: !layoutState.isLiveSyncEnabled
                        || layoutState.previewMatchesMode(for: enabledWindows),
                    onReapplyMode: {
                        customFrames.removeAll()
                        applyLiveIfEnabled(.layoutMode)
                    }
                )
                // Picking a preset means "lay them out like this" — keeping the
                // hand-dragged rects would make the preset look broken.
                .onChange(of: layoutMode) { _, newMode in
                    if presetModeBeingApplied == newMode {
                        presetModeBeingApplied = nil
                        return
                    }
                    customFrames.removeAll()
                    // Live: picking a layout lays the windows out like it now.
                    applyLiveIfEnabled(.layoutMode)
                }
                .onChange(of: layoutState.customTemplate) { _, _ in
                    customFrames.removeAll()
                    applyLiveIfEnabled(.layoutMode)
                }
                // Live on (or a new display / window) seeds the preview from
                // where the windows really are. It never moves them.
                .onChange(of: layoutState.isLiveSyncEnabled) { _, _ in liveSync.liveSyncToggled() }
                .onChange(of: selectedDisplayId) { _, _ in liveSync.windowListDidChange() }
                .onChange(of: snapshot.enabledIDs) { _, _ in liveSync.windowListDidChange() }

                if !customFrames.isEmpty {
                    Button("Reset sizes") {
                        customFrames.removeAll()
                        applyLiveIfEnabled(.resetSizes)
                    }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .help("Discard hand-dragged window sizes and go back to the preset")
                }

                Spacer()

                MonitorSelector(
                    selectedDisplayId: $layoutState.selectedDisplayId
                )
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 8)

            Divider()

            // Layout preview
            LayoutPreview(
                windows: snapshot.displayWindows,
                frames: snapshot.currentFrames,
                layoutMode: layoutMode,
                isDragToResizeEnabled: isDragToResizeEnabled,
                customFrames: $layoutState.customFrames,
                onReorder: { fromIndex, toIndex in
                    reorderWindows(from: fromIndex, to: toIndex)
                },
                onResizeEnded: { windowId in
                    applyLiveIfEnabled(.previewResize, only: [windowId])
                },
                onInteractionChanged: { windowId in
                    layoutState.interactingWindowId = windowId
                }
            )
            .animation(layoutAnimation, value: layoutMode)
            .animation(layoutAnimation, value: snapshot.enabledWindowCount)

            Divider()

            // Bottom bar
            HStack(spacing: 10) {
                connectionStatus

                Spacer()

                tunnelStatus

                Button {
                    showQRPopover.toggle()
                } label: {
                    Image(systemName: "qrcode")
                        .font(.body)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Show QR code for iPhone")
                .help("Show QR code for iPhone")
                .popover(isPresented: $showQRPopover) {
                    tunnelQRPopover
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button {
                customFrames = LiveLayoutRules.framesForArrange(
                    customFrames: customFrames,
                    isLive: layoutState.isLiveSyncEnabled
                )
                arrangeWindows()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.3.group")
                    Text("Arrange")
                }
                .font(.body.weight(.medium))
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(enabledWindowCount == 0)
            .help("Arrange enabled windows using the selected layout")
        }

        ToolbarItem(placement: .primaryAction) {
            Button("Save Layout…", systemImage: "square.and.arrow.down") {
                presetName = ""
                savePresetError = nil
                showSaveLayoutSheet = true
            }
            .help("Save the current layout as a preset you can apply from Settings → Layouts")
        }
    }

    // MARK: - Save Layout Sheet

    private var saveLayoutSheet: some View {
        VStack(spacing: 16) {
            Text("Save Layout")
                .font(.headline)

            TextField("Layout name", text: $presetName)
                .textFieldStyle(.roundedBorder)

            if let savePresetError {
                Label(savePresetError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("Cancel") { showSaveLayoutSheet = false }
                    .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Save") {
                    if saveCurrentLayout(named: presetName) {
                        showSaveLayoutSheet = false
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 300)
    }

    // MARK: - QR Popover

    private var tunnelQRPopover: some View {
        let qrURL: String = {
            switch networkMode {
            case .cloudflareTunnel: return tunnel.webSocketURL
            case .tailscale:        return tailscale.webSocketURL
            case .localOnly:        return localWSURL
            }
        }()

        return VStack(spacing: 12) {
            if networkMode == .cloudflareTunnel && qrURL.isEmpty {
                ProgressView()
                    .controlSize(.small)
                Text("Waiting for tunnel...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if networkMode == .tailscale && qrURL.isEmpty {
                if let err = tailscale.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                } else {
                    ProgressView()
                        .controlSize(.small)
                    Text("Detecting Tailscale...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Scan with iPhone")
                    .font(.headline)

                if let qrImage {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 200, height: 200)
                }

                HStack(spacing: 8) {
                    Text(qrURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(qrURL, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Copy connection URL")
                }
            }
        }
        .padding(20)
        .frame(width: 280)
        .task(id: qrURL) {
            qrImage = await PairingQR.render(for: qrURL)
        }
    }

    // MARK: - Tunnel Status

    private var tunnelStatus: some View {
        HStack(spacing: 6) {
            switch networkMode {
            case .localOnly:
                Image(systemName: "house")
                    .font(.caption)
                    .foregroundStyle(.blue)
                Text("Local only")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(localWSURL)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(localWSURL, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Copy local URL")
                .help("Copy local URL")

            case .tailscale:
                Image(systemName: "network")
                    .font(.caption)
                    .foregroundStyle(tailscale.isAvailable ? .blue : .red)
                if tailscale.isAvailable && !tailscale.webSocketURL.isEmpty {
                    Text(tailscale.webSocketURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(tailscale.webSocketURL, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Copy Tailscale URL")
                    .help("Copy Tailscale URL")
                } else if let err = tailscale.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else {
                    ProgressView()
                        .controlSize(.small)
                    Text("Detecting...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

            case .cloudflareTunnel:
                if tunnel.isRunning && !tunnel.webSocketURL.isEmpty {
                    Image(systemName: "globe")
                        .font(.caption)
                        .foregroundStyle(.green)
                    Text(tunnel.webSocketURL)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(tunnel.webSocketURL, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Copy tunnel URL")
                    .help("Copy tunnel URL")
                } else if tunnel.isRunning {
                    ProgressView()
                        .controlSize(.small)
                    Text("Starting tunnel...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "globe")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text("Tunnel offline")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Connection Status

    private var connectionStatus: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(webSocketServer.isRunning ? Color.green : Color.red)
                .frame(width: 8, height: 8)

            if webSocketServer.connectedClientCount > 0 {
                Text("^[\(webSocketServer.connectedClientCount) client](inflect: true)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if webSocketServer.isRunning {
                Text("Listening")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Offline")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: - Computed Properties

    private struct LayoutSnapshot {
        let displayWindows: [ManagedWindow]
        let enabledWindowCount: Int
        let currentFrames: [NormalizedRect]
        let enabledIDs: [String]
    }

    private var layoutSnapshot: LayoutSnapshot {
        let displayWindows = displayWindows
        // One source for the frames — the preview and Arrange must not compute
        // them differently, or a resized tile would move on arrange.
        return LayoutSnapshot(
            displayWindows: displayWindows,
            enabledWindowCount: displayWindows.count(where: \.isEnabled),
            currentFrames: currentFrames,
            enabledIDs: displayWindows.filter(\.isEnabled).map(\.id)
        )
    }

    private var selectedDisplay: WindowManager.DisplayInfo? {
        layoutState.selectedDisplay(in: windowManager.displays)
    }

    /// One order, owned by WindowManager and written only through `setOrder`.
    /// The sidebar renders the same array, so a drag in either place moves the
    /// window in both — and in the arrange slots. Display membership is
    /// `ManagedWindow.displayID` (see `LayoutState.displayWindows`).
    private var displayWindows: [ManagedWindow] {
        layoutState.displayWindows(in: windowManager)
    }

    /// Same set Arrange and Live lay out (`LayoutState.enabledWindows`), so
    /// the preview never draws a slot for a window that is not on screen.
    private var enabledWindows: [ManagedWindow] {
        layoutState.enabledWindows(in: windowManager)
    }

    private var enabledWindowCount: Int {
        enabledWindows.count
    }

    /// Frames the preview draws and Arrange uses. A window the user dragged to
    /// a size keeps that rect; the rest follow the preset. Without this the
    /// drag-to-resize toggle changed the picture and nothing else.
    private var currentFrames: [NormalizedRect] {
        layoutState.currentFrames(for: enabledWindows)
    }

    // MARK: - Actions

    /// Returns false (and says why in the sheet) when the blob could not be
    /// read or written — overwriting an unreadable blob would destroy the
    /// presets it still holds.
    private func saveCurrentLayout(named name: String) -> Bool {
        // Live frames are where the windows really are, whatever the tab
        // says; a preset of the tab alone would not bring them back.
        let mode: LayoutMode = layoutState.isLiveSyncEnabled && !customFrames.isEmpty ? .custom : layoutMode
        let preset = SavedLayoutPreset(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            mode: mode,
            customFrames: mode == .custom ? customFrames : nil,
            windowOrder: enabledWindows.map(\.id)
        )
        do {
            let existing = try LayoutPresetStore.decode(savedPresetsData)
            savedPresetsData = try LayoutPresetStore.encode(LayoutPresetStore.adding(preset, to: existing))
            return true
        } catch {
            savePresetError = "Couldn't save the layout: \(error.localizedDescription)"
            QuipLog.write(
                severity: .error, subsystem: "settings",
                message: "could not save layout preset (\(savedPresetsData.count) bytes stored) "
                       + "— existing presets left untouched: \(error)",
                to: LogPaths.webSocketPath
            )
            return false
        }
    }

    private func applyPreset(_ preset: SavedLayoutPreset) {
        if preset.mode != layoutMode {
            presetModeBeingApplied = preset.mode
            layoutMode = preset.mode
        }
        customFrames = preset.mode == .custom ? (preset.customFrames ?? [:]) : [:]
        arrangeWindows(reason: .preset)
    }

    private func reorderWindows(from fromIndex: Int, to toIndex: Int) {
        let enabled = enabledWindows
        guard fromIndex >= 0, fromIndex < enabled.count,
              toIndex >= 0, toIndex < enabled.count else { return }

        // Live: the two windows trade rects and move now, and only those two.
        if layoutState.isLiveSyncEnabled {
            if !liveSync.reorder(enabled[fromIndex].id, with: enabled[toIndex].id) {
                reportAccessibilityDenied()
            }
            return
        }

        // One write, one source. This used to swap `customOrder` and the live
        // `windows` array while the views rendered a third list, so a preview
        // drag looked like it did nothing.
        windowManager.swapOrder(enabled[fromIndex].id, with: enabled[toIndex].id)
    }

    /// With Live on, apply the preview now (all enabled windows, or `only`
    /// those). Off, the preview stays a plan until Arrange.
    private func applyLiveIfEnabled(_ reason: LayoutApplyReason, only ids: Set<String>? = nil) {
        guard layoutState.isLiveSyncEnabled, enabledWindowCount > 0 else { return }
        if !liveSync.apply(ids, reason: reason) { reportAccessibilityDenied() }
    }

    /// Same alert Arrange raises: a live apply must not silently do nothing.
    private func reportAccessibilityDenied() {
        arrangeError = ArrangeOutcome.accessibilityDenied.message
        showArrangeError = true
    }

    private func arrangeWindows(reason: LayoutApplyReason = .arrange) {
        // Target the display the user picked, converted into the top-left
        // origin space the Accessibility API speaks. This used to take
        // `NSScreen.main` — which is the *focused* screen, not the primary —
        // and pin it at (0,0), so arranging while Quip sat on a secondary
        // display threw every window onto the primary at the wrong size.
        // `currentFrames` is empty only when `enabledWindows` is, so the
        // enabled count covers both.
        // The frame → CG conversion (the display's visible frame, flipped by
        // `WindowManager.layoutRect`) lives in `WindowManager.apply`.
        let enabled = enabledWindows
        let display = selectedDisplay

        // Arrange silently doing nothing is almost always a revoked
        // Accessibility grant. Say so, and offer the one click that fixes it.
        let outcome = ArrangeOutcome.evaluate(enabledCount: enabled.count, hasDisplay: display != nil) {
            liveSync.apply(nil, reason: reason)
        }
        arrangeError = outcome.message
        showArrangeError = outcome.message != nil
    }
}
