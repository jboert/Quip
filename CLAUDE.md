# Quip Project Instructions

## Log file locations

All Mac diagnostic logs live under `~/Library/Logs/Quip/`. They survive reboots and are indexed by `Console.app` (filter on "Quip"). The main append-only files are:

- `~/Library/Logs/Quip/websocket.log` — WS handshake / message arrival, oversized-drop notices, auth events. `rate limit: dropping type=<message type> from=<peer> …` (WARN) means a phone sent more than the Mac reads in one second and the message was thrown away: 20 a second for everything except dictation audio, which has its own budget of 60 (`InboundRateLimiter`). At most 3 lines a second for each budget, so the lines can stand for more drops than they list; a `send_text` there is a dictation that was not typed. Written only for a peer that has passed the PIN check. Before 2026-12-09 these drops were silent and audio shared one budget of 10, the likely reason dictations reached the Mac 0.3 to 1.0 s short of audio (never observed directly: nothing was logged).
- `~/Library/Logs/Quip/push.log` — APNs push pipeline (the "I didn't get a notification" debugging path). `removed device (prefix=…) reason=<APNs reason> status=<http>` says why a registration was dropped; `push rejected (prefix=…) reason=DeviceTokenNotForTopic topic=<topic> action=kept-device count=N` means the token is good but the Mac's topic is wrong (throttled to one line per 30 min)
- `~/Library/Logs/Quip/kokoro.log` — Kokoro TTS daemon lifecycle and synth events
- `~/Library/Logs/Quip/whisper.log` — WhisperKit setup (`setup attempt=…`, `model=… loaded load_ms=…`, `state=ready`; the model is loaded before `ready`, so a long `load_ms` is a slow launch, not a slow first dictation) and one line per remote dictation: `transcribe session=<8 hex> chunks=… audio_s=… recv_ms=… ms=… raw_chars=… chars=…` or `… error="…"`, plus `purged sessions=N audio_s=… reason=no-final-chunk` for audio the phone never finished sending and `dropped session=… reason=no-service state=…` for audio that arrived while WhisperKit was loading or failed. The "remote dictation used the phone's captions" path: `audio_s=0.0` is no audio; `ms` (final chunk to result, the clock the phone's 8 s wait is on) over 8000 is the phone giving up first; `recv_ms` (first chunk to final chunk, so it includes the speaking) well above `audio_s` × 1000 is a slow upload; `raw_chars` above `chars=0` is placeholder tokens only, or with `dropped=silence-phrase` one of the sentences Whisper invents for silence ("Thank you."), which the Mac sends as empty so the phone's captions decide. No line at all for a dictation means its audio never reached the Mac. Lengths only, never the words.
- `~/Library/Logs/Quip/qa-mode.log` — QA-mode pair lifecycle (set/clear/lost) + throttled broadcast_filter window counts
- `~/Library/Logs/Quip/layout.log` — FAILED window moves from any layout apply (Arrange, presets, the menu-bar and phone arrange, the main window's Live preview), one line each: `LAYOUT_APPLY failed window=<id> app=<app> trigger=<arrange|preset|layoutMode|resetSizes|previewResize|previewReorder|menu-bar|phone> reason="…"`. `reason` is `window-gone`, `ax-windows-failed(<AXError>)` (-25211 is a missing Accessibility grant), `ax-match-none` / `ax-match-ambiguous(N)` (no single AX window matched the window's live position, size and title, so it was left alone rather than guessed), `set-position-failed(…)` / `set-size-failed(…)`, or `not-in-window-list`. Also `LAYOUT_OBSERVE failed pid=… app=… action=poll-fallback reason="…"`, once per app whose move/resize observer could not be made: that app's real-window moves reach the preview by the 2.0 s poll instead. The "I dragged in the preview and the window did not move" path. Successes are not logged.
- `~/Library/Logs/Quip/injection.log` — FAILED keystroke/text injections, one line each: `DROPPED op=… window=… app=… kind=… msg="…" [detail="…"]`. The "I tapped send and nothing happened" path. Fields are space separated; `op` and `window` are bare tokens (never contain spaces — anything that would goes in the quoted `detail`), `msg` and `detail` are quoted and escaped. `kind` is a closed vocabulary — `sessionNotFound | tccDenied | windowClosed | unknown | unclassified` — so a stale session id (self-heals on the next fetch) greps apart from a TCC denial (needs a human to re-grant). `msg`/`detail` pass through `SecretRedactor`. Successes are not written here; they are in `latency.log` with timing.
  The same file carries the iTerm2 session-map health lines: `SESSION_FETCH failed streak=N action=kept-last-good-mapping reason="…"` (throttled to the 1st and every 30th; `reason` is the AppleScript error or the parse failure, quoted and escaped like `msg`), `SESSION_FETCH recovered after=N`, `SESSION_FETCH skipped streak=N reason=iterm2-reported-not-running windows-tracked=N` (the running check says iTerm2 is down while its windows are still on screen, so nothing is being fetched), and `SESSION_FETCH partial unreadable=<ids> [errors=<wid>:<num>,…] action=kept-their-mappings` (`errors` is the AppleScript error number iTerm2 gave for that window, e.g. -1728, and is omitted when none was reported). While iTerm2 is not running no session fetch happens and nothing is logged for it. A window listed there kept an older mapping on purpose — the fetch could not read it, which is not the same as it having no session.

- `~/Library/Logs/Quip/phone.log` — the PHONE's own diagnostics, sent over the WebSocket (`phone_log`), so no cable is needed: `ptt start path=remote|local`, `ptt engine=analyzer|legacy for=dictation|captions readiness=…`, `ptt stop path=… chars=N` (on the remote path: `whisper_chars=… caption_chars=… used=whisper|captions chars=…`; `used=captions` means the Mac's Whisper returned nothing and the phone's captions stood in, `caption_chars` is what the phone's own recognizer had for the same press, `why=mac-shorter` means the Mac did send text but the captions were 5 or more characters longer (the Mac missed part of the speech) so the captions were typed, `sent=`/`unsent=` count the press's audio chunks handed to the socket or dropped for want of one (compare `sent` with `chunks=` on the Mac's `transcribe` line), `failed=N` (only when N > 0) counts chunks in `sent` whose send failed afterwards, `final=lost` means the final chunk could not be sent (the connection dropped mid-press) so the press ended at once from the captions instead of waiting 8 s, and `late=1` means a newer press had already begun when this one resolved. `ptt preroll buffers=N ms=M armed=… running=… ring_total=… newest_age_ms=…` at each remote press is how much audio from before the press was sent to the Mac (about 500 ms when the microphone was already running), and why not when it is 0: `armed=0` is a cold start (the engine was not running before the press; look for the `ptt disarmed` before it), `armed=1 running=0` is an engine that stopped on its own (look for `ptt engine config-change`), `ring_total=0` is a microphone tap that never delivered a buffer, and a large `newest_age_ms` is one that stopped delivering. `ptt armed rate=… reason=…` / `ptt disarmed` mark the engine starting and stopping; `ptt arm failed … retry_in_ms=1000|giving-up` an engine that would not start (retried twice), `ptt engine stopped while armed; restarting reason=…` an engine iOS had stopped, `ptt arm deferred` one that stopped during a press (restarted when the press ends). A `ptt start` with no `ptt stop` after it is a press that never produced a result), analyzer model download / readiness / flush timeouts. Each row is the Mac's receive time followed by the phone's own timestamp. Lines logged while offline are buffered (200 max) and arrive on reconnect; overflow is reported as `dropped N older lines`. Never carries transcript text — that is in `audit.log`.

