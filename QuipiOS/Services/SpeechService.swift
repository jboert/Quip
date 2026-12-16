import AVFoundation
import Observation
import Speech
import UIKit

enum DictationVocab {
    static let maxTerms = 100

    static func load(from url: URL, log: (String) -> Void = { print($0) }) -> [String] {
        let raw: String
        do {
            raw = try String(contentsOf: url, encoding: .utf8)
        } catch {
            // `loadBundled` already reports a MISSING file. This is the other
            // case: the file is there but unreadable / not UTF-8, so dictation
            // silently runs with an empty vocabulary and mis-transcribes every
            // custom term with nothing in the log to say why.
            log("[Quip][PTT] dictation vocab UNREADABLE at \(url.lastPathComponent) err=\(error) — running with EMPTY vocabulary")
            return []
        }
        let terms = raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return Array(terms.prefix(maxTerms))
    }

    static func loadBundled() -> [String] {
        guard let url = Bundle.main.url(forResource: "dictation-vocab", withExtension: "txt") else {
            NSLog("[Quip][PTT] dictation-vocab.txt not found in bundle")
            return []
        }
        return load(from: url)
    }
}

/// On-device speech-to-text. The audio engine and recognition run on a
/// background queue to avoid Swift 6 @MainActor isolation issues.
@Observable
@MainActor
final class SpeechService {

    private(set) var isRecording = false
    private(set) var transcribedText = ""
    private(set) var isAuthorized = false
    private(set) var isSpeaking = false

    /// The window ID whose audio is currently playing — drives the TTS overlay
    private(set) var currentSpeakingWindowId: String?

    // All audio work happens through this helper on a background queue
    private let worker = AudioWorker()

    // Single-player sequential queue. Chunks from different windows are interleaved
    // but play one after another. A new sessionId for the SAME window drops that
    // window's stale queued chunks without disturbing other windows' audio.
    @ObservationIgnored private var audioPlayer: AVAudioPlayer?
    @ObservationIgnored private var playerDelegate: PlayerDelegate?
    @ObservationIgnored private var audioQueue: [(windowId: String, sessionId: String, data: Data)] = []
    @ObservationIgnored private var audioQueueBytes = 0
    /// Bound queued TTS data so a backgrounded/slow phone cannot accumulate
    /// an unbounded stream of WAV chunks. The currently playing chunk is not
    /// counted here; only data waiting in `audioQueue` is evictable.
    private static let maxQueuedAudioBytes = 4_000_000
    @ObservationIgnored private var currentlyPlayingWindowId: String?
    /// Latest sessionId per window — used to drop stale chunks
    @ObservationIgnored private var activeSessionIds: [String: String] = [:]
    /// Background task token — keeps the app alive between TTS audio chunks
    @ObservationIgnored private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid

    /// Detects whether the phone's ringer switch is on silent.
    /// When silent, TTS audio plays at volume 0 so the overlay still shows
    /// without actually making noise.
    @ObservationIgnored let silentModeDetector = SilentModeDetector()

    @ObservationIgnored nonisolated(unsafe) private var interruptionObserver: NSObjectProtocol?

    /// Fires once with the final transcribed text after the worker's trailing-flush
    /// has completed (or a safety timeout has fired). Used by QuipApp so that
    /// SendTextMessage goes out with the post-flush text, not the stale pre-flush snapshot.
    @ObservationIgnored private var pendingStopCompletion: ((String) -> Void)?

    /// Incremented on every startRecording. The worker's callback closure
    /// captures the session token at the time it was registered; any callback
    /// whose token no longer matches belongs to an obsolete session (e.g. the
    /// trailing-flush from a prior press landing after a new press started)
    /// and must not mutate transcribedText / isRecording.
    @ObservationIgnored private var activeSessionToken: UUID?

    /// The remote press being RECORDED. On release it moves to `remoteLedger`.
    @ObservationIgnored private var remoteSession: RemoteSpeechSession?
    /// Released remote presses waiting for the Mac, each with its own
    /// completion: a new press must not lose the one before it.
    @ObservationIgnored private let remoteLedger = RemoteDictationLedger()
    /// Chunk send counts for the remote press being recorded.
    @ObservationIgnored private var remoteChunkCount = RemoteChunkCount()
    /// Resolver closure — returns the *current* active WebSocketClient at the
    /// moment of each PTT press. Replaces a prior `weak var webSocket` that
    /// got nilled when its initial target (a placeholder created before
    /// `BackendConnectionManager.bootstrap`) was released — leaving PTT
    /// permanently in `.local` path even when the Mac's Whisper was ready.
    @ObservationIgnored var webSocketResolver: (() -> WebSocketClient?)?
    /// Computed pass-through so the rest of this file can keep reading
    /// `webSocket` without churning every call site.
    var webSocket: WebSocketClient? { webSocketResolver?() }

    /// Wire up to the WebSocket client. Call once at app startup AFTER the
    /// manager has bootstrapped its sessions, OR pass a closure that always
    /// resolves to the current active client.
    func attachWebSocket(_ client: WebSocketClient) {
        attachWebSocketResolver { [weak client] in client }
    }

    /// Preferred form: hand a resolver that returns the current active
    /// client. Re-keys the transcript callback on every call so the freshest
    /// client routes its remote transcripts back to this service.
    func attachWebSocketResolver(_ resolver: @escaping () -> WebSocketClient?) {
        webSocketResolver = resolver
        if let client = resolver() {
            client.onTranscriptResult = { [weak self] sid, text, error in
                guard let self else { return }
                // Released presses first: by the time the Mac answers, a
                // newer press may own `remoteSession`.
                if !self.remoteLedger.route(sessionId: sid, text: text, error: error) {
                    self.remoteSession?.handleTranscript(sessionId: sid, text: text, error: error)
                }
            }
        }
    }

