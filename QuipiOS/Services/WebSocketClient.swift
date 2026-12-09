// WebSocketClient.swift
// QuipiOS — URLSessionWebSocketTask client for Mac communication
// Connects to Mac via Cloudflare tunnel (wss://) or local (ws://)

import Foundation
import Observation
import Security
import CommonCrypto
import UIKit
import Network

// MARK: - Certificate Pinning for Cloudflare Tunnel

/// Pins Cloudflare's certificate chain for wss://*.trycloudflare.com connections.
/// Local ws:// connections bypass pinning entirely.
///
/// Pin set is loaded from a manifest at runtime so a Cloudflare CA rotation
/// doesn't require an app update — the resolution order is:
///
///   1. `~/Documents/quip-cert-pins.json` in the app's Documents container
///      (user/MDM override; lets a sysadmin patch pins without rebuilding).
///   2. `CertPins.json` in the app bundle (the canonical default; ships with
///      the app — edit `QuipiOS/Resources/CertPins.json` to update).
///   3. Hardcoded fallback baked into source so unit tests with no bundle
///      and no Documents file still pin against a known set.
///
/// Manifest shape (both override and bundled):
///   { "spkiHashes": ["base64...", "base64..."] }
///
/// To produce new SPKI hashes when Cloudflare rotates: see
/// `docs/protocol.md` → "Certificate Pinning (Cloudflare Tunnel)" for the
/// openssl recipe.
final class CloudflareCertificatePinningDelegate: NSObject, URLSessionDelegate {

    /// Told the host whose chain failed the pin check, on the session's
    /// delegate queue. The task itself only fails with NSURLErrorCancelled,
    /// which says nothing about why.
    private let onReject: (@Sendable (String) -> Void)?

    init(onReject: (@Sendable (String) -> Void)? = nil) {
        self.onReject = onReject
        super.init()
    }

    /// Manifest JSON shape. Extra fields in the file (commentary, chain
    /// notes) are ignored, so the JSON can carry inline documentation
    /// without breaking decoding.
    private struct PinManifest: Decodable {
        let spkiHashes: [String]
    }

    /// Lazily-resolved pin set. Computed (not `let`) so a user can drop a
    /// new override file at runtime and the next connection picks it up
    /// without restarting the app.
    static var pinnedSPKIHashes: Set<String> {
        if let override = loadFromDocuments(), !override.isEmpty {
            return override
        }
        if let bundled = loadFromBundle(), !bundled.isEmpty {
            return bundled
        }
        return Self.hardcodedFallback
    }

    /// Hardcoded SPKI hashes used when no manifest is loadable. Mirrors the
    /// bundled `CertPins.json` so test targets without the resource still
    /// pin to the same set — `CertPinningTests` fails if the two drift.
    ///
    /// Chain as of 2026-10-13: trycloudflare.com (leaf, NOT pinned) → WE1 →
    /// GTS Root R4. The other roots are the CAs Cloudflare issues edge
    /// certificates from, so a CA change at renewal keeps the tunnel up.
    static let hardcodedFallback: Set<String> = [
        "kIdp6NNEd8wsugYyyIYFsi1ylMCED3hZbSR8ZFsa/A4=", // WE1 (Google Trust Services intermediate; signs trycloudflare.com today)
        "hxqRlPTu1bMS/0DITB1SSu0vd4u/8l8TjPgfaAp63Gc=", // GTS Root R1
        "Vfd95BwDeSQo+NUYxVEEIlvkOlWY2SalKK1lPhzOx78=", // GTS Root R2
        "QXnt2YHvdHR3tJYmQIr0Paosp6t/nggsEGD4QJZ3Q0g=", // GTS Root R3
        "mEflZT5enoR1FuXLgYYGqnVEoZvmf9c2bVBpiOjYQ0c=", // GTS Root R4 (root of today's chain)
        "C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M=", // ISRG Root X1 (Let's Encrypt)
        "diGVwiVYbubAI3RW4hB9xU8e/CH2GnkuvVFZE8zmgzI=", // ISRG Root X2 (Let's Encrypt)
        "oyD01TTXvpfBro3QSZc1vIlcMjrdLTiL/M9mLCPX+Zo=", // SSL.com Root Certification Authority ECC
        "0cRTd+vc1hjNFlHcLgLCHXUeWqn80bNDH/bs9qMTSPo=", // SSL.com Root Certification Authority RSA
        "G/ANXI8TwJTdF+AFBM8IiIUPEv0Gf6H5LA/b9guG4yE=", // SSL.com TLS ECC Root CA 2022
        "K89VOmb1cJAN3TK6bf4ezAbJGC1mLcG2Dh97dnwr3VQ=", // SSL.com TLS RSA Root CA 2022
    ]

