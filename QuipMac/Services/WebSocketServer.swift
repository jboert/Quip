// WebSocketServer.swift
// QuipMac — NWListener-based WebSocket server
// Listens on localhost:8765 for iPhone connections via Cloudflare tunnel

import Foundation
import Network
import os
import Observation

@MainActor
@Observable
final class WebSocketServer {

    var isRunning: Bool = false
    var connectedClientCount: Int = 0
    /// Number of currently-authenticated direct WebSocket clients. Diagnostic.
    var authenticatedClientCount: Int { clients.filter(\.isAuthenticated).count }
    /// Public-facing snapshot of currently-connected clients. Refreshed on
    /// connect/disconnect/auth/identity/activity so MenuBarExtra + Settings
    /// can render the per-client list (§B5). UI-thread observable.
    var connectedClients: [ConnectedClientInfo] = []
    var onMessageReceived: ((Data) -> Void)?
    /// Like `onMessageReceived` but also surfaces the originating connection.
    /// Used for per-connection state (e.g. QA pair) where the bare bytes
    /// aren't enough — we need to know which client sent them.
    var onMessageWithConnection: ((Data, NWConnection) -> Void)?
    var onClientAuthenticated: (() -> Void)?
    var pinManager: PINManager?
    /// Diagnostics log — optional so nothing breaks if the app hasn't wired
    /// it in yet. The server feeds events (connect/disconnect/auth), the
    /// Settings panel reads them.
    var connectionLog: ConnectionLog?
    /// Read from the network queue during connection handshake; written on
    /// MainActor when the user toggles `requirePINForLocal` in Settings.
    /// Bool reads/writes aren't actually atomic across all hardware, and a
    /// half-applied flip during a handshake could let an unauthenticated
    /// connection slip into the authenticated state (or vice versa).
    /// Wrap in an unfair lock — both sides serialize through the same
    /// critical section, the cost is ~10ns, and the race window closes.
    /// (GH #21.)
    @ObservationIgnored
    nonisolated private let requireAuthLock = OSAllocatedUnfairLock<Bool>(initialState: true)
    nonisolated var requireAuth: Bool {
        get { requireAuthLock.withLock { $0 } }
        set { requireAuthLock.withLock { $0 = newValue } }
    }

    /// Resolve the "Require PIN for local connections" toggle SECURELY: an unset
    /// key means the user never made a choice, and the fail-safe answer is to
    /// require auth — `UserDefaults.bool(forKey:)` would silently map "unset" to
    /// `false`, shipping every fresh install with an open WS that serves window
    /// layout + the prompt library to anyone on the LAN. Only an explicit stored
    /// `false` (the Settings opt-out) disables the gate. Callers read the raw
    /// optional via `object(forKey:) as? Bool` and pass it here.
    nonisolated static func resolveRequirePIN(stored: Bool?) -> Bool {
        stored ?? true
    }

    private var listener: NWListener?
    private var clients: [ClientConnection] = []
    /// App-level heartbeat dispatcher. Fires every `heartbeatInterval` and
    /// sends one `HeartbeatMessage` to each authenticated client. Started in
    /// `start()`, invalidated in `stop()`. Detects wedged-but-TCP-alive
    /// clients (background+suspended past OS keepalive grace, runloop stuck)
    /// that the WebSocket-protocol pong path can't see. (GH #19.)
    private var heartbeatTimer: Timer?
    private var nextHeartbeatSeq: Int = 0
    /// Seconds between heartbeat dispatches. Paired with iOS keepalive cadence
    /// (10s ping + 3s pong timeout): heartbeat at 15s gives the iOS app room
    /// to ack between its own keepalive cycles without overlap.
    nonisolated static let heartbeatInterval: TimeInterval = 15
    /// Seconds after which an outstanding heartbeat is considered "stale" and
    /// we log it. Doesn't tear down the connection — TCP keepalive +
    /// pendingBytes backpressure already cull dead sockets; this is
    /// observability only.
    nonisolated static let heartbeatStaleAfter: TimeInterval = 30
    /// §B17 — connections that have already had their first failed-JSON-parse
    /// dump emitted to kokoro.log. Membership-test gates the dump path so a
    /// noisy connection produces ONE diagnostic line per session instead of
    /// thousands. Cleared in `removeConnection`.
    private var unknownFrameLogged: Set<ObjectIdentifier> = []
    /// Per-connection QA mode pair. Key = `ObjectIdentifier(connection)`,
    /// value = (targetWindowId, terminalWindowId). Drives per-client
    /// `LayoutUpdate` filtering. Cleared on `removeConnection`.
    private var qaPairByConnection: [ObjectIdentifier: (String, String)] = [:]

    /// Set the QA pair for the given connection. Idempotent — same value
    /// overwrites in place.
    func setQAPair(targetId: String, terminalId: String, for connection: NWConnection) {
        qaPairByConnection[ObjectIdentifier(connection)] = (targetId, terminalId)
    }

    /// Drop the QA pair for the given connection.
    func clearQAPair(for connection: NWConnection) {
        qaPairByConnection.removeValue(forKey: ObjectIdentifier(connection))
    }

    /// Read the current QA pair for the given connection, or nil if none.
    func qaPair(for connection: NWConnection) -> (String, String)? {
        qaPairByConnection[ObjectIdentifier(connection)]
    }

    /// Snapshot of all (connection, pair) entries for clients that currently
    /// have a QA pair set. Filtered: clients without a pair are NOT in the
    /// returned array. Used by the snapshot-tick pair validator (Task 7) to
    /// scan only the pairs that need checking.
    func qaPairSnapshot() -> [(NWConnection, (String, String))] {
        clients.compactMap { client in
            guard client.isAuthenticated,
                  let pair = qaPairByConnection[ObjectIdentifier(client.connection)]
            else { return nil }
            return (client.connection, pair)
        }
    }

    /// Iterate ALL authenticated clients with their per-client QA pair (or
    /// nil if not in QA mode). Unlike `qaPairSnapshot()`, this visits every
    /// authenticated client — the broadcast loop needs this so non-QA
    /// phones still receive the unfiltered `LayoutUpdate`.
    func forEachAuthenticatedClientWithQAPair(_ body: (NWConnection, (String, String)?) -> Void) {
        for client in clients where client.isAuthenticated {
            body(client.connection, qaPairByConnection[ObjectIdentifier(client.connection)])
        }
    }
    private let networkQueue = DispatchQueue(label: "quip.websocket", qos: .userInitiated)

    // MARK: - Tunnel detection (local-only prompts)

    /// Set once any upgrade request on the direct listener carried Cloudflare
    /// headers. Sticky for the life of the server: it can only make the server
    /// more careful, never less.
    @ObservationIgnored
    nonisolated private let cloudflareHeadersSeen = OSAllocatedUnfairLock<Bool>(initialState: false)

    /// True when `headers` came through Cloudflare's edge.
    nonisolated static func hasCloudflareHeaders(_ headers: [(name: String, value: String)]) -> Bool {
        headers.contains { header in
            let name = header.name.lowercased()
            return name == "cf-connecting-ip" || name == "cf-ray"
        }
    }

    /// Loopback source: IPv4 127/8, IPv6 ::1, or an IPv4-mapped loopback.
    nonisolated static func isLoopbackHost(_ host: String) -> Bool {
        var h = host.lowercased()
        if let scope = h.firstIndex(of: "%") { h = String(h[..<scope]) }
        if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        if h.hasPrefix("::ffff:") { h = String(h.dropFirst("::ffff:".count)) }
        return h == "::1" || h == "127.0.0.1" || h.hasPrefix("127.")
    }