    /// Wire up AVAudioSession interruption handling. Call once from the app's
    /// entry point (after the onArm/onDisarm callbacks are set). Idempotent.
    func startObservingInterruptions() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let self else { return }
            guard let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
            switch type {
            case .began:
                self.worker.disarm()
            case .ended:
                if let optsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt {
                    let options = AVAudioSession.InterruptionOptions(rawValue: optsRaw)
                    if options.contains(.shouldResume) { self.worker.arm() }
                }
            @unknown default: break
            }
        }
    }

    deinit {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    #if DEBUG
    /// Test seam, never called by the app and absent from Release builds:
    /// `PTTRapidPressHarnessTests` has the microphone, but nothing can grant
    /// speech recognition to a simulator from the command line, and the remote
    /// path does not need it (it only feeds the on-screen captions).
    func authorizeForTesting() {
        isAuthorized = true
    }
    #endif

    func requestAuthorization() {
        let speechStatus = SFSpeechRecognizer.authorizationStatus()
        let recordPermission = AVAudioSession.sharedInstance().recordPermission
        if Self.hasCaptureAuthorization(speechStatus: speechStatus, recordPermission: recordPermission) {
            isAuthorized = true
            return
        }
        if speechStatus == .denied || speechStatus == .restricted || recordPermission == .denied {
            isAuthorized = false
            return
        }
        let callback: @Sendable (Bool) -> Void = { [weak self] authorized in
            DispatchQueue.main.async { self?.isAuthorized = authorized }
        }
        DispatchQueue.global().async {
            let requestMic: @Sendable () -> Void = {
                AVAudioApplication.requestRecordPermission { granted in
                    callback(granted)
                }
            }
            if speechStatus == .authorized {
                requestMic()
                return
            }
            SFSpeechRecognizer.requestAuthorization { status in
                guard status == .authorized else { callback(false); return }
                requestMic()
            }
        }
    }

    /// A tap on an input with no live route (0 Hz or 0 channels: a
    /// simulator whose audio is not up yet after a boot, a call holding the
    /// mic) raises an Objective-C exception Swift cannot catch, and the app
    /// aborts. Every `installTap` checks this first and backs out instead.
    nonisolated static func canTapInput(sampleRate: Double, channels: AVAudioChannelCount) -> Bool {
        sampleRate > 0 && channels > 0
    }

    /// What `arm()` should do with the long-lived audio engine.
    enum ArmAction: Equatable {
        /// Armed and running: nothing to do.
        case none
        /// Not armed, or armed but the engine has stopped: (re)install the
        /// idle tap and start the engine.
        case arm
        /// The engine has stopped but a press owns the tap; swapping in the
        /// idle tap would cut the press off. Left to the press's own end.
        case leaveForPress
    }

    /// `pressInProgress`: a press is recording or flushing (a remote press
    /// forwarding audio, or a local recognition request or analyzer session).
    ///
    /// Why "armed but stopped" re-arms. iOS stops the engine itself when the
    /// audio route or format changes (`AVAudioEngineConfigurationChange`),
    /// and `isArmed` stayed true, so `arm()` returned at once and the next
    /// press found no pre-roll (2026-12-09: 3 of the 10 presses with
    /// `ptt preroll buffers=0` came mid-session, with no return to the app).
    ///
    /// `wanted`: the app asked for the microphone (`arm()`) and has not
    /// disarmed it since (the background). Unwanted is always `.none`, so an
    /// automatic re-arm cannot turn the microphone on in the background.
    nonisolated static func armAction(wanted: Bool = true, isArmed: Bool, running: Bool,
                                      pressInProgress: Bool) -> ArmAction {
        guard wanted else { return .none }
        if isArmed && running { return .none }
        if isArmed && pressInProgress { return .leaveForPress }
        return .arm
    }

    /// Engine start failures retried by `arm()`, one second apart.
    nonisolated static let armRetries = 2

    nonisolated static func hasCaptureAuthorization(
        speechStatus: SFSpeechRecognizerAuthorizationStatus,
        recordPermission: AVAudioSession.RecordPermission
    ) -> Bool {
        speechStatus == .authorized && recordPermission == .granted
    }

    @discardableResult
    func startRecording() -> Bool {
        guard isAuthorized, !isRecording else {
            NSLog("[Quip][PTT] startRecording rejected authorized=%d alreadyRecording=%d",
                  isAuthorized ? 1 : 0, isRecording ? 1 : 0)
            return false
        }
        isRecording = true
        transcribedText = ""

        let sessionToken = UUID()
        activeSessionToken = sessionToken
        // A remote press that was never released (the app went away mid-press)
        // must not be taken for this press's session at the next release.
        remoteSession = nil

        let path: PTTPath
        if let ws = webSocket {
            path = selectPTTPath(isConnected: ws.isConnected, whisperStatus: ws.whisperStatus)
            // Pure integer logs to avoid iOS NSLog %@ redaction
            // pathRemote=1 remote, =0 local. wsReady=1 if ws.isConnected
            // whisperReady=1 if state==.ready, 0=preparing, 2=downloading, 3=failed
            let wsReady = ws.isConnected ? 1 : 0
            let whisperReady: Int = {
                switch ws.whisperStatus {
                case .ready: return 1
                case .preparing: return 0
                case .downloading: return 2
                case .failed: return 3
                }
            }()
            NSLog("[Quip][PTT] startRecording pathRemote=%d wsReady=%d whisperReady=%d",
                  path == .remote ? 1 : 0, wsReady, whisperReady)
            PhoneLog.log("ptt start path=\(path == .remote ? "remote" : "local") ws=\(wsReady) whisper=\(ws.whisperStatus)")
        } else {
            path = .local
            NSLog("[Quip][PTT] startRecording pathRemote=0 wsReady=-1 whisperReady=-1")
            PhoneLog.log("ptt start path=local ws=none")
        }

        switch path {
        case .local:
            worker.start { [weak self] text, finished in
                DispatchQueue.main.async {
                    guard let self else { return }
                    // Stale-session guard: if startRecording has been called again
                    // (new press while the prior session's trailing-flush was still
                    // in flight on the worker queue), this callback belongs to the
                    // OLD session and must not mutate state that now belongs to the
                    // new session. Fire pending completion if applicable, then bail.
                    let isCurrent = self.activeSessionToken == sessionToken
                    if finished {
                        let pending = self.pendingStopCompletion
                        self.pendingStopCompletion = nil
                        let corrected = TranscriptCorrector.shared.correct(text ?? "")
                        PhoneLog.log("ptt stop path=local chars=\(corrected.count)")
                        // Final transcript only (never partials) — correct Quip
                        // vocabulary mishearings before handing to the send path.
                        pending?(corrected)
                        if isCurrent { self.activeSessionToken = nil }
                    } else if isCurrent, let text {
                        self.transcribedText = text
                    }
                }
            }
        case .remote:
            guard let ws = webSocket else {
                isRecording = false
                return false
            }
            let chunkCount = RemoteChunkCount()
            remoteChunkCount = chunkCount
            // `RemoteChunkDelivery`: a final chunk that cannot be sent ends
            // the press now, from its captions, instead of in 8 s.
            let sender = WhisperAudioSender(sessionId: sessionToken) { [weak self] chunk in
                Task { @MainActor in
                    RemoteChunkDelivery.send(
                        chunk, primary: ws,
                        count: chunkCount,
                        finalLost: { [weak self] in
                            _ = self?.remoteLedger.route(sessionId: sessionToken, text: "",
                                                         error: "final-chunk-not-sent")
                        })
                }
            }
            let session = RemoteSpeechSession(sessionId: sessionToken, sender: sender)
            remoteSession = session
            remoteLedger.beginPress(sessionToken)
            // Display-only SFSpeech captions while remote Whisper handles the
            // authoritative transcript. Mac's final text overwrites this on
            // stopRecording. Stale-session guard so a captions update from a
            // dying recognizer doesn't bleed into the next press.
            worker.startForwarding(
                onBuffer: { [weak session] buf in
                    session?.appendBuffer(buf)
                },
                onCaption: { [weak self] text in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        // Kept per press as well: a newer press clears
                        // `transcribedText`, and this press may still need its
                        // captions if the Mac sends nothing.
                        self.remoteLedger.noteCaption(text, for: sessionToken)
                        guard self.activeSessionToken == sessionToken else { return }
                        self.transcribedText = text
                    }
                }
            )
        }
        return true
    }

    /// Stop recording. If `completion` is supplied, it is invoked on the main
    /// thread with the final post-flush transcription once the worker's 300ms
    /// trailing window and any end-of-utterance recognizer callback have fired
    /// (or after a 3s safety timeout). Callers that need the last-spoken word
    /// to make it into their send path MUST use the completion; the synchronous
    /// return value is the pre-flush snapshot.
    @discardableResult
    func stopRecording(completion: ((String) -> Void)? = nil) -> String {
        NSLog("[Quip][PTT] stopRecording entry isRecording=%d remoteSession=%d",
              isRecording ? 1 : 0, remoteSession != nil ? 1 : 0)
        guard isRecording else {
            completion?(transcribedText)
            return transcribedText
        }
        if let session = remoteSession {
            NSLog("[Quip][PTT] stopRecording taking REMOTE path")
            let sessionToken = session.sessionId
            let chunkCount = remoteChunkCount
            // The press leaves the shared slots here and resolves through the
            // ledger with its OWN completion. Before, a press that began while
            // the Mac was still transcribing this one replaced the session and
            // the token, and this dictation was dropped without a log line.
            // `pendingStopCompletion` is not touched: it may still hold the
            // completion of a LOCAL press whose trailing flush has not fired.
            remoteSession = nil
            remoteLedger.release(session) { [weak self] text, captions in
                NSLog("[Quip][PTT] remote session.stop fired textLen=%d", text.count)
                // Remote Whisper has NO contextualStrings biasing, so this is
                // the path that mangles Quip terms most. Correct the FINAL
                // transcript here (separate exit from the local `finished`
                // branch) before it reaches transcribedText / the send path.
                //
                // Empty text means the safety timeout fired, the Mac errored,
                // or the Mac withheld a silence phrase: fall back to the
                // captions heard during this press instead of wiping the
                // utterance. If the user truly said nothing, captions are
                // empty too and this is a no-op.
                let choice = RemoteDictationOutcome.choose(macText: text, captions: captions)
                let corrected = TranscriptCorrector.shared.correct(choice.raw)
                // A newer press owns the shared state by now when this is false.
                let isCurrent = self?.activeSessionToken == sessionToken
                // used=captions means the Mac's Whisper sent nothing back and
                // the phone's captions stood in.
                PhoneLog.log(RemoteDictationOutcome.logLine(
                    whisperChars: text.count, captionChars: captions.count,
                    choice: choice, finalChars: corrected.count,
                    sent: chunkCount.sent, unsent: chunkCount.unsent,
                    late: !isCurrent, failed: chunkCount.failed, final: chunkCount.final))
                if let self, isCurrent {
                    self.transcribedText = corrected
                    self.activeSessionToken = nil
                }
                NSLog("[Quip][PTT] remote firing cb completionNotNil=%d current=%d",
                      completion != nil ? 1 : 0, isCurrent ? 1 : 0)
                completion?(corrected)
            }
            isRecording = false
            // Ask the forwarding tap to stop, but leave the engine armed.
            worker.stopForwarding()
        } else {
            NSLog("[Quip][PTT] stopRecording taking LOCAL path")
            pendingStopCompletion = completion
            worker.stop()
            isRecording = false
            // Safety net: if the worker's trailing-flush never delivers a finished
            // callback (e.g. recognizer stalls, interruption arrives mid-flush),
            // fire the completion with whatever we have rather than stranding the text.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self, let pending = self.pendingStopCompletion else { return }
                self.pendingStopCompletion = nil
                PhoneLog.log("ptt stop path=local result=safety-net-3s chars=\(self.transcribedText.count)")
                pending(self.transcribedText)
            }
        }
        return transcribedText
    }

    /// Arm the long-lived audio engine so it is ready before the first PTT press.
    /// Called by HardwareButtonHandler when monitoring starts.
    func arm() { worker.arm() }

    /// Disarm the audio engine when PTT monitoring stops.
    /// Called by HardwareButtonHandler when monitoring stops.
    func disarm() { worker.disarm() }

    /// Enqueue a WAV chunk for sequential playback. Chunks from different windows
    /// queue up and play one after another. A new sessionId for the same window drops
    /// that window's stale queued chunks (and stops playback if it's the active one).
    func enqueueAudio(_ data: Data, windowId: String, sessionId: String, isFinal: Bool) {
        guard !isRecording else { return }

        // New session for this window? Drop stale chunks for that window.
        if activeSessionIds[windowId] != sessionId {
            let removed = audioQueue.filter { $0.windowId == windowId }
            audioQueue.removeAll { $0.windowId == windowId }
            audioQueueBytes = max(0, audioQueueBytes - removed.reduce(0) { $0 + $1.data.count })
            // If the currently playing chunk is from this window's old session, stop it
            if currentlyPlayingWindowId == windowId {
                audioPlayer?.stop()
                audioPlayer = nil
                playerDelegate = nil
            }
            activeSessionIds[windowId] = sessionId
        }

        // Final-marker messages arrive with empty audio — nothing to queue
        if !data.isEmpty {
            audioQueue.append((windowId: windowId, sessionId: sessionId, data: data))
            audioQueueBytes += data.count
            // Drop oldest queued chunks first. This preserves the newest
            // response tail, which is more useful than retaining stale audio
            // while a slow client catches up.
            while audioQueueBytes > Self.maxQueuedAudioBytes, !audioQueue.isEmpty {
                let dropped = audioQueue.removeFirst()
                audioQueueBytes -= dropped.data.count
            }
            if audioPlayer == nil {
                playNextChunk()
            }
        }
    }

    /// Stop all audio playback and clear the queue
    func stopSpeaking() {
        audioPlayer?.stop()
        audioPlayer = nil
        playerDelegate = nil
        audioQueue.removeAll()
        audioQueueBytes = 0
        activeSessionIds.removeAll()
        currentlyPlayingWindowId = nil
        currentSpeakingWindowId = nil
        isSpeaking = false
        endBackgroundTask()
    }

    /// Stop a specific window's audio — removes its queued chunks and stops
    /// playback if that window is currently playing, then advances the queue.
    func stopSpeaking(windowId: String) {
        let removed = audioQueue.filter { $0.windowId == windowId }
        audioQueue.removeAll { $0.windowId == windowId }
        audioQueueBytes = max(0, audioQueueBytes - removed.reduce(0) { $0 + $1.data.count })
        activeSessionIds.removeValue(forKey: windowId)
        if currentlyPlayingWindowId == windowId {
            audioPlayer?.stop()
            audioPlayer = nil
            playerDelegate = nil
            playNextChunk()
        }
    }

    private func playNextChunk() {
        guard let next = audioQueue.first else {
            audioPlayer = nil
            playerDelegate = nil
            currentlyPlayingWindowId = nil
            currentSpeakingWindowId = nil
            isSpeaking = false
            endBackgroundTask()
            return
        }
        audioQueue.removeFirst()
        audioQueueBytes = max(0, audioQueueBytes - next.data.count)

        // Audio session is already configured by HardwareButtonHandler (.playAndRecord).
        // Do NOT call setCategory/setActive here — it triggers phantom outputVolume KVO
        // events that the volume-button handler can't distinguish from real presses.

        // Re-check silent mode before each chunk so toggling the ringer switch
        // takes effect immediately on the next chunk.
        silentModeDetector.check()

        do {
            let player = try AVAudioPlayer(data: next.data)
            let delegate = PlayerDelegate { [weak self] in
                DispatchQueue.main.async { self?.playNextChunk() }
            }
            self.playerDelegate = delegate
            player.delegate = delegate
            // Mute audio when silent mode is on, but still "play" so the
            // overlay stays visible for the duration of the chunk.
            player.volume = silentModeDetector.isSilent ? 0.0 : 1.0
            player.prepareToPlay()
            player.play()
            self.audioPlayer = player
            currentlyPlayingWindowId = next.windowId
            currentSpeakingWindowId = next.windowId
            isSpeaking = true
            beginBackgroundTask()
        } catch {
            NSLog("[Quip] AVAudioPlayer failed: %@", error.localizedDescription)
            DispatchQueue.main.async { [weak self] in self?.playNextChunk() }
        }
    }

    /// Begin a background task so iOS keeps the app alive between TTS audio chunks.
    /// The audio background mode keeps us running while audio plays, but gaps between
    /// chunks could cause suspension — the background task bridges those gaps.
    private func beginBackgroundTask() {
        guard backgroundTaskId == .invalid else { return }
        backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "QuipTTS") { [weak self] in
            // Expiration handler — OS is about to kill our time, end gracefully
            DispatchQueue.main.async { self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskId)
        backgroundTaskId = .invalid
    }
}