On Linux, the equivalents live under `$XDG_STATE_HOME/quip/` (default `~/.local/state/quip/`).

On Windows (QuipWindows), the logs live in `%LOCALAPPDATA%\Quip\Logs\`: `websocket.log`, `injection.log`, `latency.log`, `phone.log`, plus one `selftest-<time>.txt` per `--selftest` run.

Path resolution lives in `QuipMac/Services/LogPaths.swift` `QuipLinux/src/services/log_paths.rs` and `QuipWindows/src/services/log_paths.rs` — change one place if you ever need to relocate.

## Debugging "photo upload spins forever"

When the phone's photo-upload thumbnail spinner never clears, the root cause is almost never obvious and almost always at least one of these — run through the whole list before declaring a fix:

1. **The 16 MiB cap is enforced at TWO layers** — `QuipMac/Services/WebSocketServer.swift` enforces both `NWProtocolWebSocket.Options.maximumMessageSize` (protocol-level) AND an explicit `data.count > N` check inside `receiveMessage` (app-level). Both pull from `WSLimits.maxMessageBytes` (`Shared/Constants.swift`) — change there once and all peers stay in sync. The app-level drop is silent (logs to `~/Library/Logs/Quip/websocket.log`, sends nothing back to the client). Look for `[WebSocketServer] Dropping oversized message`.
2. **iOS `maximumMessageSize`** — `QuipiOS/Services/WebSocketClient.swift` sets `task.maximumMessageSize = WSLimits.maxMessageBytes` on every new task. Driven by the same shared constant; if you change the limit, all three peers (Mac protocol-level, Mac app-level, iOS) move together.
3. **Race between image_upload and press_return** — `sendPendingImageIfNeeded` encodes on a background queue; callers must use its `afterSend:` callback to defer press_return / send_text, otherwise press_return reaches Mac first and the user sees a "break in the prompt" with no image pasted.
4. **Stale iOS bundle** — `devicectl install app` replaces the .app on disk but does NOT kill the running process. The user must force-quit from the app switcher and relaunch to pick up new Swift code.
5. **Dead WebSocket despite "Connected" UI** — iOS keepalive pings every 10s but can miss a one-sided disconnect (especially after a Mac restart). `netstat -an | grep 8765` on the Mac shows the truth; tell the user to tap X → reconnect or fully relaunch.
6. **Mac app predates image_upload** — commit `a4114b8` added the Mac handler. `stat -f "%Sm" /Applications/Quip.app` vs that commit date is worth a 5-second check.
7. **TCC grants lost on Mac rebuild** — Accessibility (for keystroke injection) and Screen Recording (for the `screencapture` fallback that powers the screenshot view). Even with the stable-signing recipe, macOS sometimes re-prompts after a rebuild because cdhash-level policies. Avoid rebuilding Mac when the change is iOS-only.

Diagnostic: `PendingImageState.debugStage` captures pipeline breadcrumbs (`encoding-start`, `encoded NB`, `sending b64=NB`, `sent, awaiting ack`). If a 10s watchdog fires, the error message includes the last stage — that tells you whether the problem is on the phone, in transit, or on the Mac.

## QA Mode

QA mode pairs one Mac target window (Simulator now, browser-on-localhost in v2) with one terminal so the phone can render them side-by-side for rapid iteration.

Entry: long-press a Simulator or terminal in the iOS grid → "Pair for QA" → pick the other half → side-by-side layout.

Per-connection state lives in `WebSocketServer.qaPairByConnection` (Mac) and `BackendSession.qaPair` (phone, persisted via `UserDefaults` key `"qaPair.<backendID>"`).

Pair lifecycle log: `~/Library/Logs/Quip/qa-mode.log` — set/clear/lost events + throttled `broadcast_filter` lines.

Failure modes (Mac → `qa_pair_lost`):
- `window_closed` — id no longer in snapshot
- `window_offscreen` — `isOnVisibleScreen == false` ≥5s
- `connection_reset` — phone replayed `set_qa_pair` post-reconnect with stale IDs

Reason strings live as constants on `QAPairLostMessage.Reason`.

Sim is read-only in v1: send button + TextField disabled when Sim is selected; PTT/text input only land in the terminal half.

Mac broadcast paths:
- Fast path (no QA pair anywhere) — encode `LayoutUpdate` once, broadcast.
- Per-client path (≥1 phone in QA mode) — encode per client with the right filter (paired phones get 2 windows, others get the unfiltered list). Tunnel broadcasters always get unfiltered (no per-tunnel pair state).

## Verifying a change locally

`tools/check.sh` runs only the suites a change can affect, using the same
path→scope mapping CI uses (`.github/scripts/changed-scopes.sh`), so the two can
never disagree about what a diff touches. It also handles the xcodegen/pbxproj
dance (US-005) and always prints what it skipped and why.

```bash
tools/check.sh                 # uncommitted work + commits not yet pushed
tools/check.sh --all           # every suite
tools/check.sh --since REF     # everything since REF
printf 'QuipMac/Foo.swift\n' | tools/check.sh --files -   # explicit list
```

Costs, for reference: swiftc harness ~2s, QuipMac suite ~22s, QuipiOS simulator
suite ~10s. A QuipMac-only change no longer pays for the simulator; a docs-only
change pays nothing. `QUIP_QA_SIM_UDID` overrides the QA simulator.

QuipLinux and QuipAndroid are reported as skipped rather than run — they are not
built on this machine, and an unrun suite must never be reported as green.

### Dictation without a person

"Dictate a few times, some back to back" is automated. `PTTRapidPressHarnessTests`
runs ten presses through the phone's real audio path on the simulator
(`SpeechService`, the audio engine and tap, the pre-roll, `WhisperAudioSender`,
`RemoteSpeechSession`, the ledger) against a stand-in Mac that answers each
final chunk a second later. Opt-in, about 40 s, needs the simulator's
microphone:

```bash
xcrun simctl privacy <udid> grant microphone <app bundle id>
cd QuipiOS && xcodegen generate
TEST_RUNNER_QUIP_PTT_HARNESS=1 xcodebuild -project QuipiOS.xcodeproj -scheme QuipiOS \
  -destination "id=<udid>" test -only-testing:QuipiOSTests/PTTRapidPressHarnessTests