    /// Whether a direct-listener client is to be treated as a tunnel client.
    /// Without per-connection headers the rule is: once Cloudflare headers have
    /// been seen on this listener, every loopback client (where a local
    /// cloudflared or reverse proxy would connect from) is treated as tunnel.
    /// LAN and Tailscale clients are never affected.
    nonisolated static func classifyAsTunnel(remoteHost: String, cloudflareHeadersSeen: Bool) -> Bool {
        cloudflareHeadersSeen && isLoopbackHost(remoteHost)
    }

    nonisolated private static func noteDirectUpgradeHeaders(
        _ headers: [(name: String, value: String)],
        seen: OSAllocatedUnfairLock<Bool>,
        onFirstSighting: @Sendable () -> Void
    ) {
        guard hasCloudflareHeaders(headers) else { return }
        let first = seen.withLock { flag -> Bool in
            let was = flag
            flag = true
            return !was
        }
        if first {
            wslog("direct listener saw Cloudflare headers; loopback clients are now treated as tunnel clients", severity: .warn)
            onFirstSighting()
        }
    }

    private func reclassifyLoopbackClients() {
        for i in clients.indices where !clients[i].isTunnel {
            if let host = Self.remoteHost(of: clients[i].connection.endpoint),
               Self.classifyAsTunnel(remoteHost: host, cloudflareHeadersSeen: true) {
                clients[i].isTunnel = true
            }
        }
    }

    nonisolated private static func remoteHost(of endpoint: NWEndpoint) -> String? {
        if case .hostPort(let host, _) = endpoint { return "\(host)" }
        return nil
    }

    /// For a message arriving over a tunnel: the id of the local-only prompt it
    /// names, if it is a `paste_prompt` / `put_prompt` / `delete_prompt` for one.
    /// Such a message is refused. Pure, so the rule is testable without a socket.
    nonisolated static func refusedTunnelPromptID(in data: Data, localOnly: Set<String>) -> String? {
        guard !localOnly.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String,
              type == "paste_prompt" || type == "put_prompt" || type == "delete_prompt",
              let id = object["id"] as? String else { return nil }
        // put/delete act on PromptID.sanitize(id), and the prompts volume is
        // case-insensitive, so "vibecut__proj-x!", "/vibecut__proj-x" or
        // "VIBECUT__PROJ-X" reach the same file as "vibecut__proj-x". Compare
        // the form the library will use, case-folded, not the raw string.
        let target = PromptID.sanitize(id).lowercased()
        guard localOnly.contains(where: { $0.lowercased() == target }) else { return nil }
        return id
    }

    /// Message types a tunnel client may not send (Q-87): reading the files
    /// Claude opened, closing Mac windows, and installing a Claude Code hook
    /// stay with the owner's LAN / Tailscale phones.
    nonisolated static let localOnlyMessageTypes: Set<String> = [
        "claude_preview_request", "claude_preview_dismiss", "set_claude_previews",
        "reliability_turn_on",
    ]

    /// The type of `data` if a tunnel client may not send it, else nil. Pure.
    nonisolated static func refusedTunnelType(in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String,
              localOnlyMessageTypes.contains(type) else { return nil }
        return type
    }

    /// Which prompt ids are local-only right now; set by the app from the library.
    var localOnlyPromptIDs: () -> Set<String> = { [] }

    /// Entry point for a message that arrived through the Cloudflare tunnel
    /// proxy (`CloudflareTunnel`). Refuses prompt actions on local-only prompts,
    /// logging the id only, and hands everything else on.
    func receiveFromTunnel(_ data: Data) {
        if let id = Self.refusedTunnelPromptID(in: data, localOnly: localOnlyPromptIDs()) {
            Self.wslog("tunnel client refused: prompt id=\(id) is local-only", severity: .warn)
            return
        }
        if let type = Self.refusedTunnelType(in: data) {
            Self.wslog("tunnel client refused: \(type) is local-only", severity: .warn)
            return
        }
        onMessageReceived?(data)
    }
    /// Retry interval when the listener can't bind (e.g. port 8765 squatted by
    /// another process). Without this the server would give up silently and the
    /// phone would talk to whatever is on 8765 and report "bad response from server".
    nonisolated private static let bindRetryInterval: TimeInterval = 5
    /// The one port the listener binds. Not a setting: every URL the Mac
    /// hands out (Connection pane, pairing QR, Tailscale, `localURLs`) is
    /// built from this, so none of them can point at a port nothing listens on.
    nonisolated static let listenPort: UInt16 = 8765
    private var bindRetryWorkItem: DispatchWorkItem?

    /// Tracks a WebSocket connection, its authentication state, and rate limiting.
    private struct ClientConnection {
        /// Stable per-connection UUID — used for the public-facing
        /// `ConnectedClientInfo.id`. Survives device-identity rekeys.
        let id: UUID = UUID()
        let connection: NWConnection
        var isAuthenticated: Bool = false
        /// Inbound budget: see `InboundRateLimiter` (dictation audio has its own).
        var rateLimiter = InboundRateLimiter()
        /// Bytes currently in flight (queued for send, completion not yet fired).
        /// When this exceeds `maxPendingBytes`, we stop queueing broadcasts to this
        /// client so a dead/slow socket can't balloon the NWConnection send buffer
        /// into GB-scale memory while TCP keepalive waits to reap it.
        var pendingBytes: Int = 0
        /// Endpoint description captured at connect time. NWEndpoint's debug
        /// string is "host:port" with brackets for IPv6 — good enough for UI.
        var remoteDescription: String = ""
        var connectedAt: Date = Date()
        var lastActivity: Date = Date()
        /// Populated when the peer sends `device_identity` (phone after auth).
        /// Mac→phone identity is a separate flow; these slots are for the
        /// remote peer's identity as the server sees it.
        var deviceID: String? = nil
        var deviceName: String? = nil
        var deviceKind: String? = nil
        /// Seq of the most recent heartbeat sent to this client that has not
        /// yet been acked. Cleared when matching `heartbeat_ack` arrives. The
        /// dispatcher logs a one-line warning if a new heartbeat fires while
        /// the previous one is still outstanding past `heartbeatStaleAfter`.
        /// (GH #19.)
        var pendingHeartbeatSeq: Int? = nil
        var pendingHeartbeatSentAt: Date? = nil
        var lastHeartbeatAckAt: Date? = nil
        /// True when this connection reached the Mac through a Cloudflare
        /// tunnel rather than the owner's LAN / Tailscale / loopback. Such a
        /// client never receives, and cannot paste, `local-only` prompts.
        var isTunnel: Bool = false

        /// Drop broadcasts once a single client has this much buffered. Chosen to
        /// be a couple of TTS audio chunks (~500KB each) worth — enough headroom
        /// for normal bursty traffic, small enough to bound the leak if a phone
        /// silently goes dark.
        static let maxPendingBytes = 2_000_000
    }

    /// Publicly observable snapshot of one connected client. Decoupled from
    /// `ClientConnection` (which holds non-Sendable NWConnection refs) so
    /// SwiftUI views and the MenuBarExtra can render it freely.
    struct ConnectedClientInfo: Identifiable, Hashable, Sendable {
        let id: UUID
        let remote: String
        let connectedAt: Date
        let lastActivity: Date
        let isAuthenticated: Bool
        let deviceID: String?
        let deviceName: String?
        let deviceKind: String?
        /// Display title — device name if known, else first segment of `remote`.
        var displayTitle: String {
            if let n = deviceName, !n.isEmpty { return n }
            return remote.split(separator: ":").first.map(String.init) ?? remote
        }
    }