/// Delegate wrapper to detect end of audio playback
private class PlayerDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    let onFinish: () -> Void
    init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish()
    }
}

/// Pure policy object: decides whether a stop request should flush or be rejected as duplicate.
struct FlushPolicy {
    let trailingWindow: TimeInterval
    let finishHardCap: TimeInterval

    static let `default` = FlushPolicy(trailingWindow: 0.3, finishHardCap: 2.0)
}

/// Pure decision helper — tested in isolation so SpeechService doesn't need a
/// mock WebSocketClient. Returns `.remote` when the Mac Whisper path should
/// serve this press, `.local` otherwise.
enum PTTPath: Equatable { case local, remote }

func selectPTTPath(isConnected: Bool, whisperStatus: WhisperState) -> PTTPath {
    guard isConnected else { return .local }
    if case .ready = whisperStatus { return .remote }
    return .local
}

/// Detects the silent utterance-rollover SFSpeechRecognizer performs in
/// on-device mode: after a speaker pause, partial results can restart from
/// scratch without the task ever firing `isFinal`. When that happens the new
/// partial is shorter than the pre-pause high-water mark and its first token
/// no longer matches — the pattern we key off here. Captured from device log
/// 2026-04-24: `text='First sentence' → text='Second'` with `accum=''` and no
/// intervening isFinal, so the pre-pause words were dropped by `SeamStitcher`
/// on the next partial.
enum RecognizerRollover {
    /// True when `current` looks like a reset of `previous`, not a refinement.
    /// Both empty, previous empty, or current extending previous → false.
    static func detects(previous: String, current: String) -> Bool {
        let prev = previous.trimmingCharacters(in: .whitespaces)
        let curr = current.trimmingCharacters(in: .whitespaces)
        guard !prev.isEmpty, !curr.isEmpty else { return false }
        guard curr.count < prev.count else { return false }

        let prevFirst = prev.split(separator: " ").first.map(String.init) ?? ""
        let currFirst = curr.split(separator: " ").first.map(String.init) ?? ""
        guard !prevFirst.isEmpty, !currFirst.isEmpty else { return false }
        return prevFirst.lowercased() != currFirst.lowercased()
    }
}