git checkout QuipiOS.xcodeproj/project.pbxproj
```

It prints one `QUIP-HARNESS press=…` line per press (chunks, audio against the
hold time, whether the final chunk arrived, how long the result took) and fails
when a press loses audio, its final chunk or its result. Add
`TEST_RUNNER_QUIP_PTT_HARNESS_OLD_MAC_LIMIT=1` to make the stand-in Mac read only
10 messages a second, as the real one did before `7e88516`: the run then fails
the way real dictations did (2026-12-09: 29 chunks dropped over the ten presses,
one press without its final chunk and resolved only by the 8 s timeout).

What it does not cover: the real socket, the real Mac and its Whisper model
(`WhisperLiveDecodeTests` covers the model), and the phone's own captions (speech
recognition cannot be granted to a simulator from the command line).

### At commit time

`tools/install-git-hooks.sh` installs a `pre-commit` hook that runs the same
gate over the **staged** paths, so a broken suite cannot reach a commit. Hooks
are per-clone and opt-in; the installer symlinks into whatever `core.hooksPath`
resolves to rather than repointing it, and refuses to clobber a hook it did not
create.

```bash
tools/install-git-hooks.sh              # install
tools/install-git-hooks.sh --status
tools/install-git-hooks.sh --uninstall
QUIP_SKIP_CHECK=1 git commit            # skip once (git commit --no-verify also works)
```

A docs-only commit costs nothing; a `Shared/` commit pays for all three suites.
Note the hook tests the **working tree**, not the index — if you stage only part
of your edits, what runs is not exactly what you are committing.

## Parallel sessions

More than one agent session often works on Quip at once. Sharing the main
checkout has cost real time: commits had to be staged hunk by hunk, a staged
fix sat in the index with no owner, and one session's test host overwrote
another's simulator state mid-QA (2026-10-12).

- **Own worktree.** Before editing, run `git worktree list` and `git status`.
  If another session has uncommitted work in the main checkout, work in your own
  worktree on a branch off `eb-branch` (copy the gitignored
  `QuipiOS/Signing.local.xcconfig` into it), then rebase onto `eb-branch` and
  fast-forward when the main checkout is clean. Never stash, reset or commit
  another session's changes.
- **Own simulator.** `338581B4` (Quip-only QA, iOS 27.0) is the default gate host. Create
  your own with `xcrun simctl create` and pass `QUIP_QA_SIM_UDID=<udid>` to
  `tools/check.sh` and to `git commit` (the pre-commit hook reads it). Delete it
  when done.
- **Own fake Mac.** Run `tools/fake-mac` on a port other than `8799` when
  another session's simulator is paired to that one, and stop it when done.
- **Gate the combined tree.** After rebasing onto another session's commits,
  re-run `tools/check.sh --since <base>` before fast-forwarding.