    func start() {
        guard !isRunning else { return }

        // Bind a single IPv4-wildcard listener. The previous default
        // `NWListener(using: parameters, on: 8765)` silently bound `::.8765`
        // with `IPV6_V6ONLY` semantics — it accepted the loopback path
        // (`[::1]` from the Cloudflare tunnel proxy) but rejected every IPv4
        // connection, including the Tailscale `100.x` MagicDNS path. Loopback
        // kept working and masked the bug for months.
        //
        // Binding `0.0.0.0` (IPv4 wildcard) covers loopback v4 (Cloudflare
        // tunnel resolves `localhost` to `127.0.0.1`), LAN v4, and Tailscale
        // CGNAT v4 — every path Quip currently uses. A dual-stack v6 socket
        // with `IPV6_V6ONLY=0` would also work in theory, but Network.framework
        // sets the v6-only flag on its listeners and exposes no knob to clear
        // it; running parallel v4 + v6 listeners hits `EADDRINUSE` because the
        // v4 wildcard collides with the (effectively dual-stack) v6 wildcard.
        // If Tailscale-over-IPv6 ever matters, we'll need a raw socket bind.
        do {
            listener = try makeListener()
        } catch {
            print("[WebSocketServer] Failed to create listener: \(error) — retrying in \(Self.bindRetryInterval)s")
            connectionLog?.record(
                .failed,
                remote: "listener:8765",
                detail: "bind failed: \(error) — will retry"
            )
            listener?.cancel(); listener = nil
            scheduleBindRetry()
            return
        }

        guard let listener = listener else { return }
        attachHandlers(to: listener)
        listener.start(queue: networkQueue)
        startHeartbeatTimer()
    }