/// Handles all audio/speech work off the main actor.
/// This is a plain class (not @MainActor) so its closures don't trigger isolation checks.
private class AudioWorker: @unchecked Sendable {
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale.current)
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let queue = DispatchQueue(label: "com.quip.speech", qos: .userInteractive)
    private let cachedVocab: [String] = DictationVocab.loadBundled()

    // Dictation sessions naturally terminate at ~1 minute or on silence. To let
    // users talk longer, we stitch consecutive recognition tasks together and
    // preserve the transcription across the seam.
    private var accumulatedText = ""
    // Longest partial bestTranscription seen inside the CURRENT recognition
    // task. Used to detect silent utterance rollover: the on-device recognizer
    // can restart partials mid-task when the speaker pauses (no isFinal is
    // emitted), dropping everything spoken before the pause. When we see a
    // partial that's shorter than this + starts with a different first token,
    // we commit `lastPartialText` into `accumulatedText` before stitching so
    // the pre-pause words survive instead of being overwritten.
    private var lastPartialText = ""
    private var isStopping = false
    private var isFlushing = false
    private let policy: FlushPolicy = .default
    private var onUpdateCallback: ((String?, Bool) -> Void)?

    // Long-lived engine support: arm/disarm keep the engine + tap running
    // continuously while PTT is being monitored, so there is no cold-start
    // latency on each press. The ring captures the last 500ms of audio so
    // every new recognition task can replay pre-roll and avoid first-word clip.
    private let ring = AudioRingBuffer(window: 0.5)
    private var isArmed = false
    /// Whether the microphone is WANTED: set by `arm()`, cleared by
    /// `disarm()`, on `queue`. The automatic re-arms (a configuration change,
    /// a start retry, a press ending) only run while this is true, so none of
    /// them can turn the microphone on after the app disarmed it for the
    /// background. `armGeneration` drops a retry scheduled before a disarm.
    private var wantsArmed = false
    private var armGeneration = 0
    /// A remote press is forwarding audio (`startForwarding` until
    /// `stopForwarding`). Set on `queue`.
    private var isForwarding = false
    /// See `SpeechService.ArmAction`. Read on `queue`.
    private var pressInProgress: Bool {
        isForwarding || recognitionRequest != nil || analyzerSession != nil || isFlushing
    }
    /// Log-only: the engine stops itself when the audio hardware's format or
    /// route changes and says so with this notification. Nothing here
    /// restarts it; the line in `phone.log` is to learn whether that is why a
    /// press on the phone finds no pre-roll (2026-12-09: 0 ms on the device,
    /// 500 ms on the simulator, same code).
    private var configChangeObserver: NSObjectProtocol?

    // SpeechAnalyzer engine (iOS 26+). Readiness is probed ahead of time so a
    // PTT press can build its session synchronously; anything short of ready
    // uses the SFSpeech code below, unchanged. See `SpeechEnginePolicy`.
    private var analyzerReadiness: AnalyzerReadiness = .unsupported
    private var analyzerLocale: Locale?
    private var analyzerFormat: AVAudioFormat?
    private var analyzerProbeInFlight = false
    /// The live `AnalyzerSession` (typed `AnyObject` because the class is
    /// iOS 26 only). Set on `queue`; read by the tap like `recognitionRequest`.
    private var analyzerSession: AnyObject?
    /// Latest text from the local-path analyzer session, delivered as final
    /// if its flush times out.
    private var lastAnalyzerText = ""

    func arm() {
        refreshAnalyzerReadiness()
        queue.async { [self] in
            self.wantsArmed = true
            self.armOnQueue(attempt: 0, reason: "arm")
        }
    }

    /// Call on `queue`. `attempt` counts engine start failures retried so
    /// far; `reason` names the caller in `phone.log`. Does nothing unless
    /// `wantsArmed`.
    private func armOnQueue(attempt: Int, reason: String) {
        switch SpeechService.armAction(wanted: wantsArmed, isArmed: isArmed, running: audioEngine.isRunning,
                                       pressInProgress: pressInProgress) {
        case .none:
            return
        case .leaveForPress:
            PhoneLog.log("ptt arm deferred: engine stopped during a press reason=\(reason)")
            return
        case .arm:
            break
        }
        if isArmed {
            // Armed, but the engine stopped under us (route or format change).
            PhoneLog.log("ptt engine stopped while armed; restarting reason=\(reason)")
            isArmed = false
        }
        let session = AVAudioSession.sharedInstance()
        // LOG-ONLY. Control flow is deliberately unchanged (we still fall
        // through and install the tap exactly as before) — the PTT
        // audio-session lifecycle is not being touched. But an activation
        // failure means the engine taps a dead session and PTT captures
        // pure silence, which until now looked identical to a working mic.
        do {
            try session.setActive(true)
        } catch {
            print("[Quip][PTT] arm: AVAudioSession.setActive(true) FAILED err=\(error) — mic may capture silence")
        }

        let input = audioEngine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard SpeechService.canTapInput(sampleRate: format.sampleRate, channels: format.channelCount) else {
            // Stay unarmed; the next arm (PTT press, foreground) retries.
            PhoneLog.log("ptt arm skipped: input has no format rate=\(Int(format.sampleRate)) ch=\(format.channelCount)")
            return
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            let now = Date()
            // Always forward to the live request when one is attached.
            self.recognitionRequest?.append(buffer)
            self.appendToAnalyzer(buffer)
            // Always retain last 500ms for pre-roll replay.
            self.ring.append(buffer: buffer, at: now)
        }
        do {
            audioEngine.prepare()
            try audioEngine.start()
            isArmed = true
            PhoneLog.log("ptt armed rate=\(Int(format.sampleRate)) reason=\(reason)"
                + (attempt > 0 ? " attempt=\(attempt + 1)" : ""))
        } catch {
            NSLog("[Quip][PTT] arm: engine start failed: %@", error.localizedDescription)
            // Seen at launch (2026-12-09T07:52:54Z). Without a retry the
            // next press started the microphone cold, with no pre-roll.
            let retry = attempt < SpeechService.armRetries
            PhoneLog.log("ptt arm failed: engine did not start reason=\(reason)"
                + (retry ? " retry_in_ms=1000" : " giving-up"))
            if retry {
                let generation = armGeneration
                queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    // A disarm since then cancels the retry.
                    guard let self, self.armGeneration == generation else { return }
                    self.armOnQueue(attempt: attempt + 1, reason: reason)
                }
            }
        }
        if configChangeObserver == nil {
            configChangeObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.queue.async {
                    PhoneLog.log("ptt engine config-change running=\(self.audioEngine.isRunning ? 1 : 0)")
                    // iOS stopped the engine; bring the idle tap back now so
                    // the next press has its pre-roll. A press in progress is
                    // left alone (`armAction`).
                    self.armOnQueue(attempt: 0, reason: "config-change")
                }
            }
        }
    }

    func disarm() {
        queue.async { [self] in
            // Before the `isArmed` guard: a disarm while an arm retry is
            // pending (not armed yet) must still cancel it.
            self.wantsArmed = false
            self.armGeneration += 1
            guard self.isArmed else { return }
            // Cancel any in-flight recognition task — without this the
            // SFSpeechRecognitionTask can keep the mic alive past
            // engine.stop, leaving the orange "mic in use" indicator on.
            self.recognitionTask?.cancel()
            self.recognitionTask = nil
            self.recognitionRequest = nil
            self.cancelAnalyzerSession()
            self.audioEngine.stop()
            self.audioEngine.inputNode.removeTap(onBus: 0)
            self.ring.clear()
            self.isArmed = false
            PhoneLog.log("ptt disarmed")
            // Release the shared AVAudioSession so iOS clears the mic
            // indicator. .notifyOthersOnDeactivation lets backgrounded
            // music apps resume. Best-effort — if TTS is mid-playback
            // the session will refuse to deactivate; mic will release
            // when TTS finishes.
            try? AVAudioSession.sharedInstance()
                .setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func start(onUpdate: @escaping (String?, Bool) -> Void) {
        queue.async { [self] in
            self.accumulatedText = ""
            self.lastPartialText = ""
            self.isStopping = false
            self.isFlushing = false
            self.onUpdateCallback = onUpdate
            self.lastAnalyzerText = ""

            let analyzerConfig = self.analyzerConfigForPress(purpose: "dictation")
            let recognizer = speechRecognizer
            if analyzerConfig == nil, !(recognizer?.isAvailable ?? false) {
                onUpdate(nil, true)
                return
            }

            // Under the long-lived engine model, `arm()` has already installed the tap.
            // If somehow we weren't armed (arm failed), fall back to cold-start.
            if !self.isArmed {
                let input = self.audioEngine.inputNode
                input.removeTap(onBus: 0)
                let format = input.outputFormat(forBus: 0)
                guard SpeechService.canTapInput(sampleRate: format.sampleRate, channels: format.channelCount) else {
                    PhoneLog.log("ptt start skipped: input has no format rate=\(Int(format.sampleRate)) ch=\(format.channelCount)")
                    onUpdate(nil, true)
                    return
                }
                input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                    self?.recognitionRequest?.append(buffer)
                    self?.appendToAnalyzer(buffer)
                }
                do {
                    self.audioEngine.prepare()
                    try self.audioEngine.start()
                } catch {
                    onUpdate(nil, true)
                    return
                }
            }

            if let analyzerConfig {
                self.beginAnalyzerSession(locale: analyzerConfig.locale, format: analyzerConfig.format) { [weak self] text in
                    guard let self else { return }
                    self.lastAnalyzerText = text
                    self.onUpdateCallback?(text, false)
                }
                return
            }
            guard let recognizer else { return }
            self.beginRecognitionTask(recognizer: recognizer)

            // Replay pre-roll into the request we just created.
            let now = Date()
            for entry in self.ring.entries(relativeTo: now) {
                self.recognitionRequest?.append(entry.buffer)
            }
        }
    }

    private func beginRecognitionTask(recognizer: SFSpeechRecognizer) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        if !cachedVocab.isEmpty {
            request.contextualStrings = cachedVocab
        }
        self.recognitionRequest = request

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            self.queue.async {
                let text = result?.bestTranscription.formattedString ?? ""
                let isFinal = result?.isFinal ?? false
                let hasError = error != nil

                // Silent-rollover guard: SFSpeechRecognizer on-device can drop
                // prior partial content after a pause without firing isFinal,
                // restarting bestTranscription mid-task. Confirmed via captured
                // device log — "First sentence" partial was replaced by
                // "Second" on a ~3s pause while accumulatedText stayed empty.
                // If the new partial is shorter AND starts with a different
                // first token than the previous high-water mark, commit the
                // previous partial into accumulatedText so the pre-pause words
                // survive the stitch.
                if RecognizerRollover.detects(previous: self.lastPartialText, current: text) {
                    self.accumulatedText = SeamStitcher.stitch(old: self.accumulatedText,
                                                               new: self.lastPartialText)
                }
                self.lastPartialText = text

                // Present accumulated previous chunks + current partial to caller.
                let combined = SeamStitcher.stitch(old: self.accumulatedText, new: text)

                if hasError {
                    self.onUpdateCallback?(combined.isEmpty ? nil : combined, true)
                    self.isFlushing = false
                    return
                }

                self.onUpdateCallback?(combined, false)

                if isFinal {
                    // Commit this chunk and decide whether to restart.
                    self.accumulatedText = combined
                    self.lastPartialText = ""
                    self.recognitionTask = nil
                    self.recognitionRequest = nil

                    if self.isStopping {
                        self.onUpdateCallback?(combined, true)
                        self.isFlushing = false
                    } else {
                        // End-of-speech hit (silence or the ~1-minute ceiling)
                        // but user is still holding PTT — spin up a new task so
                        // dictation continues without a forced cutoff.
                        self.beginRecognitionTask(recognizer: recognizer)
                    }
                }
            }
        }
    }

    func stop() {
        queue.async { [self] in
            guard !self.isFlushing else { return }
            if let session = self.analyzerSession {
                self.finishAnalyzerSession(session)
                return
            }
            guard !self.isStopping || self.recognitionTask != nil else { return }
            self.isStopping = true
            self.isFlushing = true

            // End audio input — tap keeps forwarding any already-buffered samples
            // into the request until we tear it down.
            self.recognitionRequest?.endAudio()

            // 300ms later, finish the task. Under the arm/disarm model the engine
            // + tap stay running — only tear them down if we were never armed
            // (cold-start fallback path).
            self.queue.asyncAfter(deadline: .now() + self.policy.trailingWindow) { [weak self] in
                guard let self else { return }
                // Engine + tap stay running under arm/disarm model. Only tear down the
                // engine if we were never armed (cold-start fallback path).
                if !self.isArmed, self.audioEngine.isRunning {
                    self.audioEngine.stop()
                    self.audioEngine.inputNode.removeTap(onBus: 0)
                }
                self.recognitionTask?.finish()

                // Hard cap: if isFinal doesn't fire within finishHardCap, force-close.
                let taskRef = self.recognitionTask
                self.queue.asyncAfter(deadline: .now() + self.policy.finishHardCap) { [weak self] in
                    guard let self else { return }
                    if self.recognitionTask === taskRef, taskRef != nil {
                        NSLog("[Quip][PTT] flush timeout at %.1fs — cancelling task", self.policy.finishHardCap)
                        taskRef?.cancel()
                        self.recognitionTask = nil
                        self.recognitionRequest = nil
                        self.onUpdateCallback?(self.accumulatedText.isEmpty ? nil : self.accumulatedText, true)
                        self.isFlushing = false
                    }
                }
            }
        }
    }

    // MARK: - SpeechAnalyzer engine

    /// Probes whether the iOS 26 SpeechAnalyzer model can run, downloading it
    /// once if the locale is supported but the asset is missing. Until it
    /// reports ready, every press uses SFSpeech.
    func refreshAnalyzerReadiness() {
        guard #available(iOS 26, *) else { return }
        queue.async { [self] in
            guard !self.analyzerProbeInFlight, self.analyzerReadiness != .ready else { return }
            self.analyzerProbeInFlight = true
            Task {
                var (readiness, locale, format) = await AnalyzerAssets.readiness(for: Locale.current)
                if readiness == .needsDownload {
                    PhoneLog.log("analyzer model missing, downloading locale=\(Locale.current.identifier)")
                    await AnalyzerAssets.install(for: Locale.current)
                    (readiness, locale, format) = await AnalyzerAssets.readiness(for: Locale.current)
                }
                PhoneLog.log("analyzer readiness=\(readiness) locale=\(locale?.identifier ?? "none")")
                self.queue.async {
                    self.analyzerReadiness = readiness
                    self.analyzerLocale = locale
                    self.analyzerFormat = format
                    self.analyzerProbeInFlight = false
                }
            }
        }
    }

    /// The locale and audio format for an analyzer session when this press
    /// should use SpeechAnalyzer, else nil (SFSpeech). Call on `queue`.
    private func analyzerConfigForPress(purpose: String) -> (locale: Locale, format: AVAudioFormat)? {
        guard #available(iOS 26, *) else { return nil }
        let legacyForced = UserDefaults.standard.bool(forKey: LabsFlags.legacySpeechRecognizer)
        let engine = SpeechEnginePolicy.choose(osSupportsAnalyzer: true,
                                               readiness: analyzerReadiness,
                                               legacyForced: legacyForced)
        PhoneLog.log("ptt engine=\(engine == .analyzer ? "analyzer" : "legacy") for=\(purpose) readiness=\(analyzerReadiness) legacy_forced=\(legacyForced ? 1 : 0)")
        if analyzerReadiness != .ready { refreshAnalyzerReadiness() }
        guard engine == .analyzer, let locale = analyzerLocale, let format = analyzerFormat else { return nil }
        return (locale, format)
    }

    /// Starts an analyzer session fed by the tap. Pre-roll is replayed before
    /// the session is published, so the tap never appends concurrently with
    /// the replay. Call on `queue`; `onText` runs on `queue`.
    private func beginAnalyzerSession(locale: Locale, format: AVAudioFormat,
                                      onText: @escaping (String) -> Void) {
        guard #available(iOS 26, *) else { return }
        let session = AnalyzerSession(locale: locale, format: format, vocab: cachedVocab) { [weak self] text in
            self?.queue.async { onText(text) }
        }
        for entry in ring.entries(relativeTo: Date()) { session.append(entry.buffer) }
        analyzerSession = session
    }

    private func appendToAnalyzer(_ buffer: AVAudioPCMBuffer) {
        guard #available(iOS 26, *), let session = analyzerSession as? AnalyzerSession else { return }
        session.append(buffer)
    }

    /// Local-path release: keep feeding the tap for the trailing window, then
    /// finalize. Same hard cap as the SFSpeech flush, delivering the last
    /// text seen if the analyzer never finishes. Call on `queue`.
    private func finishAnalyzerSession(_ object: AnyObject) {
        guard #available(iOS 26, *), let session = object as? AnalyzerSession else { return }
        guard !isFlushing else { return }
        isStopping = true
        isFlushing = true
        queue.asyncAfter(deadline: .now() + policy.trailingWindow) { [weak self] in
            guard let self, self.analyzerSession === session else { return }
            if !self.isArmed, self.audioEngine.isRunning {
                self.audioEngine.stop()
                self.audioEngine.inputNode.removeTap(onBus: 0)
            }
            session.finish { text in
                self.queue.async {
                    guard self.analyzerSession === session else { return }
                    self.analyzerSession = nil
                    self.onUpdateCallback?(text.isEmpty ? nil : text, true)
                    self.isFlushing = false
                }
            }
            self.queue.asyncAfter(deadline: .now() + self.policy.finishHardCap) { [weak self] in
                guard let self, self.analyzerSession === session else { return }
                PhoneLog.log("analyzer flush timeout after \(self.policy.finishHardCap)s, delivered last text chars=\(self.lastAnalyzerText.count)")
                session.cancel()
                self.analyzerSession = nil
                let text = self.lastAnalyzerText
                self.onUpdateCallback?(text.isEmpty ? nil : text, true)
                self.isFlushing = false
            }
        }
    }

    /// Drops any analyzer session without a final callback. Call on `queue`.
    private func cancelAnalyzerSession() {
        if #available(iOS 26, *), let session = analyzerSession as? AnalyzerSession {
            session.cancel()
        }
        analyzerSession = nil
    }

    /// Remote-path variant: forward mic buffers to `onBuffer` and optionally
    /// pipe them through a *display-only* SFSpeech recognizer so the user
    /// still sees live captions on the phone overlay while the Mac handles
    /// authoritative Whisper transcription. The captions task does NOT
    /// auto-restart on isFinal — it's purely visual; the Mac's final result
    /// wins and overwrites `transcribedText` on stop.
    func startForwarding(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
                         onCaption: (@Sendable (String) -> Void)? = nil) {
        queue.async { [self] in
            self.isForwarding = true
            // Cold-start fallback: if `arm()` never ran or its `audioEngine.start()`
            // threw, `isArmed=false` and the prior silent-bail produced no audio
            // chunks (Mac → no transcript) and no captions (§B8 path) — exactly
            // the "PTT runs, captions blank, Whisper silent" symptom. Mirror the
            // local-path `start(onUpdate:)` fallback so remote PTT degrades the
            // same way: try to bring the engine up here, and only abort if even
            // that fails.
            // For the `ptt preroll` line: what this press found.
            let wasArmed = self.isArmed
            let wasRunning = self.audioEngine.isRunning
            let ringBefore = self.ring.diagnostics(relativeTo: Date())
            // `|| !isRunning`: armed, but iOS stopped the engine (route or
            // format change). Trusting `isArmed` alone left the press with
            // no audio at all.
            if !self.isArmed || !self.audioEngine.isRunning {
                do {
                    let session = AVAudioSession.sharedInstance()
                    // LOG-ONLY, as in `arm()`. Kept as an inner catch rather
                    // than promoting to the outer `try` on purpose: letting it
                    // throw would skip `audioEngine.start()` and change the
                    // cold-start path's behaviour.
                    do {
                        try session.setActive(true)
                    } catch {
                        print("[Quip][PTT] startForwarding: AVAudioSession.setActive(true) FAILED err=\(error) — continuing to engine start anyway")
                    }
                    self.audioEngine.prepare()
                    try self.audioEngine.start()
                    self.isArmed = true
                    NSLog("[Quip][PTT] startForwarding cold-started engine (was not armed)")
                } catch {
                    NSLog("[Quip][PTT] startForwarding cold-start FAILED: %@",
                          error.localizedDescription)
                    return
                }
            }
            let input = self.audioEngine.inputNode
            input.removeTap(onBus: 0)
            let format = input.outputFormat(forBus: 0)
            guard SpeechService.canTapInput(sampleRate: format.sampleRate, channels: format.channelCount) else {
                PhoneLog.log("ptt forward skipped: input has no format rate=\(Int(format.sampleRate)) ch=\(format.channelCount)")
                return
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                onBuffer(buffer)
                guard let self else { return }
                // Feed captions recognizer if active. Same buffer, two consumers.
                self.recognitionRequest?.append(buffer)
                self.appendToAnalyzer(buffer)
                self.ring.append(buffer: buffer, at: Date())
            }
            // Replay the ~500ms pre-roll into the Whisper sender too. Before
            // this, only the captions recognizer got pre-roll — the remote path
            // structurally lost everything spoken at/before the press plus the
            // tap-swap latency, which is why remote transcripts started
            // mid-sentence ("Voice to Texting that well.").
            let now = Date()
            let preRoll = self.ring.entries(relativeTo: now)
            var preRollFrames = 0
            for entry in preRoll {
                onBuffer(entry.buffer)
                preRollFrames += Int(entry.buffer.frameLength)
            }
            // How much audio from before the press went to the Mac. When the
            // Mac's text is missing the first word, this says whether the
            // pre-roll was there to send.
            // `armed`/`running`: the engine's state when the press arrived
            // (armed=0 is a cold start, armed=1 running=0 an engine that
            // stopped under us). `ring_total`: buffers the idle tap ever
            // delivered; `newest_age_ms`: age of the last one (-1: none held).
            PhoneLog.log("ptt preroll buffers=\(preRoll.count) ms=\(Int(Double(preRollFrames) / format.sampleRate * 1000))"
                + " armed=\(wasArmed ? 1 : 0) running=\(wasRunning ? 1 : 0)"
                + " ring_total=\(ringBefore.total) newest_age_ms=\(ringBefore.newestAgeMs ?? -1)")
            if let onCaption {
                self.beginCaptionTask(onCaption: onCaption)
            }
        }
    }

    /// Spin up a display-only SFSpeech recognizer for the remote-PTT path.
    /// Partial results call `onCaption`; isFinal is treated as "this chunk
    /// done, but user still talking" — start a fresh task so captions keep
    /// flowing for the duration of the remote upload.
    private func beginCaptionTask(onCaption: @escaping @Sendable (String) -> Void) {
        if let config = analyzerConfigForPress(purpose: "captions") {
            // No recycling needed: the analyzer has no one-minute ceiling.
            beginAnalyzerSession(locale: config.locale, format: config.format) { text in
                if !text.isEmpty { onCaption(text) }
            }
            return
        }
        guard let recognizer = speechRecognizer, recognizer.isAvailable else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        if !cachedVocab.isEmpty { request.contextualStrings = cachedVocab }
        self.recognitionRequest = request
        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let self else { return }
            self.queue.async {
                let text = result?.bestTranscription.formattedString ?? ""
                if !text.isEmpty { onCaption(text) }
                if result?.isFinal == true {
                    // Recycle: SFSpeech emits isFinal at ~1-min boundary or on
                    // silence; user may still be holding PTT. Spawn a fresh task.
                    self.recognitionTask = nil
                    self.recognitionRequest = nil
                    self.beginCaptionTask(onCaption: onCaption)
                }
            }
        }
        // Replay pre-roll into the request so the first ~500ms of audio
        // (captured before this task spun up) doesn't get clipped from
        // the caption display.
        let now = Date()
        for entry in self.ring.entries(relativeTo: now) {
            request.append(entry.buffer)
        }
    }

    /// Stop remote-path forwarding. Tears down the captions recognizer (if
    /// any) and re-installs the default tap that only feeds the ring so
    /// subsequent local-path presses get pre-roll replay.
    func stopForwarding() {
        queue.async { [self] in
            self.isForwarding = false
            guard self.isArmed else { return }
            // Cancel the captions task if remote-with-captions was running.
            self.recognitionTask?.cancel()
            self.recognitionTask = nil
            self.recognitionRequest = nil
            self.cancelAnalyzerSession()
            let input = self.audioEngine.inputNode
            input.removeTap(onBus: 0)
            let format = input.outputFormat(forBus: 0)
            guard SpeechService.canTapInput(sampleRate: format.sampleRate, channels: format.channelCount) else {
                PhoneLog.log("ptt rearm skipped: input has no format rate=\(Int(format.sampleRate)) ch=\(format.channelCount)")
                return
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                guard let self else { return }
                self.recognitionRequest?.append(buffer)
                self.appendToAnalyzer(buffer)
                self.ring.append(buffer: buffer, at: Date())
            }
            // The engine may have stopped during the press (an arm attempt
            // then was deferred to here); no-op when it is running.
            self.armOnQueue(attempt: 0, reason: "press-ended")
        }
    }
}