    /// Override path inside the app's Documents container. iOS sandboxes mean
    /// only the user (via Files.app or sharing) or an MDM profile can drop
    /// a file here, so the trust boundary matches the existing app data.
    private static var documentsOverrideURL: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("quip-cert-pins.json")
    }

    /// `pinnedSPKIHashes` is COMPUTED (deliberately — a dropped-in override file
    /// is picked up without a relaunch), so both loaders re-run on every read.
    /// Every cause they report is PERSISTENT (a malformed file stays malformed),
    /// and the failure self-amplifies: a bad pin set fails the pin check →
    /// the connection is cancelled → the client reconnects → new handshake →
    /// more lines. Latch so each distinct cause is reported once, and re-armed
    /// only when the cause changes (or the load starts succeeding).
    static let documentsPinLatch = LogLatch()
    static let bundlePinLatch = LogLatch()

    /// `url`/`latch`/`log` are injected so tests can drive the failure paths
    /// without touching the real app container. Defaults are the production
    /// wiring.
    static func loadFromDocuments(url: URL? = documentsOverrideURL,
                                  latch: LogLatch = documentsPinLatch,
                                  log: (String) -> Void = { print($0) }) -> Set<String>? {
        guard let url else { return nil }
        // No override file is the normal case — stay quiet. But a file that
        // EXISTS and won't parse must be loud: the user (or MDM) deliberately
        // placed pins here, we silently ignore them, fall through to the
        // bundled/hardcoded set, and every connection then fails a pin check
        // for reasons nothing in the logs explains.
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let manifest = try JSONDecoder().decode(PinManifest.self, from: data)
            // "Using the override" is itself a per-handshake line — latch it on
            // the pin set so it announces the override once, not every connect.
            let v = latch.verdict(for: "ok:\(manifest.spkiHashes.sorted().joined(separator: ","))")
            if v.shouldLog {
                log("[Quip][CertPin] Using Documents override (\(manifest.spkiHashes.count) pin(s))" + v.suffix)
            }
            return Set(manifest.spkiHashes)
        } catch {
            // Keyed on the fault's SHAPE, not "\(error)" — see LogLatch.fingerprint.
            let v = latch.verdict(for: "err:" + LogLatch.fingerprint(of: error))
            if v.shouldLog {
                log("[Quip][CertPin] Documents override present but UNUSABLE at \(url.lastPathComponent) "
                    + "err=\(error) — IGNORING it and falling back to the bundled/hardcoded pins" + v.suffix)
            }
            return nil
        }
    }

    static func loadFromBundle(url: URL? = Bundle.main.url(forResource: "CertPins", withExtension: "json"),
                               latch: LogLatch = bundlePinLatch,
                               log: (String) -> Void = { print($0) }) -> Set<String>? {
        guard let url else {
            let v = latch.verdict(for: "missing")
            if v.shouldLog {
                log("[Quip][CertPin] CertPins.json missing from bundle — falling back to hardcoded pins" + v.suffix)
            }
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            let pins = Set(try JSONDecoder().decode(PinManifest.self, from: data).spkiHashes)
            latch.noteSuccess()
            return pins
        } catch {
            // Keyed on the fault's SHAPE, not "\(error)" — see LogLatch.fingerprint.
            let v = latch.verdict(for: "err:" + LogLatch.fingerprint(of: error))
            if v.shouldLog {
                log("[Quip][CertPin] bundled CertPins.json UNUSABLE err=\(error) — falling back to hardcoded pins" + v.suffix)
            }
            return nil
        }
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let host = challenge.protectionSpace.host

        // Only pin for trycloudflare.com — local LAN connections use default handling
        guard host.hasSuffix("trycloudflare.com") else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        // Evaluate the trust chain first
        var error: CFError?
        guard SecTrustEvaluateWithError(serverTrust, &error) else {
            NSLog("[CertPin] Trust evaluation failed for %@: %@", host, error?.localizedDescription ?? "unknown")
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        // Check if any certificate in the chain matches a pinned SPKI hash
        let chainLength = SecTrustGetCertificateCount(serverTrust)
        guard let certChain = SecTrustCopyCertificateChain(serverTrust) as? [SecCertificate] else {
            NSLog("[CertPin] Could not copy certificate chain for %@", host)
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        // Resolve the pin set ONCE per handshake. `pinnedSPKIHashes` is a
        // computed property that hits the filesystem and runs a JSON decode, so
        // reading it inside the loop did that work 2-3× per handshake (once per
        // certificate in the chain) — and, before the latches above, emitted
        // its failure lines that many times too.
        let pins = Self.pinnedSPKIHashes
        if let i = Self.firstPinnedPosition(in: certChain, pins: pins) {
            NSLog("[CertPin] Pin matched at chain position %d for %@", i, host)
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
            return
        }

        NSLog("[CertPin] No pinned certificate matched for %@ (chain length: %d)", host, chainLength)
        onReject?(host)
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    /// Position of the first certificate in `chain` whose SPKI hash is in
    /// `pins`, or nil when none is. Pure so tests can drive it with real
    /// certificates and no handshake.
    static func firstPinnedPosition(in chain: [SecCertificate], pins: Set<String>) -> Int? {
        chain.firstIndex { cert in
            spkiSHA256(of: cert).map(pins.contains) ?? false
        }
    }

    /// Base64(SHA-256(SubjectPublicKeyInfo DER)) for a certificate — the
    /// same value `openssl x509 -pubkey | openssl pkey -pubin -outform der |
    /// openssl dgst -sha256 -binary | base64` prints, which is what the pin
    /// files hold. `SecKeyCopyExternalRepresentation` returns only the bare
    /// key (PKCS#1 for RSA, X9.63 for EC), so the ASN.1 SPKI prefix for the
    /// key's algorithm and size is put back before hashing. Hashing the bare
    /// key, as this did before, never matched a pin. Returns nil for a key
    /// type with no known prefix, which therefore never matches.
    static func spkiSHA256(of certificate: SecCertificate) -> String? {
        guard let publicKey = SecCertificateCopyKey(certificate),
              let attributes = SecKeyCopyAttributes(publicKey) as? [CFString: Any],
              let keyType = attributes[kSecAttrKeyType] as? String,
              let bits = attributes[kSecAttrKeySizeInBits] as? Int,
              let prefix = spkiPrefix(keyType: keyType, bits: bits) else { return nil }
        var error: Unmanaged<CFError>?
        guard let rawKey = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else { return nil }

        let spki = prefix + rawKey
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = spki.withUnsafeBytes { bytes in
            CC_SHA256(bytes.baseAddress, CC_LONG(spki.count), &hash)
        }
        return Data(hash).base64EncodedString()
    }

    /// DER header of a SubjectPublicKeyInfo up to the key bits, for the key
    /// shapes public CAs use.
    private static func spkiPrefix(keyType: String, bits: Int) -> Data? {
        let rsa = kSecAttrKeyTypeRSA as String
        let ec = kSecAttrKeyTypeECSECPrimeRandom as String
        let hex: String
        switch (keyType, bits) {
        case (rsa, 2048): hex = "30820122300d06092a864886f70d01010105000382010f00"
        case (rsa, 4096): hex = "30820222300d06092a864886f70d01010105000382020f00"
        case (ec, 256): hex = "3059301306072a8648ce3d020106082a8648ce3d030107034200"
        case (ec, 384): hex = "3076301006072a8648ce3d020106052b81040022036200"
        default: return nil
        }
        var bytes = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return bytes
    }
}

/// The client's place in its URL list, and the rule for leaving a URL
/// (PRD 2026-10-07, US-012). A value type so the rule is unit-testable
/// without a socket.
///
/// A URL is abandoned for the next one when it has not authenticated since
/// it became current (the first failure moves on, as before), when it has
/// failed twice in a row since it last authenticated, or at once on an
/// address-class error. Before this, a URL that had authenticated once was
/// retried forever: the 2026-10-07 QA pass redialed a vanished link-local
/// address for over two minutes while the Mac answered on its LAN address.
/// Leaving the last URL wraps to the first, which means every URL failed.
struct URLFailoverCursor: Equatable {
    private(set) var urls: [URL] = []
    private(set) var index = 0
    /// The current URL authenticated since it became current.
    private(set) var authenticatedOnCurrent = false
    /// Failed attempts on the current URL since it last authenticated (or
    /// became current). A drop of a working connection counts as one.
    private(set) var failuresOnCurrent = 0

    enum Step: Equatable {
        /// Keep the current URL; retry it after the backoff.
        case retry
        /// Moved on to the next URL; dial it now.
        case advanced
        /// Every URL failed and the cursor is back on the first; dial it
        /// after the backoff.
        case wrapped
    }

    init(urls: [URL] = []) {
        self.urls = urls
    }

    var current: URL? { urls.indices.contains(index) ? urls[index] : nil }
    var hasFallback: Bool { index + 1 < urls.count }

    mutating func noteAuthenticated() {
        authenticatedOnCurrent = true
        failuresOnCurrent = 0
    }

    /// Back to the primary for the next dial (a network path change). Keeps
    /// `authenticatedOnCurrent`, so a rewound primary gets a retry before it
    /// is given up on. Returns false when already there.
    @discardableResult
    mutating func rewindToPrimary() -> Bool {
        guard !urls.isEmpty, index != 0 else { return false }
        index = 0
        failuresOnCurrent = 0
        return true
    }

    mutating func noteFailure(addressClassError: Bool) -> Step {
        guard !urls.isEmpty else { return .retry }
        failuresOnCurrent += 1
        let abandon = !authenticatedOnCurrent || failuresOnCurrent >= 2 || addressClassError
        guard abandon else { return .retry }
        authenticatedOnCurrent = false
        failuresOnCurrent = 0
        if index + 1 < urls.count {
            index += 1
            return .advanced
        }
        index = 0
        return .wrapped
    }
}

@Observable
@MainActor
final class WebSocketClient {

    var isConnected = false
    var isConnecting = false
    var isAuthenticated = false
    var authError: String?
    var serverURL: URL?
    var lastError: String?
    /// Structured cause of the most recent disconnect. Set BEFORE clearing
    /// `isConnected` / calling `handleDisconnect` so the §K pill and
    /// DiagnosticsSheet render the typed reason instead of keyword-matching
    /// the free-form `lastError` string. Cleared on a fresh connect attempt
    /// and on `disconnect()` (user-initiated).
    var lastDisconnectReason: DisconnectReason?

    var onLayoutUpdate: ((LayoutUpdate) -> Void)?
    /// Mac → phone: a swrm story was moved into `in_progress` ("Started").
    /// (project, taskId, title, ts). The host renders a card/toast. (US-004.)
    var onSwrmStoryStarted: ((SwrmStoryStartedMessage) -> Void)?
    var onStateChange: ((String, String) -> Void)?
    var onTerminalContent: ((String, String, String?, [String]?, TerminalAutosuggest?) -> Void)?  // (windowId, content, screenshot, urls, autosuggest)
    var onOutputDelta: ((String, String, String, Bool) -> Void)?  // (windowId, windowName, text, isFinal)
    // (windowId, windowName, sessionId, sequence, isFinal, wavData)
    var onTTSAudio: ((String, String, String, Int, Bool, Data) -> Void)?
    /// Mac asks the phone to switch its selected window — fired when the Mac just
    /// spawned a new window (e.g. duplicate) and wants the phone to follow along.
    var onSelectWindow: ((String) -> Void)?
    /// Mac broadcasts its current frontmost ManagedWindow.id (or nil if the
    /// frontmost app is untracked). Phone uses this to auto-retarget
    /// `selectedWindowId` when the user has the "Auto" pref enabled.
    /// (wishlist §B16.)
    var onFrontmostChanged: ((String?) -> Void)?
    var onProjectDirectories: (([String]) -> Void)?
    /// Mac responded to a `scan_iterm_windows` request with the full list of
    /// iTerm2 windows it can see. The iOS scan sheet listens for this.
    var onITermWindowList: (([ITermWindowInfo]) -> Void)?
    var onError: ((String) -> Void)?
    var onAuthRequired: (() -> Void)?
    var onAuthResult: ((Bool, String?) -> Void)?
    /// Backend identifies itself with a stable UUID right after auth_ok.
    /// `BackendConnectionManager` uses this to key per-backend state.
    var onDeviceIdentity: ((DeviceIdentityMessage) -> Void)?
    /// Mac is sending back a preferences snapshot the phone previously
    /// uploaded — used to repopulate UserDefaults after a reinstall.
    var onPreferencesRestore: ((PreferencesSnapshot) -> Void)?
    /// Mac dropped the QA pair on this connection — either a paired window
    /// vanished, went off-screen sustained ≥5s, or the IDs the phone replayed
    /// post-reconnect don't match. Phone exits QA mode and shows a toast.
    /// Args: (missingId, reason).
    var onQAPairLost: ((String, String) -> Void)?
    /// Mac sent its current TCC permission status. Phone surfaces it in the
    /// settings sheet + as a badge on the main screen when anything is denied.
    var onMacPermissions: ((MacPermissionsMessage) -> Void)?
    /// Q-90: whether the Mac will restart Quip on its own (`reliability_status`).
    var onReliabilityStatus: ((ReliabilityStatusMessage) -> Void)?
    /// Mac confirms an image upload; argument is the absolute path the Mac wrote.
    var onImageUploadAck: ((String) -> Void)?
    /// Mac rejects an image upload; argument is a human-readable reason.
    var onImageUploadError: ((String) -> Void)?
    /// Mac confirmed a `send_text` (and, from US-115 on, a `paste_prompt`);
    /// argument is the message's id. Fires for every ack, including ids the
    /// latency tracker has evicted, so a broadcast can count each target.
    var onSendTextAck: ((UUID) -> Void)?
    /// Mac reported an `error` that names the `send_text` or `paste_prompt`
    /// it answers (US-115); argument is that message's id. Fires before
    /// `onError`, which still shows the reason.
    var onSendTextError: ((UUID) -> Void)?
    /// Latest Whisper model lifecycle state from the Mac. Starts as .preparing
    /// until the Mac broadcasts its status. SpeechService reads this at PTT-start
    /// to decide between remote (Whisper) and local (SFSpeech) paths.
    var whisperStatus: WhisperState = .preparing
    /// Mac returned the final transcript for a session.
    var onTranscriptResult: ((UUID, String, String?) -> Void)?
    #if DEBUG
    /// Test seam, nil in the app and absent from Release builds: when set,
    /// audio chunks go here instead of the socket, so a test can stand in for
    /// the Mac (`PTTRapidPressHarnessTests`, `RemoteChunkDeliveryTests`).
    /// Return false to act as a client with no socket.
    var audioChunkSink: ((AudioChunkMessage) -> Bool)?
    #endif
    /// Mac returned a diagnostics bundle (zip of the three logs + system
    /// info). Wired by ConnectionDiagnosticsSheet to drop the zip in
    /// Documents and open a UIActivityViewController.
    var onDiagnosticsBundle: ((DiagnosticsBundleMessage) -> Void)?
    /// Mac returned a tail snapshot of its three log files as text.
    /// Wired by ConnectionDiagnosticsSheet to render inline so the
    /// user sees recent events without triggering the full zip path.
    var onLogTail: ((LogTailMessage) -> Void)?
    /// Mac sent the latest prompt-library catalog (wishlist §57).
    /// Phone caches into `promptLibrary` so the Prompts sheet can render
    /// without a fresh fetch.
    var onPromptLibrary: (([PromptEntry]) -> Void)?
    /// Mac confirms prompt create/update reached disk, or reports why it failed.
    var onPutPromptAck: ((PutPromptAckMessage) -> Void)?
    /// Mac confirms prompt delete reached disk, or reports why it failed.
    var onDeletePromptAck: ((DeletePromptAckMessage) -> Void)?
    /// Mac confirms a VibeCut prompt sync completed (with the synced/skipped
    /// counts), or reports why it could not run.
    var onSyncVibeCutAck: ((SyncVibeCutAckMessage) -> Void)?
    /// Mac answered `vibecut_status_request` (Q-85): whether VibeCut changed
    /// since the last sync. The Prompts hub sets this directly, as it does
    /// `onSyncVibeCutAck`; no manager bridge.
    var onVibeCutStatus: ((VibeCutStatusMessage) -> Void)?
    /// Every URL in the list failed and the client wrapped back to the first.
    /// Fires once per exhausted pass, before the first URL is dialed again,
    /// so the connection manager can re-run Bonjour and rebuild the list from
    /// the Mac's announced URLs instead of redialing a dead address (US-012).
    var onURLListExhausted: (() -> Void)?
    /// Cached catalog from the Mac — published so SwiftUI views can
    /// observe directly (avoids piping through host state).
    var promptLibrary: [PromptEntry] = []
    /// The Mac's build (Q-86), from `mac_build` on auth. nil until it arrives
    /// and again after any disconnect, so a reconnect to another Mac never
    /// shows the old one's row.
    var macBuild: MacBuildMessage?
    var onMacBuild: ((MacBuildMessage) -> Void)?
    /// Q-87: files Claude opened on the Mac, newest first. Replaced whole on
    /// every `claude_previews`.
    var claudePreviews: [ClaudePreviewItem] = []
    /// Q-87: the Mac's "Show Claude's previews on phone" switch — "off", "on",
    /// "stale", "unreadable", or "remote" (tunnel: not available). nil until a
    /// Mac that supports it says so; the Settings row stays hidden.
    var claudePreviewsState: String?
    /// Q-87: the full image the viewer asked for.
    var onClaudePreviewImage: ((ClaudePreviewImageMessage) -> Void)?

    /// Cached PIN for the current session — used for auto-auth on reconnect
    private(set) var sessionPIN: String?

    private var webSocketTask: URLSessionWebSocketTask?
    private var session: URLSession?
    private var pinningDelegate: CloudflareCertificatePinningDelegate?
    /// Host whose certificate failed the pin check on the current attempt.
    private var pinRejectedHost: String?
    private var intentionalDisconnect = false
    /// Full URL list for the current pairing — primary at index 0,
    /// fallbacks after — and the position in it. On a failure the cursor
    /// decides whether to retry the URL, move to the next one, or wrap to the
    /// first (see `URLFailoverCursor`). Reset on every fresh connect call;
    /// rewound to the primary on an NWPathMonitor path change. Internal, not
    /// private, so tests can place it without dialing; production code moves
    /// it only through connect, `handleDisconnect`, `resetToPrimaryURL` and
    /// auth success.
    var failover = URLFailoverCursor()
    private var reconnectDelay: TimeInterval = 1.0
    private var reconnectTask: Task<Void, Never>?
    private var connectionTimeoutTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private var foregroundProbeTask: Task<Void, Never>?

    /// Watches for OS-level network path changes (WiFi roam, VPN flap, cellular
    /// regained). When path becomes satisfied while we're disconnected,
    /// short-circuit the exponential backoff and reconnect immediately.
    private var pathMonitor: NWPathMonitor?
    /// Periodic watchdog that catches the rare case where `isConnecting` flips
    /// true but never resolves — neither becomes connected nor errors out.
    /// Force-restarts the connection after the stall threshold.
    private var stuckWatchdogTask: Task<Void, Never>?
    private var connectingStartedAt: Date?
    /// Fires if the server never returns an `auth_result` after the transport
    /// connected. The stuck watchdog only guards the `isConnecting` window,
    /// which ends on ping-success — so without this a transport-up but
    /// auth-dead path (e.g. a Tailscale socket that opens but never speaks)
    /// would hang forever with no multi-URL failover.
    private var authTimeoutTask: Task<Void, Never>?

    /// Stall threshold for the watchdog — once `isConnecting` has been true
    /// this long without progress, the watchdog rips the socket down and
    /// re-runs `establishConnection` so the user isn't stuck on "Connecting…".
    private static let stuckThresholdSec: TimeInterval = 25

    /// Budget for the server's first `auth_result` after the transport
    /// connects. No reply within this → the path is app-layer-dead; tear it
    /// down so `connect(toURLs:)` advances to the next candidate URL.
    private static let authTimeoutSeconds: TimeInterval = 6

    /// Pure, in-memory connection metrics for the diagnostics view / export.
    private(set) var connectionMetrics = ConnectionMetrics()
    /// Socket-start time for the in-flight attempt (drives time-to-auth).
    private var connectStartedAt: Date?

    /// Diagnostic ring buffer — last 30 connection events with timestamps.
    /// Surfaced via `recentConnectionEvents` for the in-app diag panel.
    private var connectionEvents: [String] = []
    var recentConnectionEvents: [String] { connectionEvents }

    /// Phase 3: which physical hop the WebSocket is using. Inferred at sample
    /// time from `serverURL`; stable for the lifetime of a single connection.
    /// `.localWS` = direct LAN ws://; `.cloudflareTunnel` = wss://*.trycloudflare.com;
    /// `.unknown` for anything else (custom relays, future transports).
    enum LatencyTransport: String, Equatable, Codable {
        case localWS
        case cloudflareTunnel
        case unknown

        /// Pure classifier so tests can drive it without spinning up a socket.
        static func classify(_ url: URL?) -> LatencyTransport {
            guard let url else { return .unknown }
            switch url.scheme {
            case "ws":
                return .localWS
            case "wss":
                if url.host?.hasSuffix("trycloudflare.com") == true {
                    return .cloudflareTunnel
                }
                return .unknown
            default:
                return .unknown
            }
        }
    }

    /// Phase 3: which radio is the phone actually using right now. Read off
    /// the existing NWPathMonitor at sample time. iOS hides Wi-Fi/cellular
    /// RSSI from non-system apps, so this is the best signal-class proxy
    /// without MetricKit aggregation lag.
    enum LatencyNetworkClass: String, Equatable, Codable {
        case wifi
        case cellular
        case wired
        case unknown
    }

    /// Pure classifier for an NWPath. Wi-Fi wins over cellular if the path
    /// has both (rare; happens during a hand-off). `.unknown` when the path
    /// is unsatisfied or carries no recognized interface — keeps samples
    /// from getting silently bucketed as Wi-Fi when the radio state is
    /// genuinely unknown.
    nonisolated static func networkClass(for path: NWPath) -> LatencyNetworkClass {
        guard path.status == .satisfied else { return .unknown }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        if path.usesInterfaceType(.wiredEthernet) { return .wired }
        return .unknown
    }

    /// Population std-dev (in ms) of `netRtt` across `samples`, computed
    /// inline so handleSendTextAck stays O(N) per sample without a separate
    /// per-bucket cache. Returns 0 if fewer than 2 samples — variance of a
    /// single sample is undefined; treat as "stable until proven otherwise."
    nonisolated static func netVariance(of samples: [LatencySample]) -> Int {
        guard samples.count >= 2 else { return 0 }
        let values = samples.map { Double($0.netRtt) }
        let mean = values.reduce(0, +) / Double(values.count)
        let sumSq = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
        return Int((sumSq / Double(values.count)).squareRoot().rounded())
    }

    /// One round-trip text-land sample. `totalRtt` is observed end-to-end on
    /// the phone (send→ack); `injectMs` is what the Mac reports for its own
    /// AppleScript / paste duration; `netRtt = totalRtt - injectMs` isolates
    /// the network from the Mac. Path is "pasteText" or "sendText" so a
    /// Codex-only regression doesn't smear the Claude bucket.
    ///
    /// Phase 3 widens with `transport`, `networkClass`, and `netVariance` so
    /// the future `BackendScorer` can answer "is the slowdown my Mac, the
    /// link, or the radio?" — and so per-message routing has signal to
    /// prefer the lowest-score backend without flapping on a single spike.
    struct LatencySample: Equatable {
        let timestamp: Date
        let totalRtt: Int   // ms — phone send to phone ack-receive
        let injectMs: Int   // ms — Mac AppleScript / paste alone
        let totalMs: Int    // ms — Mac message-arrival to text-landed
        let netRtt: Int     // ms — totalRtt - totalMs
        let path: String    // "pasteText" | "sendText" | "probe"
        let transport: LatencyTransport
        let networkClass: LatencyNetworkClass
        /// ms — population std-dev of the last (≤10) `netRtt` samples for
        /// the same transport bucket on this client at insert time. High
        /// variance = lossy / weak link → Phase 3 scorer penalizes it.
        let netVariance: Int
        /// Phase 3 commit 2: URL host portion (no scheme, no port) of the
        /// connection that produced this sample. `transport` alone lumps
        /// Bonjour LAN and Tailscale CGNAT together; `serverURLHost` is
        /// what URLSwapPolicy needs to address per-URL buckets when
        /// deciding whether an alt path is faster than the current one.
        /// Empty string when the sample was recorded without a known URL
        /// (legacy paths; shouldn't happen post-migration).
        let serverURLHost: String
    }

    /// Rolling buffer of recent text-land samples (cap 100). Read by
    /// SettingsSheet → Diagnostics to render the friendly average +
    /// sparkline. Triggers @Observable redraws on each append.
    private(set) var latencySamples: [LatencySample] = []
    private static let latencySampleCap = 100

    /// Outbound send_text bookkeeping: messageId → moment we put it on the
    /// wire. The ack handler looks up by messageId, computes deltas, and
    /// removes the entry. Capped at 32 — anything older than that has
    /// almost certainly been dropped on the floor by the Mac.
    private var pendingSendTexts: [UUID: Date] = [:]

    /// (#7) Last `SelectWindowMessage.windowId` we sent. Cached so we can
    /// re-sync the Mac on every auth_result success — the Mac nils its
    /// `clientSelectedWindowId` when the selected window vanishes from its
    /// snapshot, and without a resend the phone's selection effectively
    /// disappears Mac-side until the user re-picks.
    private(set) var lastSelectedWindowId: String?

    /// Phase 3: latest classification from NWPathMonitor. Updated on every
    /// path change so the next `handleSendTextAck` can stamp the sample
    /// with the current radio without re-walking the path. `.unknown` until
    /// the first path update lands.
    private(set) var currentNetworkClass: LatencyNetworkClass = .unknown

    init() {
        startPathMonitor()
        startStuckWatchdog()
    }

    /// Stops the path monitor + stall watchdog. Call from `forget(_:)` so a
    /// pruned backend's client doesn't leak its background subscribers. The
    /// `[weak self]` captures inside the handlers already make stale fires
    /// harmless, but cancelling is tidier.
    func teardownDiagnostics() {
        pathMonitor?.cancel()
        pathMonitor = nil
        stuckWatchdogTask?.cancel()
        stuckWatchdogTask = nil
    }

    /// Predicate: should a `.satisfied` NWPath event tear down whatever the
    /// client is doing and kick a fresh connection attempt? Factored out as
    /// a pure function for test coverage — see `PathDrivenReconnectGuardTests`.
    ///
    /// The `!isConnecting` guard is load-bearing: without it, a Wi-Fi path
    /// flap (router DHCP renewal, BSSID roam, screen-on radio wakeup — all
    /// fire 2-3 `.satisfied` events within a few seconds) preempts the
    /// in-flight handshake mid-ping, spawns a fresh socket, and the previous
    /// socket dies Mac-side as `POSIX 57 ENOTCONN`. The `startStuckWatchdog`
    /// (5s tick, `stuckThresholdSec` deadline) already covers the genuine
    /// "in-flight handshake actually wedged" case, so refusing to preempt
    /// an in-flight attempt loses nothing — worst case is one extra
    /// connection-timeout cycle on a true Wi-Fi → cellular handoff.
    nonisolated static func shouldKickReconnect(isConnected: Bool,
                                                isConnecting: Bool,
                                                intentional: Bool,
                                                hasServerURL: Bool) -> Bool {
        return !isConnected && !isConnecting && !intentional && hasServerURL
    }

    /// Subscribes to network path changes. When the path becomes satisfied and
    /// we're not already connected (or mid-connect), reset the backoff and
    /// kick a connection attempt. Catches the "phone gave up retrying after a
    /// network blip" failure mode that leaves the UI stuck on "Connecting…".
    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self else { return }
                self.currentNetworkClass = Self.networkClass(for: path)
                if path.status == .satisfied {
                    self.logEvent("network path satisfied")
                    if Self.shouldKickReconnect(isConnected: self.isConnected,
                                                isConnecting: self.isConnecting,
                                                intentional: self.intentionalDisconnect,
                                                hasServerURL: self.serverURL != nil) {
                        self.logEvent("path-driven reconnect kick")
                        self.reconnectDelay = 1.0
                        self.reconnectTask?.cancel()
                        self.reconnectTask = nil
                        self.establishConnection()
                    } else {
                        // Diagnostic: spell out which guard tripped so future
                        // POSIX-57 sleuthing can tell "guard fired correctly"
                        // from "monitor dead". Most common case during a
                        // Wi-Fi flap burst is isConnecting=true.
                        let why: String
                        if self.isConnected { why = "already connected" }
                        else if self.isConnecting { why = "handshake in-flight" }
                        else if self.intentionalDisconnect { why = "intentional disconnect" }
                        else { why = "no server URL" }
                        self.logEvent("path-driven reconnect suppressed (\(why))")
                    }
                } else {
                    self.logEvent("network path unsatisfied (\(path.status))")
                }
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        pathMonitor = monitor
    }

    /// Periodically checks whether we've been stalled mid-connect. If
    /// `isConnecting` has been true for more than `stuckThresholdSec` without
    /// flipping to connected (and we're not intentionally disconnected),
    /// rip the socket down and start over. Belt-and-suspenders against
    /// URLSession's occasional zombie state where the ping callback never
    /// fires and the connection-timeout task somehow never trips either.
    private func startStuckWatchdog() {
        stuckWatchdogTask?.cancel()
        stuckWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, let self else { return }
                if self.isConnecting,
                   !self.intentionalDisconnect,
                   let started = self.connectingStartedAt,
                   Date().timeIntervalSince(started) > Self.stuckThresholdSec {
                    let secs = Int(Date().timeIntervalSince(started))
                    self.logEvent("stall watchdog tripped after \(secs)s — forcing reconnect")
                    let reason: DisconnectReason = .stalled(seconds: secs)
                    self.lastDisconnectReason = reason
                    self.lastError = reason.label
                    self.connectingStartedAt = Date()  // start clock for next attempt
                    self.handleDisconnect()
                }
            }
        }
    }

    /// Fail over when the transport connected but the server never returned an
    /// `auth_result`. Once ping-success flips `isConnecting` false, the stuck
    /// watchdog goes dormant and nothing else times out the "awaiting
    /// authentication" state — so a half-open path (observed: a Tailscale
    /// socket that opens but never speaks) would hang indefinitely. Cancelled
    /// the moment ANY auth_result arrives (success / failure / auth_required),
    /// which proves the app layer is alive on this URL.
    private func startAuthTimeout() {
        authTimeoutTask?.cancel()
        authTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.authTimeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if !self.isAuthenticated, !self.intentionalDisconnect {
                self.logEvent("auth timeout after \(Int(Self.authTimeoutSeconds))s — no auth_result; failing over")
                self.lastDisconnectReason = .stalled(seconds: Int(Self.authTimeoutSeconds))
                self.handleDisconnect()
            }
        }
    }

    /// Append a timestamped line to the diagnostic ring buffer (cap 30) and
    /// echo to NSLog. Cheap; called from connection lifecycle transitions so
    /// the in-app diag panel can show what actually happened without the user
    /// having to plug in a Mac and tail device logs.
    private func logEvent(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] \(msg)"
        connectionEvents.append(line)
        if connectionEvents.count > 30 { connectionEvents.removeFirst(connectionEvents.count - 30) }
        NSLog("[WebSocketClient] %@", msg)
    }

    /// Combined diagnostics text (metrics + recent events) for the in-app
    /// diagnostics sheet and a future support export.
    func diagnosticsReport() -> String {
        connectionMetrics.formattedReport()
            + "\n\nRecent events (\(connectionEvents.count)):\n"
            + connectionEvents.joined(separator: "\n")
    }

    func connect(to url: URL) {
        connect(toURLs: [url])
    }

    /// Multi-URL connect with auto-fallback. Tries `urls[0]` first; if the
    /// initial WS handshake fails OR no auth_result lands within
    /// `authTimeoutSeconds`, advances to `urls[1]` and so on. Used by the
    /// LAN/Tailscale fallback flow — `BackendConnectionManager` passes the
    /// merged paired-backend URL list (LAN first, Tailscale fallback).
    /// Single-URL callers route here via `connect(to:)`.
    func connect(toURLs urls: [URL]) {
        guard let first = urls.first else { return }
        intentionalDisconnect = false
        failover = URLFailoverCursor(urls: urls)
        serverURL = first
        reconnectDelay = 1.0
        lastError = nil
        lastDisconnectReason = nil
        isConnecting = true
        connectingStartedAt = Date()
        logEvent("connect(toURLs: \(urls.count) total, primary: \(first.absoluteString))")
        establishConnection()
    }

    /// Reset the URL pointer so the next reconnect starts from the
    /// primary again. Called by `BackendConnectionManager` on
    /// `NWPathMonitor` path-change — after a Wi-Fi join/leave the LAN
    /// URL may have become reachable again and we want to prefer it.
    func resetToPrimaryURL() {
        guard failover.rewindToPrimary() else { return }
        if let first = failover.current { serverURL = first }
        logEvent("resetToPrimaryURL: rewound to index 0")
    }

    /// POSIX errnos meaning the address itself is unusable, not just slow:
    /// 49 EADDRNOTAVAIL (the local address vanished with its interface),
    /// 50 ENETDOWN, 51 ENETUNREACH, 65 EHOSTUNREACH. One of these abandons a
    /// URL at once instead of after two failures (US-012). iOS reports its
    /// own errno, which can differ from what the Mac logged for the same
    /// outage.
    nonisolated static let addressClassPOSIXCodes: Set<Int> = [49, 50, 51, 65]

    /// The POSIX errno behind a socket error, wherever it was put: an
    /// `NSPOSIXErrorDomain` error (what a dropped established socket
    /// reports), a Network.framework `NWError.posix`, CFNetwork's stream
    /// error keys, or an underlying error. nil when there is none: a dial
    /// URLSession could not complete reports only `NSURLErrorDomain` -1004.
    nonisolated static func posixCode(of error: Error?) -> Int? {
        guard let error else { return nil }
        if let nw = error as? NWError, case .posix(let code) = nw { return Int(code.rawValue) }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return ns.code }
        if (ns.userInfo["_kCFStreamErrorDomainKey"] as? Int) == 1,
           let code = ns.userInfo["_kCFStreamErrorCodeKey"] as? Int {
            return code
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            return posixCode(of: underlying)
        }
        return nil
    }

    nonisolated static func isAddressClassError(_ error: Error?) -> Bool {
        guard let code = posixCode(of: error) else { return false }
        return addressClassPOSIXCodes.contains(code)
    }

    func disconnect() {
        intentionalDisconnect = true
        // Another Mac (or none) next: its previews are its own.
        claudePreviews = []
        claudePreviewsState = nil
        keepaliveTask?.cancel()
        keepaliveTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil
        authTimeoutTask?.cancel()
        authTimeoutTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        session?.invalidateAndCancel()
        session = nil
        pinningDelegate = nil
        isConnected = false
        isConnecting = false
        isAuthenticated = false
        macBuild = nil
        authError = nil
        sessionPIN = nil
        // Bug #1 — without these, the previous run's "Stalled 26s — resetting"
        // watchdog message lingers in the top-bar lastError view even after
        // disconnect/forget. Picker simultaneously shows "Enter tunnel URL"
        // because urlText is empty — confusing contradiction at fresh launch
        // when a previously-paired backend was forgotten.
        lastError = nil
        lastDisconnectReason = .userInitiated
        connectingStartedAt = nil
        NSLog("[WebSocketClient] Disconnected intentionally")
    }

    /// Called when the app resigns active (user swipes away, switches apps, etc).
    /// Starts a background task so iOS gives the socket ~30s of grace before suspending
    /// network I/O — enough to cover most quick app switches without dropping the
    /// connection at all.
    func suspendForBackground() {
        guard backgroundTaskId == .invalid else { return }
        backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "QuipWebSocket") { [weak self] in
            DispatchQueue.main.async { self?.endBackgroundTask() }
        }
    }

    /// Called when the app returns to active. Ends the background task, probes the
    /// socket with a short-timeout ping, and force-reconnects (with backoff reset to 1s)
    /// if the probe doesn't come back fast. Prevents the 2–10s "stuck reconnecting"
    /// UI after a quick app switch.
    func resumeFromBackground() {
        endBackgroundTask()
        foregroundProbeTask?.cancel()

        // If we were already mid-reconnect, shortcut the exponential delay so the
        // user doesn't wait out a 2–10s sleep after foregrounding.
        if !isConnected && !intentionalDisconnect {
            reconnectDelay = 1.0
            reconnectTask?.cancel()
            reconnectTask = nil
            establishConnection()
            return
        }

        guard let task = webSocketTask else { return }

        foregroundProbeTask = Task { [weak self] in
            let pongReceived = await Self.probeSocket(task: task, timeoutNanos: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            if !pongReceived {
                NSLog("[WebSocketClient] Foreground probe failed — forcing reconnect")
                self.reconnectDelay = 1.0
                self.handleDisconnect()
            }
        }
    }

    /// Send a WebSocket ping and wait up to `timeoutNanos` for a response.
    /// Returns true if the pong came back in time, false otherwise.
    private nonisolated static func probeSocket(task: URLSessionWebSocketTask, timeoutNanos: UInt64) async -> Bool {
        let result = ProbeResult()
        task.sendPing { error in
            Task { await result.set(error == nil) }
        }
        try? await Task.sleep(nanoseconds: timeoutNanos)
        return await result.get() ?? false
    }

    private actor ProbeResult {
        private var value: Bool?
        func set(_ v: Bool) { if value == nil { value = v } }
        func get() -> Bool? { value }
    }

    private func endBackgroundTask() {
        guard backgroundTaskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskId)
        backgroundTaskId = .invalid
    }

    func sendAuth(pin: String) {
        sessionPIN = pin
        authError = nil
        send(AuthMessage(pin: pin))
        NSLog("[WebSocketClient] Sent auth message")
    }

    /// QA mode — set the pair for THIS connection. Mac will filter its
    /// LayoutUpdate broadcast to only these two windows for this client.
    func setQAPair(targetId: String, terminalId: String) {
        send(SetQAPairMessage(targetId: targetId, terminalId: terminalId))
    }

    /// QA mode — clear the pair for THIS connection.
    func clearQAPair() {
        send(ClearQAPairMessage())
    }

    /// Tell the Mac who this phone is so its connected-clients table can
    /// show a human label instead of an endpoint string. Reuses
    /// `DeviceIdentityMessage` (Mac→phone uses the same shape going the
    /// other way). Called after auth_result success and after every
    /// reconnect that returns success without a fresh PIN exchange.
    func sendSelfIdentity() {
        let id = KeychainDeviceID.get()
        let name = UIDevice.current.name
        send(DeviceIdentityMessage(deviceID: id, deviceKind: "ios", displayName: name))
    }

    /// Round-trip a SendTextAckMessage into a LatencySample. Drops samples
    /// for messageIds we never sent (or whose entry has aged out of the
    /// pending-bookkeeping cap) so a stale ack from a prior session can't
    /// poison the rolling buffer.
    /// Phase 3 commit 3: probe-sample append used by `LatencyProbeService`.
    /// Probe samples carry `path = "probe"` and zero on the Mac-side fields
    /// (probes don't traverse Mac processing); only `netRtt` is meaningful.
    /// Caller pre-classifies `transport` because the probe service has the
    /// alt URL in scope while this class only knows its own `serverURL`.
    func appendProbeSample(host: String, netRtt: Int, transport: LatencyTransport) {
        let sample = LatencySample(
            timestamp: Date(),
            totalRtt: netRtt,
            injectMs: 0,
            totalMs: 0,
            netRtt: netRtt,
            path: "probe",
            transport: transport,
            networkClass: currentNetworkClass,
            netVariance: 0,
            serverURLHost: host
        )
        latencySamples.append(sample)
        if latencySamples.count > Self.latencySampleCap {
            latencySamples.removeFirst(latencySamples.count - Self.latencySampleCap)
        }
        NSLog("[Quip][LATENCY] path=probe netRtt=%d host=%@ transport=%@",
              netRtt, host, transport.rawValue)
    }

    private func handleSendTextAck(_ msg: SendTextAckMessage) {
        onSendTextAck?(msg.messageId)
        guard let sentAt = pendingSendTexts.removeValue(forKey: msg.messageId) else {
            NSLog("[WebSocketClient] send_text_ack with unknown messageId %@", msg.messageId.uuidString)
            return
        }
        let totalRtt = Int(Date().timeIntervalSince(sentAt) * 1000)
        // Mac's totalMs covers message-arrival → text-landed (Mac-side end-to-end).
        // Subtracting from the phone-observed RTT gives a clean network-only
        // figure. Clamp at 0 to defend against clock skew putting it negative.
        let netRtt = max(0, totalRtt - msg.totalMs)
        // Phase 3: stamp transport from current serverURL, networkClass from
        // the live path monitor, and netVariance from the most recent
        // same-transport samples on this client. Variance is computed BEFORE
        // appending so it reflects the prior 10-sample distribution — the
        // current sample's deviation gets reflected in the *next* one's
        // variance, which is the property the scorer actually wants.
        let transport = LatencyTransport.classify(serverURL)
        let recentSameTransport = latencySamples
            .filter { $0.transport == transport }
            .suffix(10)
        let variance = Self.netVariance(of: Array(recentSameTransport))
        let host = serverURL?.host ?? ""
        let sample = LatencySample(
            timestamp: Date(),
            totalRtt: totalRtt,
            injectMs: msg.injectMs,
            totalMs: msg.totalMs,
            netRtt: netRtt,
            path: msg.path,
            transport: transport,
            networkClass: currentNetworkClass,
            netVariance: variance,
            serverURLHost: host
        )
        latencySamples.append(sample)
        if latencySamples.count > Self.latencySampleCap {
            latencySamples.removeFirst(latencySamples.count - Self.latencySampleCap)
        }
        NSLog("[Quip][LATENCY] path=%@ totalRtt=%d netRtt=%d injectMs=%d macTotal=%d transport=%@ net=%@ var=%d host=%@",
              msg.path, totalRtt, netRtt, msg.injectMs, msg.totalMs,
              transport.rawValue, currentNetworkClass.rawValue, variance, host)
    }

    /// Q-85: ask the Mac whether VibeCut changed since the last sync. The
    /// answer arrives on `onVibeCutStatus`; an older Mac never answers.
    @discardableResult
    func requestVibeCutStatus() -> Bool {
        send(VibeCutStatusRequestMessage())
    }

    @discardableResult
    func send<T: Codable>(_ message: T) -> Bool {
        guard let task = webSocketTask else {
            NSLog("[WebSocketClient] send skipped kind=%@ err=no active socket",
                  String(describing: T.self))
            return false
        }
        // Latency tracking — record the moment we put a SendTextMessage on
        // the wire so the SendTextAck handler can compute total round-trip.
        // Messages without a messageId are ignored (older protocol, Mac can't
        // ack them anyway). Cap the dict so a Mac that never acks doesn't
        // grow this unbounded.
        // A paste_prompt is acked the same way since US-115, so it is tracked
        // too; otherwise every library-prompt broadcast logged one "unknown
        // messageId" per target.
        let trackedID = (message as? SendTextMessage)?.messageId ?? (message as? PastePromptMessage)?.messageId
        if let mid = trackedID {
            pendingSendTexts[mid] = Date()
            if pendingSendTexts.count > 32 {
                if let oldest = pendingSendTexts.min(by: { $0.value < $1.value }) {
                    pendingSendTexts.removeValue(forKey: oldest.key)
                }
            }
        }
        // (#7) Cache the last selection so we can re-sync the Mac on every
        // auth_result success — Mac drops clientSelectedWindowId when the
        // selected window vanishes from its snapshot (iTerm respawn, layout
        // change), and the phone has no other prompt to re-pick. Caching
        // here intercepts every existing call site without touching them.
        if let sw = message as? SelectWindowMessage {
            lastSelectedWindowId = sw.windowId
        }
        do {
            let data = try JSONEncoder().encode(message)
            let string = String(data: data, encoding: .utf8) ?? ""
            task.send(.string(string)) { error in
                if let error = error {
                    NSLog("[WebSocketClient] send transport FAILED kind=%@ err=%@",
                          String(describing: T.self), error.localizedDescription)
                }
            }
            return true
        } catch {
            NSLog("[WebSocketClient] send encode FAILED kind=%@ err=%@",
                  String(describing: T.self), error.localizedDescription)
            return false
        }
    }

    /// Send pre-encoded JSON. Used by services that already have a Data
    /// blob and don't need a second encode pass.
    func sendRaw(_ data: Data) {
        guard let task = webSocketTask else { return }
        let string = String(data: data, encoding: .utf8) ?? ""
        task.send(.string(string)) { error in
            if let error = error {
                NSLog("[WebSocketClient] sendRaw error: %@", error.localizedDescription)
            }
        }
    }

    /// Serialize and send an audio chunk. Safe to call from any thread;
    /// uses the same URLSessionWebSocketTask.send path as other outbound messages.
    /// False when the chunk was dropped here: no socket at this moment, or
    /// it could not be encoded. The caller counts these (`phone.log`
    /// `unsent=`), because a dropped chunk is speech the Mac never hears.
    ///
    /// `onSendError` runs, on an arbitrary queue, when a chunk that was
    /// handed to the socket fails afterwards (the socket was reset under it):
    /// such a chunk counted as sent but never left the phone.
    @discardableResult
    func sendAudioChunk(_ msg: AudioChunkMessage,
                        onSendError: (@Sendable () -> Void)? = nil) -> Bool {
        #if DEBUG
        if let audioChunkSink {
            return audioChunkSink(msg)
        }
        #endif
        guard let data = MessageCoder.encode(msg),
              let task = webSocketTask else { return false }
        task.send(.data(data)) { err in
            if let err {
                NSLog("[WebSocketClient] audio chunk send failed: %@", err.localizedDescription)
                onSendError?()
            }
        }
        return true
    }

    // MARK: - Private

    private func establishConnection() {
        guard let url = serverURL else { return }

        webSocketTask?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        connectionTimeoutTask?.cancel()
        // Single choke point for every (re)connect path (connect / reconnect /
        // resumeFromBackground): kill any pending auth-timeout from the prior
        // attempt so a ghost 6s task can't fire against this new connection.
        authTimeoutTask?.cancel()
        authTimeoutTask = nil
        connectionMetrics.recordConnectAttempt()
        connectStartedAt = Date()

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 10

        // Pins wss://*.trycloudflare.com to Cloudflare's CAs (GH #10); every
        // other host gets default handling. Pin set lives in
        // QuipiOS/Resources/CertPins.json (docs/protocol.md → "Updating
        // Pins"); a user override at ~/Documents/quip-cert-pins.json wins —
        // see CloudflareCertificatePinningDelegate for the resolution order.
        // The session holds its delegate strongly; every path that replaces
        // `session` calls invalidateAndCancel(), which releases it.
        pinRejectedHost = nil
        // Main queue, not a Task: the rejection is queued before the task's
        // own failure, which also reaches the client through the main queue.
        let delegate = CloudflareCertificatePinningDelegate(onReject: { [weak self] host in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.pinRejectedHost = host } }
        })
        pinningDelegate = delegate
        let urlSession = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        session = urlSession

        let task = urlSession.webSocketTask(with: url)
        // Allow large messages for base64-encoded image uploads and TTS audio
        // payloads (URLSession default is 1 MB). See Shared/Constants.swift.
        task.maximumMessageSize = WSLimits.maxMessageBytes
        webSocketTask = task
        task.resume()

        NSLog("[WebSocketClient] Connecting to %@", url.absoluteString)

        // Connection timeout — give up if the initial ping doesn't respond.
        // Adaptive: when a fallback URL remains (LAN primary + Tailscale /
        // Cloudflare fallback), use a short 4s budget so a dead/unreachable
        // primary fails over fast instead of stalling ~8s. On the LAST URL
        // (no fallback left) keep the full 8s so a slow-but-reachable tunnel
        // link still gets a fair chance. A reachable LAN/tunnel handshake +
        // ping completes well under 4s, so this only trims the dead-primary case.
        let hasFallbackURL = failover.hasFallback
        let connectTimeoutNs: UInt64 = hasFallbackURL ? 4_000_000_000 : 8_000_000_000
        connectionTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: connectTimeoutNs)
            guard let self, !Task.isCancelled else { return }
            if !self.isConnected && self.isConnecting {
                NSLog("[WebSocketClient] Connection timeout")
                self.lastDisconnectReason = .timedOut
                self.lastError = DisconnectReason.timedOut.label
                self.handleDisconnect()
            }
        }

        // Start receive loop
        receiveNext()

        // Check connection by sending a ping
        task.sendPing { [weak self] error in
            guard let self else { return }
            DispatchQueue.main.async {
                // A socket this client already replaced or tore down still
                // answers its pending ping, with NSURLErrorCancelled. Acting
                // on that cancelled the NEXT attempt's timeout and sent it
                // through handleDisconnect, which now also counts failures.
                guard self.webSocketTask === task else { return }
                self.connectionTimeoutTask?.cancel()
                self.connectionTimeoutTask = nil

                if let error = error {
                    let detail = Self.connectFailureDetail(error, pinRejectedHost: self.pinRejectedHost)
                    self.logEvent("initial ping failed: \(detail)")
                    let reason: DisconnectReason = .networkError(detail)
                    self.lastDisconnectReason = reason
                    self.lastError = reason.label
                    self.handleDisconnect(error: error)
                } else {
                    self.logEvent("connected, awaiting authentication")
                    self.isConnected = true
                    self.isConnecting = false
                    self.connectingStartedAt = nil
                    self.authError = nil
                    self.lastError = nil
                    self.lastDisconnectReason = nil
                    self.reconnectDelay = 1.0
                    // Do NOT mark the URL authenticated here (failover
                    // .noteAuthenticated): the transport is up but
                    // UNauthenticated. Marking it now would delay the multi-URL
                    // failover (see URLFailoverCursor) on a path that opens but
                    // never returns auth_result. It is set on auth_result
                    // success instead.
                    self.startKeepalive()
                    self.startAuthTimeout()
                    // Don't send auth eagerly — wait for the server's first
                    // auth_result message which carries the auth_required
                    // signal. On a Mac with `requireAuth=false` the server
                    // immediately replies success=true, and a stray PIN we
                    // sent here would land at handleAuthMessage where the
                    // missing pinManager.pin produces "Server PIN not
                    // configured" → flips isAuthenticated back to false →
                    // phone gets stuck in "Authenticating…". The cached
                    // sessionPIN now waits in the auth_result handler and
                    // only fires when we actually see the auth_required
                    // signal.
                }
            }
        }
    }

    /// What a failed connect attempt reports. A pin rejection surfaces as a
    /// bare "cancelled", so name the real cause when the delegate saw one.
    nonisolated static func connectFailureDetail(_ error: Error, pinRejectedHost: String?) -> String {
        if let host = pinRejectedHost {
            return "\(host)'s certificate is not from a CA Quip trusts for the tunnel (pin check failed)"
        }
        return error.localizedDescription
    }

    private func receiveNext() {
        guard let task = webSocketTask else { return }
        receive(on: task)
    }

    /// One receive on `task`, re-armed on that same task after each message.
    /// Bound to the task rather than to whatever `webSocketTask` is by the
    /// time it completes: a socket that was replaced or torn down still
    /// completes its pending receive (with NSURLErrorCancelled), and that late
    /// failure used to reach handleDisconnect and tear down the attempt that
    /// had replaced it — after a manager reconnect, often skipping straight
    /// past the URL it meant to prefer.
    private func receive(on task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }

            switch result {
            case .success(let message):
                let data: Data
                switch message {
                case .string(let text):
                    data = Data(text.utf8)
                case .data(let d):
                    data = d
                @unknown default:
                    data = Data()
                }

                if !data.isEmpty {
                    DispatchQueue.main.async {
                        guard self.webSocketTask === task else { return }
                        // Mark connected on first successful message if ping hasn't fired yet
                        if !self.isConnected {
                            self.isConnected = true
                            self.isConnecting = false
                            self.authError = nil
                            self.connectionTimeoutTask?.cancel()
                            self.connectionTimeoutTask = nil
                            self.lastError = nil
                            self.reconnectDelay = 1.0
                            // Prompt for PIN unless server already auto-authenticated us
                            // (handleMessage below will process auth_result first)
                        }
                        self.handleMessage(data)
                    }
                }

                // Continue receiving on this socket; its failure ends the loop.
                self.receive(on: task)

            case .failure(let error):
                NSLog("[WebSocketClient] Receive error: %@", error.localizedDescription)
                DispatchQueue.main.async {
                    // A replaced socket's late failure is not this
                    // connection's (see the comment on this function).
                    guard self.webSocketTask === task else { return }
                    // Receive errors land here on socket close (normal or
                    // abnormal). URLSession surfaces "Software caused
                    // connection abort" on a server-side close, "The
                    // operation couldn't be completed" on path drops, etc.
                    // Map to networkError unless we already have a reason
                    // set (e.g. stall watchdog tripped first).
                    if self.lastDisconnectReason == nil {
                        let reason: DisconnectReason = .networkError(error.localizedDescription)
                        self.lastDisconnectReason = reason
                        self.lastError = reason.label
                    }
                    self.handleDisconnect(error: error)
                }
            }
        }
    }

    /// §30/4 loud-drop helper. `try? decoder.decode(...)` silently swallows
    /// schema drift / version skew / corrupt frames — phone shows a "feature
    /// broken" symptom with zero log evidence. Helper logs the failure with
    /// enough context (msg type tag + decode target type + payload size +
    /// underlying error) to triage without re-running. Pure + nonisolated
    /// + log-injected so tests can assert format without trapping NSLog.
    nonisolated static func decodeMessage<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        msgType: String,
        log: (String) -> Void = { NSLog("%@", $0) }
    ) -> T? {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            log("[WebSocketClient] decode FAILED type=\(msgType) kind=\(String(describing: T.self)) bytes=\(data.count) err=\(error)")
            return nil
        }
    }

    /// Whether a `preferences_restore` is for this device. A message that
    /// names no device comes from a Mac older than the field and is applied,
    /// as it always was.
    static func restoreIsForThisDevice(_ messageDeviceID: String?, own: String) -> Bool {
        guard let messageDeviceID else { return true }
        return messageDeviceID == own
    }

    /// Dispatches one wire message. Internal, not private, so tests can feed
    /// messages without a socket.
    func handleMessage(_ data: Data) {
        struct TypePeek: Codable { let type: String }
        guard let peek = Self.decodeMessage(TypePeek.self, from: data, msgType: "<peek>") else {
            NSLog("[WebSocketClient] Could not peek type from %d bytes", data.count)
            return
        }

        switch peek.type {
        case "auth_result":
            if let msg = Self.decodeMessage(AuthResultMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] auth_result: success=%d error=%@", msg.success ? 1 : 0, msg.error ?? "none")
                // App layer is alive on this URL (any auth_result — success,
                // failure, or auth_required — proves the server is speaking),
                // so the transport-up/auth-dead failover no longer applies.
                authTimeoutTask?.cancel()
                authTimeoutTask = nil
                // "auth_required" is the server's connection-ready signal —
                // server wants a PIN. Send the cached one if we have it,
                // else surface the prompt to the UI.
                if msg.error == "auth_required" {
                    if let pin = sessionPIN {
                        sendAuth(pin: pin)
                    } else {
                        onAuthRequired?()
                    }
                    return
                }
                if msg.success {
                    isAuthenticated = true
                    // Only now is this URL proven fully usable — mark it so the
                    // multi-URL failover gives it a retry before abandoning it,
                    // and clear its failure count. (Set here, NOT on
                    // ping-success — see startAuthTimeout.)
                    failover.noteAuthenticated()
                    if let started = connectStartedAt {
                        connectionMetrics.recordAuthSuccess(
                            timeToAuthMs: Int(Date().timeIntervalSince(started) * 1000))
                    }
                    authError = nil
                    // A PIN rejected earlier on this connection left
                    // "Auth failed: …" in lastError and lastDisconnectReason;
                    // the connected bar showed it in red next to "Connected"
                    // until the next reconnect. Any other reason stays for
                    // the diagnostics sheet.
                    lastError = nil
                    if case .authFailed? = lastDisconnectReason {
                        lastDisconnectReason = nil
                    }
                    // §B5: tell the Mac who we are so its MenuBarExtra and
                    // Settings → Connection list can show "iPhone 17 Pro Max"
                    // instead of an opaque endpoint string. deviceID is the
                    // Keychain-persisted UUID (survives app reinstall — same
                    // id the prefs-backup pipeline keys against).
                    sendSelfIdentity()
                    // Phone diagnostics ride this connection to the Mac's
                    // phone.log; anything logged while offline goes now.
                    PhoneLog.shared.attach(self)
                } else {
                    isAuthenticated = false
                    authError = msg.error ?? "Invalid PIN"
                    sessionPIN = nil  // Clear bad PIN
                    // Server rejected the PIN. Connection stays alive
                    // (server keeps the WS open so phone can retry),
                    // but record the typed reason so the §K pill can
                    // surface "Auth failed" + the diagnostic sheet
                    // shows the structured cause.
                    let reason: DisconnectReason = .authFailed(message: msg.error)
                    lastDisconnectReason = reason
                    lastError = reason.label
                }
                // (#7) On every successful auth, re-sync the Mac to the
                // window the phone considers selected. Mac drops its copy
                // when the selected window vanishes from its snapshot
                // (iTerm respawn, layout change) and never gets it back
                // until the user re-taps. Replaying here closes the gap.
                if msg.success, let wid = lastSelectedWindowId {
                    logEvent("auth_result replay: re-selecting window \(wid)")
                    send(SelectWindowMessage(windowId: wid))
                }
                onAuthResult?(msg.success, msg.error)
            }
        case "device_identity":
            if let msg = Self.decodeMessage(DeviceIdentityMessage.self, from: data, msgType: peek.type) {
                onDeviceIdentity?(msg)
            }
        case "send_text_ack":
            if let msg = Self.decodeMessage(SendTextAckMessage.self, from: data, msgType: peek.type) {
                handleSendTextAck(msg)
            }
        case "layout_update":
            guard isAuthenticated else { return }
            if let update = Self.decodeMessage(LayoutUpdate.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] layout_update: %d windows", update.windows.count)
                onLayoutUpdate?(update)
            }
        case "swrm_story_started":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(SwrmStoryStartedMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] swrm_story_started: %@ / %@", msg.project, msg.title)
                onSwrmStoryStarted?(msg)
            }
        case "state_change":
            guard isAuthenticated else { return }
            struct SC: Codable { let windowId: String; let state: String }
            if let c = Self.decodeMessage(SC.self, from: data, msgType: peek.type) {
                onStateChange?(c.windowId, c.state)
            }
        case "terminal_content":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(TerminalContentMessage.self, from: data, msgType: peek.type) {
                onTerminalContent?(msg.windowId, msg.content, msg.screenshot, msg.urls, msg.autosuggest)
            }
        case "output_delta":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(OutputDeltaMessage.self, from: data, msgType: peek.type) {
                onOutputDelta?(msg.windowId, msg.windowName, msg.text, msg.isFinal)
            }
        case "tts_audio":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(TTSAudioMessage.self, from: data, msgType: peek.type) {
                // Empty audioBase64 can happen on the final marker message
                let wavData = Data(base64Encoded: msg.audioBase64) ?? Data()
                onTTSAudio?(msg.windowId, msg.windowName, msg.sessionId, msg.sequence, msg.isFinal, wavData)
            }
        case "select_window":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(SelectWindowMessage.self, from: data, msgType: peek.type) {
                onSelectWindow?(msg.windowId)
            }
        case "frontmost_changed":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(FrontmostChangedMessage.self, from: data, msgType: peek.type) {
                onFrontmostChanged?(msg.windowId)
            }
        case "qa_pair_lost":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(QAPairLostMessage.self, from: data, msgType: peek.type) {
                onQAPairLost?(msg.missingId, msg.reason)
            }
        case "heartbeat":
            // GH #19: Mac→iOS app-level heartbeat. Reply with same seq so
            // Mac knows the iOS app is still processing messages (not just
            // alive at TCP). Do NOT gate on isAuthenticated — Mac only
            // dispatches heartbeats to authenticated clients, so by the
            // time we receive one we're already past auth from Mac's POV.
            // Fail-soft: if decode fails, drop silently — Mac will log a
            // stale-heartbeat warning and resync on the next dispatcher tick.
            if let msg = Self.decodeMessage(HeartbeatMessage.self, from: data, msgType: peek.type) {
                send(HeartbeatAckMessage(seq: msg.seq))
            }
        case "preferences_restore":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(PreferenceRestoreMessage.self, from: data, msgType: peek.type) {
                // A Mac that names the device gets its restore applied only
                // on that device; one that names none (older Mac) is applied
                // as before. Without this, every device connected to the Mac
                // took on the settings of whichever device authenticated last.
                guard Self.restoreIsForThisDevice(msg.deviceID, own: KeychainDeviceID.get()) else {
                    PhoneLog.log("prefs restore ignored: for another device")
                    return
                }
                onPreferencesRestore?(msg.preferences)
            }
        case "project_directories":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(ProjectDirectoriesMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] Received %d project directories", msg.directories.count)
                onProjectDirectories?(msg.directories)
            }
        case "iterm_window_list":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(ITermWindowListMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] iterm_window_list: %d windows", msg.windows.count)
                onITermWindowList?(msg.windows)
            }
        case "error":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(ErrorMessage.self, from: data, msgType: peek.type) {
                if let messageId = msg.messageId { onSendTextError?(messageId) }
                onError?(msg.reason)
            }
        case "image_upload_ack":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(ImageUploadAckMessage.self, from: data, msgType: peek.type) {
                onImageUploadAck?(msg.savedPath)
            }
        case "image_upload_error":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(ImageUploadErrorMessage.self, from: data, msgType: peek.type) {
                onImageUploadError?(msg.reason)
            }
        case "mac_permissions":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(MacPermissionsMessage.self, from: data, msgType: peek.type) {
                onMacPermissions?(msg)
            }
        case "reliability_status":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(ReliabilityStatusMessage.self, from: data, msgType: peek.type) {
                onReliabilityStatus?(msg)
            }
        case "mac_build":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(MacBuildMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] mac_build: %@", BuildInfo.shortDisplay(msg.stamp))
                macBuild = msg
                onMacBuild?(msg)
            }
        case "transcript_result":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(TranscriptResultMessage.self, from: data, msgType: peek.type) {
                NSLog("[Quip][PTT] transcript_result arrived textLen=%d errNil=%d",
                      msg.text.count, msg.error == nil ? 1 : 0)
                onTranscriptResult?(msg.sessionId, msg.text, msg.error)
            } else {
                NSLog("[Quip][PTT] transcript_result DECODE FAILED")
            }
        case "diagnostics_bundle":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(DiagnosticsBundleMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] diagnostics_bundle: %@ size=%d err=%@",
                      msg.filename, msg.sizeBytes, msg.errorReason ?? "none")
                onDiagnosticsBundle?(msg)
            }
        case "log_tail":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(LogTailMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] log_tail: %d bytes", msg.totalBytes)
                onLogTail?(msg)
            }
        case "prompt_library":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(PromptLibraryMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] prompt_library: %d prompts", msg.prompts.count)
                promptLibrary = msg.prompts
                onPromptLibrary?(msg.prompts)
            }
        case "put_prompt_ack":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(PutPromptAckMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] put_prompt_ack: id=%@ success=%d err=%@",
                      msg.id, msg.success ? 1 : 0, msg.error ?? "none")
                onPutPromptAck?(msg)
            }
        case "delete_prompt_ack":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(DeletePromptAckMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] delete_prompt_ack: id=%@ success=%d err=%@",
                      msg.id, msg.success ? 1 : 0, msg.error ?? "none")
                onDeletePromptAck?(msg)
            }
        case "claude_previews":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(ClaudePreviewsMessage.self, from: data, msgType: peek.type) {
                claudePreviews = msg.items
                claudePreviewsState = msg.state
            }
        case "claude_preview_image":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(ClaudePreviewImageMessage.self, from: data, msgType: peek.type) {
                onClaudePreviewImage?(msg)
            }
        case "sync_vibecut_ack":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(SyncVibeCutAckMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] sync_vibecut_ack: synced=%d skipped=%d err=%@",
                      msg.syncedCount, msg.skippedCount, msg.error ?? "none")
                onSyncVibeCutAck?(msg)
            }
        case "vibecut_status":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(VibeCutStatusMessage.self, from: data, msgType: peek.type) {
                NSLog("[WebSocketClient] vibecut_status: freshness=%@ synced=%d err=%@",
                      msg.freshness, msg.syncedCount ?? -1, msg.error ?? "none")
                onVibeCutStatus?(msg)
            }
        case "whisper_status":
            guard isAuthenticated else { return }
            if let msg = Self.decodeMessage(WhisperStatusMessage.self, from: data, msgType: peek.type) {
                let tag: Int = {
                    switch msg.state {
                    case .preparing: return 0
                    case .ready: return 1
                    case .downloading: return 2
                    case .failed: return 3
                    }
                }()
                NSLog("[Quip][PTT] whisper_status arrived stateTag=%d (0prep 1ready 2dl 3fail)", tag)
                whisperStatus = msg.state
            } else {
                NSLog("[Quip][PTT] whisper_status DECODE FAILED")
            }
        default:
            NSLog("[WebSocketClient] Unknown message type: %@", peek.type)
        }
    }

    /// Ping the server every 10s and *await the pong* with a 3s timeout.
    /// Two consecutive missed pongs → treat the socket as dead and reconnect.
    ///
    /// The previous fire-and-forget `sendPing` only flipped to disconnected on a
    /// local send error. One-sided drops (Mac restart, NAT idle timeout, Cloudflare
    /// tunnel rotation) leave the callback hanging silently — pong never arrives,
    /// no error fires, and the UI shows "Connected" forever. Worst case to detect
    /// a real disconnect is now ~13s (10s interval + 3s pong timeout) instead of
    /// "until iOS or the OS notices TCP is dead," which can take many minutes on
    /// cellular.
    private func startKeepalive() {
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            var consecutiveMisses = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled, let self, let task = self.webSocketTask else { return }
                let pongReceived = await Self.probeSocket(task: task, timeoutNanos: 3_000_000_000)
                guard !Task.isCancelled else { return }
                if pongReceived {
                    consecutiveMisses = 0
                } else {
                    consecutiveMisses += 1
                    self.logEvent("keepalive pong missed (\(consecutiveMisses)/2)")
                    let reason: DisconnectReason = .networkError("No pong (\(consecutiveMisses)/2)")
                    self.lastDisconnectReason = reason
                    self.lastError = reason.label
                    if consecutiveMisses >= 2 {
                        self.logEvent("two consecutive missed pongs — forcing reconnect")
                        self.handleDisconnect()
                        return
                    }
                }
            }
        }
    }

    /// One failed attempt (or a dropped connection) on the current URL.
    /// `error` is the socket error when there is one; an address-class POSIX
    /// error abandons the URL at once. Internal, not private, so tests can
    /// drive the failover without a socket.
    func handleDisconnect(error: Error? = nil) {
        guard !intentionalDisconnect else { return }
        keepaliveTask?.cancel()
        keepaliveTask = nil
        authTimeoutTask?.cancel()
        authTimeoutTask = nil
        connectionMetrics.recordDisconnect(reason: lastDisconnectReason?.tag ?? "unknown")
        isConnected = false
        isConnecting = true
        if connectingStartedAt == nil { connectingStartedAt = Date() }
        isAuthenticated = false
        macBuild = nil
        connectionTimeoutTask?.cancel()
        connectionTimeoutTask = nil

        // Don't nil the task if it's already been replaced by a new connection attempt
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        session?.invalidateAndCancel()
        session = nil

        // Multi-URL fallback (US-012). A URL that never authenticated is left
        // for the next one immediately (no backoff sleep), as before. A URL
        // that did work keeps one retry, so a brief drop doesn't ping-pong
        // between LAN and Tailscale, but is left after its second failure in
        // a row, or at once on an address-class error: it used to be retried
        // forever. Leaving the last URL wraps to the first and tells the
        // manager, which re-runs Bonjour and rebuilds the list.
        let failedURL = serverURL
        let hadWorked = failover.authenticatedOnCurrent
        let failures = failover.failuresOnCurrent + 1
        let posix = Self.posixCode(of: error)
        let addressClass = Self.isAddressClassError(error)
        let step = failover.noteFailure(addressClassError: addressClass)
        if step != .retry {
            serverURL = failover.current
            if serverURL != failedURL { connectionMetrics.recordFailover() }
            if hadWorked {
                let reason = addressClass ? "address-error posix=\(posix ?? 0)" : "failed \(failures)x"
                PhoneLog.log("ws url abandoned reason=\(reason) from=\(failedURL?.host ?? "?") "
                             + "next=\(serverURL?.host ?? "?") urls=\(failover.urls.count)"
                             + (step == .wrapped ? " (list exhausted)" : ""))
            }
        }
        switch step {
        case .advanced:
            logEvent("advanceToNextURL: trying [\(failover.index)] \(serverURL?.absoluteString ?? "?")")
            logEvent("falling back to next URL immediately")
            reconnectTask?.cancel()
            reconnectTask = Task { [weak self] in
                guard let self, !Task.isCancelled, !self.intentionalDisconnect else { return }
                self.establishConnection()
            }
            return
        case .wrapped:
            logEvent("all \(failover.urls.count) URL(s) failed — wrapping to [0] \(serverURL?.absoluteString ?? "?")")
            onURLListExhausted?()
        case .retry:
            break
        }

        logEvent("will reconnect in \(Int(reconnectDelay))s")

        let delay = reconnectDelay
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.intentionalDisconnect else { return }
            self.reconnectDelay = min(self.reconnectDelay * 2, 10.0)
            self.establishConnection()
        }
    }
}