    /// Arm the per-server heartbeat dispatcher. Idempotent — invalidates any
    /// previous timer before scheduling a new one. (GH #19.)
    private func startHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: Self.heartbeatInterval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.dispatchHeartbeats()
            }
        }
    }

    /// Send one `HeartbeatMessage` to each authenticated direct-WS client.
    /// If a client still has a previous heartbeat outstanding past the stale
    /// threshold, log a one-line warning before firing the next one. Does
    /// not tear down stale connections — TCP keepalive + pendingBytes
    /// backpressure already handle that. (GH #19.)
    private func dispatchHeartbeats() {
        let now = Date()
        for i in clients.indices {
            guard clients[i].isAuthenticated else { continue }

            if let pending = clients[i].pendingHeartbeatSeq,
               let sentAt = clients[i].pendingHeartbeatSentAt,
               now.timeIntervalSince(sentAt) > Self.heartbeatStaleAfter {
                let remote = clients[i].remoteDescription
                Self.wslog("heartbeat seq=\(pending) stale (>\(Int(Self.heartbeatStaleAfter))s) for \(remote)")
            }

            nextHeartbeatSeq &+= 1
            let seq = nextHeartbeatSeq
            let msg = HeartbeatMessage(seq: seq, ts: now.timeIntervalSince1970)
            clients[i].pendingHeartbeatSeq = seq
            clients[i].pendingHeartbeatSentAt = now
            send(msg, to: clients[i].connection)
        }
    }

    /// Build the IPv4-wildcard listener. Pinning the local endpoint via
    /// `requiredLocalEndpoint` is what forces the bind to `0.0.0.0:8765`
    /// instead of letting Network.framework default to `[::]:8765`. The
    /// seemingly-equivalent `NWProtocolIP.Options.version = .v4` is honored
    /// only for outbound connections — `NWListener(using:on:)` ignores it.
    private func makeListener() throws -> NWListener {
        // Aggressive TCP keepalives so zombie connections — phones that went
        // to background without sending FIN/RST — are reaped within ~30s
        // instead of waiting for the 2h default RTO. Without this, every
        // broadcast (including 300–700 KB TTS audio chunks) piles up in the
        // dead connection's NWConnection send buffer until the socket times out.
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 15
        tcpOptions.keepaliveInterval = 5
        tcpOptions.keepaliveCount = 3

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.any), port: NWEndpoint.Port(rawValue: Self.listenPort)!)
        parameters.allowLocalEndpointReuse = true

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        // Default max message size is ~1 MiB, which rejects image uploads
        // (base64 of a full-resolution phone photo is ~7-10 MB). See WSLimits.
        wsOptions.maximumMessageSize = WSLimits.maxMessageBytes
        // Cloudflare's edge adds CF-Connecting-IP / CF-Ray to every request it
        // forwards. Quip's own cloudflared is pointed at the tunnel proxy, not
        // this listener, so a request here carrying them means some other
        // tunnel or reverse proxy is in front of it. The framework hands the
        // headers over with no handle on the connection, so this can only mark
        // the LISTENER (see `noteDirectUpgradeHeaders`); the safe reading is
        // applied to loopback clients in `classifyAsTunnel`.
        let seen = cloudflareHeadersSeen
        let onSeen: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.async { self?.reclassifyLoopbackClients() }
        }
        wsOptions.setClientRequestHandler(networkQueue) { subprotocols, headers in
            Self.noteDirectUpgradeHeaders(headers, seen: seen, onFirstSighting: onSeen)
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: subprotocols.first)
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        return try NWListener(using: parameters)
    }

    /// Wire state + new-connection handlers onto the listener.
    private func attachHandlers(to listener: NWListener) {
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self else { return }
            switch state {
            case .ready:
                let port = listener?.port?.rawValue ?? 0
                DispatchQueue.main.async {
                    self.isRunning = true
                    print("[WebSocketServer] Listening on 0.0.0.0:\(port)")
                }
            case .failed(let error):
                print("[WebSocketServer] Listener failed: \(error) — retrying in \(Self.bindRetryInterval)s")
                DispatchQueue.main.async {
                    self.connectionLog?.record(
                        .failed,
                        remote: "listener:8765",
                        detail: "listener failed: \(error) — will retry"
                    )
                    self.listener?.cancel(); self.listener = nil
                    self.isRunning = false
                    self.scheduleBindRetry()
                }
            case .cancelled:
                DispatchQueue.main.async {
                    if self.listener == nil {
                        self.isRunning = false
                    }
                }
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleNewConnection(connection)
        }
    }

    /// Per-connection setup. Identical for v4 and v6 acceptors.
    /// `nonisolated` because NWListener.newConnectionHandler runs on the
    /// network queue, not the main actor — same context the original inline
    /// closure ran in. Internal main-actor mutations are dispatched via
    /// `DispatchQueue.main.async` blocks, matching the prior pattern.
    /// One-bit box so the @Sendable state closure can record "handshake done"
    /// without Swift 6 rejecting a captured mutable local (`sending 'x' risks
    /// causing data races`). Accessed only from the network queue.
    private final class HandshakeFlag: @unchecked Sendable {
        var reachedReady = false
    }

    private nonisolated func handleNewConnection(_ connection: NWConnection) {
        Self.wslog("newConnectionHandler fired for \(connection.endpoint)")
        // Did this connection ever complete the WS handshake? A probe never
        // does — and a probe closing is not a failure. Class instance so the
        // @Sendable state closure can flip it without capturing a mutable var.
        let handshake = HandshakeFlag()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                handshake.reachedReady = true
                // CRITICAL: fire the auth signal and start the receive loop
                // IMMEDIATELY on the network queue. We used to do this inside
                // DispatchQueue.main.async, but under reconnect storms main
                // would get backed up 3-26s by SwiftUI re-renders, iOS would
                // time out, and the socket would reset mid-handshake.
                let requireAuthNow = self.requireAuth
                Self.wslog(requireAuthNow
                    ? "connection ready from \(connection.endpoint) — awaiting PIN"
                    : "connection ready from \(connection.endpoint) — authenticated (no PIN required)")
                KokoroTTSDebug.log("WS connection ready from \(connection.endpoint)")
                let signalMsg: AuthResultMessage = requireAuthNow
                    ? AuthResultMessage(success: false, error: "auth_required")
                    : AuthResultMessage(success: true, error: nil)
                KokoroTTSDebug.log(requireAuthNow ? "WS sending auth_required" : "WS sending auth_result success (no auth required)")
                self.send(signalMsg, to: connection)
                // Send DeviceIdentityMessage so the phone can rekey its
                // paired-backend row to this Mac's stable UUID. Normally
                // sent inside handleAuthMessage on PIN success — but the
                // no-PIN path skips that entirely, so phone never sees
                // device_identity and same-Mac dedupe (Bonjour vs
                // Tailscale) can't run.
                if !requireAuthNow {
                    self.send(DeviceIdentityMessage(
                        deviceID: Self.deviceID(),
                        deviceKind: "mac",
                        displayName: Host.current().localizedName ?? "Mac",
                        localURLs: Self.localWebSocketURLs()
                    ), to: connection)
                }
                self.receiveMessage(on: connection)
                Self.wslog("Sent auth signal, starting receiveMessage")
                Self.wslog("client live: \(connection.endpoint) (auth=\(requireAuthNow ? "pin" : "none"))")
                let remoteStr = String(describing: connection.endpoint)
                let tunnel = Self.remoteHost(of: connection.endpoint).map {
                    Self.classifyAsTunnel(remoteHost: $0, cloudflareHeadersSeen: self.cloudflareHeadersSeen.withLock { $0 })
                } ?? false
                DispatchQueue.main.async {
                    var client = ClientConnection(connection: connection)
                    client.isTunnel = tunnel
                    client.isAuthenticated = !requireAuthNow
                    client.remoteDescription = remoteStr
                    self.clients.append(client)
                    self.connectedClientCount = self.clients.count
                    self.refreshConnectedClients()
                    self.connectionLog?.record(
                        .connected,
                        remote: remoteStr,
                        detail: requireAuthNow ? "awaiting PIN" : "no PIN required"
                    )
                    // requireAuth=false path bypasses handleAuthMessage,
                    // so onClientAuthenticated would never fire and the
                    // host's "send initial layout / permissions /
                    // prompt_library" handler never runs. Fire it here
                    // for the no-PIN case so phones get their catalog
                    // exactly the same way they would on a PIN-required
                    // server.
                    if !requireAuthNow {
                        self.onClientAuthenticated?()
                    }
                }
            case .failed(let error):
                let outcome = ConnectionOutcome.classify(
                    reachedReady: handshake.reachedReady,
                    error: String(describing: error))
                Self.wslog(outcome.describe(endpoint: String(describing: connection.endpoint)),
                           severity: outcome.severity)
                switch outcome {
                case .failed, .failedHandshake:
                    // Genuine failures — a socket that died, or a dial that
                    // broke mid-handshake — mirror into kokoro.log, whose WS
                    // lifecycle trace already carries "connection ready".
                    // Benign TCP-only latency probes (LatencyProbeService)
                    // close before ever reaching .ready with no error and are
                    // classified as .abortedHandshake — don't let those show up
                    // as "FAILED" here (same class of bug Task 2 fixed in
                    // websocket.log).
                    KokoroTTSDebug.log(outcome.describe(endpoint: String(describing: connection.endpoint)))
                case .abortedHandshake, .closedNormally:
                    break
                }
                let remoteStr = String(describing: connection.endpoint)
                let errStr = String(describing: error)
                DispatchQueue.main.async {
                    self.connectionLog?.record(.failed, remote: remoteStr, detail: errStr)
                    self.removeConnection(connection)
                }
            case .cancelled:
                let outcome = ConnectionOutcome.classify(
                    reachedReady: handshake.reachedReady, error: nil)
                Self.wslog(outcome.describe(endpoint: String(describing: connection.endpoint)),
                           severity: outcome.severity)
                let remoteStr = String(describing: connection.endpoint)
                DispatchQueue.main.async {
                    self.connectionLog?.record(.disconnected, remote: remoteStr, detail: nil)
                    self.removeConnection(connection)
                }
            default:
                break
            }
        }
        connection.start(queue: networkQueue)
        Self.wslog("connection.start() called immediately")
        // Bound the wait for the WS upgrade. Without this an accepted socket
        // that never handshakes is held forever — the phone's TCP-only latency
        // probes leaked one per alt URL per minute, and each leak later took an
        // RST from the peer's FIN_WAIT_2 timer that we logged as a failed dial.
        // Same queue as the state handler, so `handshake` stays single-threaded.
        networkQueue.asyncAfter(deadline: .now() + PreHandshakeReapPolicy.deadline) {
            guard PreHandshakeReapPolicy.shouldReap(reachedReady: handshake.reachedReady) else { return }
            Self.wslog("reaping connection from \(connection.endpoint) — no WebSocket handshake "
                       + "within \(Int(PreHandshakeReapPolicy.deadline))s (probe or abandoned dial)")
            connection.cancel()
        }
    }

    /// Schedule a single-shot retry of `start()`. Idempotent — replaces any
    /// already-pending retry so we don't stack timers when `.failed` fires
    /// repeatedly.
    private func scheduleBindRetry() {
        bindRetryWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.bindRetryWorkItem = nil
            self.start()
        }
        bindRetryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.bindRetryInterval, execute: work)
    }

    func stop() {
        bindRetryWorkItem?.cancel()
        bindRetryWorkItem = nil
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        listener?.cancel()
        listener = nil
        for client in clients {
            client.connection.cancel()
        }
        clients.removeAll()
        connectedClientCount = 0
        refreshConnectedClients()
        isRunning = false
        print("[WebSocketServer] Stopped")
    }

    /// Rebuild the public-facing `connectedClients` list from the private
    /// `clients` array. Cheap (typically 1-2 entries); called on every
    /// connect / disconnect / auth / identity. Activity-tick refreshes are
    /// throttled separately in `touchActivity` so a busy stream doesn't
    /// republish 60×/sec.
    private func refreshConnectedClients() {
        connectedClients = clients.map { c in
            ConnectedClientInfo(
                id: c.id,
                remote: c.remoteDescription,
                connectedAt: c.connectedAt,
                lastActivity: c.lastActivity,
                isAuthenticated: c.isAuthenticated,
                deviceID: c.deviceID,
                deviceName: c.deviceName,
                deviceKind: c.deviceKind
            )
        }
    }

    /// Bump `lastActivity` for the connection's owning client and republish
    /// the snapshot — but only if at least 2s have passed since the last
    /// publish. Without throttling, screenshot streaming churns the
    /// observable list dozens of times per second.
    private func touchActivity(for connection: NWConnection) {
        guard let idx = clients.firstIndex(where: { $0.connection === connection }) else { return }
        let now = Date()
        let prev = clients[idx].lastActivity
        clients[idx].lastActivity = now
        if now.timeIntervalSince(prev) >= 2.0 {
            refreshConnectedClients()
        }
    }

    /// Tunnel clients that handle their own WebSocket framing.
    /// Protected by its own lock so registration can happen from the proxy queue
    /// without waiting for the main queue, which may be congested.
    private struct TunnelBroadcaster: @unchecked Sendable {
        let id: ObjectIdentifier
        let sender: @Sendable (Data) -> Void
    }

    @ObservationIgnored
    private let tunnelBroadcastersLock = NSLock()
    @ObservationIgnored
    private nonisolated(unsafe) var tunnelBroadcasters: [TunnelBroadcaster] = []

    var hasConnectedClients: Bool {
        !clients.isEmpty || tunnelBroadcasterCount > 0
    }

    private var tunnelBroadcasterCount: Int {
        tunnelBroadcastersLock.lock()
        defer { tunnelBroadcastersLock.unlock() }
        return tunnelBroadcasters.count
    }

    /// Register a tunnel connection for receiving broadcast messages.
    /// Safe to call from any queue.
    nonisolated func registerTunnelClient(_ conn: NWConnection, sender: @escaping @Sendable (Data) -> Void) {
        let connId = ObjectIdentifier(conn)
        tunnelBroadcastersLock.lock()
        // Remove any existing broadcaster for this connection before adding
        tunnelBroadcasters.removeAll { $0.id == connId }
        tunnelBroadcasters.append(TunnelBroadcaster(id: connId, sender: sender))
        let count = tunnelBroadcasters.count
        tunnelBroadcastersLock.unlock()
        print("[WebSocketServer] Tunnel client registered. \(count) tunnel client(s)")
    }

    /// Unregister a tunnel connection when it disconnects.
    /// Safe to call from any queue.
    nonisolated func unregisterTunnelClient(_ conn: NWConnection) {
        let connId = ObjectIdentifier(conn)
        tunnelBroadcastersLock.lock()
        tunnelBroadcasters.removeAll { $0.id == connId }
        let count = tunnelBroadcasters.count
        tunnelBroadcastersLock.unlock()
        print("[WebSocketServer] Tunnel client unregistered. \(count) tunnel client(s)")
    }

    /// Keyed by message type, not by connection: the same kind of message
    /// failing for the same reason is one story regardless of which client it
    /// was headed for, and the phone reconnects often enough that a
    /// per-connection key would report the same fault on every new socket.
    nonisolated private static let unicastDropGate = LogTransitionGate<String>()

    /// One line when a unicast starts being dropped, one when it recovers, and
    /// nothing in between. `cause == nil` means this send went through.
    nonisolated private static func reportUnicastDrop(kind: String, cause: String?, bytes: Int) {
        switch unicastDropGate.evaluate(kind, cause: cause) {
        case .stayQuiet:
            return
        case .report:
            guard let cause else { return }  // unreachable: .report implies a cause
            QuipLog.write(
                severity: .warn, subsystem: "ws",
                message: "unicast \(kind) (\(bytes) bytes) DROPPED: \(cause). "
                       + "The phone will not receive this update.",
                to: LogPaths.webSocketPath
            )
        case .reportRecovery:
            QuipLog.write(
                severity: .info, subsystem: "ws",
                message: "unicast \(kind) is being delivered again.",
                to: LogPaths.webSocketPath
            )
        }
    }

    /// Send a `LayoutUpdate` (or any other message) to a specific
    /// authenticated connection. Used by `broadcastLayout` when at least
    /// one phone is in QA mode and each client needs a per-pair filtered
    /// window list. Tracks `pendingBytes` like `broadcast(_:)` does so
    /// backpressure logic stays consistent.
    func sendToClient<T: Encodable & Sendable>(_ message: T, connection: NWConnection) {
        let data: Data
        do {
            data = try JSONEncoder().encode(message)
        } catch {
            print("[WebSocketServer] sendToClient encode FAILED kind=\(String(describing: T.self)) err=\(error)")
            return
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "textMessage", metadata: [metadata])
        let payloadSize = data.count
        // Both drops below used to be silent, while the encode failure eight
        // lines up logged — so a unicast that never arrived looked identical to
        // one that was never attempted. Gated per reason: a client stuck
        // unauthenticated or wedged behind backpressure fails EVERY send, and an
        // unthrottled line would bury the signal it exists to give.
        guard let idx = clients.firstIndex(where: { $0.connection === connection }),
              clients[idx].isAuthenticated else {
            Self.reportUnicastDrop(kind: String(describing: T.self),
                                   cause: "no authenticated client for this connection",
                                   bytes: payloadSize)
            return
        }
        if clients[idx].pendingBytes + payloadSize > ClientConnection.maxPendingBytes {
            Self.reportUnicastDrop(kind: String(describing: T.self),
                                   cause: "backpressure — client is over the in-flight cap "
                                        + "of \(ClientConnection.maxPendingBytes) bytes",
                                   bytes: payloadSize)
            return
        }
        Self.reportUnicastDrop(kind: String(describing: T.self), cause: nil, bytes: payloadSize)
        clients[idx].pendingBytes += payloadSize
        let conn = connection
        conn.send(content: data, contentContext: context, isComplete: true,
                  completion: .contentProcessed({ [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let i = self.clients.firstIndex(where: { $0.connection === conn }) {
                    self.clients[i].pendingBytes = max(0, self.clients[i].pendingBytes - payloadSize)
                }
                if error != nil { self.removeConnection(conn) }
            }
        }))
    }

    /// True when at least one authenticated client has a QA pair set.
    /// Drives the broadcastLayout fast path: when no pair is active, encode
    /// the LayoutUpdate once and broadcast (existing behavior). When at
    /// least one is active, encode per-client.
    var anyQAPairActive: Bool {
        clients.contains { client in
            client.isAuthenticated && qaPairByConnection[ObjectIdentifier(client.connection)] != nil
        }
    }

    /// Serial, and that is load-bearing. `JSONEncoder().encode` ran on the
    /// MainActor for payloads up to 4 MiB — `TTSAudioMessage` is 300-700 KB per
    /// chunk, screenshots and diagnostics bundles are larger — so every
    /// broadcast blocked the UI for the length of its own encode. Moving it off
    /// main must not reorder anything: TTS chunks have to reach the phone in
    /// sequence. A serial queue encodes in submission order, and each item hops
    /// back with `DispatchQueue.main.async`, which is FIFO — so sends happen in
    /// call order. A concurrent queue, or a `Task { @MainActor }` hop (unordered
    /// by design), would silently scramble audio.
    private let encodeQueue = DispatchQueue(label: "com.quip.ws.encode", qos: .userInitiated)

    func broadcast<T: Encodable & Sendable>(_ message: T) {
        let kind = String(describing: T.self)
        encodeQueue.async { [weak self] in
            let data: Data
            do {
                data = try JSONEncoder().encode(message)
            } catch {
                print("[WebSocketServer] broadcast encode FAILED kind=\(kind) err=\(error)")
                return
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.deliverBroadcast(data)
            }
        }
    }

    /// The send half of `broadcast`, once the message is already bytes.
    /// Snapshotting `clients` here rather than at call time is deliberate: a
    /// client that dropped while its payload was encoding should not be sent to.
    ///
    /// `restricted`, when given, is what tunnel clients get instead of `data`
    /// (the prompt library with its local-only prompts removed).
    private func deliverBroadcast(_ data: Data, restricted: Data? = nil) {
        // Send to authenticated direct WebSocket clients
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "textMessage", metadata: [metadata])
        for i in clients.indices {
            guard clients[i].isAuthenticated else { continue }
            let data = clients[i].isTunnel ? (restricted ?? data) : data
            let payloadSize = data.count
            // Backpressure: skip this client if its NWConnection is already sitting
            // on a large backlog — a phone that backgrounded and hasn't been TCP-
            // reaped yet must not soak up layout updates, TTS chunks, and screenshots.
            if clients[i].pendingBytes + payloadSize > ClientConnection.maxPendingBytes {
                continue
            }
            clients[i].pendingBytes += payloadSize
            let conn = clients[i].connection
            conn.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed({ [weak self] error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if let idx = self.clients.firstIndex(where: { $0.connection === conn }) {
                        self.clients[idx].pendingBytes = max(0, self.clients[idx].pendingBytes - payloadSize)
                    }
                    if error != nil {
                        self.removeConnection(conn)
                    }
                }
            }))
        }

        // Send to authenticated tunnel clients
        tunnelBroadcastersLock.lock()
        let broadcasters = tunnelBroadcasters
        tunnelBroadcastersLock.unlock()
        for broadcaster in broadcasters {
            broadcaster.sender(restricted ?? data)
        }
    }

    /// Broadcast the prompt library. Local-only prompts (VibeCut project
    /// prompts) go to the owner's LAN / Tailscale / loopback clients only; every
    /// tunnel client gets the library with them removed.
    func broadcastPromptLibrary(_ entries: [PromptEntry]) {
        let safe = PromptPrivacy.strippingLocalOnly(entries)
        encodeQueue.async { [weak self] in
            let full: Data, restricted: Data?
            do {
                full = try JSONEncoder().encode(PromptLibraryMessage(prompts: entries))
                restricted = safe.count == entries.count
                    ? nil : try JSONEncoder().encode(PromptLibraryMessage(prompts: safe))
            } catch {
                print("[WebSocketServer] broadcastPromptLibrary encode FAILED err=\(error)")
                return
            }
            DispatchQueue.main.async {
                self?.deliverBroadcast(full, restricted: restricted)
            }
        }
    }

    /// Broadcast `message` to the owner's LAN / Tailscale / loopback clients
    /// and `tunnelVersion` to every tunnel client (Q-87: Claude's previews
    /// never leave over the tunnel).
    func broadcast<T: Encodable & Sendable>(_ message: T, tunnelVersion: T) {
        encodeQueue.async { [weak self] in
            let full: Data, restricted: Data
            do {
                full = try JSONEncoder().encode(message)
                restricted = try JSONEncoder().encode(tunnelVersion)
            } catch {
                print("[WebSocketServer] broadcast(tunnelVersion:) encode FAILED kind=\(String(describing: T.self)) err=\(error)")
                return
            }
            DispatchQueue.main.async {
                self?.deliverBroadcast(full, restricted: restricted)
            }
        }
    }

    /// Whether `connection` is a direct client classified as tunnel.
    func isTunnelClient(_ connection: NWConnection) -> Bool {
        clients.first(where: { $0.connection === connection })?.isTunnel ?? true
    }

    /// Send a message to authenticated tunnel clients ONLY — does not touch
    /// direct `clients`. Used by `broadcastLayout` when at least one direct
    /// client is in QA mode: direct clients get per-client filtered updates
    /// via `sendToClient`, but tunnel-routed phones can't have per-connection
    /// pair state (the tunnel doesn't surface per-phone identity), so they
    /// always receive the unfiltered LayoutUpdate.
    func broadcastTunnelsOnly<T: Encodable & Sendable>(_ message: T) {
        let data: Data
        do {
            data = try JSONEncoder().encode(message)
        } catch {
            print("[WebSocketServer] broadcastTunnelsOnly encode FAILED kind=\(String(describing: T.self)) err=\(error)")
            return
        }
        tunnelBroadcastersLock.lock()
        let broadcasters = tunnelBroadcasters
        tunnelBroadcastersLock.unlock()
        for broadcaster in broadcasters {
            broadcaster.sender(data)
        }
    }

    /// Send a message to a specific connection (used for auth results).
    /// `nonisolated` because it's a pure encode-then-write helper that touches
    /// no `self` state — safe to call from the network queue during handshake.
    private nonisolated func send<T: Encodable>(_ message: T, to connection: NWConnection) {
        let data: Data
        do {
            data = try JSONEncoder().encode(message)
        } catch {
            print("[WebSocketServer] send encode FAILED kind=\(String(describing: T.self)) err=\(error)")
            return
        }

        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "textMessage", metadata: [metadata])

        connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed({ error in
            if let error = error {
                print("[WebSocketServer] Send error: \(error)")
            }
        }))
    }

    // MARK: - Private

    private nonisolated static func wslog(_ msg: String, severity: QuipLog.Severity = .info) {
        QuipLog.write(severity: severity, subsystem: "ws", message: msg, to: LogPaths.webSocketPath)
        print("[WebSocketServer] \(msg)")
    }

    private nonisolated static func oversizedImageId(from data: Data) -> String? {
        let prefix = Data(data.prefix(4096))
        guard let text = String(data: prefix, encoding: .utf8),
              text.contains("\"type\":\"image_upload\""),
              let keyRange = text.range(of: "\"imageId\":\"") else { return nil }
        let remainder = text[keyRange.upperBound...]
        guard let end = remainder.firstIndex(of: "\"") else { return nil }
        return String(remainder[..<end])
    }

    // addConnection is handled inline in newConnectionHandler to avoid
    // DispatchQueue.main.async delay which causes ECONNABORTED

    private func removeConnection(_ connection: NWConnection) {
        clients.removeAll(where: { $0.connection === connection })
        connectedClientCount = clients.count
        refreshConnectedClients()
        // §B17 — drop the per-connection log-once flag so reconnects of the
        // same logical client get a fresh diagnostic. Without this, a noisy
        // connection's UUID would never re-emit even after a real reconnect.
        unknownFrameLogged.remove(ObjectIdentifier(connection))
        qaPairByConnection.removeValue(forKey: ObjectIdentifier(connection))
        // Force the NWConnection to tear down immediately. Without this the
        // socket's send buffer can sit on queued bytes (layout updates, TTS
        // chunks) until the kernel notices — which on a dead Wi-Fi link can
        // take the full TCP keepalive window (~30s). Repeated over a night,
        // that's how you grow to tens of GB of resident memory.
        connection.cancel()
        print("[WebSocketServer] Connection removed. \(clients.count) remaining.")
    }

    private func isAuthenticated(_ connection: NWConnection) -> Bool {
        clients.first(where: { $0.connection === connection })?.isAuthenticated ?? false
    }

    private func setAuthenticated(_ connection: NWConnection) {
        if let index = clients.firstIndex(where: { $0.connection === connection }) {
            clients[index].isAuthenticated = true
            refreshConnectedClients()
        }
    }

    /// Match an inbound `heartbeat_ack` to its outstanding heartbeat and
    /// clear the pending state for that client. If the seq doesn't match
    /// the pending one (e.g. delayed ack after a newer heartbeat already
    /// fired), still record `lastHeartbeatAckAt` since the connection
    /// proved itself responsive. (GH #19.)
    private func applyHeartbeatAck(_ msg: HeartbeatAckMessage, from connection: NWConnection) {
        guard let idx = clients.firstIndex(where: { $0.connection === connection }) else { return }
        clients[idx].lastHeartbeatAckAt = Date()
        if clients[idx].pendingHeartbeatSeq == msg.seq {
            clients[idx].pendingHeartbeatSeq = nil
            clients[idx].pendingHeartbeatSentAt = nil
        }
    }

    /// Apply an inbound `device_identity` message from a peer (typically the
    /// phone after auth). Updates the matched client's metadata + republishes
    /// the public list so UI reflects the device name.
    private func applyPeerIdentity(_ msg: DeviceIdentityMessage, from connection: NWConnection) {
        guard let idx = clients.firstIndex(where: { $0.connection === connection }) else { return }
        clients[idx].deviceID = msg.deviceID
        clients[idx].deviceName = msg.displayName
        clients[idx].deviceKind = msg.deviceKind

        // Dedup the same phone reaching the Mac on two paths (LAN + Tailscale
        // racing, or a socket the phone abandoned on reconnect). Drop any OTHER
        // connection already claiming this deviceID and keep THIS (freshest)
        // one: a genuine reconnect's new socket wins over a not-yet-reaped dead
        // one, and the Mac stops fanning layout/TTS broadcasts out to two
        // sockets that reset each other — the dual-socket "flap". The phone's
        // own dedup converges to a single client; this just closes the Mac's
        // half of the overlap window.
        let stale = clients.filter { $0.connection !== connection && $0.deviceID == msg.deviceID }
        for s in stale {
            Self.wslog("dedup: dropping older connection for deviceID \(msg.deviceID) (\(s.remoteDescription ?? "?"))")
            removeConnection(s.connection)
        }
        refreshConnectedClients()
    }

    /// Stable per-installation UUID. Generated on first call and persisted in
    /// `UserDefaults` under `quip.deviceID`. The phone uses this to key
    /// per-backend state (PIN in Keychain, paired-backend row) so that state
    /// survives URL/hostname changes.
    nonisolated static func deviceID() -> String {
        let key = "quip.deviceID"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let new = UUID().uuidString
        UserDefaults.standard.set(new, forKey: key)
        return new
    }

    /// True for an RFC1918 private-LAN IPv4 literal (10/8, 172.16-31/12,
    /// 192.168/16). Deliberately excludes loopback (127/8), link-local
    /// (169.254/16), and Tailscale CGNAT (100.64-127/10) — the phone reaches
    /// Tailscale on its own path and we never want to advertise a TS address
    /// as "local network". Delegates to the shared `NetworkClassifier` so the
    /// Mac's advertise gate and the phone's `urlPriority` can never drift.
    nonisolated static func isPrivateIPv4(_ ip: String) -> Bool {
        NetworkClassifier.isRFC1918IPv4(ip)
    }

    /// True for a PRIMARY Wi-Fi/Ethernet interface name (`en0`, `en1`; USB and
    /// Thunderbolt Ethernet adapters also enumerate as `en*`). Excludes every
    /// interface that carries a private-IPv4 address the phone can NOT reach:
    /// Internet-Sharing / Thunderbolt bridges (`bridge*`), VPN/Tailscale tunnels
    /// (`utun*`), virtualization host interfaces (`vmenet*`, `vnic*`, `vboxnet*`,
    /// `vlan*`), and Apple Wireless Direct Link (`awdl*`, `llw*`). Advertising a
    /// bridge/VM subnet IP (e.g. `192.168.2.1` on `bridge100`) as a LAN URL
    /// dead-ends the "Use Local Network" switch, so only `en*` is advertised.
    nonisolated static func isPrimaryLANInterface(_ name: String) -> Bool {
        name.hasPrefix("en")
    }

    /// Ready-to-use LAN WebSocket URLs this Mac is reachable on — one per
    /// private-IPv4 address on a PRIMARY (`en*`) interface that's up and
    /// non-loopback. Sent in `DeviceIdentityMessage.localURLs` so the phone can
    /// learn the LAN path even when it only ever paired over Tailscale. The WS
    /// listener binds a fixed `0.0.0.0:listenPort`, so the port is constant. Bridge /
    /// VM / tunnel interfaces are excluded (see `isPrimaryLANInterface`) — their
    /// private IPs are not reachable from the phone.
    nonisolated static func localWebSocketURLs(port: UInt16 = listenPort) -> [String] {
        var urls: [String] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0 else { return [] }
        defer { freeifaddrs(ifaddrPtr) }
        var ptr = ifaddrPtr
        while let p = ptr {
            defer { ptr = p.pointee.ifa_next }
            let flags = Int32(p.pointee.ifa_flags)
            let ifName = String(cString: p.pointee.ifa_name)
            guard (flags & IFF_UP) == IFF_UP,
                  (flags & IFF_LOOPBACK) == 0,
                  isPrimaryLANInterface(ifName),
                  let addr = p.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                                 &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard rc == 0 else { continue }
            let ip = String(cString: host)
            guard isPrivateIPv4(ip) else { continue }
            let url = "ws://\(ip):\(port)"
            if !urls.contains(url) { urls.append(url) }
        }
        return urls
    }

    /// Per-host auth throttle. See AuthThrottle.swift for policy.
    private let authThrottle = AuthThrottle()

    private func handleAuthMessage(_ data: Data, from connection: NWConnection) {
        KokoroTTSDebug.log("handleAuthMessage: \(data.count) bytes from \(connection.endpoint)")
        guard let authMsg = MessageCoder.decode(AuthMessage.self, from: data) else {
            KokoroTTSDebug.log("auth: failed to decode AuthMessage")
            send(AuthResultMessage(success: false, error: "Malformed auth message"), to: connection)
            return
        }

        guard let expectedPIN = pinManager?.pin, !expectedPIN.isEmpty else {
            KokoroTTSDebug.log("auth: no PIN configured in pinManager (pinManager=\(pinManager == nil ? "nil" : "set"))")
            send(AuthResultMessage(success: false, error: "Server PIN not configured"), to: connection)
            return
        }

        let remoteStr = String(describing: connection.endpoint)
        let host = AuthThrottle.host(from: remoteStr)

        // Reject locked-out hosts BEFORE comparing the PIN — there's nothing
        // they can send during a lockout window that we want to act on.
        if case .locked(let remaining) = authThrottle.check(host: host) {
            let secs = Int(remaining.rounded(.up))
            KokoroTTSDebug.log("auth: host \(host) locked, \(secs)s remaining")
            send(AuthResultMessage(success: false,
                                   error: "Too many attempts; try again in \(secs)s"),
                 to: connection)
            connectionLog?.record(.authFailed, remote: remoteStr,
                                  detail: "locked (\(secs)s remaining)")
            return
        }

        if authMsg.pin == expectedPIN {
            KokoroTTSDebug.log("auth: PIN matched, sending success")
            authThrottle.recordSuccess(host: host)
            setAuthenticated(connection)
            send(AuthResultMessage(success: true, error: nil), to: connection)
            // Stable backend UUID so the phone can key per-backend state
            // (PIN in Keychain, paired-backend row) against something that
            // survives URL/hostname changes. See DeviceIdentityMessage.
            send(DeviceIdentityMessage(
                deviceID: Self.deviceID(),
                deviceKind: "mac",
                displayName: Host.current().localizedName ?? "Mac",
                localURLs: Self.localWebSocketURLs()
            ), to: connection)
            print("[WebSocketServer] Client authenticated successfully")
            connectionLog?.record(.authSucceeded, remote: remoteStr, detail: nil)
            onClientAuthenticated?()
        } else {
            // Never log either PIN. Lengths only, so we can still spot a
            // misconfigured client.
            KokoroTTSDebug.log("auth: PIN mismatch (got len=\(authMsg.pin.count), expected len=\(expectedPIN.count))")
            authThrottle.recordFailure(host: host)
            // Schedule the response after a brief delay so a brute-force
            // script bottlenecks at one attempt per few seconds rather than
            // racing the network. Lower bound 0 means the first wrong PIN
            // gets answered immediately — typo tolerance.
            let delayMs: Int
            if case .proceed(let d) = authThrottle.check(host: host) { delayMs = d } else { delayMs = 0 }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                guard let self else { return }
                self.send(AuthResultMessage(success: false, error: "Incorrect PIN"), to: connection)
                print("[WebSocketServer] Authentication failed: incorrect PIN")
                self.connectionLog?.record(.authFailed, remote: remoteStr, detail: "incorrect PIN")
            }
        }
    }

    /// `nonisolated` because the body just arms an async receive callback on
    /// the NWConnection — all `self` access inside the callback already hops
    /// to main via `DispatchQueue.main.async`.
    private nonisolated func receiveMessage(on connection: NWConnection) {
        connection.receiveMessage { [weak self] content, contentContext, isComplete, error in
            guard let self else { return }

            if let error = error {
                print("[WebSocketServer] Receive error: \(error)")
                DispatchQueue.main.async {
                    self.removeConnection(connection)
                }
                return
            }

            // Skip non-text WS frames. NWProtocolWebSocket delivers ping/pong
            // payloads here even with `autoReplyPing = true` — the framework
            // sends the pong itself but the original ping bytes still surface
            // as a "message" with opcode `.ping`. Without this filter every
            // 10s iOS keepalive lands in the JSON dispatcher, fails to parse,
            // and emits `type=unknown (4 bytes)` to kokoro.log forever.
            if let metadata = contentContext?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata,
               metadata.opcode != .text && metadata.opcode != .binary {
                self.receiveMessage(on: connection)
                return
            }

            if let data = content, !data.isEmpty {
                // Application-layer drop: matches the WebSocket protocol's
                // maximumMessageSize above. Image uploads from the phone are
                // commonly 1-10 MiB (base64-encoded JPEG/PNG). The previous 64KB
                // cap silently murdered every image_upload, leaving the phone's
                // spinner hanging forever. TTS audio chunks run 300-700 KB so
                // they comfortably fit under the ceiling. See WSLimits.
                if data.count > WSLimits.maxMessageBytes {
                    KokoroTTSDebug.log("WS: dropping oversized msg \(data.count) bytes")
                    print("[WebSocketServer] Dropping oversized message (\(data.count) bytes)")
                    Self.wslog("drop_oversized bytes=\(data.count) image_id=\(Self.oversizedImageId(from: data) ?? "<unknown>")")
                    self.receiveMessage(on: connection)
                    return
                }

                let receivedData = data
                DispatchQueue.main.async {
                    let messageType = MessageCoder.messageType(from: receivedData)
                    KokoroTTSDebug.log("WS received: type=\(messageType ?? "unknown") (\(receivedData.count) bytes)")

                    // §B17 — when a frame fails JSON parse (messageType nil),
                    // dump the raw bytes the FIRST time per connection so the
                    // next session can identify what's leaking through. After
                    // the first dump per connection, suppress further `type=
                    // unknown` log entries so the log doesn't flood. Cleared
                    // when the connection drops via `removeConnection`.
                    if messageType == nil {
                        let cid = ObjectIdentifier(connection)
                        if !self.unknownFrameLogged.contains(cid) {
                            self.unknownFrameLogged.insert(cid)
                            let utf8 = String(data: receivedData, encoding: .utf8) ?? "<non-utf8>"
                            let hex = receivedData.map { String(format: "%02x", $0) }.joined(separator: " ")
                            KokoroTTSDebug.log("§B17 first-unknown bytes utf8=\"\(utf8)\" hex=[\(hex)]")
                            // The frame is about to be dropped on the floor by
                            // the `guard let type` in handleIncomingMessage, so
                            // a phone-side send vanishes into thin air. Say so
                            // in the log the user is actually told to read —
                            // once per connection, same suppression as above.
                            QuipLog.write(
                                severity: .warn, subsystem: "ws",
                                message: "dropped inbound frame with no decodable `type` field "
                                       + "(\(receivedData.count) bytes): \"\(utf8.prefix(200))\". "
                                       + "Further malformed frames on this connection are suppressed.",
                                to: LogPaths.webSocketPath
                            )
                        }
                    }

                    // Auth messages bypass rate limiting and auth checks
                    if messageType == "auth" {
                        self.handleAuthMessage(receivedData, from: connection)
                        return
                    }

                    // Rate limit, per client: 20 a second, and a separate, larger
                    // budget for dictation audio (`InboundRateLimiter`). The
                    // first few drops of each second are logged; until
                    // 2026-12-09 they were silent. Only for a peer that is
                    // past the auth check, and with the type cleaned, because
                    // this runs before that check and the type is the peer's.
                    guard let clientIndex = self.clients.firstIndex(where: { $0.connection === connection }) else {
                        return
                    }
                    let verdict = self.clients[clientIndex].rateLimiter.admit(
                        InboundRateLimiter.kind(ofMessageType: messageType))
                    if verdict == .dropReport, !self.requireAuth || self.isAuthenticated(connection) {
                        Self.wslog("rate limit: dropping type=\(InboundRateLimiter.logSafe(type: messageType)) "
                            + "from=\(self.clients[clientIndex].remoteDescription ?? "?") "
                            + "(over the per-second budget; at most "
                            + "\(InboundRateLimiter.maxReportedDropsPerWindow) drops a second are logged)",
                            severity: .warn)
                    }
                    guard verdict.isAllowed else { return }

                    // All other messages require authentication
                    guard !self.requireAuth || self.isAuthenticated(connection) else {
                        print("[WebSocketServer] Dropping message from unauthenticated client: \(messageType ?? "unknown")")
                        return
                    }

                    // §B5: inbound device_identity from the peer — populate the
                    // per-client display name + kind so MenuBarExtra and Settings
                    // can render "iPhone 17 Pro Max" instead of "[::1]:54321".
                    // Don't forward to onMessageReceived; it's metadata, not a
                    // host-level command.
                    if messageType == "device_identity",
                       let msg = MessageCoder.decode(DeviceIdentityMessage.self, from: receivedData) {
                        self.applyPeerIdentity(msg, from: connection)
                        self.touchActivity(for: connection)
                        return
                    }

                    // GH #19: heartbeat_ack from the iOS client. Match seq,
                    // clear pending, update lastHeartbeatAckAt. Don't forward
                    // to onMessageReceived — pure liveness metadata.
                    if messageType == "heartbeat_ack",
                       let ack = MessageCoder.decode(HeartbeatAckMessage.self, from: receivedData) {
                        self.applyHeartbeatAck(ack, from: connection)
                        self.touchActivity(for: connection)
                        return
                    }

                    // A direct client marked as tunnel (see `classifyAsTunnel`)
                    // may not act on local-only prompts any more than a proxy one.
                    if self.clients[clientIndex].isTunnel,
                       let id = Self.refusedTunnelPromptID(in: receivedData, localOnly: self.localOnlyPromptIDs()) {
                        Self.wslog("tunnel client refused: prompt id=\(id) is local-only", severity: .warn)
                        return
                    }
                    if self.clients[clientIndex].isTunnel, let type = Self.refusedTunnelType(in: receivedData) {
                        Self.wslog("tunnel client refused: \(type) is local-only", severity: .warn)
                        return
                    }
                    self.touchActivity(for: connection)
                    self.onMessageWithConnection?(receivedData, connection)
                    self.onMessageReceived?(receivedData)
                }
            }

            // Continue receiving
            self.receiveMessage(on: connection)
        }
    }
}
