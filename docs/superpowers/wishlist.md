# Quip Wishlist

Future features, improvements, and known bugs tracked for eventual implementation. Each item here is a candidate for a GitHub issue or sprint work. When you're ready to implement one, it should graduate to a spec in `docs/superpowers/specs/` and a plan in `docs/superpowers/plans/`, then land as a commit on a working branch.

---

## Session log — 2026-12-08 (bug sweep, reinstall, stale builds)

Handoff `docs/superpowers/handoffs/2026-12-08-session-handoff.md`. Board: Q-93 to Q-98, Q-92 (Mac side).

- **Done:**
  - The Mac app builds again under xcodegen 2.49 and a fresh clone can generate both projects (`53be01d`, `35997ff`).
  - Quip no longer grows 330 MB a minute (`82d370d`, Q-94).
  - iTerm2 scripts go by bundle id (`7356fdf`) and a failed session fetch logs the AppleScript error and its number (`073d1ec`).
  - The gate has a live default simulator and runs its guards on Mac and iOS changes (`a12a1f6`, `8f1dec3`).
- **Round two, same day ("commit to the fixes"):** four named agents. Each open item below got a fix or a log line that names its cause; see the board rows.
  - Whisper: every remote dictation writes a `whisper.log` line (`573f87d`, `a1dfe19`, `617ac25`). Diagnosis only.
  - Whisper, cause found and fixed (`155568c`, `952873e`, `cfcedd6`, board Q-96): the vocabulary prompt emptied the Mac's transcript; removed. Silence came back as "Thank you." and is now sent as empty. The model loads before the Mac says ready. Installed; a real dictation from the phone not yet seen.
  - Push: `push.log` says why APNs rejected a device; a topic mismatch no longer deletes the registration (`25124b4`, `6532147`). Diagnosis plus one behaviour change.
  - Keychain: read about once a minute per item instead of every second (`e231a02`, `ee4864f`). Fixed.
  - Polls: nothing is sent to iTerm2 or Terminal.app unless it is running and has finished launching (`59c689f`, `d92d16c`). Fixed in code, not tested by quitting iTerm2.
  - Sidebar New terminal by bundle id; unreadable iTerm2 windows log their AppleScript error number (`74c0d17`).
  - Push, cause found: the Mac sent under its configured bundle id, the phone's token belongs to another. The phone now sends its bundle id and the Mac uses it per device (`26a8680`). APNs accepted a push to the phone's current token at 22:08:00Z, the first in the logs.
  - Push, second cause: after any restart of the Mac app the phone's selected window was forgotten and every push skipped until a window was tapped again. The Mac remembers it now (`c55c77c`, `a74f717`, board Q-99).
  - Tests for three places a fix could be reverted unseen: the `apns-topic` header on the real request, the cache readers' call order, and that the iTerm2 and sidebar AppleScript sources compile (`7179a63`, `74a3e01`, `65f50bc`, by Tess Case; each seen red with the fix reverted).
- **Installed:** Mac `cfcedd6` (launchd, 2026-12-08 15:52 MST) and primary iPhone `fe73e1b` (1.6.0 (1), Debug, 2026-12-08 17:14 MST). Stale builds: `mdfind` finds only `/Applications/Quip.app`.
- **Not proven:** why the phone lost iTerm2 for 26 hours on 12-07/08 (Q-93). `7356fdf`'s commit message states a cause as fact; `073d1ec` corrects it.
  - Whisper seen working on real dictations after the install: 8 transcribed by the Mac, none empty, about 1 s each; the phone typed the Mac's text.
  - A dictation lost when the next press began before the Mac answered: fixed on the phone (`736899a`, board Q-100).
- **2026-12-09, the rate limit (`7e88516` Mac, installed; `0ace3f0` harness; `af191ca` ring-buffer lock; phone on `0ace3f0`):** the Mac dropped every message over 10 a second per phone, silently, and dictation audio alone is 10 a second plus a 5-chunk burst. Every dictation lost 0.3 to 1.0 s of audio; sometimes the dropped message was the final chunk. Audio now has its own budget (60 a second) and drops are logged. **Not yet confirmed by a real dictation**: read the next `transcribe` lines (`audio_s` about 0.4 s above `recv_ms`/1000), look for no new `purged`, and no `rate limit:` lines in `websocket.log`. Dictation testing no longer needs the owner: `PTTRapidPressHarnessTests` (see CLAUDE.md, "Dictation without a person").
- **2026-12-09, confirmed live and the next fixes (phone `7b73c2f`, installed 08:18Z):** the Mac rate-limit fix held on 34 real dictations (0 purged, 0 drops, 0 unsent). 10 of them had no pre-roll (`ptt preroll buffers=0`), and they were the short ones. Phone fixes: diagnostics (`faf9c1f`); the microphone re-arms when it failed to start, was stopped by iOS, or the app became active (`978f218`, `0f0f31f`), never after the app disarmed it for the background (`7b73c2f`, privacy defect caught by the security review); a final chunk that cannot be sent ends the press at once from the captions (`af52993`, its reroute to another connection removed in `0f0f31f`). Reviewer: ship with follow-ups, all acted on. **To confirm from normal use:** no `ptt preroll buffers=0`; any `ptt arm failed`, `engine stopped while armed`, `final=lost`.
- **Skepti Cal's read of `af191ca`, `7e88516`, `0ace3f0` (2026-12-09): SHIP WITH FOLLOW-UPS, no correctness bug.** Acted on in `0a503ba` (the drop log line is written only after the PIN check, with the type cleaned; 3 drops a second logged; other messages 20 a second; clock set back handled; the cause reworded as likely) and `23a4f8b` (harness seams Debug-only, upper bound). Mac reinstalled at `23a4f8b` 01:26Z; phone left on `0ace3f0` (the difference is test-only). **Not acted on:** 2 of the 5 purged dictations were the socket lost mid-press, a separate fault (board Q-101); there is no cap on the size of an audio chunk; a chunk that reaches a not-yet-authenticated socket is only `print`ed, not logged; `send_text` has no ack or retry; the harness has no captions engine and no UI load.
- **Follow-ups from this:** QuipWindows has the same limit of 10 a second (`ws_server.rs`), unchanged. Non-audio messages are still limited to 10 a second; a drop is now visible in the log, so raise it only if the log shows real drops. A press still sends its audio on the connection it started on, even after a Tailscale-to-LAN swap mid-press. `BackendConnectionManager.onTranscriptResult` is never set, so a transcript arriving on a connection that was never the active one is dropped (read, not seen to cause a loss).
- **Still not fixed:** Q-93's cause is still unproven. Q-101: a dictation's final audio chunk sometimes never reaches the Mac (four seen; one was a connection swap mid-press). Q-102: the Mac's text sometimes misses the start of the dictation; the phone now types its captions for those (`fe73e1b`), the cause is open.
- **Review follow-ups not done:** a device kept after a topic mismatch never expires, and old device rows with no bundle id are rejected and kept (19 devices registered, most stale; Settings has no per-device remove); an older install's token still accepts pushes, so an event can notify twice if that app is still on the phone; `isFinishedLaunching` during iTerm2's window restore at login is unmeasured; the 5 s permission probe still runs with no phone connected; the selection memory lags a tap by up to 2 s; on CI the two iTerm2 compile tests skip (no iTerm2 there).
- **Smaller, from the log sweep:**
  - `focusWindow: 2 AX windows match on position, size and title — refusing to guess` 8 times in 7 days: a tap on the phone does not bring the window forward when two iTerm2 windows are stacked exactly.
  - `kokoro.log` is a catch-all: `WebSocketServer.swift` writes every received message to it on the main thread, one open/seek/write/close per line (24,785 `audio_chunk` lines since 11-29).
  - `SESSION_FETCH partial` is not throttled (about 130 lines in 20 minutes on 11-14).
  - 87% of accepted connections in `websocket.log` are probes reaped at 10 s (by design).
- **Owner's Mac, not Quip:** the keychain search list has 17 dead `eas-build-*.keychain` entries (`security list-keychains`); four simulators are listed "unavailable" (`xcrun simctl delete unavailable`).
- **Acceptance flow (owner):**
  1. Force-quit Quip on the phone, reopen it, send a line to an iTerm2 window, open its pane. Then `tail -5 ~/Library/Logs/Quip/injection.log`: no new `DROPPED` or `SESSION_FETCH failed`.
  1a. Dictate once with the Mac path. `tail -3 ~/Library/Logs/Quip/whisper.log` shows a `transcribe` line (or `dropped`, or nothing: each means something different, see `CLAUDE.md`).
  1a. Dictate a sentence with the phone connected to the Mac. `grep transcribe ~/Library/Logs/Quip/whisper.log | tail -3` shows `chars` above 0, and `grep "ptt stop" ~/Library/Logs/Quip/phone.log | tail -3` shows `used=whisper`. Then press and release without speaking: nothing is typed, and the line shows `dropped=silence-phrase` or `chars=0`.
  1b. Let a prompt wait in the phone's selected window with the phone locked. A banner arrives; `grep -E "push sent|removed device|push rejected" ~/Library/Logs/Quip/push.log | tail -5` shows `push sent to 4294A09D…`. Two banners for one event means the older Quip install is still on the phone: delete it.
  1c. Phone Settings, Mac Permissions row: push still shows as configured.
  2. After the next reboot or iTerm2 update, without restarting Quip, send again. If it fails, `grep SESSION_FETCH ~/Library/Logs/Quip/injection.log | tail -3` now gives the reason.
  3. `ps -o rss= -p $(pgrep -f /Applications/Quip.app/Contents/MacOS/Quip)` after a day of use: hundreds of MB, not GB.

## Session log — 2026-11-08 (Q-91 phase 1 code-complete: S10-S12, review, R2)

Plan `docs/superpowers/plans/2026-11-06-q91-windows-host.md`, install guide `QuipWindows/README.md`. Board: Q-91, Q-92.

- **Done:** S10 arrange, minimize, close (`ffc80df`, `f6b4f9b`); S11 focus, typing, keys and the integrity guard, plus the parent-pid-reuse fix (`21a803e`..`f30587c`); S12 build stamp, icon, version resource, Bonjour retry, `tools/build-windows.sh`, README (`ebc90a3`..`0c3483a`, `c8fec0a`); one review of S10-S12 (needs fixes: 0 high, 3 medium, 7 low); R2 fixed 9 of 10 (`c10ab3d`..`d637c00`). The owner said "Proceed" on 2026-11-07, so S10-S12 started before the PC check. Windows CI green at `73edd67` (run 42465625413, attempt 2): win32_arrange 7/7, win32_input 10/10, win32_listing 7/7, tray 4/4, selftest 24/24.
- **With the owner:** `Quip.exe` 0.1.0 (`3851d944897e`), SHA-256 `180e6c1b7f5054a96a022b9df2514ab0cbeea2629cb9ad100ff1c72d5774c364`, sent 2026-11-08; replaces every earlier build.
- **WIP / next:** the owner's PC check, using spec 11 (10 checks) and the README. Record it in the plan's "Owner gates" and on the board.
- **Blocked:** Q-92 (the iOS project does not open on Xcode 27.2).
- **Owner decisions pending:**
  - The PIN-guess rate summed across IPv4 addresses.
  - Should the Mac's "New PIN" disconnect phones?
  - Should `localURLs` refresh when the PC's address changes? Today the README says to restart Quip.
  - Should typing be refused while the owner holds Ctrl or Shift?
  - Is the phone's "after 0 characters" wording right for an admin window?
  - Phase-2 order, signing and push (`docs/superpowers/specs/2026-11-07-q91-windows-phase2.md` section 6).
- **Known gaps / future:**
  - Finding 10: the 1 s listing opens every process for `GetProcessTimes`. Read the creation time only for the pids that `is_child_of` compares, which needs a lazy field in `Proc`.
  - Flaky CI case `focus_stolen_stops_typing`: the first window read back `Some("")`, not its first 32 characters (twice, runs 42463785410 and 42465625413 attempt 1). `FocusLost{32}` itself was right, so this is a read-back timing race in the test.
  - Untested off the PC: focus step 3 and the foreground lock, a run without admin rights (CI runs elevated), an admin window next to normal ones, two monitors with different scaling, the real lane-watchdog trigger.
  - Phone 1.5.7 never sends `arrange_windows`, and QA mode and send-to-all exclude Windows terminals (phone tickets in phase 2).
  - Delete simulator clone `1CA3EE21` when Q-91 ends.
- **Acceptance flow (owner, on the PC):** follow `QuipWindows/README.md`. Install to `%LOCALAPPDATA%\Programs\Quip\` and allow it on Private networks. Pair by QR. Check the PowerShell window shows on the grid, then send `Get-Date` and check it runs. Run `Quip --selftest` and send the report. Repeat over Tailscale with `ws://<100.x>:8765`. Then run spec 11 checks 1-10.

## Session log — 2026-11-07 (Q-91 Quip for Windows: owner PC test)

Plan `docs/superpowers/plans/2026-11-06-q91-windows-host.md`, spec `docs/superpowers/specs/2026-11-06-q91-quip-windows-host.md`, handoff `docs/superpowers/handoffs/2026-11-06-session-handoff.md`. Board: Q-91, Q-92.

- **Done:** S1–S9, the review, R1 review-fix (`db0699c`) and the eviction fix (`b009569`: a pre-auth socket is evicted only when that admits the sender). Windows CI green at `b009569` (run 42343467201).
- **With the owner:** `Quip.exe` built from `b009569`, sent 2026-11-07 for the PC test. It covers tray, pairing (PIN or QR), Bonjour, the phone grid of PC windows and `--selftest`. Typing, keys and arrange are not in this build; the phone shows an error for them.
- **WIP / next:** record the owner's PC test in the plan's "Owner gates" and on the board. Then S10 Win32 arrange, S11 focus/typing/keys, S12 logs on Windows, release build, README and install doc. One review after S12.
- **Blocked:** Q-92. The iOS project does not open on Xcode 27.2, so the iPhone suite is unrun. Shared Swift changes are not verified on iOS. Simulator QA ran phone 1.5.7, not 1.6.0.
- **Owner decisions pending:** PIN-guess rate summed across many IPv4 addresses (spec 3.1 has the math). Should Mac "New PIN" also disconnect phones, as Windows does (parity)?
- **Future asks:** retry Bonjour when no LAN address exists at startup. A `.ico` for Explorer (S12). Tailscale from Windows: the owner has Tailscale on the PC; Bonjour is LAN only, so the phone adds `ws://<100.x>:8765` by hand. Delete simulator clone `1CA3EE21` when Q-91 ends.
- **Review 2026-11-07 (auth and slot code at `b009569`):** no code defect found. One design gap, owner to decide: on IPv6, an attacker on the same /64 (guest on the LAN or a tailnet node) can keep all 8 network slots busy with queued wrong PINs whose sockets already closed (`QuipWindows/src/host.rs` ~834 keeps the slot with the queued PIN), refusing the owner as NetworkFull until a slot frees. Not reachable today: the host listens on IPv4 only (spec 3.1 note, pinned by a test); fix before any IPv6 listener. Mitigations: cap queued slots per network below 8, cap how long a closed socket's queued PIN holds its slot, or reserve one slot for a sender holding none. No test covers it yet.
- **Tailscale notes (code trace, not device-tested):** a manual `ws://100.x:8765` row pairs with the PIN and a Bonjour LAN row merges into it by `did` (no second row). The row keeps the name "Backend". Tailscale sets its own adapter to Private, so "Allow on Private" usually covers it; if not, check `Get-NetConnectionProfile` and the firewall rules for the exe path.
- **Acceptance flow (owner, on the PC):**
  1. Copy `Quip.exe` to `%LOCALAPPDATA%\Programs\Quip\` and run it (SmartScreen: More info, Run anyway).
  2. Allow the firewall prompt on **Private** networks.
  3. Tray icon → Show pairing QR…, scan from the phone.
  4. Open a PowerShell window; it shows on the phone grid.
  5. Run `--selftest` and send the newest `%LOCALAPPDATA%\Quip\Logs\selftest-*.txt`.
  6. Then repeat pairing and the grid over Tailscale.

## Session log — 2026-10-31 (Q-90 Mac wiring installed)

- **Shipped + installed:** `474cf00` watchdog restart reasons (owner's open / reboot / install are not crashes; quit is `quit`), `f9ee248` launchd owns the running Quip (hand-off, heartbeat + App Nap opt-out, Stop Quip…, Reliability settings, `reliability_status`, `tools/install-mac.sh`). Mac at `f9ee248`.
- **Verified on the Mac:** agent-owned pid, `kill -9` back in 4 s, `kill -STOP` sampled + killed + back.
- **Owner to check:** phone Settings → Auto-restart reads "On"; Mac permissions (Accessibility, Screen Recording) still granted for the launchd-started copy; Stop Quip… stays stopped and the phone shows Remote in; ~~three `kill -9` in 10 min → stopped~~ (verified 06:02Z 2026-10-31, notice shown on reopen; 30-min retry not watched).
- **Then shipped (`d51b9b6`, Mac + iPhone installed):** "Quip was stopped" on the phone after Stop Quip…, Turn on from the phone, Mac restart list with Copy for a ticket, Diagnostics files, crash-loop notice. `22f74d6` fixes install-mac.sh exiting 113 before it reports.
- **Open:** ~~top-3 frames per restart~~ (shipped `85e3e8b`, Mac installed); phone "keeps crashing" / "disk full" wording (needs a channel while Quip is down); owner checks above.
- **Later (Mac at `8376891`):** Dock Quit and ⌘Q ask "Stop Quip?" (`92e3dd9`), and the Mac side of Stop is verified (17:37Z). The watchdog no longer takes the test host for Quip (`87f7d2c`). Two false `crash` rows (16:59:35, 17:00:05Z) are still in `restarts.json`. The hand-off copy no longer leaves a ghost Dock tile (`8376891`). **Owner check still open:** phone unlocked and connected → Dock Quit → Stop Quip → the phone says "Quip was stopped on your Mac" + Remote in → reopen → Settings Auto-restart "On".
- **iPhone Debug launch crash, fixed `b1df59f`:** the `d51b9b6` Debug install died at launch (stack-guard SIGSEGV under `MainiOSView.windowLayout`). Debug code gives each modifier-chain temporary its own stack slot; windowLayout ran with 1078 KB used, past the phone's 1 MB main stack (simulator has 8 MB, so it never showed). AnyView stage boundaries take the peak to 251 KB; `StackHeadroom` asserts at 512 KB in Debug so the simulator trips first. Verified on the iPhone: Debug build launches, connects, PTT. Release builds were never affected.

## Session log — 2026-10-30, night (Q-90 PRD run through Ralph, merged `df5ff35`)

- **Shipped (phone, live now):** after 15 s without its Mac the phone probes Screen Sharing (TCP 5900, once a minute) and says "Quip isn't running on your Mac" + Remote in, or "Can't reach your Mac" + Check Tailscale. A Mac that reports restart protection gets "Restarting… usually under a minute", with Remote in from 90 s. Settings shows an Auto-restart row (reads Unknown until the Mac sends `reliability_status`). A once-per-restart toast says why Quip restarted.
- **Built, not wired (Mac):** `QuipMac/Resources/quip-watchdog.sh` (hang kill on two stale checks; sleep, launch and install guards; 3-in-10-min crash-loop stop, one retry at 30 min; full-disk hold), `QuipMac/Services/Reliability.swift` (launch hand-off, settings → agents, status, watchdog plist), `CrashRecoveryAgent keepAliveAlways`.
- **Next, owner at the Mac:** heartbeat writer, App Nap opt-out, launch hand-off, Stop Quip…, Reliability settings, agent install, send `reliability_status`, clear `stoppedForCrashLoop` on a manual open, then one Mac rebuild (also carries `windowOrderMode` and `remoteInJSON`).
- **Fix before wiring the watchdog:** it counts ANY new Quip pid as a crash, so a manual quit-and-reopen or a reboot is recorded as one; three in 10 min would boot the crash agent out. Have the Mac app mark a clean quit / clean launch (like the `installing` marker) so only unexpected exits count.
- **iPhone:** installed at `b70769f` (2026-10-30, after the merge).

## Session log — 2026-10-30, later (Q-88 US-009…US-011 shipped; Q-90 specced)

- **Shipped:** US-009 smart landing (`1f729cd`), US-010 Remote-in settings (`101cdc0`), US-011 Remote in here (`9b07c1d`), mic launch-crash fix (`cd25dcc`). iPhone at `9b07c1d`.
- **Q-90 (spec):** `docs/superpowers/specs/2026-10-30-q90-mac-app-stays-up.md`. The crash-restart agent is installed but not watching the running Quip (its copy lost the single-instance race and exited 0), and hangs are never restarted. Stories: launchd owns the running Quip, a hang watchdog, the Mac tells the phone it restarted, the phone says what is down in plain words and offers Remote in; phone stories ship first. Decisions in §6.
- **Owner rules:** Berriscope is owner-only (preset shown only where installed); Tailscale is the only remote path.
- **Mac rebuild pending:** carries `windowOrderMode` and `remoteInJSON`; do it together with Q-90 US-001…US-004.

## Session log — 2026-10-30 (Q-88 US-004…US-008 shipped; Q-89 tightened)

Handoff: `docs/superpowers/handoffs/2026-10-30-session-handoff.md`.

- **WIP / next:** Q-88 US-009 smart landing. Open design question first: an idle agent is `waiting_for_input` too, so "jump to a waiting window" needs a question on screen or a fresh transition into waiting, or it will jump to idle agents.
- **Acceptance flows to try on the phone:** relaunch within 30 min → same window, panels, draft text and terminal scroll; Recent grid order holds still while tapping, re-sorts on return; Yes / No bar only under a real Yes/No question.
- **Blocked on hardware:** Q-89 arrow walk in a live Claude/Codex menu; draft file protection (device only); backend-switch restore with two real Macs.
- **Mac rebuild pending:** carries `windowOrderMode` in the Mac backup; phone-only work since `1505be7`.

## Tickets opened 2026-09-18 — window focus, and the wand

Q-22 / Q-22a / Q-23 come out of one read-only inspection of the focus path plus
a probe run against live windows. Q-24 is an owner request. Q-25 and Q-26 are
carried over from the 2026-09-16 session as proper tickets rather than loose
open threads.

### Q-22a — a focus that finds nothing must say so

**Land this first.** It is small, it is independent of Q-22, and without it
nobody can tell a focus failure from a focus that worked.

`WindowManager.focusWindow` walks the app's AX windows looking for one whose
position is within 10pt of `window.bounds.origin`. If none matches, the `for`
loop simply ends. Nothing is logged, nothing is returned, and nothing is sent
back to the phone — the tap is swallowed whole. `axFocusGate` today reports only
the case where the AX window *list* is unreadable (a revoked Accessibility
grant), never the case where the list is fine and the match failed.

Acceptance:
- A focus request whose AX match fails writes one line naming the window id, the
  CG origin it looked for, and the AX positions it actually saw.
- Throttled per pid the way the existing `axFocusGate` is, so a persistently
  unmatchable window cannot spam the log on every tap.
- A focus request that matches more than one AX window logs the ambiguity (see
  Q-22) rather than silently taking the first.
- Successes stay out of the log, matching the `injection.log` rule in CLAUDE.md.

Files: `QuipMac/Services/WindowManager.swift` (`focusWindow`, `axFocusGate`),
`QuipMac/Services/LogPaths.swift` for the destination. Decide whether this
belongs in `injection.log` (it is the same "I tapped and nothing happened"
class) or stays in `websocket.log` where `focusWindow` already writes.

### Q-22 — focus the window by id, not by fuzzy position

`focusWindow` uses position as a key because there is no id linkage between the
CG window and the AX element. Measured on a live desk (probe mirrors the
matching logic exactly): **matched 5, missed 6, of 11** real iTerm / Chrome /
Terminal / Finder windows. Three independent reasons:

1. **Stale bounds.** `window.bounds` comes from the 2.0s CG poll, so a window
   moved since the last tick misses its own AX element.
2. **Duplicate origins.** Chrome `1710` and `1711` both reported
   `cg=(692,56)`. Where a match does land with duplicates present, `break` takes
   whichever AX element is enumerated first — so the wrong window is raised.
   This is the "I toggled and got the wrong window" report.
3. **Windows with no readable AX position at all** fall through silently.

This repo has already learned this lesson once, in `98fbf1d` — *"map iTerm2
session by exact window id, not fuzzy bounds."* Same mistake, different surface.

**Decision the owner must make before implementation:** getting a CGWindowID off
an AX element means `_AXUIElementGetWindow`, which is **private API**. Options:

- Use it, accept the private-API risk, and keep a position fallback for when it
  returns an error. Exact, and kills all three failure modes.
- Stay public-only: match on title + size + position together, break ties
  explicitly (prefer the frontmost / most recently raised), and refuse to act
  when still ambiguous rather than guessing. Weaker, but nothing private ships.

Acceptance, whichever route:
- Every window the phone can see can be focused, including after it has been
  moved between polls.
- Two windows sharing an origin resolve to the one that was asked for, proven by
  a test with two same-origin candidates.
- An unresolvable request reports (Q-22a) instead of doing nothing.

Files: `QuipMac/Services/WindowManager.swift` (`focusWindow`, and
`ManagedWindow.windowNumber` already carries the CGWindowID).

### Q-23 — raising a minimized window must unminimize it

`kAXRaiseAction` does not restore a minimized window, so even a correct match
does nothing when the target is in the Dock. Set `kAXMinimizedAttribute` to
false before raising.

This is the other half of the 2026-09-16 visibility work: a minimized window is
now honestly labelled **Hidden** on the phone instead of being claimed to be on
another desktop, which means the user can finally SEE it in the grid — and
tapping it must then work.

Acceptance: minimize a tracked terminal, tap its card on the phone, and the
window restores and comes forward. Covered by Q-22a's logging if it does not.

Files: `QuipMac/Services/WindowManager.swift` (`focusWindow`).

### Q-24 — wand: an option that UNSELECTS simulators

Owner request, 2026-09-18: on the Mac app, the magic wand's toggle options
should include one that unselects simulators.

Design note worth settling before writing code: `WandTargetKinds` today governs
both *what the wand enables* and *what sorts first* — a coupling that has
already needed untangling twice (`af86695` derived the sort tier from the
configured kinds; `c149959` stopped `.mostActive` presenting an alphabetical
list as a ranking). "Unselect simulators" is an **action**, not a kind filter,
so bolting another bit onto `WandTargetKinds` would overload that field a third
time. It likely belongs in the `WandOrder` rotation, or as a separate action
next to the wand.

Acceptance:
- Reachable from the wand on the Mac sidebar without opening Settings.
- Turns every simulator window OFF, leaves every other window's enabled state
  untouched.
- Idempotent — firing it twice leaves the same state.
- A desk with no simulators does not offer a dead option (same rule the display
  chips follow on a single-display Mac).

Files: `QuipMac/Models/WandSort.swift` (`WandOrder`, `WandTargetKinds`,
`WandWindowKind`), `QuipMac/Views/SettingsView.swift:891`,
`QuipMac/Tests/WandSortTests.swift`.

### Q-27 — duplicate prompts: reported, NOT reproduced, two latent paths found

Owner report 2026-09-19 (dictated): *"make sure prompts aren't duplicate so
prompts when you sync"*, confirmed as **sync creates duplicate prompts**.

**Measured, and the reported path is clean.** Nothing here reproduces:

- VibeCut catalog `~/Projects/vibecut/shared/prompts.json`: 54 prompts, 34
  inheritable, **0 slug collisions**, **0 entries sharing name + body**. No
  packs present in `~/Library/Application Support/VibeCut/packs`.
- On-disk library `~/Library/Application Support/Quip/prompts`: 41 `.txt` =
  **exactly 34 `vibecut__*`** (one per inheritable prompt) + 6 user prompts +
  `README.txt`. Every title unique; no title shared between a `vibecut__` file
  and a user file. So `replaceVibeCutSet` is not leaving orphans behind.
- Phone: `WebSocketClient` does `promptLibrary = msg.prompts` — a wholesale
  replace, so a re-broadcast cannot accumulate.

So either the duplicates came from a state already cleaned up, or from a path
below, or from something not yet looked at. **Get a screenshot of the actual
duplicate pair before implementing anything.**

**Latent path 1 — the mapper dedupes ids, never content.**
`VibeCutPromptMapper.map` slugs the name, then `uniqueID` suffixes collisions
`-2`, `-3`. Two VibeCut prompts with the SAME name and the SAME body therefore
become two entries that are identical in every visible way and differ only by an
id suffix. Not present in today's catalog, so this is a latent trap rather than
the live defect — but it is the one that would look exactly like "sync
duplicated my prompts".

**Latent path 2 — pack import never overwrites, by design.**
`applyImportedPack` calls `SharedPromptPack.uniquePromptID(desired:existing:)`
for every prompt, so importing the same `.quippack` twice creates a suffixed
copy of every prompt in it. Reproducible on demand. Correct as a
never-clobber-the-user rule, but there is no "this pack is already installed"
check and no way to replace rather than add.

Decide per path: dedupe on (label, body) at map time, and/or offer
replace-vs-add on a pack import whose ids already exist.

### Q-25 — hardware acceptance for the 2026-09-16 grid work

**Blocked on the phone**, unreachable since 2026-09-13. Nothing from that
session has run on hardware; every user-visible claim is test-verified only.

1. Launch with no Labs flag set: no 26pt chip row above the grid, and every
   window the Mac broadcasts has a card — including one minimized while
   watching.
2. With the ultrawide attached, a window on the left third of the desk occupies
   the left third of the phone canvas, and cards are no longer stretched
   vertically. **If the true-aspect band reads as too short to use, say so** —
   one line in `hostScreenRect` brings the 1.45 back, and the arrange modes are
   the intended answer instead.

### Q-26 — `MainiOSView.body` is at the type-checker's budget

One iOS run on 2026-09-16 failed with "the compiler is unable to type-check this
expression in reasonable time", pointing at a trivial `DispatchQueue.main.async`
line inside `body`; the same tree compiled on the next run. Bisected to no
single edit — it is the body's size. It will refuse again, and next time it may
not be in a session that can afford to bisect it. Break `body` into subviews.

Files: `QuipiOS/QuipApp.swift` (`MainiOSView.body`).

---

## Session log — 2026-09-16 (window filter row made opt-in; canvas aspect fixed)

**Shipped on `eb-branch`. NOT installed — no paired device was reachable
(`devicectl list devices` reported every device `unavailable`). NOT pushed.**

- `f50a7a4` — `fix(grid)`: stop calling a minimized window "Other Desktops".
- `1c2edf2` — `fix(grid)`: make the filter row opt-in and stop the canvas
  distorting the desk.

### Reported

"The screens and displays don't work and are not reliable — toggle this and
make it a setting to turn on." Owner picked, from a menu: the whole row is
noise, and the all-displays canvas is wrong.

### What was actually broken

Three things, two of them measured on this machine rather than argued.

**1. The desktop split was not a desktop split.** The Mac derived
"This Desktop" / "Other Desktops" from the set difference between the full
CoreGraphics window list and the one taken with `optionOnScreenOnly`, on the
theory that that option is Space-scoped. It is not — it means "currently
composited". Probe on a live single-Space desk: **76 layer-0 windows, 10 on
screen, 66 declared to be on other desktops.** A second probe minimized a
Finder window and watched it flip on-screen → off-screen → on-screen with no
Space change at all. Since the phone defaults to the first bucket, minimizing
a tracked terminal deleted its card from the grid and the row blamed another
desktop. Naming the real Space needs `CGSCopySpacesForWindows` (private API),
so the buckets now claim only what they measure: **On Screen** / **Hidden**,
reset chip **All Windows**. Wire ids are unchanged.

**2. The canvas lied about the desk by 45%.** `hostScreenRect` multiplied the
height by 1.45 in the letterboxed branch "so the thumbnail isn't a narrow
strip". Every card is a normalized frame multiplied by that rect, so the fudge
drew every window 45% taller than the window it stands for. A portrait phone
takes that branch on any desk wider than the canvas — and this desk is a single
**3440×1440 ultrawide, aspect 2.39**, the worst case. True aspect in both
branches now, covered by tests rather than by eye.

**3. The display chips cannot appear on this desk at all.** `NSScreen.screens`
reports one display, and `displayChipGroup` renders nothing below two. Half of
what "screens and displays" names has never been visible here. No code change —
recorded so the next session does not go hunting for a bug in it.

### The setting

`LabsFlags.windowFilters` → Settings → Quip Labs → **Window filters**, off by
default. It gates the whole row and both axes. The gate is read once and routed
through `effectiveSpaceID` / `pinnedDisplayID`, so the row, the grid and the
canvas cannot disagree about whether filtering is on. The per-backend monitor
pick is left in `UserDefaults` untouched, so turning the row back on restores
the pinned monitor rather than resetting it.

### Verified

| Claim | Evidence |
|---|---|
| `optionOnScreenOnly` is not a Space test | **Measured twice.** 66 of 76 layer-0 windows misfiled; a Finder minimize/restore flips the flag with no Space change. |
| Bucket labels no longer claim a desktop | **Test-verified**, both the `split` path and the `desktops(inSnapshot:)` path that actually feeds the broadcast. |
| Canvas keeps the desk's aspect | **Test-verified**, 4 cases: ultrawide letterbox, pillarbox, a 16:10 desk on a portrait canvas, and the nonsense-aspect fallback. |
| Full gate | **Green.** harness 62 checks, QuipMac 865 tests, QuipiOS 811 tests (806 before this session). |
| Anything on hardware | **NOT verified.** No device was reachable; nothing has run on the phone or been installed to the Mac. |

### Open threads

1. **Nothing is installed — blocked on the phone, not on the build.** The device
   build is verified: `xcodebuild -scheme QuipiOS -destination
   'generic/platform=iOS' build` → **BUILD SUCCEEDED**, `QuipWatch.app` embedded,
   `TeamIdentifier=D2PM6R797Q`. `devicectl device install app` fails with
   `CoreDeviceError 1011 … unable to locate a device matching the requested
   device identifier`; `tunnelState: unavailable`, last connection 2026-09-13.
   Cable or same-network-and-unlocked, then install and force-quit from the app
   switcher (`devicectl install` replaces the bundle but does not kill the
   running process).

   Unblocked on the way: `xcodebuild -downloadPlatform watchOS` installed
   watchOS 26.5 (23T570, 3.96 GB). The scheme had been refusing to build **at
   all** — device destinations included, not just tests — for want of the
   simulator runtime. `tools/check.sh` now runs the real scheme with the
   `QuipWatch` target and is green (harness 62, QuipMac 865, QuipiOS 811); the
   watch-free `project.nowatch.yml` fallback is no longer on the path.

   The Mac half (bucket labels) still needs a QuipMac rebuild, and that costs the
   Screen Recording + Accessibility TCC grants — worth deferring, since the
   labels are only visible with the Labs flag on, which is off by default.
2. **Confirm the row is gone on the phone.** Acceptance: launch the app with no
   Labs flag set and confirm no 26pt chip row above the grid and that every
   window the Mac broadcasts has a card, including a minimized one.
3. **Confirm the canvas matches the desk.** Acceptance: with the ultrawide
   attached, check that a window occupying the left third of the desk occupies
   the left third of the phone canvas, and that cards are no longer stretched
   vertically. If the resulting band reads as too short to use, the arrange
   modes are the intended answer — but say so, because reverting one line in
   `hostScreenRect` brings the 1.45 back.
4. **`body` is near the type-checker's budget.** One run of the iOS suite
   mid-session failed with "the compiler is unable to type-check this expression
   in reasonable time" pointing at a trivial line inside `MainiOSView.body`, and
   the same tree compiled on the next run. Not chased. `MainiOSView.body` is the
   thing to break up when it next refuses.
5. **Display chips are still untested anywhere.** They need a second monitor.
   The span composition (`DisplayGeometry.spanFrame`) has unit tests but has
   never been seen on hardware.

---

## Session log — 2026-09-11 (iTerm2 unmapping fixed; injection logging added)

**Shipped on `eb-branch`, installed, hardware-confirmed. Not pushed.**

- `00d2f1e` — `fix(iterm2)`: a failed AppleScript no longer unmaps every window.
- `9a4ac75` — `feat(diagnostics)`: failed injections now write `injection.log`.
- `b9dbeec` — `fix(tts)`: a stale session map no longer reports itself as a
  permissions problem. Found by following this session's own lead — open
  thread 5 below was written as a suspicion and closed in the same session.

### The bug: one timed-out AppleEvent unmapped nine windows

Reported as a red toast on the phone: `Text send failed: iTerm2 session not yet
mapped for window com.googlecode.iterm2.808`.

It was neither a Spaces regression nor a lost TCC grant, and both were ruled out
by measurement rather than argument: iTerm2's `id of w` equals the CGWindowID for
all nine windows (808 included) with bounds identical to the pixel, so the
matcher and the Automation grant were both healthy.

The defect was one collapsed return value. `fetchIterm2SessionIds()` handed back
a bare `[Iterm2SessionInfo]`, so **"the AppleScript failed" and "iTerm2 has no
windows" were the same value** — `AppleScriptRunner.Output.failed` was computed
and then discarded. `applyIterm2SessionIds` opens by clearing every mapping
before re-matching, so a single failed fetch unmapped all nine at once, and every
send failed until some later fetch happened to succeed.

`ensureITermSessionResolved` — written specifically to heal this — made it worse,
because it calls the same fetch. A failed heal did the wiping, then ran
`perform(refreshed)` on a still-nil window. That is the call that fired the toast.

Corroborating evidence in `kokoro.log`: windows 246, 247 and 808 all read empty
**within the same second** (15:03:25Z). One failure burst, not three faults.

Fix: `Iterm2SessionFetch { ok([Iterm2SessionInfo]), failed }` plus
`applyIterm2SessionFetch`, which drops a `.failed` pass and keeps the last good
mapping. `.ok([])` still clears, so a quit iTerm2 cannot pin a dead session id.
**All ten call sites had the bug**; all ten migrated.

The generalisable lesson, worth carrying past this bug: *a function that returns
a collection cannot report failure.* Every `guard … else { return [] }` over an
I/O boundary is this bug waiting for a caller that treats empty as authoritative.
`applyIterm2SessionIds` was exactly that caller.

### Injection had no log at all

Chasing the above surfaced a second gap. `KeystrokeInjector`'s only record of a
failure was `print`, which reaches neither `~/Library/Logs/Quip/` nor the unified
log — verified: `log show --predicate 'process == "Quip"'` returns **zero lines**
for a Quip launched from Finder. So every "not yet mapped" and every TCC denial
went on the floor, and "did the keystrokes land?" was answerable only by looking
at the user's screen.

`injection.log` now takes one line per FAILED injection:

```
DROPPED op=sendText window=com.googlecode.iterm2.808 app=iTerm2 kind=sessionNotFound msg="…"
```

`kind` renders the existing `InjectionError` as a closed vocabulary
(`sessionNotFound | tccDenied | windowClosed | unknown | unclassified`) so a
stale session id (self-heals) greps apart from a TCC denial (needs a human).
Successes stay out — `latency.log` already has them with timing. Six sites wired:
the five iTerm2 session guards plus `executeAppleScript`, where TCC denials and
AppleEvent timeouts surface. Three guards that returned an unclassified result
now carry `kind: .sessionNotFound`, which they always were — so the self-heal
path can finally see them.

### Verified

| Claim | Evidence |
|---|---|
| Desktop chips render with real counts | **Owner-confirmed on hardware** — This Desktop 10 / Other Desktops 2 / All Desktops 12. Closes half of 2026-09-10 open thread 1. |
| The unmapping fix works end to end | **Confirmed on hardware.** `send_text` to window 808 at 17:17:25Z landed with no toast and no `injection.log` entry. |
| `Iterm2SessionFetch` semantics | **Test-verified, proven non-vacuous.** Reverting the guard fails with `nil is not equal to Optional("UUID-808")` — the reported symptom exactly. |
| `injection.log` line format | **Test-verified.** 6 cases via a pure static builder, including that a quote or newline in an AppleScript error is escaped rather than forging a second log line. |
| Full gate | **Green.** harness 62 checks, QuipMac 808 tests, QuipiOS 800 tests. |
| Phone authenticates over LAN | **Observed at last.** `client live: <lan-ip>:54980 (auth=pin)` at 16:33:08Z. The 2026-09-10 handoff had this as never-seen. |
| `injection.log` actually writes | **NOT verified.** The format is unit-tested; the append path has never run, because nothing has failed since install. It is created on first failure. |

### Open threads

1. **Walk the chip interactions past the row.** Still the oldest open item. The
   row renders with correct counts; untested are tapping "Other Desktops" to
   filter, tapping a card on another desktop to switch Space and raise it
   (`activate(options: [.activateAllWindows])` + AX raise), and returning via
   "All Desktops".
2. **`injection.log`'s write path is unexercised.** First real failure proves it.
   If it matters sooner, force one by sending to a window id that no longer
   exists.
3. **Dual-path flap still shows up.** A `CLOSE_WAIT` sat beside the live LAN
   socket at 16:33 and collapsed on its own. Related to
   `project_dual_path_reap_deadlock`; not chased.
4. **Nothing pushed.** Both commits are local on `eb-branch`.
5. ~~**`TTS DROPPED — window content read empty`**~~ — **closed, `b9dbeec`.** The
   suspicion was right. `readContent` separates a failed AppleScript (nil) from
   an empty buffer (""), and `waitForStableContent` collapsed both with `?? ""`,
   so an unmapped window, a genuinely failed read, and a quiet terminal all
   produced the same "suspect a revoked Automation/Accessibility grant" line.
   `ContentSettleOutcome { stable, noSessionId, unreadable, empty }` splits them,
   and `.noSessionId` now says outright that it is not a permissions problem.
   The 2026-08-11 history of this message is therefore **not** evidence of a
   long-standing TCC fault — much of it was probably the unmapping bug all along.

6. **The write path of `injection.log` is still unexercised** after three
   installs — nothing has failed since. Same caveat as thread 2.


**Scrub history:** 2026-05-05 — collapsed verbose ✅ Done bodies to status line + commit hash. Original context lives in git log + code; the entries here track *what shipped* not *how*. Wishlist / In Progress / Blocked items kept full. Tabled §55 (Universal Clipboard already covers it) and §52 (no iPad).

---

## Session log — 2026-08-18 (§58 Iterations 1, 2, 4 shipped; Mac installed; a flap found by testing, then fixed)

### Shipped

| Commit | What |
| --- | --- |
| `316f483` | §58 Iteration 2 closed. The acks/pending-UI/metadata work had already landed piecemeal; the last gap was client-side id validation. The Mac's filename sanitizer moved to `Shared/PromptID.swift` (two-peer contract, like `NumberedPromptDetector`) and the editor now previews the real filename, refuses ids that sanitize to nothing, warns on a sanitized collision, and sends the sanitized id. |
| `cf0f1b3` | §58 Iteration 1. One order source (`WindowManager.customOrder` via `setOrder`/`swapOrder`) instead of three; Arrange builds rects from the selected display converted into AX top-left space; failures raise an alert instead of doing nothing; sidebar numbers are arrange slots, not row positions. |
| `f42ae84` | §58 Iteration 4 minus the resize decision: spawn-path quoting (the sidebar interpolated an NSOpenPanel path straight into `do script "cd \(dir)"` — unquoted and unescaped), 11 icon-only Mac controls labelled, iOS prompt rows given the button trait plus a named "Paste and send" action, prompt-ack timeouts + sanitization documented in `docs/protocol.md`. |
| `198b43c` | Drag-to-resize made real. The toggle had shipped for months with nothing behind it — `customFrames` was passed in, never written, never read by Arrange. Eight handles per tile, `LayoutResize` for the arithmetic, Arrange and the preview reading one computed property, presets clearing hand-dragged rects, "Reset sizes" escape hatch. |

### The generalisable one: two views, two lists, one lie

Iteration 1's order bug and Iteration 4's resize toggle are the same failure. In
both, the UI rendered from one data structure and the action read from another,
so the picture and the behaviour could disagree indefinitely without anything
erroring. The preview drag wrote `customOrder`; the sidebar drag wrote
`windowOrder`; Arrange computed frames in its own switch statement while the
preview computed them in a different one. Nothing crashes when two sources
diverge — it just quietly stops meaning anything.

Worth looking for elsewhere: any place a SwiftUI view takes a `@Binding` it
writes but nothing reads, or where two call sites compute "the same" derived
value independently.

### Mac install (2026-08-18 11:30 PDT)

`/Applications/Quip.app` rebuilt from `198b43c` — Developer ID
(`D2PM6R797Q`), hardened runtime, `codesign --verify --deep --strict` valid on
the installed bundle, fresh pid 88438 (verified `STARTED`, not the trapped-SIGTERM
no-op), `nm` confirms `LayoutResize` + `PromptID` symbols are present.

Trap re-confirmed: the Release build failed first with ~30 `cannot find X in
scope` errors because the committed `pbxproj` is stale — the pre-commit gate
restores it under the zero-pbxproj protocol, so `xcodegen generate` is mandatory
before any build, not just after adding files.

APNs orphaned by the reinstall exactly as predicted — `push.log` now logs
`waiting_for_input skipped — APNs not configured in Settings → Notifications`.
The `.p8` needs re-entering.

### Found by testing, not by reading: state flaps ~26×/min

Running the Q-16 smoke surfaced something unrelated and more interesting.
`push.log` carries 73 `neutral↔waiting_for_input` transitions in 2m50s for a
single busy iTerm window (other windows: 2–7 in the same period).

Cause is a single `cpuIdleThreshold = 5.0` with no hysteresis: an agent doing
work oscillates across it, and the existing 2-poll debounce (0.5s at a 0.25s
interval) is nowhere near long enough to absorb that. Pushes are protected by a
separate 30s per-(window, device) debounce in `PushNotificationService`, so this
is not notification spam — it is phone-grid badge flicker plus one layout
broadcast per transition. Filed as Q-20 with the fix shape (separate enter/exit
thresholds + a minimum dwell).

**Fixed the same day** in `TerminalStateDebounce`. The key observation is that
the two directions were never symmetric and should never have shared a number:

- Raising `waitingForInput` is the expensive mistake — it badges the phone grid
  and can fire a push claiming an agent is asking the user something when it is
  not. That direction now needs **6 agreeing polls (1.5s)** of sustained quiet.
- Clearing it is cheap to get wrong and expensive to get slow (a stale "answer
  me" badge), so it stays at the original **2 polls (0.5s)**.

That asymmetry is why this did not need the latency trade it looked like it
needed. A genuine prompt idles indefinitely, so it still lands — about a second
later than before, against a human reaction time measured in seconds. A working
agent essentially never idles 1.5s straight inside a turn, so the flap stops.
The regression oracle is `test_alternatingPollsNeverTransition`: it replays the
measured shape (two quiet polls, two busy, 200 times) and asserts **zero**
transitions, where the old flat threshold produced one roughly every other poll.

Also tightened: the pending run is now dropped on `untrackWindow`,
`stopMonitoring`, `trackWindow`, and both STT state writes, so a half-accumulated
candidate can never survive a lifecycle event and complete a transition it did
not earn.

Confirmed on hardware 2026-08-19 (Q-20a) — and it did **not** clear the bar:
44 transitions in 180s for one window, ~14.7/min against a ~26/min baseline and
a single-digit target. The debounce is a real ~1.8x improvement and stays, but
it was answering the wrong question. See below.

## Session log — 2026-08-19 (Q-20a failed, Q-21 shipped and confirmed)

### The flap was never a timing problem

`TerminalStateDetector.swift:515` decides the state with `totalCPU <
cpuThreshold` over the AI child processes alone. An agent blocked on an LLM
stream or an MCP call burns ~0% CPU, so by that measure it is *identical* to a
prompt waiting on a human. Q-20 made the required quiet run longer, which can
only delay the same wrong answer. The log said so plainly once it was read the
right way: every raise cleared again after 1-5s, and a real prompt idles
indefinitely — so none of those 22 cycles were prompts at all.

### The obvious fix is a trap

"Read the pane and look for the prompt" does not work. **Claude Code draws its
`❯` input box while it is working too** — verified against live panes, the box
is present in both states. Status-line glyphs do not separate them either: a
working pane shows `✶ Crystallizing… (40s · ↓ 1.4k tokens)`, a finished one
`✻ Cooked for 23m 34s`, both a glyph plus an elapsed time. The design was
approved on the input-cue rule and had to be changed mid-build once the live
captures falsified it.

What separates them is **movement**. A working agent redraws a live counter
every frame; an idle one is frozen — the same idle pane read three times a
second apart came back byte-identical. So the raise, and only the raise, now
captures the pane twice 400ms apart and proceeds only if nothing moved. This
needs no per-CLI dialect knowledge, which matters: the status verbs are
randomized per turn and every CLI draws its own chrome, so a matcher would have
started rotting immediately.

Shipped in `7611d32` as three pieces, split so the logic is testable without
spawning `osascript` against a live terminal — which is exactly the shape of
test that missed the original flap:

- `Shared/PaneStability.swift` — pure text compare; strips ANSI so a colour
  repaint is not movement, and refuses to answer on an empty capture rather
  than calling two failed reads "identical"
- `QuipMac/Services/PromptRaiseGate.swift` — pure decision: stable raises,
  moving drops, unreadable **fails open**, and staleness outranks all three
- detector wiring — resolves the reader on main (window metadata is MainActor),
  runs the reads on `pollQueue` (they fork `osascript`), applies back on main
  behind the Q-16b generation guard

Unreadable panes fail open deliberately. A missing Automation grant that
silently stopped the badge would look exactly like a fixed flap, so it raises on
CPU alone as before and logs `prompt-gate skipped` into `push.log` next to the
transitions it failed to gate.

### Q-21a — confirmed, same protocol

| window | Q-20 only | with gate |
| --- | --- | --- |
| `iterm2.114` | 44 | 1 |
| `iterm2.118` | 39 | 3 |
| `iterm2.116` | 24 | 0 |
| `iterm2.115` | 24 | 0 |
| `iterm2.113` | 2 | 6 |
| **raises, all windows** | **67** | **10** |

Zero `prompt-gate skipped` lines in the window, so every raise was actually
gated — none of the improvement came from the fail-open path, which is the
reading that would have made these numbers meaningless. The two
`com.apple.Terminal` windows that raised once and stayed raised are correct: no
agent process, so they take the early return at `:511` and genuinely are waiting
on a human.

Still owed: confirming on hardware that a real prompt badges the phone within
~2s. The unit oracle covers it; the grid does not yet.

### Owed regardless — APNs is still dark

`push.log` logged `waiting_for_input skipped — APNs not configured` throughout
this session, including after the key was re-entered. Quip was reinstalled twice
more afterwards for the Q-21 build, and every stable-resign reinstall re-triggers
the keychain-orphan pattern, so the key needs re-importing through Settings →
Notifications rather than just re-typing.

### Smokes still not run

- **Q-16 (poll guards): NOT verified.** The window opened for the test never
  entered a tracked state, and three AppleScript `close` variants against it
  returned success while leaving it open (iTerm window id 2962 is still on the
  desktop — worth closing by hand). Nothing about the guard was exercised;
  do not read the clean log as a pass.
- **Q-18a multi-display: unrunnable here.** This machine reports one display, so
  the half of Iteration 1 that matters most cannot be tested without a second
  monitor attached.
- **Q-19b (resize) and Q-17a (prompt CRUD)** need hands on the UI.

---

## Session log — 2026-08-17 (multi-select "still broken" = stale binary; probe socket leak; LAN routing)

### Shipped
- **Latency swap actually works** (`58dd75e`) — the engine was gated behind a
  default-off key nobody ever wrote, and its comparison mixed measurement kinds. Both
  fixed; the phone moved to LAN on hardware at `21:57:02Z`. Full write-up below.
- **Pre-handshake reaper** (`1dbd64b`) — `PreHandshakeReapPolicy` closes any accepted
  connection that has not completed the WebSocket upgrade within 10s. The listener
  previously waited forever, so every phone latency probe (TCP-only, one per alternate
  URL per minute, closed as soon as TCP is up) pinned a Mac socket in `CLOSE_WAIT` —
  measured still open four minutes after the peer's FIN. Worse, ~60s later the peer's
  own FIN_WAIT_2 timer RST'd the abandoned socket, the Mac's connection object was
  still alive to receive it, and websocket.log printed `[WARN] broke during handshake
  — the client never got connected: POSIX 54`. 43 of those in one day, all describing
  a LAN path that was healthy. Deadline is pinned by test between the ~60s RST window
  and a real handshake (milliseconds). Mac suite 685 green; verified live against the
  phone's own probe (`reaping … within 10s` at INFO, zero WARNs since).
- **Mac app brought current** — `/Applications/Quip.app` was the **Jun 20** build.

### The one that mattered — no code was broken

The reported symptom was multiple-choice answers failing three ways at once: tap does
nothing, "Prompt changed — not sent", multi-select never submits. Every fix for all
three had already shipped to `eb-branch`; none of it was running. The installed binary
predated the entire interactive-checkbox path (`7654f6c`, Jul 1 — so the Mac typed
`"1, 3"` as text into an Ink widget that ignores typed text), the Terminal.app space
key (`bf050c7`), the untoggle + submit-review fix (`2c57768`), and two `fingerprint()`
rule changes (`22e4f01`, `18b2ec0`) that break the phone↔Mac two-peer contract against
a current phone — a mismatch that yields "Prompt changed — not sent" on *every* prompt.

Diagnostic worth keeping: three symptoms spanning unrelated code paths point at one
stale binary, not three live bugs. `stat -f "%Sm" /Applications/Quip.app` against the
feature's commit date costs five seconds and would have opened this session instead of
closing it. Verify the installed binary actually carries the feature with
`nm -a …/Contents/MacOS/Quip | grep -ci multiselect` (68 after, 0 before) — `strings`
does not work on Swift symbols, and `ditto` leaves the `.app` directory mtime stale so
check `Contents/MacOS/Quip` instead.

**Live-verified end to end:** phone tapped two options on a real Claude Code checkbox
widget → `audit.log` recorded `select_multi:1,2` at `20:40:45Z` → the picks came back
correct. First successful phone-driven multi-select on this machine; the three attempts
earlier the same morning (`15:41`–`15:42`) hit the old binary and died silently.

### Already shipped, contrary to the backlog
- **Persist connections across reinstall** — done (`f75dcef`). `PreferencesSnapshot`
  carries `pairedBackendsJSON`, `recentConnectionsJSON`, `activeBackendID`; restore goes
  through merge hooks (never clobbers live rows) and is mirrored to
  `NSUbiquitousKeyValueStore`, so it survives a reinstall even with no Mac reachable.
- **Bonjour in Tailscale mode** — done (`8dbfa93`, TXT-fold). The Mac advertises LAN
  Bonjour in all modes now.
- **Dual-path row flap** — not reproducing. All 20 authenticated connects on 2026-08-17
  came over Tailscale, never two at once; `urlsByRefreshingLocal` + `ingestLocalURLs`
  are in place. What looked like a flap in websocket.log was the probe artifact above.

### Answered, then fixed — the phone was never going to use LAN
The open question above ("why has the phone authenticated over Tailscale on all 20
connects, never LAN?") had two independent answers, and both had to be fixed
(`58dd75e`).

1. **The swap engine was dark for everybody.** `evaluateSwap` gates on
   `latencyAutoSwapEnabled`, and `UserDefaults.bool(forKey:)` returns false for a key
   nobody ever wrote. It shipped "off until hardware-verified", which in practice meant
   off forever — the verification required the engine to run. Unset now means on
   (`BackendConnectionManager.autoSwapEnabled`); an explicit choice either way still
   wins, and the Settings row reads through the same helper so the toggle cannot
   disagree with the engine.
2. **Turning it on would have decided wrongly.** `LatencyProbeService` skipped the URL
   it was connected to, so that URL's bucket held only live samples — a full WebSocket
   round trip — while every candidate's bucket held only TCP-connect times. A handshake
   is cheaper than an application round trip by construction, so *any* candidate scored
   far better than the URL in use, including a slower one. The `candidateRatio` guards
   sampling noise; nothing guarded the unit mismatch. Now every URL is probed (the
   connected one included, force-added since a hot-swap can briefly hide it from the
   provider's view) and `URLSwapPolicy` scores probe samples only. Live samples stay in
   the buffer for Diagnostics; they no longer vote.

**Verified live on hardware.** Phone connected Tailscale-first as designed at
`21:54:49Z`; both URLs probed in the same second each cycle (the signature of the fix —
previously only the LAN line appeared); third probe round completed ~`21:56:5x`; swap
landed at **`21:57:02Z`**, inside the window the thresholds predict. `netstat` confirmed
the live socket as `<lan-ip>.8765 ← <lan-ip>` — LAN to LAN, relay out of the
path. QuipiOS suite: 756 tests, 0 failures.

### Verified end to end this session
| Change | Evidence |
| --- | --- |
| Phone-driven multi-select | `audit.log` `select_multi:1,2` at `20:40:45Z` → correct picks returned |
| Pre-handshake reaper | `reaping … within 10s` at INFO; zero `broke during handshake` since; no leaked sockets |
| LAN routing | `client live: <lan-ip>` at `21:57:02Z`, first LAN auth on record |

---

## Session log — 2026-07-13 (error-handling sweep + crash fix + duplicate-instance fix)

### Shipped
- **AppleScript serialization** (`f32a625`) — `AppleScriptRunner` funnels all 9 NSAppleScript
  call sites through one serial queue, plus an in-flight gate on the 2s window poll.
  NSAppleScript shares a process-wide parser; concurrent compiles were segfaulting in
  `TASLexer::EndUse()`. Honest caveat: the segfault never reproduced under 260 forced
  concurrent compiles, so this is principled, not a reproduce-then-fix cycle.
- **Error-handling sweep** (spec `2026-07-13-error-handling-design.md`, plan
  `2026-07-13-error-handling.md`, audit `2026-07-13-swallowed-errors-audit.md`) —
  `QuipLog` facility, `ConnectionOutcome` (benign latency probes no longer log as
  `Connection FAILED`), phone-side `InFlightAction` deadline contract so no action spins
  forever, `LogTransitionPolicy` + keyed `LogTransitionGate` for cadence.
  **525 sites audited (Mac 212 + iOS 313): 71 real swallows, 53 fixed, ~16 still open.**
- **Single-instance guard** (`a684524`) — see below.

### Root cause worth remembering: "two Quips" was two LAUNCHERS, not two installs
The login item opens the bundle through LaunchServices; `CrashRecoveryAgent`'s LaunchAgent
exec's `Contents/MacOS/Quip` **directly** with `RunAtLoad=true`. LaunchServices dedupes app
launches — a direct exec of the Mach-O bypasses that check entirely. At login: two
instances, two menu-bar icons, two servers racing for 8765.
Fixed by an exclusive `flock` on `~/Library/Application Support/Quip/instance.lock`, taken
before the server binds. `flock` over an `NSRunningApplication` scan because both instances
start milliseconds apart (check-then-claim is a race both can win) and because the kernel
drops the lock on crash — the exact moment CrashRecoveryAgent relaunches us. Loser exits 0
so `KeepAlive.SuccessfulExit=false` does not relaunch it in a loop.

### OPEN — acceptance test still unverified on hardware (FIVE sessions running)
Terminal.app smart-answer multi-select (`bf050c7`). Flow: Terminal.app → Claude Code
checkbox prompt → select 2+ options on the phone → Submit, while tailing
`~/Library/Logs/Quip/websocket.log`. **Blocked:** the iPhone is unreachable to `devicectl`
(no USB; on Tailscale but not the Mac's LAN, and devicectl pairs over Bonjour only, so the
Tailscale IP does not work). Needs a cable or same-Wi-Fi + unlock. iOS build is ready.

### OPEN — deferred, with reasons
- **~16 remaining swallowed errors** — listed with risk notes in
  `docs/superpowers/plans/2026-07-13-swallowed-errors-audit.md`.
- ~~**`pasteImage` has no Terminal.app fallback**~~ **FIXED 2026-08-03.** Codex
  under Terminal.app took the clipboard-bytes route, which only `pasteImage`
  serves and `pasteImage` only drives iTerm2 — so the upload failed after the
  photo had already been saved, and the phone showed an error. Measured on
  codex-cli 0.146.0: given a bare absolute path, Codex opens the file itself
  ("Viewed Image └ …" then described the picture), so Terminal.app now takes the
  same typed-path route every other CLI uses. iTerm2 + Codex still pastes bytes.
- ~~**Image paste puts only `public.tiff` on the clipboard**~~ **FIXED 2026-08-03.**
  `writeImagePayload` now offers TIFF + PNG + the file URL as ONE pasteboard
  item. TIFF stays the primary representation (it is what the proven iTerm2 +
  Codex paste consumes), so this only widens what a target can accept. NOTE: the
  live paste itself is still unverified from a dev shell — System Events
  keystrokes need an Accessibility grant the shell does not have, so only Quip
  can exercise it. Covered by unit tests against a private pasteboard.
- ~~**`APNsJWTTests` hangs the whole Mac suite**~~ **RESOLVED — re-measured
  2026-08-03.** The tests already inject the PEM (`keyPEM:`) and no longer reach
  `APNsKeyStore.get()`, so the Keychain prompt never fires: the class runs
  unskipped in 0.018s (7 tests), and the full suite is 669 tests in 24s with no
  `-skip-testing`. Drop that flag if any script still passes it. The one live
  hazard left is the *default argument* `keyPEM: Data? = APNsKeyStore.get()` —
  it is evaluated per call site, so a future test that omits the parameter puts
  the Keychain read back inside the test host. Called out at the initializer.
- **Final whole-branch review** across this session's 28 commits was never run.

---

## VibeCut prompt inherit (SHIPPED 2026-07-03, branch ralph/vibecut-prompt-inherit)

One-way inherit of VibeCut's prompt catalog (`~/Projects/vibecut/shared/prompts.json`)
into Quip's Prompts page, via a manual Sync button. US-001..US-006 all green.
- Pure Shared mapper (`VibeCutPromptMapper`): real-text filter (type text|nil +
  non-empty body + mode!=send), preamble stripped, `vibecut__<slug>` ids, `vibecut`
  tag, deterministic collision suffixes.
- Mac engine: `VibeCutPromptReader` (+ `vibecutRepoPath` override) + least-flap
  `PromptLibrary.replaceVibeCutSet` (delete-only-`vibecut__`, one broadcast) +
  `handleSyncVibeCut` (`sync_vibecut` / `sync_vibecut_ack`).
- iOS: Sync button in `PromptLibrarySheet`, `VibeCut` badge, per-prompt hide
  (`hiddenPromptIDsJSON`, `PromptHideState`) filtered at `sortedPromptsByMRU()`.
- Contract: `docs/vibecut-prompt-inherit.md`. **NOT hardware-verified** — needs a
  Mac rebuild (touches QuipMac) + live phone sync.
- ~~Possible v2: Settings UI for `vibecutRepoPath`~~ SHIPPED 2026-08-14 (`7f28b61`,
  `8470340`): Mac Settings → Prompts VibeCut section (repo probe + Change… +
  Sync Now via shared `VibeCutSyncService` + persisted last-sync counts), header
  yours/inherited split, purple badge + prefix-free slugs on inherited rows,
  sync trigger + outcome logged to websocket.log. Installed + Mac-verified
  2026-08-14; live PHONE sync against the new build still unverified. Comps:
  claude.ai/code/artifact/ae6ff381-5fef-4235-bc1a-ee6987075e57.
  Open question: two syncs on 2026-08-14 (12:38:53, 12:43:44 local) fired with
  zero WS clients and no button press, during synthetic AppleScript keystrokes
  racing window restoration; unreproducible ×4 afterward. If websocket.log ever
  shows `sync started (trigger=…)` nobody asked for, that line names the caller.
- Two-way sync still out of scope.

## Wishlist — Alternate app icons (user-selectable in Settings)  [2026-06-20, requested]

User ask: "add a couple new icons and in settings make the icon change in preferences, up to the user — creative icons that keep the [brand] integrity intact."

iOS **alternate app icons**, user-picked in QuipiOS Settings:
- 2-3 on-brand variants — keep the waveform/Quip identity (color/treatment variants, NOT new marks).
- Settings → Appearance: an icon-picker grid calling `UIApplication.shared.setAlternateIconName(_:)`.
- Info.plist `CFBundleIcons.CFBundleAlternateIcons` — on iOS, alt icons are top-level bundle PNGs (NOT asset-catalog); the primary icon stays in the catalog.
- Each alt needs 120px (@2x) + 180px (@3x) minimum.
- Honor the compact-UI rule (fits existing Settings style; no bloat).
- Blocker = icon ART. I can scaffold the picker + Info.plist + simple recolor variants; polished art needs a design pass. **/prd candidate.**

---

## Session log — 2026-06-23 (drag-reorder fixes + multi-select answers)

Shipped on eb-branch (unpushed):
- `389957b` drag-reorder review follow-ups — selection cycle follows the visual
  `displayWindows` order; legacy free-position overrides cleared on load; reorder
  math extracted to pure statics + 11 tests.
- `0e8db47` **phone-grid drag never engaged** — the card's `.gesture(DragGesture)`
  lost to `WindowRectangle`'s inner `.onTapGesture`+`.contextMenu` (descendant
  gestures win over ancestor). Fix: `.highPriorityGesture`. See
  [[project_windowrectangle_gesture_priority]].
- `73ce783` **multi-select answers for Claude `[ ]` checkbox menus** (§18.2) —
  detector tolerates body-lines-between-options + accepts checkbox runs +
  `isMultiSelect`; iOS `MultiSelectAnswerBar` accumulates picks → one
  `select_multi:1,3` submit; Mac toggles each digit + one Return. Both peers
  rebuilt + installed (Mac Release Developer-ID, TCC survived; iOS to device).
  See [[project_smart_answer_multiselect_gap]].

### RESOLVED 2026-08-03 — the keystroke assumption was wrong, and now it is measured
- The old note here guessed that Claude's TUI toggles a checkbox on the option's
  number key. It does not. Probed live against Claude Code v2.1.220: **space**
  toggles, **Return on an option row toggles that row too** (the footer says
  "Enter to select"), and committing means walking onto an unnumbered `Submit`
  row and then confirming a review step. The checked box is `[✔]` (U+2714). See
  the 2026-08-03 section at the end of this file and
  [[project_agent_cli_prompt_dialects]]. Fixed in `2c57768`; the live captures
  are regression fixtures in `tools/main.swift`.
- Still owed: the **phone→Mac leg**. Tap 2+ options in a Claude multi-select from
  the phone and Submit; the terminal must list every pick under "Review your
  answers" and land on `⏺ User answered Claude's questions`. The Mac-side
  choreography is verified by direct injection; only the WebSocket hop between
  them is untested, and it needs a paired phone (the Mac requires a PIN, so it
  cannot be driven from a script here).

## Session log — 2026-06-15 (prompt-save crash + connection triage)

HEAD `997a196` (local, unpushed). User reported "Erroring" (screenshot: "Connect to the Mac before
saving prompts") + "PTT and mobile quip not working with grok and codex".

### Root cause: the Mac app was DEAD, not a CLI bug
- **Prompt-save crashed the whole Mac app** (2026-06-14 18:14): `PromptLibrary.put` →
  `String.write(to:atomically:)` → swift-foundation `writeToFileAux` → **SIGTRAP** (runtime trap, not a
  thrown error → put's do/catch couldn't catch it → whole app died → every phone WS connection dropped).
  Prompts dir already had 26 files, so it was the atomic temp+rename machinery trapping, NOT a missing dir.
- A dead Mac = phone can't connect = PTT/save/everything fails. Grok/Codex were just what was being tested;
  **routing is proven working** (latency.log: grok presses `success=1` via pasteText at 17:09 on the
  317530f build).

### Shipped (`997a196`)
- `PromptLibrary.put` writes via ObjC `FileManager.createFile(atPath:contents:)` (Bool, never
  throws/traps) instead of swift-foundation atomic write. `ensureDirExists()` added defensively.
- `PromptPutDirectoryTests` regression (put into missing dir → creates + writes, no crash). Test + build green.
- Mac rebuilt + reinstalled (stable recipe, seal valid, running). Exact swift-foundation trap trigger not
  pinned (single occurrence); createFile sidesteps the trapping path entirely.

### ⚠️ Open — WebSocket connection instability (pre-existing, NOT from this work)
websocket.log: 5486 resets vs 1743 ready. Pattern:
- **WiFi** (<lan-ip>) reaches ready→authenticated and holds 3+ min when phone is foreground (carried
  the 17:09 grok presses). Works.
- **Tailscale** (<phone-tailscale-ip>) opens a fresh connection every ~60s that goes `preparing` → **never
  `ready`** → reset. Redundant path failing to handshake — wasted churn, not the carrier.
- Since 17:10 the phone held no connection (backgrounded/locked/off-wifi). Immediate remedy: foreground +
  reconnect/relaunch the phone app on the same wifi (per check-socket-first).
- **Follow-ups to investigate:** (1) why the Tailscale path never completes the WS handshake (only
  `preparing`); (2) hypothesis — `pasteText` blocks the Mac main thread ~2.5s/press; 3 grok presses ≈ 7.5s
  could trip the phone's 25s stall watchdog → reset (would feel "grok/codex-specific").

---

## Session log — 2026-06-13 (PTT into Grok/Codex panes — fix + telemetry)

HEAD `5151384` (committed, **not pushed** — eb-branch). Both apps installed (Mac via stable recipe, seal
valid; iOS to iPhone 17 Pro Max). Reported symptom: voice push-to-talk "doesn't recognize" Grok/Codex —
transcript lands nowhere, no log explains why, unresolved for months.

### Root cause (evidence-backed)
- **Stale-cache routing on the PTT path.** `send_text` (PTT) read the periodic poll's `windowCLIKind`
  cache. A stale `.shell`/`.claude` read routed voice down the `sendText` PTY-write path, which Codex's/
  Grok's composer silently drops (documented in TerminalStateDetector header, lines 26-29). `image_upload`
  was hardened with just-in-time `refreshCLIKind()` in `1286251`; `send_text` never was.
- **No decision telemetry.** Classification logged its verdict (`cli=shell`) but never its inputs (the
  process list), so a misclassification left zero trace — the months-long "why".
- **Codex-hardcoded readiness badge.** `PTTReadiness.classify()` (`8b22b10`) returned `.ready` only for
  `.codex`; the Grok routing commit (`420272e`) added the `.grok` hint but missed the gate, so Grok panes
  read "Selected window isn't Codex".

### Shipped (`5151384`)
- `send_text` now calls `refreshCLIKind()` (JIT re-classify + TTY-based PID re-resolve), mirroring
  image_upload. `cached_cli=` added to the latency line.
- New `classify.log` (`LogPaths.classifyPath`): one line per on-demand classification — `chosen` kind,
  prior `cached` kind, resolved PID, and the raw `comm` list the classifier matched. Confirmed writing live.
- `PTTReadiness.classify()` generalized to Codex **or** Grok; labels CLI-neutral ("Ready for voice").
- `PTTReadinessTests` (7 cases incl. Grok regression). iOS tests pass; Mac builds.

### ✅ Acceptance test PASSED on hardware (2026-06-14)
latency.log shows 5/5 Grok+Codex PTT presses `success=1` via `pasteText` (00:37–06:30):
`cli=grok cached_cli=grok`, `cli=codex cached_cli=codex`. Symptom fixed.
**Caveat:** every sample had `cli == cached_cli` — the stale-cache *divergence* (`cached=shell chosen=grok`)
was never captured, so "stale cache was THE months-long cause" stays consistent-but-unproven; the presses
likely would have succeeded off cache too. The fix is correct hardening regardless.

### Follow-up shipped (`317530f`) — latency regression I introduced, then fixed
Unconditional `refreshCLIKind()` (`ps -ax`) on every send_text regressed common Claude PTT
~75ms→~350ms total (snappy→ok). Gated the re-classify to `cachedCliKind == .shell` only (the documented
stale case); positive caches (codex/grok/claude/cursor) are trusted since classifyCLI matches agents
before the node/claude fallback. Restores snappy on positive-cache presses. Accepted gap: codex/grok
launched into a `.claude`-cached pane within one poll gap routes sendText for that one press
(empirically unobserved; latency `cached_cli` + classify.log will surface it). **Needs a quick re-press
check on the `317530f` build to confirm Claude PTT is back to <250ms.**

### Install-recipe gotcha (saved to memory)
`ditto` doesn't prune. Debug→Release install left orphan `__preview.dylib` + `Quip.debug.dylib` in
`/Applications/Quip.app/Contents/MacOS/` → broken seal (`codesign --verify` = "sealed resource invalid").
Fix is surgical `rm -f` of the two orphans + re-verify, never `rm -rf` the bundle (resets TCC).

---

## Session log — 2026-05-24 (Quip Labs beta features — §0 + §7.4 shipped)

HEAD `9003bcd`. Four-feature Labs effort, built by **extension** (no parallel systems).
Design: `specs/2026-05-24-quip-labs-beta-features-design.md`. Plan: `~/.claude/plans/polished-wondering-garden.md`.
Full handoff: `handoffs/2026-05-24-labs-beta-features-handoff.md`. Tests: QuipMac 346 / QuipiOS 367 green.

### Shipped (`9003bcd`)
- **§0 Quip Labs** — opt-in Settings → Quip Labs section; `LabsFlags` registry; all flags default off
  (`labs.cursorAgent`, `labs.oneTapAnswer`, `labs.promptPackSharing`).
- **§7.4 Cursor agent** — `CLIKind.cursor` + `SpawnAgent.cursor`; Mac classifies `cursor-agent`
  (below codex, above node→claude) + routes/spawns it; Cursor in the iOS agent picker gated by
  `labs.cursorAgent`. ⚠️ Cursor not installed on dev box — process name + routing are assumptions,
  verify on a device with Cursor (currently routed like Claude / sendText).

### Shipped (cont. 2026-05-25)
- **§3.2 One-tap answers** — DONE (`acf1b60`, `84c9d85`, `ab200ca`, `d113537`, `e36dab1`).
  Detector moved to Shared + fingerprint/yes-no; Mac sends dynamic push categories
  (`waiting.yn/.12/.123/.1234`) with `quip_options`+`quip_prompt_fingerprint`; iOS registers the
  category set, unifies answers onto `select_N`/`press_y`/`press_n` and echoes the fingerprint;
  Mac re-validates (`answerStillValid`) and drops stale answers with "Prompt changed — not sent";
  Labs-gated prominent in-app buttons (`labs.oneTapAnswer`). Tests: Mac 371 / iOS 383.

- **§6.1 Prompt/hot-button packs** — DONE (`997ded0` metadata+front-matter, `436c9cb` SharedPromptPack
  model, `da89497` uniquePromptID/remint, `33694f8` export/import UI). Share prompts/buttons as `.quippack`;
  import via "Open in Quip" → preview → apply (non-colliding prompt ids, reminted button UUIDs). All
  Labs-gated (`labs.promptPackSharing`).

### All four Labs features SHIPPED — remaining is on-device validation only
- One Mac rebuild + reinstall (re-grant Accessibility + Screen Recording), then verify on a device:
  Cursor spawn/classify (Cursor not yet installed), one-tap answers incl. stale→"Prompt changed",
  pack export→import. Optional: Mac version bump 1.5.2→1.5.4.

### Notes for next session
- Projects are xcodegen-globbed → new/moved files need only `xcodegen generate` (no pbxproj surgery).
- iOS tests require watchOS 26.5 runtime (installed). Dedicated QA sim recreated 2026-05-24:
  `Quip QA — iPhone 17 Pro Max` UDID `3B2ACF04-1B0A-4842-827C-5B1699B8D4F8` (iOS 26.4).
  Final on-device verify needs one Mac rebuild (re-grant TCC).

---

## Session log — 2026-05-07 cont-3 (QA mode v1.5 — live content + focus mode + a11y)

HEAD `4f2c8c8` (pushed pending). Eleven-task plan from `docs/superpowers/plans/2026-05-07-qa-mode-v1.5.md` driven via subagent-driven-development. 354/354 iOS tests passing, 335/335 Mac tests passing.

### v1.5 scope shipped (16 commits this round)

- **Live per-pane content**: per-windowId state maps (`terminalContent{Text,Screenshot,URLs}ById`) replace the single-window state slots in QA panes. Both pair halves refresh simultaneously on the existing screenshot cadence. Bug fix `4964df5` plumbed `onRefresh` so the periodic timer chain still fires; `4102841` purges both slots on QA exit / `qa_pair_lost`.
- **Focus mode**: cycle arrows, follow-frontmost auto-pin, spawn / arrange / photo / prompts buttons all gated `&& !isQAModeActive` in `MainiOSView`. PTT mic, keyboard, Send still visible. `cycleWindow(direction:)` early-returns in QA. Final-review fix added the same guard to `volumeHandler.onSelectionChanged` so volume-button cycling honors QA mode.
- **Accessibility labels**: `WindowRectangle` now exposes `accessibilityLabel("Window: \(app) — \(folder ?? name)")` + `accessibilityHint(...)` so VoiceOver and `ios-simulator-skill`'s `screen_mapper.py` can address grid tiles by meaning.
- **Position-swap chip**: `arrow.left.arrow.right` button in the header chip swaps which window renders left vs right. Persisted per-backend via `BackendSession.swapKey(forBackendId:)` → `UserDefaults("qaPair.swapped.\(backendId)")`. `init` re-seeds `@State` from defaults so the choice survives view recycling.
- **Divider drag UX (cont-3 user-feedback iteration, `3ecde3f`)**: 4pt visible line + 3×24pt low-opacity grip pill + 44pt invisible hit zone via `.contextShape(Rectangle().inset(by: -20))`. `.highPriorityGesture` on the divider so its `DragGesture(minimumDistance: 1)` wins over the parent HStack `swipeFlipGesture` (was eating slow drags). Double-tap divider snaps to 50/50.
- **Final review fixes (`4f2c8c8`)**: sticky content writes (no flicker on transient `screencapture` failure), volume-cycle gated in QA, header separator changed from `arrow.left.arrow.right` to `circle.fill` so it stops looking like the swap button.

### Bugs caught by review (all fixed)

1. `applyContent` was clearing the screenshot/urls slots on nil/empty input while legacy single-state was sticky → QA panes flickered for one tick on transient capture fails. Fixed with sticky semantics + `testApplyContentIsStickyOnNilScreenshotAndEmptyURLs`.
2. `volumeHandler.onSelectionChanged` not gated on QA mode → volume buttons could change selection out from under the pair, second pane went stale. Fixed with same `manager.active.qaPair != nil` early-return as `cycleWindow`.
3. Header chip used `arrow.left.arrow.right` for both static separator AND swap button → visually ambiguous. Static separator changed to a small filled dot.

### Skipped / future work

- **Task 11 — full single-state cleanup**: `BackendSession.swift` and `BackendConnectionManager.swift` still hold legacy `terminalContentText/Screenshot/URLs/WindowId` for the phone-prefs-backup mechanism. Removing them without migrating the prefs backup would break sync. Documented as v1.6+ work.
- **Sim writability** (KeystrokeInjector): out of scope per use case (agent drives the Sim, not the human).
- **Browser-on-localhost target type**: separate spec, ships as v2.
- **Multi-pair management**: single pair per backend stays the limit.
- **Refresh-rate boost**: only if v1.5 field testing shows lag.

### Smoke pass (driven this session)

| Step | Status | Notes |
|------|--------|-------|
| Sim tile in grid + long-press → "Pair for QA" → picker → side-by-side | ✅ | Carried over from cont-2 fixes |
| **Live content in BOTH panes** | ✅ | Headline v1.5 deliverable confirmed on physical iPhone |
| Position-swap chip swaps left↔right + persists | ✅ | User confirmed |
| Focus mode hides cycle/spawn/arrange/photo/prompts | ✅ | User confirmed |
| Divider drag with grip pill + 44pt hit zone | ✅ | User-driven UX iteration mid-session |
| Double-tap divider → 50/50 snap | ✅ | New escape hatch |
| All 354 iOS tests passing | ✅ | +1 sticky-write test added in final-review pass |
| All 335 Mac tests passing | ✅ | No Mac-side changes this round |

---

## Session log — 2026-05-07 (QA mode v1 — paired Simulator + terminal layout)

19 commits on `eb-branch`. Started after `b4a9090`. Spec at `docs/superpowers/specs/2026-05-07-qa-mode-design.md`. Plan at `docs/superpowers/plans/2026-05-07-qa-mode.md`.

| Section | Status | Commit | Hardware-tested |
|---------|--------|--------|-----------------|
| Tasks 1–8: Shared protocol + entire Mac side (set/clear/lost messages, WindowState.targetKind, ManagedWindow.isTarget+targetKind, windowsForBroadcast(qaPair:), per-connection storage, message handlers, per-client filter, snapshot validator, Mac unit tests) | ✅ | through `d672f343` | n/a (Mac unit tests pass — 333/333) |
| iOS deployment-target fix — `onScrollGeometryChange` gated on iOS 18 (pre-existing break from `02f6457`) | ✅ | `e342b178` | n/a (build fix) |
| Tasks 9–16: phone side (QAPair model + tests, WebSocketClient send/recv, BackendSession persistence + reconnect replay, picker sheet, WindowAction.pairForQA + context menu row, QAPairLayoutView, RemoteLayoutView branch, QuipApp wiring) | ✅ | through `11c7bbd4` | install + 16-step smoke pass DEFERRED to user (Task 17) |
| Task 18: throttled broadcast_filter log line | ✅ | `bea56c7` | n/a (Mac code) |
| Task 19: CLAUDE.md QA mode docs | ✅ | `a2e8777` | n/a (docs) |
| Task 20: final acceptance — all tests passing (333 Mac + 349 iOS = 682) | ✅ tests pass; manual smoke deferred | tests verified | DEFERRED |

### v1 scope shipped

- Pair source: target (Simulator only in v1) + terminal. Never two terminals or two targets.
- Phone-side picker sheet, long-press → "Pair for QA" entry, header chip with re-pair + exit, side-by-side 50/50 with draggable divider (clamps 0.30–0.70, snaps to [0.30, 0.50, 0.70]), horizontal swipe-to-flip selection.
- Mac per-connection broadcast filter (only the 2 paired windows ride out for that connection); tunnel broadcasters always get unfiltered.
- Snapshot-tick validator with 5s grace for off-screen; immediate `qa_pair_lost` for closed windows.
- Pair persistence per-backend via `UserDefaults` keyed `"qaPair.<backendID>"`; `dividerRatio` per-backend in `@AppStorage`.
- Sim is read-only (TextField + Send disabled when target selected; "Read-only — switch to terminal to type" hint).
- Reason constants on `QAPairLostMessage.Reason` (windowClosed / windowOffscreen / connectionReset).
- Toast on `qa_pair_lost`: `<App name> closed. Exited QA mode.` (3s auto-dismiss, mirrors existing `errorToast` path).
- Per-tick throttled `broadcast_filter` log to `~/Library/Logs/Quip/qa-mode.log` (5s OR count-change).

### Outstanding (DEFERRED to user)

- **Task 17 — manual hardware smoke pass**: Mac install via stable-signing recipe (`reference_quip_install_recipe.md`), iPhone install via `devicectl` to UDID for "iPhone 17 Pro Max", then run the 16-step flow documented in `docs/superpowers/plans/2026-05-07-qa-mode.md` Task 17. Required to validate visual layout, gesture feel, end-to-end pair lifecycle, and toast behavior in real conditions.
- **Task 20 — final acceptance**: re-run Task 17 smoke after any user-found polish iterations.

### v2 hooks (deferred — design accommodates)

- **Browser-on-localhost target**: `WindowState.targetKind` is a string for forward compat. Add `"browser_localhost"` value + a Mac-side `BrowserURLExtractor` (parallel to `TerminalURLExtractor`) that AX-scrapes Safari/Chrome/Arc URLs and returns true when matching `localhost|127\.0\.0\.1|:\d+`. No protocol changes needed.
- **Sim text injection**: extend `KeystrokeInjector` with a non-terminal paste path (focus Sim via `NSRunningApplication.activate`, then `NSPasteboard.general` + simulated `⌘V`). Toggle Sim from read-only to writable when this lands.
- **Named/saved multi-pair management**: not asked for in v1; would require Mac-side pair store + UI for pair selector. v1 has single active pair per backend.
- **Refresh-rate boost on the pair**: bandwidth is freed up by the filter, so the pair's screenshots could push at higher fps. Currently keeps existing snapshot cadence.
- **Backend cycle while in QA**: spec called for a header-chip chevron menu to switch backends without leaving QA. v1 expects the user to tap ✕ to exit QA, switch backends via existing chrome, and re-enter QA on the new backend. Header chip already has the affordance space for a chevron when v1.5 lands.
- **Push-to-text** as primary input affordance (vs PTT). v1 keeps PTT prominent + Enter prominent + manual chevron-down minimize. Future iteration when push-to-text UX is designed.

### Notes / minor follow-ups

- `RemoteLayoutView.swift` was extended with a QA-mode branch (Task 15) but the iOS app actually renders the grid inline in `MainiOSView.body` — not via `RemoteLayoutView`. The Task 15 changes are dead code. Either wire `RemoteLayoutView` into the iOS app (cleanup), or remove the QA branching from `RemoteLayoutView` and document it as the inline-only path.
- `BackendSession.qaPair` UserDefaults entries under the synthetic legacy backend ID get orphaned when `onDeviceIdentity` rekeys to the real UUID. Harmless (key namespaced, never collides), but a future cleanup could add `UserDefaults.standard.removeObject(forKey: "qaPair.\(oldID)")` in the rebuild path.
- Phone-side `WindowState.isTerminal` matches by exact lowercased app name (`"iterm2"` / `"terminal"`). Adding a new terminal emulator on the Mac requires updating this set or QA-mode pairing will silently exclude it. Documented at `QuipiOS/Models/WindowState+QAMode.swift`.

## Session log — 2026-05-07 cont (QA mode v1 — Task 17 smoke pass partial)

Continuation of QA mode v1 session. 2 fix commits + smoke drive on QA sim's Quip iOS instance.

| Section | Status | Commit | Hardware-tested |
|---------|--------|--------|-----------------|
| Discoverability fix — `windowsForBroadcast` includes visible targets in mirror=off path | ✅ | `8e8da66` | n/a (Mac unit tests pass, smoke confirmed) |
| Wire fix — `Pair for QA` row added to `WindowRectangle.contextMenu` (the actual long-press menu); Task 13 had only added it to `ContextMenuView` (alternate sheet) | ✅ | `2bbec18` | yes (sim smoke) |
| Mac install (rebuild + stable-sign + ditto) at HEAD `2bbec18`+`8e8da66` | ✅ | n/a | yes |
| iOS install (physical iPhone 17 Pro Max + QA sim) | ✅ | n/a | yes (sim) / install-only (physical) |
| Smoke: Sim tile in grid → long-press → "Pair for QA" appears | ✅ | n/a | yes (sim) |
| Smoke: picker sheet → tap iTerm → side-by-side renders | ✅ | n/a | yes (sim) |
| Smoke: divider drag with 0.30/0.50/0.70 snaps | ✅ | n/a | yes (sim) |
| Smoke: tap-pane to select + horizontal swipe-flip selection | ✅ | n/a | yes (sim) |
| Smoke: Sim selected = Send disabled + read-only hint visible | ✅ | n/a | yes (sim) |
| Smoke: type+send → text reaches iTerm2 | ⚠️ unverified | n/a | not driven |
| Smoke: chevron-down keyboard min | ⚠️ unverified | n/a | not driven |
| Smoke: xmark exit returns to grid | ⚠️ unverified | n/a | not driven |
| Smoke: `qa_pair_lost` window_closed reason | ⚠️ unverified | n/a | sim-shutdown closed the WS connection itself; pair cleaned by connection-close hook, NOT by validator |
| Smoke: reconnect-replay (force-quit phone, relaunch → pair restored) | ⚠️ unverified | n/a | not driven |
| Smoke: Mac restart → phone receives `qa_pair_lost` | ⚠️ unverified | n/a | not driven |

### Bugs found + fixed during smoke

1. **Sim windows never broadcast in default mode.** `windowsForBroadcast(mirrorDesktop: false)` only included `isEnabled` windows. Sim windows are non-terminal, non-enabled by default → never appeared in the grid → user couldn't long-press to enter QA. Fixed in `8e8da66`: targets ride along default broadcast when on-visible-screen, same as terminals in mirror=on path. Added 2 unit tests pinning the new visibility paths.
2. **"Pair for QA" row missing from long-press menu.** Task 13 added the row to `ContextMenuView` (alternate sheet-style overlay), not to `WindowRectangle.swift` `.contextMenu` modifier — the latter is what fires on long-press. Result: row never visible. Fixed in `2bbec18`: added Button gated on `isTarget || isTerminal` between Restart Claude and the destructive-divider section.

### New v2 asks surfaced this round

- **Live content in QA panes (highest priority).** v1 panes use `WindowRectangle` (colored tile + label). User's first reaction: "am I able to see the contents?" → no. To deliver: refactor `terminalContentView` (currently parameterized by `selectedWindowId` state) into a per-window-id view, render one in each pane, drive content updates for both paired windows even when one is "selected." Rough scope: per-pane `terminalContentText` / `terminalContentScreenshot` state, Mac-side push to send content for both pair halves, then `pane(window:)` swaps from `WindowRectangle` to that view. Side-of-screen-swap (currently swipe-flip is selection-flip only) is a nice-to-have on the same code path.
- **Long-press menu on grid tiles needs accessibility labels.** While trying to drive smoke via `ios-simulator-skill` scripts (`screen_mapper.py`, `navigator.py`), the grid tiles surfaced as zero accessibility elements — they're SwiftUI tap-gesture views without `accessibilityLabel`. Adding labels (e.g., "Window: nugget-expo iTerm2") would unlock end-to-end UI test automation and improves VoiceOver UX.
- **`qa_pair_lost` window_closed test path is hard to isolate** when the paired Sim is also hosting the phone-side test client. Future testability: a Mac-side debug command to drop a specific window from the snapshot without touching the connection (so the validator path is exercisable without WS churn).

### Outstanding for next session

- Drive remaining 6 smoke steps on physical iPhone (type/send/chevron/exit + 3 recovery cases).
- v2 work: live content streaming in panes, accessibility labels on grid tiles.

## Session log — 2026-05-06 (§B16 + log-spam burn-down)

6 commits, all pushed to `origin/eb-branch`. Started after `c6eb974`.

| Section | Status | Commit | Hardware-tested |
|---------|--------|--------|-----------------|
| §B16 Mac broadcast frontmost (NSWorkspace + 400ms AX poll + FrontmostChangedMessage + PreferencesSnapshot field) | ✅ | `b6ef907` | install only — needs phone follow-frontmost smoke |
| §B16 iOS receive + Auto pill + manual-tap pin | ✅ | `918cb5c` | install only — needs phone smoke |
| Continuation 3 handoff (recap + resume one-liner) | ✅ | `18cdf5b` | n/a (docs) |
| Mac log-spam fix (NWProtocolWebSocket opcode filter + Kokoro log-once) | ✅ | `3a3a7c7` | yes (Mac live verify, control-frame filter shipped, kokoro log-once shipped) |
| iOS prefs storm + select_window heal on reconnect | ✅ | `f471415` | yes (live monitor: 0 prefs_snapshot post-fix vs ~30/min before) |
| §B17 wishlist file (4-byte unknown trace) | ✅ | `80d5d3c` | n/a (docs) |

Tail finding: `type=unknown (4 bytes)` survived the opcode filter — the payload is a TEXT frame, not a control frame. Filed as §B17 for next-session trace.

## Session log — 2026-05-04 (autonomous burn-down)

20 commits on `eb-branch`. Started after `64a8376` (§44 iOS WS resilience).

| Section | Status | Commit | Hardware-tested |
|---------|--------|--------|-----------------|
| §45 Mac NWPath + stall watchdog | ✅ | `352be75` | yes (Mac) |
| PTT lifecycle fix (pauseMonitoring split + 100ms suppression) | ✅ | `efb49c7` | yes (iPhone) |
| PTT route-change hardware-only filter + telemetry | ✅ | `149bcf6` | yes (iPhone) |
| §46 iOS Connection diagnostics panel | ✅ | `6668893` | yes (iPhone) |
| §47 Image upload encoder | ✅ then reverted | `684956b` → `2097684` | yes (failed → fixed) |
| §48 Mac menubar last-event + tunnel state | ✅ | `45346ed` | yes (Mac) |
| §49 Diagnostics bundle (Mac share + iOS request) | ✅ | `d0a69bc` | yes (both) |
| §B1 Custom Buttons scroll-conflict fix | ✅ | `067c0a2` | yes (iPhone) |
| §53 v1 Apple Watch glance | ✅ | `a2c977b` | install only — needs Watch verify |
| §50 v1 QR pairing | ✅ | `a52ad4f` | install only — needs end-to-end pair |
| §57 v1 Mac prompt library + Stream Deck importer | ✅ | `ad4fb57` | yes (both) |
| §57 v2 iPhone prompt editor (create/edit/delete) | ✅ | `fcd2ba1` | install only — needs verify |
| §B3 Prompts as keyboard quick-buttons | ✅ | `2ec3ed9` | install only — needs verify |
| §B6 addMenu observation-chain leak + sheet picker rewrite | ✅ | `3dbc7da` + `5a00a36` | yes (iPhone) |
| §B7 Prompts as main-row button option | ✅ | `3dbc7da` | yes (iPhone) |
| §B5 Per-client visibility (Mac + iOS transport tag) | ✅ | `2cbeb21` | yes (iPhone) |
| §B8 Live captions regressed on remote Whisper path | ✅ | `4751272` | yes (iPhone) |
| §B9 Auto-pick first window on layout (PTT silent-fail fix) | ✅ | `6d47a51` | yes (iPhone) |
| §B10 Paired-backends dedupe on load + addPaired URL match | ✅ | `93cc9a8` | yes (iPhone) |
| §B11 SpeechService weak-ref drop fix + 4 tests | ✅ | `059f614` + `314b37d` | yes (iPhone) |
| §B12 Strip Whisper [BLANK_AUDIO] tokens + 8 tests | ✅ | `a6afdc5` | needs verify (Mac) |
| §B4 Prompts paste-wrong-window — closure-resolver fix | ✅ | `bc39aaf` | install only — needs verify |
| §A1 Auto-enable mainRow.prompts on first non-empty catalog | ✅ | `bc39aaf` | install only — needs verify |
| §A4 Searchable PromptsQuickPickerSheet | ✅ | `bc39aaf` | install only — needs verify |

---

## Session log — 2026-05-05 (continuation)

13 commits on `eb-branch` after `bc39aaf`. Mac CFBundleShortVersionString stepped 1.3.3 → 1.4.0 → 1.4.1 → 1.4.2 → 1.5.0 → 1.5.1.

| Section | Status | Commit | Hardware-tested |
|---------|--------|--------|-----------------|
| §B13 iOS PTT remote silent-bail when engine not armed | ✅ | `dc5e322` | yes (iPhone — captions + audio_chunks confirmed in Mac kokoro.log) |
| §22 Visible Mac-side perms surface (menubar warning + wake re-probe) | ✅ | `40af168` | install only (warning glyph triggers when a TCC grant is revoked) |
| §25 iTerm2 verb smoke tests (11 read-only verbs) | ✅ | `e6b3539` | green against current iTerm2 |
| §23 Spawn-race dedupe + vanish toast | ✅ | `2701983` | unit-tested via `SpawnedWindowPicker` (7 tests) |
| §27 Idempotent message IDs + Mac dedupe table v1 | ✅ | `e26a8f6` | 7 dedupe-table unit tests; manual not yet exercised |
| §15 Push notifs — all-windows toggle + batched body | ✅ | `c15d575` | install only — needs hardware verify (push lands w/ 🤖 copy + collapsed batch) |
| §15 follow-up — DevicePushPreferences decode tolerant of missing fields | ✅ | `6cdae55` | 4 regression tests; user confirmed pause-bug behavior on hardware |
| §15 v2 — UNNotificationCategory yes/no/1/2 actions on lock screen + Watch (path A) | ✅ | `26e04a3` | yes (Yes button verified at 19:07:42 + 19:08:56 audit.log press_y) |
| §15 v2 — Notifications settings sectioned + status footer + test-fire button | ✅ | `506c195` | yes (test fire round-trips to APNs; lock-screen banner renders) |
| §15 v2 — test-fire bypass selection gate + per-tap synthetic id | ✅ | `b46b45d` | yes (push.log `test_push fired synthetic id=…` confirms branch hit) |
| §49 follow-up — DiagnosticsBundle redacts IPv4s + hostname before share | ✅ | `2dfccc8` | 11 LogRedactor tests + 2 systemInfoText tests green; Tailscale + LAN + public IPv4 all masked, hostname → 8-char hash |
| §22 follow-up — MacPermissionsStore aggregation tests | ✅ | `2dfccc8` | 8 tests covering nil/all-granted/all-denied/single/pair/replace |
| §27 follow-up — dedupe wiring audit (no new handlers) | 📝 | `8fdbd66` | grep confirms all 7 side-effecting handlers (`send_text`/`quick_action` (covers `test_push`)/`duplicate_window`/`close_window`/`spawn_window`/`paste_prompt`/`attach_iterm_window`) still wrap `messageDedupe.checkAndRecord` post-`b46b45d`; no code change |
| §B14 iOS quick-button row seed on fresh install (built-ins + demo custom) | ✅ | `43dbbc5` | 7 new `QuickSlotStoreSeedTests` green; verified on `simctl erase`'d iPhone 17 — `customButtonsJSON` contains `/help` demo, `quickSlotsJSON` contains 11 slots including a `.custom` slot pointing at the demo def. iOS CFBundleShortVersionString bumped 1.4.0 → 1.5.2 |

**Test still owed by user:**
- §15 hardware verify: phone backgrounded → trigger `waiting_for_input` → push lands with `🤖 AI is waiting`. Trigger 2+ windows → batches to `🤖 N AIs waiting`. Toggle "Notify on All Windows" → non-selected window now pushes.
- §22: revoke Accessibility for Quip in System Settings → menubar icon flips to ⚠️ red triangle within 5s; "Permissions needed" section appears with click-to-open button.
- §15 v2 — "1" or "2" buttons confirmed visually but not yet seen in audit.log; "All Windows" toggle behavior; Watch tap (only iPhone-side `press_y` confirmed).
- Carryovers from 2026-05-04: §53 v1 Watch glance, §50 v1 QR pairing, §57 v2 prompt CRUD, §B3 keyboard pills.

**Resolved today:**
- Watch notifications gave "dismiss only" — picked path A (UNNotificationCategory inline actions). Yes / No / 1 / 2 buttons render on lock screen + Watch via iOS forwarding. Tap on wrist → iOS dispatches `quick_action press_y` / `press_n` or `send_text "1"` / `"2"`. §53 v2 (full Watch slash-button send-back) remains the bigger-lift v2 if interactivity past these four actions is needed.

---

**Maintenance rules:**

- Every item has **Title**, **Status**, **Context**, optionally **spec/plan** links.
- Status values: `Wishlist` (idea), `Planned` (spec + plan exist), `In Progress` (note branch), `Blocked` (depends on item or external decision), `Done` (note commit).
- Lives on `eb-branch`; pullable into `main` when desired.

---

## Active Wishlist

### 0. PTT reliability — C-scope timing fixes

**Status:** ✅ Done on `eb-branch` — 17 commits 2026-04-23 (`1b5cba2` → `4a89731`). Five iterations + three bonus fixes. Tests: 120 passing in `QuipiOSTests` (was 51).

**Spec:** `docs/superpowers/specs/2026-04-23-ptt-reliability-design.md`
**Plan:** `docs/superpowers/plans/2026-04-23-ptt-reliability.md`

---

### 0b. PTT recognizer swap (D-scope) — Mac Whisper local, v1 thinnest slice

**Status:** 🟡 Code landed on `eb-branch` (2026-04-24) — pending user acceptance on hardware.

**Spec:** `docs/superpowers/specs/2026-04-24-ptt-whisper-recognizer-design.md`
**Plan:** `docs/superpowers/plans/2026-04-24-ptt-whisper-recognizer.md`
**Commits (9):** `f1dec29` → `59cc271` → `c88fea4` → `bd34ec5` → `ddf82ca` → `52432db` → `c5da543` → `a216533` → `37619c6`

iPhone streams 100ms PCM frames over Bonjour WS. Mac runs WhisperKit 0.18.0 (`openai_whisper-base`, ~150MB). Auto-fallback to iPhone on-device SFSpeech if WS down or status != `.ready`.

**Pending acceptance tests (block shipped status):**
1. Happy path: WS up, 5-10s dictation with technical vocab — Whisper transcribes cleanly.
2. Fallback at start: kill Mac → PTT works via local SFSpeech.
3. Mid-session drop: PTT, `pkill -9 Quip` → toast within 3s, no ghost recording.
4. First-run model download: fresh install → SFSpeech until download finishes, then Whisper.

---

### 0c. PTT recognizer Settings picker + model-size selector (follow-up to §0b)

**Status:** Wishlist
**Depends on:** §0b acceptance passing

**Scope:**
- Settings UI — recognizer source picker (iPhone on-device / Mac Whisper / Mac Apple Speech).
- Model-size picker for Mac Whisper: tiny (~40MB) / base (~150MB, current) / small (~500MB) / medium (~1.5GB) / large (~3GB).
- Per-source diagnostics panel.
- Vocab editor — live-editable companion to bundled `dictation-vocab.txt`. Whisper `promptTokens`.

---

### 1. `/plan` shortcut button on iPhone

**Status:** ✅ Done (upstream) — `68fdb04`, `87f6e16`, `aa3ab2e`, `5fd0bf6` on `main`.

---

### 2. Add / close terminal tabs from iPhone

**Status:** ✅ Done — open via `SpawnWindowMessage` (§29 commits `5b35c71`+`24fee2d`+`2320170`); close via `CloseWindowMessage` (commits `44033ee`→`75c2b95`).

---

### 3. Landscape layout for `/plan` shortcut button

**Status:** ✅ Done — `/plan` already in landscape `TerminalContentOverlay` (upstream `5fd0bf6`); `/btw` added in `c3d8b78`.

---

### 4. Cross-platform parity for `/plan` button

**Status:** Wishlist
**Depends on:** #1
**Context:** QuipLinux and QuipAndroid lack the `/plan` button. Mirror to other clients — at least two follow-up commits (one per client).

---

### 5. `/plan` button v2 — optional auto-dictation

**Status:** Wishlist
**Depends on:** #1
**Context:** Original `/plan` ask included auto-starting voice dictation after button tap. Scrapped for v1; may revisit. Edge cases: cancel mid-way → does `/plan ` stay typed but uncommitted?

---

### 6. Real Claude Code plan mode via Shift+Tab cycling

**Status:** ✅ Done on `eb-branch` (2026-04-20). New `shift+tab` keystroke + `set_plan_mode` / `set_auto_accept_mode` / `set_normal_mode` quick actions reading `claudeModeDetector.windowModes[windowId]` for cycle math. iOS `planMode` + `shiftTab` QuickButton cases. 116 Mac tests pass.

---

### 7. Read Claude Code mode from terminal content stream

**Status:** ✅ Done on `eb-branch` (2026-04-20). New `ClaudeModeDetector` polls each tracked window every 2s for `plan mode on` / `auto-accept edits on`; exposes via optional `claudeMode: String?` on `WindowState`.

**Unlocks:** #6, #18, mode indicator on iPhone status area.

---

### 8. Number shortcut buttons (1 / 2 / 3) for multiple-choice answers

**Status:** ✅ Done (upstream) — shipped by jboert in `4e774e6` as part of settings drawer + configurable quick-buttons.

---

### 9. Window list organized/filtered by application, iTerm2 at top

**Status:** ✅ Partially done (upstream) — `23f1032`. Terminal windows herded to top; folder name in bold colored text.
**Still wishlist:** Explicit grouping by app (section headers on phone), per-app filtering.
**Related:** #16 (alternative arrangements).

---

### 10. Persist last session — remember which windows were open

**Status:** ✅ Done (upstream) — jboert's `9f1b531` ("Fix push-to-talk not submitting, and persist enabled windows across Mac restarts").

---

### 11. Window ID stability across QuipMac restarts

**Status:** ✅ Partially done — `30be68c` on `eb-branch`. iPhone auto-selects first window when its `selectedWindowId` is no longer in the list. Full stable-UUID-based identity still wishlist.
**Related:** #10, #20.

---

### 12. Silent failure diagnostics

**Status:** ✅ Done — `30be68c` on `eb-branch`. Added `ErrorMessage` to protocol; all 4 Mac handlers that drop messages broadcast back. Phone shows red capsule toast (3s auto-dismiss).

---

### 13. Multi-iTerm2-window keystroke targeting

**Status:** ✅ Done — `2ec1ed0` on `eb-branch`. iTerm2 session `unique id` (UUID) cached on `ManagedWindow.iterm2SessionId`; all three injection functions select by `unique id of s` with fallback to `current session of front window`. 40 Mac + 51 iOS tests pass.

**Spec:** `docs/superpowers/specs/2026-04-15-iterm2-session-id-targeting-design.md`

---

### 14. Gitignore generated Info.plist files

**Status:** ✅ Done — `6ca6f60` on `eb-branch`. Both `QuipMac/Info.plist` and `QuipiOS/Info.plist` now `.gitignore`'d; README note explains rule + asymmetry with `.xcodeproj`.

**Spec:** `docs/superpowers/specs/2026-04-15-gitignore-generated-info-plist-design.md`

---

### 15. Push notifications when Claude asks for input

**Status:** ✅ Done v1+v2 on `eb-branch` 2026-05-05. v1 (`c15d575`) added `notifyAllWindows: Bool` toggle, batched body (`🤖 AI is waiting` / `🤖 N AIs waiting`), shared `waiting-batch` collapseId. v1 follow-up (`6cdae55`) made `DevicePushPreferences` decode tolerant of missing fields. v2 (`26e04a3`) added UNNotificationCategory inline actions (Yes/No/1/2) on lock screen + Watch via iOS forwarding. Settings UX restructured into 5 sections + status footer + test-fire button (`506c195`); test-fire bypasses selection gate via per-tap synthetic id (`b46b45d`).

Mac CFBundleShortVersionString: 1.4.0 → 1.4.1 → 1.4.2 → 1.5.0 → 1.5.1.

---

### 16. Alternative window list arrangements (grid / compact / carousel)

**Status:** ✅ Done v1 — grid mode shipped 2026-05-06 (`93b5f23`). Arrange-button cycle: horizontal → vertical → grid → horizontal. Auto-chooser picks grid for 4+ windows. Compact + carousel modes deferred to future iterations; file as new entries if needed.

---

### 17. Keyboard-input `onSubmit` + `pressReturn: true` double-Return bug

**Status:** ✅ Not a bug — investigated 2026-04-15. SwiftUI's `onSubmit` consumes Return before text buffer; `sendTextInput()` trims newlines. Single `pressReturn: true` flag appends exactly one newline.

---

### 18. Context-aware 1/2/3 buttons — auto-appear only when Claude shows numbered prompt

**Status:** ✅ Done 2026-05-06 (commit shipping with this update). Pure detector `NumberedPromptDetector.detect(in:)` in `QuipiOS/Services/NumberedPromptDetector.swift` scans the last 30 lines of `terminalContentText`, looks for contiguous numbered-option lines (`. ` or `) ` separators), requires at least one `❯` (or ASCII `>`) cursor marker in the run to disambiguate real prompts from prose with numbered lists. Strips ANSI color codes before matching. Returns `[Int]?` of contiguous option numbers (typically `[1,2,3]` or `[1,2]`).

UI: when detector returns ≥2 options, a strip of small numbered chips renders inside `InlineTerminalContent` between the header and the URL tray. Tap fires `quick_action("select_<n>")` which the Mac handler maps to `sendText(digit, pressReturn: true)` — same shape as `press_y` / `press_n`. Hidden entirely when no prompt detected (compact-UI discipline preserved).

12 NumberedPromptDetectorTests cover positive paths (3-options, 2-options, marker on second line, ASCII `>` fallback, `)` separator), negative cases (prose without marker, empty, out-of-order numbers, single option, prompt past scan-window cutoff, ANSI sequences stripped before match), and helper coverage (parseNumberedLine pickup).

Deferred to follow-ups: option labels (currently shows "1 / 2 / 3" only, not "Yes / No / Cancel"), letter-marker prompts (a/b/c).

---

### 19. `/btw` shortcut button on iPhone

**Status:** ✅ Done — `c3d8b78` on `eb-branch`. Added `btw` case to `QuickButton` enum.

---

### 20. WebSocket heartbeat / dead-peer detection

**Status:** ✅ Partially done — `30be68c` on `eb-branch`. Client keepalive 30s→10s ping; failed pings trigger immediate reconnect with exponential backoff. Server already had TCP keepalives at 15s/5s/3-probe (~30s). Combined: dead connections surface within ~10-15s. Full bidirectional app-level heartbeat with server-initiated pings still wishlist.

---

### 21. Automated test suite — `MessageProtocol.swift` round-trip tests

**Status:** ✅ Done — 4 commits on `eb-branch` 2026-04-15: `a0f69a9`, `fca32f9`, `9f09851`, `97cff43`. Tests run on both platforms: `QuipiOSTests` (51) + new `QuipMacTests` (40). Shared at `Shared/Tests/MessageProtocolTests.swift`.

**Side-quest:** Two pre-existing latent test-target bugs (`GENERATE_INFOPLIST_FILE: YES` missing; `@testable import QuipiOS` should have been `import Quip` since `PRODUCT_NAME: Quip`). Both fixed in `a0f69a9`.

**Spec:** `docs/superpowers/specs/2026-04-15-protocol-round-trip-tests-design.md`

**Not yet done (follow-ups):** Handler-level tests with fake KeystrokeInjector + WindowManager; iPhone ViewModel tests for `sendAction`; cross-platform JSON key compat checks. File as own wishlist items if priority.

**Related:** #26.

---

### 22. Startup self-test for required macOS permissions

**Status:** ✅ Done v1 on `eb-branch` 2026-05-05. New `MacPermissionsStore` (@Observable @MainActor) — single source the menubar reads. `MenuBarExtra` icon flips from `waveform.circle.fill` to `exclamationmark.triangle.fill` when any TCC perm denied. New "Permissions needed" section + `NSWorkspace.didWakeNotification` re-probe so sleep/wake doesn't leave warning stale up to 5s.

Local Network deliberately skipped — macOS lacks a clean public probe (no Mac counterpart to iOS `NWParameters.requiresLocalNetworkPermission`). Stance: "if you can read this, Local Network is working."

Follow-up (`2dfccc8`): 8 unit tests on aggregation logic.

**Related:** #12, #20.

---

### 23. Race conditions in just-shipped duplicate/close feature

**Status:** ✅ Audited + fixed v1 on `eb-branch` 2026-05-05. **Race A** (3 rapid duplicates picking same window): fixed via pure `SpawnedWindowPicker.pick(...)` + `claimedSpawnedIds` accumulator. 7 unit tests including 3-rapid-spawn case. **Race C** (keystroke target vanished mid-async): added `ErrorMessage("Window closed mid-action")` broadcasts in `ensureITermSessionResolved`'s two silent-return paths. **Race B** (spawn-then-close-original): confirmed benign by code review.

---

### 24. Crash recovery for QuipMac via launchd LaunchAgent

**Status:** ✅ Done 2026-05-06 (commit shipping with this update). New `CrashRecoveryAgent` enum in `QuipMac/Services/` writes `~/Library/LaunchAgents/com.quip.QuipMac.crash-recovery.plist` and bootstraps via `launchctl bootstrap gui/$UID`. KeepAlive gated on `Crashed: true` + `SuccessfulExit: false` so Cmd+Q never triggers relaunch. ThrottleInterval=30 prevents tight crash loops. RunAtLoad=true also covers Mac-just-rebooted. ProcessType=Interactive lets the relaunched app draw windows + take focus.

Settings UI: new "Reliability" section in GeneralTab between Startup and Phone Display. Toggle wired to `crashRecoveryEnabled` AppStorage; flip → install/uninstall via custom Binding. Errors surface inline in red below the caption (revert toggle visually if launchctl refuses).

10 CrashRecoveryAgentTests cover: label stability, plist-URL location in user LaunchAgents, label/ProgramArguments/RunAtLoad/KeepAlive/ThrottleInterval/ProcessType plist content, XML round-trip, and unusual paths (spaces + version digits round-trip verbatim).

**Hardware verification needed:** rebuild Mac + reinstall + toggle on → verify plist exists at `~/Library/LaunchAgents/com.quip.QuipMac.crash-recovery.plist`; force-crash via `kill -SEGV $(pgrep -f Quip.app)` → verify launchd relaunches within ~30s; toggle off → plist removed; Cmd+Q → no relaunch. Path captured at toggle-time = `Bundle.main.executablePath`, so users running from DerivedData and toggling on get a stale plist on next rebuild — opt-in footgun, acceptable for v1.

**Related:** #20.

---

### 25. iTerm2-version smoke test against AppleScript verbs

**Status:** ✅ Done v1 on `eb-branch` 2026-05-05. New `QuipMacTests/ITermVerbSmokeTests` exercises 11 read-only verbs against live iTerm2, asserts return TYPE on each. Auto-skips when iTerm2 isn't running.

Discovery: iTerm2 returns `miniaturized` Booleans as `typeTrue`/`typeFalse` rather than `typeBoolean`; assertion accepts all three.

**Related:** #13.

---

### 26. Diagnostic-capture ("share state") gesture on iPhone

**Status:** ✅ Done 2026-05-06 (commit shipping with this update). Shake the phone → DiagnosticsSheet presents with a frozen iPhone-side snapshot: app version + build, connection flags (connected/connecting/authenticated), serverURL, lastError, paired count, active backend name, last 30 lifecycle events from `WebSocketClient.recentConnectionEvents`. Sheet has a Copy button (writes the full snapshot to UIPasteboard) and a Request Mac bundle button (fires existing `RequestDiagnosticsMessage`; gated on `client.isAuthenticated` so dropped requests don't silently fail).

Pure formatter `DiagnosticsSnapshotFormatter.format(_:now:)` with stable line order — users grep for tokens like `connected: true` / `lastError: <none>`, so additions APPEND new sections rather than reshuffle. Shake detection via `ShakeDetector` (UIViewControllerRepresentable that becomes first responder + handles `motionEnded`) mounted as a 0×0 background view on MainiOSView, in the responder chain without taking layout space.

8 DiagnosticsSnapshotFormatterTests cover: app-version line, all connection flags, lastError nil-sentinel + verbatim, paired count + active name, empty-events sentinel, events rendered in order, ISO8601 timestamp in header.

Deferred to follow-ups: device shake-to-share UI tweak (haptic on detection), include `lastConnectedAt` per-backend in the snapshot block (now that §J ships), inverse-direction (Mac shake → request iOS bundle).

---


### 27. Idempotent message IDs + Mac-side dedupe table

**Status:** ✅ Done v1 on `eb-branch` 2026-05-05 — `e26a8f6`. Lighter "ID + dedupe, no ack" path. `messageId: UUID?` on 7 side-effecting iPhone-originated messages. `MessageDedupeTable` (cap 100, TTL 30s, NSLock-guarded ring + dict index, pluggable clock). Mac handlers wrap each in `if messageDedupe.checkAndRecord(msg.messageId) { break }`. 7 unit tests including 8-thread concurrent insert.

**Deliberately NOT covered v1:** `image_upload` (already file-path idempotent), `put_prompt` / `delete_prompt` (FS-idempotent), `arrange_windows` (geometric), `audio_chunk` (per-frame stream — dedupe would BREAK upload), strict ack-required version (parked for retry-on-reconnect).

Mac CFBundleShortVersionString 1.3.3 → 1.4.0.

Follow-up audit (`8fdbd66`): all 7 wraps still cover post-`b46b45d`; no new side-effecting handlers added.

---

### 28. Larger / higher-contrast option for shortcut row buttons (esp. night mode)

**Status:** ✅ Partially done — contrast fix shipped on `eb-branch` 2026-04-15. Bumped shortcut row font 9pt→11pt (icons 11→13pt), weight `.medium`→`.semibold`, opacities up, padding 7×5→9×7. Settings-based size picker (Small/Medium/Large) still wishlist.

**Two distinct accessibility needs:** size (tap accuracy — fat fingers, gloves, one-handed) vs contrast (visibility — low light, aging eyes, sunglasses). Should ship as separate options. Open: scope (just 1/2/3 row, full shortcut row, or every iPhone button), Settings placement (row vs new Accessibility tab), Dynamic Type interop.

**Related:** #8, #18.

---

### 29. Launch iTerm2 window from iPhone — project directory picker

**Status:** ✅ Done — 3 commits on `eb-branch` 2026-04-15: `5b35c71`, `24fee2d`, `2320170`. Implemented as project-directory picker (simpler than original iTerm2-profile approach). Mac broadcasts subdirectories of configured project roots via `ProjectDirectoriesMessage`. iPhone "+" button (40pt, between chevrons and PTT) opens sheet. Tap → `SpawnWindowMessage` → Mac spawns iTerm in dir with configured spawn command, auto-enables, broadcasts updated layout, auto-selects on phone.

**Related:** #2.

---

### 30. Reliability & UX hardening pass (5-thread backlog)

**Status:** Half-eaten 2026-05-06 (continuation 7). Threads #1, #2, #4 shipped; #3 + #5 still wishlist.

**5 threads:**
1. **Diagnostic tooling / observability** — extend the loud-drop logging pattern. ✅ **Shipped 2026-05-06** (`5b2a6a8`): WatchSyncService + PromptLibrary + CloudflareTunnel + PushNotificationService + MessageDedupeTable now log enough context to spot the cause.
2. **Connection truth / status pill honesty** — surface *why* a disconnect happened. ✅ **Shipped 2026-05-06** (`9f382ef`): `DisconnectReason` enum (userInitiated / timedOut / stalled / authFailed / networkError / serverClosed / unknown). `lastDisconnectReason` set BEFORE clearing isConnected. `TopBarStatus.classify(reason:)` overload prefers structured signal over keyword-matching `lastError`. DiagnosticsSheet renders the typed tag.
3. **State invariants across app lifecycle** — audit `willResignActive` / `didEnterBackground` / `willEnterForeground` / `didBecomeActive` on iOS + Mac equivalents. Known offenders: `isPTTActive`, Live Activity handles, `PreferencesSyncService.suppressUntil`, force-quit-after-install. **Untouched.**
4. **Error-handling gaps** — `try?`, silent `if let { } else { return }`, empty `catch {}`, swallowing `guard`. ✅ **Shipped 2026-05-06** (`cc3bddc` + `6aca7d8`):
   - `WebSocketClient.decodeMessage` helper replaces 22 silent `try? decoder.decode(...)` sites in `handleMessage`. Failures now log `[WebSocketClient] decode FAILED type=<wire-tag> kind=<Swift.Type> bytes=<N> err=<...>`. Helper is `nonisolated static` + log-injected; 6 new tests assert the exact format.
   - Encode side: Mac `WebSocketServer.broadcast<T>` + Mac `WebSocketServer.send<T>` + iOS `WebSocketClient.send<T>` log `kind=<Swift.Type>` so a per-type encode regression is identifiable without backpressure-log spelunking.
   - **Remaining audit hits not yet converted:** `PinManifest` decode from disk in `WebSocketClient` (config layer, different blast radius). Most other `try?` in the repo are FileManager / Task.sleep / defer-close — legit silent. If a new swallow site shows up in production, mirror the helper pattern.
5. **Notification triage in-app** — surface recent push attempts + skip reasons in Mac Settings → Notifications (instead of `tail push.log`). **Untouched.**

**Tests added:** `DecodeMessageHelperTests` (6) — success path, malformed JSON, missing-key drift, type mismatch, empty payload, opaque-tag passthrough.

**When picking up:** §30 is now a meta tracker. If reliability work resumes, threads #3 (lifecycle) and #5 (in-app triage view) are the remaining open bets.

**Related:** `8517835` (push-service loud-drop seed), `843fb68` (volume KVO guard), `3431046` (keepalive-pong fix), `5b2a6a8` (#1 ship), `9f382ef` (#2 ship), `cc3bddc` + `6aca7d8` (#4 ship).

---

### 33. Mac perms feature — verify all sub-flows in production

**Status:** Partially verified (autonomous). Manual checklist below pending user.

**Pending user (state-change sub-flows + visual confirmation):**
- Revoke a perm in System Settings → phone strip flips red within 5s, gear-icon red dot, Dynamic Island shows triangle + count.
- Tap red row in iOS SettingsSheet → matching System Settings pane opens (test all three: Accessibility, Automation, Screen Recording).
- Tap Dynamic Island banner from Quip-backgrounded state → Quip launches via `quip://perms` deep link.
- Mac UI Settings → General → Permissions: Grant on a denied row → matching pane opens; flip green within 3s.
- Live Activities toggle in Quip iOS Settings: OFF kills any active perms LA + suppresses new ones; ON spawns one if degraded.

**Related:** commits `0f3a0be`, `90e8e1a`, `59cfb3a`. PR https://github.com/jboert/Quip/pull/6.

---

### 34. iPhone Quip never receives `mac_permissions` despite Mac broadcasting it

**Status:** ✅ Mitigated (root not nailed). 5s periodic re-broadcast (`QuipMacApp.swift:permsTimer`) catches missed auth-time messages. §22 (2026-05-05) added Mac-side menubar surface so perms state isn't dependent on phone receiving broadcast.

**Suspected root causes (not narrowed):** backpressure check in `WebSocketServer.broadcast(_:)` dropping for iPhone client only; NWConnection frame fragmentation differing LAN vs localhost; iOS WS task queue dropping messages received during specific moment of auth flow.

---

### 35. Cross-app paste from iPhone clipboard into Quip terminal

**Status:** ✅ Done 2026-05-06 (commit shipping with this update). Long-press the keyboard main-row button reads `UIPasteboard.general.string` and ships it to the selected window via `SendTextMessage(pressReturn: false)`. Single-tap behavior unchanged (toggle text input panel). 32 KiB ceiling via pure helper `MainiOSView.clipText(_:maxBytes:)` that trims by character (not byte) so multi-byte glyphs never split into invalid UTF-8. Haptic feedback on success/warning. Accessibility hint on the keyboard button documents the gesture for VoiceOver users. 6 ClipTextTests cover empty / at-limit / over-limit / multi-byte glyph / sub-glyph cap.

Deferred to follow-ups: dedicated paste button (vs long-press gesture), paste-with-return variant, line-by-line chunking for huge multi-line payloads, inverse direction (terminal selection → iPhone clipboard). The long-press shape ships a usable v1 without growing the main row.

---

### 38. iTerm scrollback navigation from the iPhone

**Status:** ✅ Done 2026-05-06 (commit shipping with this update). MVP shipped via two new buttons in the InlineTerminalContent panel header (chevron-up / chevron-down). Tap = scroll one page; long-press = scroll to top/bottom. Routes through existing `quick_action` channel with new action strings `scroll_page_up` / `scroll_page_down` / `scroll_top` / `scroll_bottom`. Mac handler restricted to iTerm2 (broadcasts ErrorMessage for Terminal.app / Claude Desktop). New `KeystrokeInjector.ScrollDirection` enum + `iterm2Scroll(_:to:iterm2SessionId:)` method walk window→tab→session in AppleScript and send the corresponding modifier+key via System Events: Shift+PageUp/Down for one-page, Cmd+Home/End for top/bottom — these are iTerm2's default scrollback shortcuts (bare keys go to the running program). State stays Mac-side; the existing screenshot capture loop reflects scrolled viewport on the next snapshot. 5 Iterm2ScrollKeystrokeTests lock the keycode + modifier mapping so a future refactor can't silently flip a direction or drop a modifier.

Deferred to follow-ups: pan-gesture (vs button) trigger, "scrolled up by N lines" indicator, snap-to-bottom button, no-more-scrollback edge feedback. The button shape ships a usable v1.
**Related:** `QuipiOS/QuipApp.swift:~2892` (image branch). Reopened from https://github.com/jboert/Quip/issues/7.

---

### 39. Auto-arrange phone windows on open + manual realign button

**Status:** ✅ Done (`runAutoChooser` + `chooseAutoLayout` + Realign-on-long-press of arrange button). 2026-05-06 v2 (`93b5f23`): chooser now picks `"grid"` for 4+ windows, full mode cycle is horizontal → vertical → grid → horizontal. Tests cover all chooser cases at counts 1-10.

---

### 40. Drag-to-move windows on the iPhone layout

**Status:** ✅ Done (FR-13 to FR-16 — drag-gesture in `WindowRectangle`, `phoneFrameOverrides` @AppStorage persistence, swap-on-overlap, snap-to-grid via `nearestGridIndex` + `gridFrame`). 2026-05-06: grid-mode `nearestGridIndex` test coverage added (`93b5f23`/`288b812` series). Resize-with-drag, cross-display moves, and free-drag (no snap) deferred — file as new wishlist items if needed.

---

### 41. Volume-button KVO must not clobber other-app audio

**Status:** ✅ Done on `eb-branch` — `1f5254c` (2026-04-26). `HardwareButtonHandler.startMonitoring` and `resumeAfterBackground` now call `primeRailIfNeeded(session:)`. Reads `session.outputVolume`; if it's already in (0.0625, 0.9375), saves user's actual level and leaves system volume alone. Only at rails does Quip nudge.

---

### 42. Hardening audit 2026-04-26 — backlog (🟡 GitHub-tracked)

**Status:** Filed as GitHub issues `jboert/Quip#10`–`#26` under label `audit-2026-04`. Tracker: [#26](https://github.com/jboert/Quip/issues/26).

**Grades:** iOS security C+, iOS code quality A−, Mac security C, Mac robustness B+, build/signing B−, protocol design B+, repo hygiene B+, tests B−, docs B. **Overall B−.**

**Critical (transport + sandboxing):**
- §A `#10` — Re-enable TLS pinning in `WebSocketClient.swift:312-314`. Verify Cloudflare SPKI hashes first.
- §B `#11` — Replace `NSAllowsArbitraryLoads: true` with `NSExceptionDomains` allow-list.
- §C `#12` — Enable `com.apple.security.app-sandbox`. Triggers TCC re-prompts.
- §D `#13` — `ENABLE_HARDENED_RUNTIME: true` + `DEVELOPMENT_TEAM: D2PM6R797Q`. Required for notarization.

**High:** `#14` Mac PIN → Keychain + 8+ alphanum. `#15` audit `CloudflareTunnel` Process spawn for `sh -c` injection. `#16` remove 37MB `cloudflared` binary from git, fetch+verify in build script. `#17` per-message HMAC-SHA256 over WS (HKDF from PIN + nonces).

**Medium:** `#18` Idempotency keys on `SendTextMessage` + `ImageUploadMessage` (✅ partially superseded by §27). `#19` Mac→iOS app-level heartbeat (5s). `#20` tighten message types (enum for `arrange_windows.layout`). `#21` lock `requireAuth` (`nonisolated(unsafe)`). `#22` APNs keyId/teamId/bundleId → Keychain. `#23` CI: `xcodebuild test` for QuipiOS+QuipMac, `cargo test` for QuipLinux. `#24` test gaps (auth handshake, dispatch, Bonjour).

**Low:** `#25` expand `docs/protocol.md`.

**Already shipped from this audit (`b6a8498`):** PIN values redacted from `/tmp` debug log; empty audio-session catches now `NSLog`; `.gitignore` `*.profraw` / `*.profdata`.

**Order of attack:** `#16`+`#23` (pure ops) → `#15` (cheap) → `#14`+`#22` (Keychain) → `#13` (team+hardened runtime) → `#10`+`#11` (transport) → `#12` (sandbox last). Protocol items (`#17`+`#19`+`#20`) bump version once, ship together.

---

### 43. Custom quick-buttons editor + reorderable slot row

**Status:** ✅ Done on `eb-branch` — 3 commits: `2ef5f6b` (UI tightening), `498a29d` (remove dedicated `/plan` quick button), `9283a69` (custom buttons + slot editor, v1.4.0). Quick-button row is now flat user-controlled ordered list, Apple-toolbar-style. `Settings → Quick Buttons` editor: drag handle to reorder, swipe to delete, "+" toolbar menu adds Built-in / Custom / Spacer. Persisted via `quickSlotsJSON` + `customButtonsJSON` (@AppStorage); legacy `enabledQuickButtons` CSV kept in sync for downgrade safety. `PreferencesSnapshot` extended for reinstall survival.

`QuickSlot` and `CustomPayload` use hand-rolled `Codable` (Swift's automatic synthesis fails under `SWIFT_STRICT_CONCURRENCY=minimal`). Cascade-delete prunes slot references on definition removal.

---

### 44. iOS WS resilience — NWPathMonitor + stall watchdog + Reset button

**Status:** ✅ Done on `eb-branch` — `64a8376`. Confirmed working 2026-05-03.

`NWPathMonitor` auto-reconnect on path-satisfied; stall watchdog fires every 5s, resets if `isConnecting` >25s; one-tap Reset button when `!isConnected && serverURL != nil`; diagnostic ring buffer (last 30 events) → §46 panel; keepalive miss surfaces "No pong (1/2)" / "(2/2)" to UI; `teardownDiagnostics()` cleans NWPathMonitor + watchdog on `forget()`.

**Detection times before → after:** Network blip ~immediate (NWPath kick); zombie URLSession forever → ≤30s; keepalive drop unchanged but now visible.

---

### 45. Mac CloudflareTunnel: NWPathMonitor + stall watchdog parity

**Status:** ✅ Done on `eb-branch` — `352be75`. Mirrors §44 on Mac side. NWPathMonitor restart on path-satisfied + URL-still-empty; 5s stall watchdog (>30s threshold); `connectionEvents` ring (feeds §48); `restartTunnel()` unifies recovery paths.

---

### 46. iOS Connection diagnostics panel

**Status:** ✅ Done on `eb-branch` — `6668893`. New `Section { Diagnostics }` in `SettingsSheet` → `ConnectionDiagnosticsSheet`. Two sections: Current state (Connected, Authenticated, Server, Last error) + Recent events (last 30 timestamped lines, monospaced, newest first, text-selectable, Copy button).

---

### 47. iOS image upload: HEIC encode for size

**Status:** ✅ Done on `eb-branch` — `684956b`. Pivoted from WebP (iOS 18-only encode) to HEIC (iOS 11+, what iPhone camera roll already uses). `UIImage+HEIC.heicData(quality:)` via `ImageIO + CGImageDestination + UTType.heic`. `sendPendingImageIfNeeded` tries HEIC first, falls back to PNG or JPEG-0.95.

Cuts typical photo payload 50-70% vs PNG.

---

### 48. Mac menubar: last-event indicator + tunnel state

**Status:** ✅ Done on `eb-branch` — `45346ed`. `MenuBarView` gains three-color status dot (green/yellow/red), tunnel row (green when URL resolved, yellow when resolving), last-event row (icon + relative time). `ConnectionLog` and `CloudflareTunnel` injected into MenuBarExtra environment.

---

### 49. Bundle-and-share diagnostics from Mac + iOS request path

**Status:** ✅ Done on `eb-branch` — `d0a69bc`. Mac Settings → Diagnostics tab: "Reveal in Finder" + "Bundle and share…" zips logs + system-info to `/tmp` via `/usr/bin/zip`, opens `NSSharingServicePicker`. iOS Settings → Diagnostics → Connection diagnostics → "Get Mac logs": new `RequestDiagnosticsMessage` round-trips a base64-encoded zip back as `DiagnosticsBundleMessage` (4 MiB cap). iOS surfaces `UIActivityViewController` to AirDrop to Mac.

`DiagnosticsBundle.makeZip(maxBytes:)` writes `Quip-diagnostics-YYYYMMDD-HHMMSS.zip` to `NSTemporaryDirectory`; tolerates missing log files; throws `.overSizeCap` on budget exceed.

Follow-up (`2dfccc8`): `LogRedactor` masks IPv4s (LAN/Tailscale/public — last two octets) + replaces hostname; `systemInfoText` ships salted SHA256 hash of host name instead of raw name.

---

### Boundary marker — autonomous loop halts here, awaiting user input

Tickets §50–§56 (QR pairing, iCloud KVS sync, ~~iPad layout~~ tabled, Apple Watch glance, wake-word PTT, ~~clipboard sync~~ tabled, voice macros) need user decisions, multi-device hardware testing, or new Xcode targets.

---

### 50. QR pairing — Mac shows QR, iPhone scans

**Status:** ✅ Done v1 on `eb-branch` — `a52ad4f`. Payload format: `quip://pair?url=<base64>&pin=<6digits>` (re-uses registered `quip` URL scheme). Mac Settings → Security shows 160×160 QR (CIQRCodeGenerator, errorCorrection=M) + URL + PIN for fallback typing. iPhone QR scanner callback tries `PairingPayload.decode(code)` first, falls back to legacy raw URL.

**Deferred to v2:** TTL / payload-aging; mid-pairing UX (spinner/haptic); universal-link entry from Mail/Messages.

---

### 51. iCloud KVS sync of paired backends

**Status:** Backlog — needs second device to test.

---

### 53. Apple Watch glance — per-window state + haptics

**Status:** ✅ Done v1 on `eb-branch` — `a2c977b`. New `QuipWatch` target (single watchOS app, embedded). `WatchSyncService` (WCSessionDelegate) pushes active Mac's window snapshot to wrist — live channel via `sendMessage` when reachable, falls back to `updateApplicationContext`. ContentView shows scroll list of windows: state dot (yellow=awaiting / blue=thinking / green=idle), name, claudeMode badge. Haptic on `waiting_for_input` transitions.

**Sendable quirk:** WCSessionDelegate callbacks are nonisolated; `[String: Any]` payload isn't Sendable under Swift 6 strict concurrency. Extract Data for "windows" key in nonisolated callback (Data IS Sendable), then hop to MainActor.

**xcodegen quirks:** iOS app's `path: .` source spec must `exclude: ["QuipWatch/**"]` (avoids "Multiple commands produce Quip.app/Info.plist"). Watch app `PRODUCT_NAME` must be `QuipWatch` (avoids bundle-name collision).

**Deferred to v2:** Complication via WidgetKit; slash-button send-back ("/yes" / "/no" from wrist via WCSession reverse channel) — partially obsoleted by §15 v2 Path A inline actions; per-window vs all-windows toggle.

---

### 54. Wake-word PTT — "Hey Claude" → start dictation

**Status:** 📋 Backlog. Big technical decision (which keyword-spotting stack) + hardware-test loop required.

**Stack options:**

| Option | Pros | Cons |
|--------|------|------|
| Apple `SFSpeechRecognizer` + keyword filter | Free, on-device | Not always-on; battery; false-trigger rate |
| Picovoice Porcupine | Designed for wake-word, ~1% CPU | Free tier non-commercial; paid SDK $$$ |
| `SFSpeechRecognizer` `requiresOnDeviceRecognition=true` + custom rolling buffer | On-device, free, fits `SpeechService` | Same battery; recognizer drops partials on pause (`project_sfspeech_ondevice_rollover.md`) |
| Custom Whisper-tiny streaming | Full control | Big — weeks |

**Open:** battery (always-listening 2-5%/hr; opt-in toggle? Auto-disable <20%); privacy (always-listening copy on first enable; mic indicator stays on); wake-word config (hardcoded "Hey Claude" or user-pickable); Siri conflict.

**Memory caveat:** SFSpeech on-device drops partials on pause. Lose words spoken in brief moment between wake-word detection and PTT-stream-start. Need pre-roll buffer — extend `354e2aa` ("Long-lived audio engine with 500ms pre-roll replay") rather than add new one.

---

### 56. Voice macros — "ship it" → multi-step

**Status:** Wishlist — open UX shape decision.

---

### 57. Prompt library — Mac watches a directory, iPhone pastes

**Status:** ✅ Done v1+v2 on `eb-branch` — v1 `ad4fb57`, v2 `fcd2ba1`. 15 of 25 streamdeck-claude-scripts auto-imported.

**v1:** `PromptLibrary` (DispatchSource FS observer over `~/Library/Application Support/Quip/prompts/*.txt`). `PromptLibraryMessage` (Mac→iPhone catalog) + `PastePromptMessage` (iPhone→Mac id+windowId+pressReturn). iOS `PromptLibrarySheet` under Settings → Prompts. `import-streamdeck-prompts.sh` extracts `set the clipboard to "..."` body via `osadecompile` + python regex.

**v2:** `PromptEntry` carries full `body` inline (was preview only). New `PutPromptMessage` (id, label, body) + `DeletePromptMessage` (id). iOS `PromptEditorSheet` (id locked when editing, label, multi-line `TextEditor` monospaced, byte counter). Swipe Edit/Delete + "+" toolbar. `PromptLibrary.sanitizeID` strips path separators / leading dots / shell metacharacters.

**Deferred to later v:** chains (multi-step prompts), search/filter when catalog grows past one screen.

### 58. Review hardening loop - layout order, prompt trust, terminal polling

**Status:** Planned 2026-06-04. Plan: `docs/superpowers/plans/2026-06-04-review-hardening-loop.md`.

**Scope:** Four independently shippable iterations from the review pass: unify Mac layout order and selected-display Arrange; add ack-based prompt save/delete with metadata preservation and ID collision UX; add TerminalStateDetector generation/backpressure/stale-result guards; close polish items such as drag-to-resize promise, terminal spawn path quoting, accessibility labels, protocol docs, and hardware install verification.

---

## Completed

### 31. iOS terminal URLs aren't tappable

**Status:** ✅ Done. Root cause: `.foregroundStyle(.white.opacity(0.85))` on SwiftUI `Text` overrode per-run colors set by `.link` AttributedString runs AND interfered with link-tap recognition. Fix: bake foreground color into `AttributedString` itself in `linkifiedTerminalContent`; set link runs to `.cyan`; drop `.foregroundStyle` modifier.

**Related:** `d3bf4c9` (initial linkifier), `b5bb8d7` (scheme filter + tests), `03ebfc9` (gesture-routing fix).

---

### 32. `mailto:` link support in terminal content

**Status:** ✅ Done. Extended `linkifiedTerminalContent` scheme filter to accept `mailto:` substring + URLs whose `scheme` is "mailto". NSDataDetector returns bare emails as `mailto:` URLs natively. Two unit tests added.

---

### 36. Allow more vertical scrolling in iPhone `InlineTerminalContent` (issue #7)

**Status:** ⏪ Reverted. Shipped `c5416e2` as "zoom screenshot + pan around it"; reverted in `cfcfb6c` after device testing — user's actual ask is iTerm scrollback navigation (tracked as §38), not panning around current screenshot.

**Lessons:** `ContentZoomLevel.widthFraction` is dead code (verify before re-using). Raw `@AppStorage` ordinals 0/1/2 persist; case renames free, semantics changes are NOT. `GeometryReader { ScrollView { ... } }` works; reverse does not.

---

### 37. PTT in-press pause wipes prior transcription

**Status:** ✅ Done — verified on device with 3-utterance trace. Root cause: SFSpeechRecognizer on-device silently rolls over partial results mid-task when speaker pauses — no `isFinal` fires, `bestTranscription.formattedString` just restarts. `AudioWorker` committed to `accumulatedText` only on `isFinal`, so seam-stitching replaced pre-pause words with post-pause ones.

**Fix:** added `RecognizerRollover.detects(previous:current:)` + per-task `lastPartialText` high-water mark. When partial is shorter AND first token (case-insensitive) doesn't match previous high-water mark's first token, commit `lastPartialText` into `accumulatedText` before stitching.

**Diagnostic trail worth keeping:** `NSLog %{public}@` lands as `<private>` on iOS 17/18 unified-logging redaction; `os.Logger` with `privacy: .public` doesn't reach `devicectl --console` (only captures stdout). Only `print()` survived. Kept integer-only NSLogs for non-string fields.

**Related:** commit `eacca48`. Tests: `RecognizerRolloverTests` (8 cases).

---

### B1. iOS Custom Buttons editor — scrolling buggy

**Status:** ✅ Fixed 2026-05-04. Root cause: `Button { … } .buttonStyle(.plain)` rows inside `Custom Buttons` `List` section ate scroll gestures (well-known SwiftUI conflict). Replaced with `HStack { … }.contentShape(Rectangle()).onTapGesture`. `.onDelete` swipes also recover.

---

### B3. Prompts as keyboard quick-buttons

**Status:** ✅ Done v1 on `eb-branch` — `2ec3ed9`. New `QuickSlot.prompt(promptID:)` case + Codable wire format with `prompt` kind discriminator. Editor "+" menu gains "Prompt from library…" picker (visible only when catalog non-empty). Keyboard runtime: `promptQuickButton` view, tap = paste no submit, long-press = paste-and-submit. Reuses §57's `PastePromptMessage` handler — no new protocol bits.

---

### B4. Prompts pasting into wrong window

**Status:** ✅ Fixed 2026-05-04. Root cause: phone-side stale-capture — Settings → Prompts NavigationLink passed `windowId: selectedWindowId` to `PromptLibrarySheet` as a stored `String?` captured at NavigationLink construction. Once Settings was open, sheet kept firing pastes at whatever window was active when the user opened Settings.

**Fix:** converted both `SettingsSheet.selectedWindowId` and `PromptLibrarySheet.windowId` to closure resolvers (`windowIdProvider: () -> String?`). Same pattern as §B11 SpeechService weak-ref → resolver migration.

---

### B5. Per-client connection visibility on Mac + iOS

**Status:** ✅ Done v1 2026-05-04. `WebSocketServer.connectedClients: [ConnectedClientInfo]` published list — id, remote endpoint, connectedAt, lastActivity, isAuthenticated, deviceID/deviceName/deviceKind. MenuBarExtra popover replaces "N clients connected" with one row per client. Settings → Connection has new "Connected Clients" section.

iPhone: `WebSocketClient.sendSelfIdentity()` fires `DeviceIdentityMessage` after `auth_result success`. Connection Diagnostics gains "Transport" row (Cloudflare tunnel / LAN Bonjour / Tailscale CGNAT / LAN RFC1918 / Loopback).

**Deferred to v2:** Manual disconnect from Mac; show currently-active backend's deviceID in iOS Backend picker; tunnel-broadcaster clients in same list.

---

### B6. Quick Buttons "+" menu observation-chain leak

**Status:** ✅ Fixed 2026-05-04. Root cause: `addMenu` body still read `client.promptLibrary` directly, so every Mac catalog broadcast re-evaluated entire `QuickButtonsSheet` body during open Menu, dismissing or jumping it mid-tap. Switched menu's gating to `!promptLabelByID.isEmpty`.

---

### B7. Prompts as a main-row button

**Status:** ✅ Done v1 2026-05-04. New `mainRow.prompts` @AppStorage toggle (default OFF). Enabled → `doc.text.magnifyingglass` button renders in RIGHT cluster 1 next to Photo. Tap opens same MRU-sorted `PromptsQuickPickerSheet` as keyboard pill. Sheet hoisted to `MainiOSView.body` for shared presentation.

---

### B8. Live captions regressed on remote Whisper path

**Status:** ✅ Fixed 2026-05-04 — `4751272`. Root cause: remote branch in `SpeechService.startRecording` only set up `worker.startForwarding(onBuffer:)` — raw audio chunks fired to Mac's Whisper, no local recognizer for captions. `transcribedText` populated only on `session.stop` with Mac's final, leaving overlay empty during speaking.

**Fix:** Remote path now runs *display-only* on-device SFSpeech recognizer in parallel with Whisper streaming. Single mic tap fans buffers to two consumers.

---

### B9. PTT silent-fail when no window selected

**Status:** ✅ Fixed 2026-05-04 — `6d47a51`. Root cause: `MainiOSView.startRecording` gates on `selectedWindowId != nil`, silently returns when nil. Both on-screen mic Button and hardware volume-down PTT funnel through same closure. `onLayoutUpdate` only auto-picked first window when previously-selected id was stale; nil-from-cold-launch case never handled.

**Fix:** `onLayoutUpdate` now also auto-picks `windows.first` when `selectedWindowId == nil` and sends `SelectWindowMessage`. `startRecording` warning-haptic + `print()` on bail.

---

### B10. Paired backends — duplicate "Backend" rows

**Status:** ✅ Fixed 2026-05-04 — `93cc9a8`. Two failure modes: (1) `addPaired(url:)` deduped only on primary URL — duplicate appended if same URL was a *fallback* on existing row; (2) `mergeSameIDRows` was gated behind one-shot `pairedMultiURLMigrationV2Done` flag — once migration ran, future stuck duplicates accumulated forever.

**Fix:** `addPaired` matches against full `urlsInOrder` set. `mergeSameIDRows` runs unconditionally on every `loadPaired`.

---

### A1. Auto-enable Prompts main-row button on first non-empty catalog

**Status:** ✅ Done 2026-05-04. New users with no prompts get toggle off. First time Mac broadcasts non-empty `prompt_library`, `.onChange` hook in `MainiOSView` flips `mainRow.prompts = true` AND records `mainRow.prompts.autoEnabledOnce = true` (one-shot flag prevents re-flipping after explicit user-off).

---

### A4. Searchable PromptsQuickPickerSheet

**Status:** ✅ Done 2026-05-04. Stream-Deck users with 30+ prompts couldn't find specific entry past MRU window. Added `.searchable($query, placement: .navigationBarDrawer(displayMode: .always))`. Filter case-insensitive, matches `label` + `bodyPreview` + `id`. Empty result shows `No matches for "…"`.

---

### B15. iPhone accessibility hygiene — traits + image alt labels

**Status:** Partially done — main-row swept in cont-4 (`288b812`); slot-row chips + reset/disconnect/cancel-auth + prompt buttons swept in cont-5 (commit shipping with this update). Wishlist for any remaining elements not yet surfaced by the audit script (sim has to be paired + show slot row to render those elements).
**Surfaced:** 2026-05-05 QA pass via `accessibility_audit.py` on the booted simulator (32 elements, 32 issues — 1 critical, 31 warnings).

**Critical (1):** one image element on the main view has no `accessibilityLabel`. Likely the pending-image preview thumbnail or one of the window-card screenshots embedded in `WindowRectangle`. VoiceOver users hit a dead end when the element is focused.

**Warnings (31):** every interactive icon button is missing explicit `accessibilityTraits(.isButton)`. Most affected: main-row chevrons / spawn / arrange / mic / photo / prompts / keyboard / return + slot-row chip pills + Settings gear. SwiftUI's `Button { ... } label: { Image(systemName: ...) }` infers the trait at runtime in normal use, but VoiceOver / Switch Control occasionally fail to announce them as tappable when the label is icon-only and short.

**Likely shape:**
- Sweep `QuipApp.swift` for `Button { ... } label: { Image(systemName: ...) ... }` patterns, add `.accessibilityLabel("...")` (descriptive verb, e.g. "Cycle to previous window" instead of "chevron.left") + `.accessibilityAddTraits(.isButton)` belt-and-suspenders.
- Find the unlabeled image — most likely `PendingImagePreviewStrip` or the per-window screenshot inside `WindowRectangle`. Add `.accessibilityLabel("Pending image attachment, \(filename)")` / `.accessibilityLabel("Window screenshot: \(window.title)")`.
- Run `accessibility_audit.py --json` again post-fix; target should be ≤2 critical + ≤5 warnings.

**Why low priority:** no functional impact on the typical sighted user. Worth doing as a single sweep PR when next touching `QuipApp.swift` heavily; not a blocker for shipping.

**Tooling:** `python3 ios-simulator-skill/scripts/accessibility_audit.py --udid <booted> --verbose` produces the per-element list. Re-run after each batch to see the count drop.

---

### B16. Phone follows Mac frontmost window (image+text routing)

**Status:** ✅ Done 2026-05-06 (`b6ef907` Mac broadcast + `918cb5c` iOS follow + Auto pill, plus `f471415` companion fix that healed `clientSelectedWindowId` on phone reconnect). Mac broadcasts its current frontmost `ManagedWindow.id` via new `FrontmostChangedMessage` (NSWorkspace activation hook + 400ms AX focused-window poller). iOS auto-retargets `selectedWindowId` when `followFrontmost` pref is on; manual tap on a window card pins. Icon-only Auto pill in window-layout top-right (filled `cursorarrow.rays` when following / outlined `hand.point.up.left` when pinned). Layer 2 (per-window AX raise inside Claude branch) turned out to be unneeded — `WindowManager.focusWindow` already raises the specific window before keystroke fires.

---

### B17. Trace `type=unknown (4 bytes)` mystery frame

**Status:** ✅ Closed 2026-05-07 — self-resolved by `3a3a7c7` once running. Initial reading was wrong: the 4-byte payload IS a ping/pong control frame (the fix shipped 2026-05-06 11:46 in source but the running Mac binary was old; the 17:49–17:54 unknowns on May 6 came from the pre-fix binary). After the May 7 13:29:45 rebuild + ditto of `/Applications/Quip.app`, kokoro.log shows zero `type=unknown` lines despite normal traffic (47+ `type=request_content` etc per session). The §B17 diagnostic at `WebSocketServer.swift:874-888` (commit `462db63`) is standing by to dump bytes if any non-control frame ever fails JSON parse, but the receiveMessage opcode filter eats every 4-byte frame before JSON dispatch.

**Surfaced:** 2026-05-06 — kokoro.log showed `WS received: type=unknown (4 bytes)` at ~10-15s cadence per connected client. Initial hypothesis was that `3a3a7c7`'s `NWProtocolWebSocket.Metadata.opcode != .text` filter wasn't catching them, but it was — just running the old binary at the time.

**Context:** Filter at `QuipMac/Services/WebSocketServer.swift:637-642` drops .ping/.pong/.close cleanly; everything else falls through to `MessageCoder.messageType(from: data)` which returns nil for non-JSON. The log line at `WebSocketServer.swift:661` then prints `"unknown"`. Cosmetic only — the frame is silently ignored downstream because no handler matches a nil messageType. But it pollutes the log and makes real signal harder to spot.

**Hypotheses (rank by likelihood):**
1. **Empty / minimal JSON literal sent somewhere** — `null` (4 bytes), `true` (4 bytes), or `[{}]` (4 bytes) encoded somewhere on iOS or Watch and shipped via `task.send(.string(s))`. Check every `JSONEncoder().encode(...)` call site that could pass a nil/Optional/single-Bool value.
2. **Watch sync writing a stub** — `WatchSyncService.push` may emit a heartbeat / empty-list frame; check `QuipiOS/Services/WatchSyncService.swift` for any send path with a degenerate payload.
3. **iOS `sendRaw` round-trip with empty JSON** — `WebSocketClient.sendRaw` (line 520) does `String(data: data, encoding: .utf8) ?? ""`. If `data` is exactly 4 bytes of valid UTF-8 that isn't valid JSON (e.g. literal `null` body without quotes — possible if MessageCoder somewhere encodes Optional.none), it sends 4 bytes that fail Mac's parse.

**Likely shape:**
- Add a one-shot diagnostic Mac-side: log the raw bytes (hex dump or UTF-8 string preview) the FIRST time `messageType(from:) == nil` per connection, then suppress further logs for that connection. Lets the next session capture exactly what the 4-byte payload contains without flooding logs.
- Once the byte content is known, locate the iOS sender and either drop the send or wrap it in a typed message envelope so it parses correctly.

**Why low priority:** silently ignored downstream — no functional impact. Fix it as a single-PR hygiene item the next time someone is touching `WebSocketServer.receiveMessage` or `WebSocketClient.send` paths.

**Acceptance:** kokoro.log captures one `type=unknown` line per session with the raw bytes. Code change drops the empty-frame send. Subsequent sessions show zero `type=unknown` events.

---

### Bug-1. Empty-URL stalled-state contradiction (sim QA)

**Status:** ✅ Done 2026-05-06 (`f779bd3`). `WebSocketClient.disconnect()` now also clears `lastError` + `connectingStartedAt` — without this, a previous run's "Stalled Ns — resetting" watchdog message lingered in the top-bar `client.lastError` view after disconnect/forget, contradicting the empty-state "Enter tunnel URL" placeholder. Install-verified on QA sim (D853A014) at t=5s, t=40s, and t=4min — no stale watchdog text leaks. 3 WebSocketClientDisconnectTests cover the fix.

---

### G. Picker shows live per-backend reachability

**Status:** ✅ Done 2026-05-06 (`0001371`). BackendPickerSheet now reads `manager.sessions[id].reachability` for every paired-backend row dot color AND adds a per-row caption above the URL: "Connected" / "Connecting…" / "Unreachable" / "PIN required" / "Off". Pure classifier `BackendPickerSheet.classification(enabled:reachability:)` mapped from `(Bool, Reachability?) → RowStatus`. 7 BackendPickerStatusTests lock the mapping. Surfaced from user feedback that "shows recent devices, but it's not clear if they're currently connected or can be currently connected."

---

### H. PTT health banner above mic button

**Status:** ✅ Done 2026-05-06 (`0001371`). Single-line capsule above the main row, hidden by default, surfaces path-degraded states near the mic instead of leaving them buried in Settings → Diagnostics. Priority order: mid-press disconnect (red `wifi.exclamationmark`) → Whisper offline (orange `waveform.slash`, includes the `.failed` reason) → warming up / downloading (secondary, only during a press). Pure classifier `MainiOSView.classifyPTTBanner(isConnected:isRecording:whisperStatus:)`. 9 PTTBannerClassifierTests cover priority + percent rendering + idle-vs-recording gating. Surfaced from user feedback "couldn't tell what was working and what wasn't" with PTT/voice.

---

### I. Codex CLI image-paste path (per-CLI input routing)

**Status:** ✅ Done 2026-05-06 (`6186fee`). Codex CLI's interactive composer accepts pasted IMAGE BYTES via Cmd+V (per OpenAI Codex docs), not a typed absolute path the way Claude Code does. Existing image_upload handler had been typing `<savedURL.path> ` into the window — Claude attaches the image, Codex left a literal string and never attached. Fix:
- New `CLIKind: String, Codable, Sendable, CaseIterable { case claude, codex, shell }` in `Shared/MessageProtocol.swift` + optional `cliKind` field on WindowState (backward-compat).
- `TerminalStateDetector.classifyCLI(children:)` static helper sniffs process names; codex match wins over claude/node because Codex is itself a Node app. Per-window `windowCLIKind` updated every poll cycle.
- New `KeystrokeInjector.pasteImage(at:to:terminalApp:iterm2SessionId:)`: load NSImage from disk, write to NSPasteboard, activate iTerm2 + select target session via AppleScript walk, send Cmd+V via System Events. Restores the user's clipboard string after 0.6s.
- image_upload handler in QuipMacApp branches by cliKind: `.codex` → pasteImage; `.claude / .shell` (default) → existing path-typing path, unchanged.
- 8 CLIKindClassifierTests cover empty / shell / claude / bare node / codex / codex-under-node / both-present / isAIProcess. Live-verified against user's running setup: `node /usr/.../codex` + native `codex` on ttys001 → classifier returns `.codex`; `claude` on ttys002/3/5 → `.claude`.

**Hardware verification needed:** rebuild Mac + send image upload from phone to a Codex window in iTerm2 — should Cmd+V the image into Codex's composer instead of typing the path. Subsequent PTT transcript continues to use existing send_text (write text via AppleScript, unchanged).

---

## Tabled (parked, revisit on demand)

_Empty — entries previously parked here (§52 iPad, §55 Clipboard sync) were dropped 2026-05-06 by user request. Add new tabled items below as needed._

---

## Session log — 2026-06-17 (Settings/Keyboard/Voice + Kaizen, 8 stories)

**Shipped + pushed + installed both devices (eb-branch → `2467402`, in sync).** Full detail in
`docs/superpowers/handoffs/2026-06-17-session-handoff.md` + spec
`docs/superpowers/specs/2026-06-16-settings-modernize-keyboard-ux-design.md`.

- ✅ Settings row visual consistency (chip style for Latency/Version).
- ✅ Custom-button add-key clarity (live preview, auto-label, help footers).
- ✅ Hold-any-slash-key palette (long-press → all slash commands).
- ✅ Dictation vocab expansion + `TranscriptCorrector` (both PTT paths) + Kaizen corrector terms.
- ✅ Mac WhisperKit decode biasing (`QuipDictationVocabulary` → `DecodingOptions(promptTokens:)`, guarded).
- ✅ README dev-app install/first-trust-gate note.

**Open — acceptance flows to run on hardware (USER's pass):**
- Settings → Diagnostics: Latency + Version render as tinted-chip rows; Version still copies.
- Settings → Input → Quick Buttons → `+` → Custom Button: live preview + auto-label + footers; Save → pill fires.
- Quick-button row: long-press a lone `/plan` pill → full slash palette → tap fires; single tap unchanged; row scrolls.
- **Connected PTT "Tailscale monospace Codex" → canonical spelling** (Mac generation-bias + iOS output-correct). Primary payoff.

**Blocked / needs user action:**
- Dual-backend flap: delete the LAN backend entry on the phone (keep Tailscale) to collapse the two
  pre-existing same-Mac backends — `f632cb9` only prevents NEW dups. Never confirmed done.
- **APNs "not configured" / push dark** — CORRECTED 2026-10-07: not a re-sign problem. The app-hosted
  QuipMac test suite (`APNsMetadataStoreTests.wipeKeychainAndDefaults()`) deletes the real Keychain
  keyId/teamId on every `tools/check.sh` or pre-commit run, so push has been dark since at least
  2026-09-12. Fix (board Q-48, Mac batch): test backing in `APNsMetadataStore` + `APNsKeyStore`.
  **Owner action, only after that fix lands:** Settings → Notifications → type Team ID `D2PM6R797Q`,
  Replace .p8… (Key ID fills from the filename), Send Test Push.
- Headless XCTest hangs (TEST_HOST=Quip.app) — run new test suites from Xcode/CI to confirm execution
  (all pass via standalone `swiftc` oracle).

**Future asks / next 1% (Kaizen):**
- ~~Future-proof APNs/PIN keychain against Mac re-signs with `keychain-access-groups`~~ — dropped
  2026-10-07: the items were never orphaned by re-signing, they were deleted by the test suite (see the
  corrected item above). Still worth doing instead: app-hosted QuipMac tests should use a
  `UserDefaults(suiteName:)` under XCTest so they stop writing the owner's real `com.quip.mac` defaults
  (test push tokens like ROUNDTRI/REMOVEME have been registered through the real `registeredPushDevices` key).
- Grow `TranscriptCorrector` + `QuipDictationVocabulary` 1–2 terms per session from real mishearings.
- Keep Mac + iOS vocab lists in sync (today: iOS `dictation-vocab.txt` + a hardcoded Mac mirror).

---

## PRD — Windows-list "Magic Wand" auto-sort (SHIPPED 2026-06-22)

**Ask (user):** a magic-wand button in the Windows-list header that one-tap
auto-sorts: iTerm2/Terminal windows on top, simulators next, the rest below.
"Smart and dev-focused."

**Design (locked with user):**
- **Where:** `WindowListSidebar` header, `wand.and.stars` button left of the `+`.
- **Tiers:** ① terminals (`isTerminal` = iTerm2 + Terminal.app) → ② simulators
  (`targetKind == "simulator"`) → ③ everything else (`windowTier()`).
- **Smart sub-sort (terminals):** attention-first — windows where Claude is
  WAITING FOR INPUT (`TerminalStateDetector.windowStates[id] == .waitingForInput`)
  bubble to the very top; secondary key the project `subtitle`, then prior order
  for stability.
- **Behavior:** ONE-SHOT (not sticky). Tap snapshots current states into
  `windowOrder` with a 0.22s ease-out; you can drag to tweak after and it stays
  put; tap again to re-snap. (Sticky/live-resort was explicitly declined.)

**Core behavior change it required:** `orderedWindows()` no longer re-ranks the
list every frame (the old always-on `sidebarRank`). `windowOrder` is now
authoritative — manual drag AND wand sorts stick; only brand-new windows not yet
in `windowOrder` get tier-appended. The old 8-level rank collapsed into the
3-tier `windowTier()` (terminals / simulators / other), which also drives the
row-group dividers.

**Verified:** builds clean; wand button live in `/Applications` (AX help =
"Auto-sort — terminals on top (attention-needed first), simulators next, the
rest below"). Functional tap-behavior not yet hardware-exercised by USER.

**Possible v2 (open to input):** a thinking/active middle sub-tier (today it's
waiting → everything-else); a sticky toggle as an opt-in; remember per-display
arrangements.

---

## Accept Claude's autocomplete / ghost text from the phone

**Ask (2026-07-05, USER):** The terminal shows Claude's autocomplete suggestion
(greyed ghost text) in the prompt. Quip renders it, but there's no way to ACCEPT
/ enter it from the phone. Want a control that accepts the shown suggestion.

**Shape (unbuilt):**
- **Accept key:** shell/Claude ghost-suggest is accepted with a keystroke —
  usually Right-arrow (zsh/fish autosuggest) or End; Claude Code's own inline
  suggestion may differ. CONFIRM the exact key on a live prompt before wiring.
- **Wiring exists:** `KeystrokeInjector.sendKeystroke` already takes a key
  vocabulary (`tab`/`escape`/`ctrl+c`/`backspace`/`shift+tab`/…). Add `right`
  (and/or `end`) to that vocab + a `quick_action`/wire message from iOS, same
  pattern as the existing action keys in `QuipMacApp.swift` (~line 2527+).
- **iOS control (Compact UI):** an icon button in the existing input row (e.g.
  `arrow.right.to.line` / `text.append`), only shown when ghost text is present
  if detectable — else always-available "accept suggestion" key. No new fixed
  row (see compact-UI rule).
- **Detection (optional v2):** Mac could detect that a suggestion is present
  (dim/ANSI-styled trailing text after the cursor) and only then surface the
  button + push it to the phone; v1 can be an unconditional accept key.

**Gate when built:** pure keystroke-mapping unit + live confirm on a real
autosuggesting prompt. `/prd`-able as a small 2-3 story feature (add key to vocab
→ iOS control + wire message → optional suggestion-present detection).

---

## VibeCut prompt sync — follow-ups from 2026-07-09 verification

Pack merge (`af82c77`) verified end-to-end (sim → live Mac); items surfaced:

- **DECISION (USER) — RESOLVED 2026-07-26:** user chose delete. The 17 remaining
  Jun-3-vintage flat imports (`00-rules.txt` … `42-spawn-agents.txt`) removed from
  `~/Library/Application Support/Quip/prompts`; newer personal flats (`next`,
  `ralph-prd`, `KAIZEN`, `44-prd-enforce`, `45-rm-stale`, `code-review`) and the
  `vibecut__*` inherited set kept. Library now 32 rows.
- **Security check (USER confirm intent):** Mac runs "no auth required" —
  unauthenticated WS clients receive full window layout + prompt library.
  Pre-existing, not af82c77. Re-enable PIN gate or bless the mode explicitly.
- **UX (small, /prd-able) — RESOLVED (verified in code 2026-07-26):** all three
  gaps are implemented in QuipiOS/QuipApp.swift: skipped feedback = "N synced ·
  M pack file(s) skipped" (`handleSyncAck`), error/missing-repo acks show the
  reader's reason string in orange, sync has an 8s timeout + 3s result clear,
  and the ⟳ button carries "Sync from VibeCut" a11y label + footer hint.
  Remaining: the physical-device acceptance pass below.
- **Acceptance flow (physical <your-iphone>):** Settings → Prompts → sync icon →
  expect green "N synced", VibeCut badge rows at list bottom. Same code path as
  sim; 5-minute confirm.

---

## Dictation + multi-select fixes — follow-ups from 2026-07-10 session

Shipped (eb-branch bf050c7..6a3ff24, Mac + iPhone installed): Terminal.app space
keystroke (multi-select), vocab additions both platforms + bare codex→Codex
corrector, Whisper base→small.en, remote PTT pre-roll + 8s timeout + caption
fallback.

- **Acceptance (USER, 5 min):** (1) Terminal.app Claude Code checkbox prompt →
  select 2+ options on phone → Submit → checkboxes toggle + submit lands.
  (2) Dictate "codex, Opus, Sonnet and other AI model names" → arrives intact,
  capitalized. First remote PTT after Mac relaunch waits on small.en model load.
- **Deferred — trailing-audio race at PTT release (H4):** remote path flushes
  sender immediately at stop; local path has 300ms trailing window. Buffers
  landing post-finish orphan a new session buffer Mac-side (never transcribed).
  Also Mac ignores `seq` — no gap detection for dropped audio chunks.
- **Deferred — model quality escalation:** if small.en still mangles jargon,
  next step is large-v3-turbo (bigger download, faster than large); also
  consider `noSpeechThreshold` relaxation (soft-spoken windows dropped whole).
- **Check after this reinstall:** APNs push still configured (keychain .p8 has
  history of orphaning on reinstall — Settings → Notifications if push.log
  shows skips).

---

## AppleScript crash (SIGSEGV) — fixed 2026-07-12, watch for recurrence

Mac app segfaulted inside `TASLexer::EndUse()` (crash report
`Quip-2026-07-12-161807.ips`, v1.5.5): `NSAppleScript` keeps the AppleScript
parser/lexer in process-wide shared state, and Quip drove it from three
unsynchronized contexts — the 2s window poll on the *concurrent* global queue
(`fetchSubtitles` / `fetchIterm2SessionIds`), the 2s Claude-mode poll on its own
queue (`readContent`), and keystroke injection on main. The subtitle fetch also
blocks 1-3s, i.e. longer than its own 2s timer period, so it could overlap
*itself* on the concurrent pool.

Fix: every `NSAppleScript` in the app now runs through `AppleScriptRunner` —
one serial queue — plus an in-flight gate so the window poll skips a tick
instead of stacking. FIFO ordering is what the multi-keystroke paths already
assumed.

- **Not reproduced on demand:** 260 unserialized concurrent compiles (both pure
  scripts and `tell`-scoped ones across two terminologies) survived in a
  standalone harness. The race window is narrow — hours of uptime per crash. So
  the fix is principled (removes the documented-unsafe concurrent access the
  crash died inside) but was NOT confirmed by a reproduced-then-fixed cycle.
  **If Quip segfaults again, pull the new `.ips` and check the faulting thread:
  if it is still inside AppleScript, the serialization theory is wrong and the
  next suspect is the OSA component instance itself.**
- **Latency trade (measured, acceptable):** keystroke injection now waits behind
  any in-flight poll script. Measured on the dev Mac against live iTerm2:
  `fetchSubtitles` 186ms, `fetchIterm2SessionIds` 208ms, `readContent` 91ms per
  window — *not* the 1-3s the old code comment claimed. With a few tracked
  windows the queue is busy ~15-20% of the time and the worst-case wait for a
  keystroke is one in-flight script (~200ms). If the tracked-window count grows
  a lot (mode poll is 91ms × N every 2s) this gets worse — at that point move
  the pollers to `osascript` subprocesses (process isolation, no shared lexer,
  main never waits) and keep in-process AppleScript for injection only.

---

## Main-thread hangs — fixed 2026-08-01, tail open

**What it was:** the app never crashed. Zero `.ips` reports for Quip, ever. Five
`Quip_*.hang` reports in `/Library/Logs/DiagnosticReports/` (913s, 85s, 39s,
6.3s, 3.2s) plus three `cpu_resource.diag` ("95% cpu average"). The app froze,
got force-quit, and that read as a crash. **When the user says "Quip crashed",
look for `*.hang`, not `*.ips`.**

Every stack was one defect: a blocking system call on the MainActor. The trap is
that `nonisolated` does NOT hop off the actor — a synchronous `nonisolated` func
called from `@MainActor` code runs inline on the main thread.

Plan: `docs/superpowers/plans/2026-08-01-main-thread-hang-fixes.md`.
Commits `c6631ef`..`e451f57`. Suite 636 → 663 tests.

**Regression oracle:** `TerminalStateDetector.mainThreadProcessSpawns` — counts
`Process()` launches where `Thread.isMainThread`. Tests assert it stays 0. Reuse
it for any new spawn site rather than inventing a second mechanism.

### Same defect class — swept 2026-08-08

Found by a full `QuipMac/` sweep, ranked by exposure. None were speculative; each
was a named blocking call on a confirmed MainActor path. Four are fixed, three
are deliberately left alone with reasons.

**Fixed**

- `WhisperDictationService.ingest(_:)` — base64 PCM decode plus `queue.sync` on
  main, **once per audio chunk of every PTT stream**. Highest frequency of the
  set. Both halves now run on the existing serial whisper queue; because it is
  serial, a later `hasBuffer`/`purgeStaleSessions` still sees the append.
  `ingestAsync` (test-only) routes through the same path via a continuation,
  so tests and production agree about where the decode happens.
  Oracle: `WhisperDictationService.mainThreadChunkDecodes`, same shape as
  `TerminalStateDetector.mainThreadProcessSpawns`, asserted 0.
- `WebSocketServer.broadcast<T>` — `JSONEncoder().encode` on main for payloads up
  to 4 MiB. Encode moved to a **serial** `encodeQueue`, each item hopping back
  via `DispatchQueue.main.async`. Serial + FIFO is the whole point: TTS audio
  chunks must arrive in sequence, and a concurrent queue or a `Task { @MainActor }`
  hop (unordered by design) would scramble them.
- `VibeCutPromptReader.read()` — packs-directory walk plus a JSON decode per
  pack. Now `Task.detached`; `handleSyncVibeCut` split so only the read moved and
  the MainActor tail (`finishSyncVibeCut`) is unchanged.
- `QuipMacApp.windowIndexForWindow(_:terminalApp:)` — AX title walk with zero
  callers anywhere in the repo. Deleted rather than fixed.

**Left alone, on purpose**

- `ImageUploadHandler.save(message:)` — moving it off main makes the whole
  `image_upload` branch async, and `handleIncomingMessage` is what currently
  guarantees frames are processed in arrival order. That ordering is exactly what
  the press_return race in CLAUDE.md ("break in the prompt with no image pasted")
  depends on. Needs a way to keep per-connection message ordering across an async
  hop first; a bare `Task` reintroduces a bug that was already fixed once.
- `PromptLibrary.rescan()` — `replaceVibeCutSet`'s own comment states the
  single-broadcast guarantee "relies on this running synchronously on the
  MainActor … Do not introduce an `await` between the delete and the final
  rescan." Making `rescan` async breaks that invariant; N prompts would emit N
  `prompt_library` messages instead of one.
- `PINStore.read()` — a synchronous `SecItemCopyMatching` during `App.init`, with
  a sampled hang already recorded in the file's own comment. Left because it is
  the authentication path: making the first read async means deciding what the
  server does with connections that arrive before the PIN is known, and getting
  that wrong fails open. Wants a deliberate design pass, not a thread hop.

**Not swept:** `sendToClient` and `broadcastTunnelsOnly` still encode on main.
Same fix shape as `broadcast`; they carry the QA-mode per-client layout path.

### Deliberate deviations from the plan (do not "fix" without reading why)

- **No cap on the cloudflared poll window.** With incremental reads the log is
  read once in total, so a cap only adds a way to kill a legitimately slow
  tunnel. The 30s stall watchdog already covers never-resolves.
- **The cloudflared `Process.run()` itself still spawns on main.** One
  `posix_spawn` on an explicit user action, not a timer. Moving it would spread
  the process handle and `terminationHandler` wiring across threads.

### Signing flags noticed during the install (not acted on)

- `com.apple.security.get-task-allow = true` is present in the **Release**
  build. Harmless for local install; would block notarization if Quip is ever
  distributed. Untouched because changing signing config mid-install was out of
  scope.
- `CFBundleVersion` is still `1` while `CFBundleShortVersionString` is `1.5.5`.
  Bump it if you ever need to tell two installs apart.

### Acceptance test — the only real proof

Tests pin the mechanism; they cannot prove the freeze is gone. Run a Claude Code
session that spawns many short-lived children in a tracked terminal window, with
the Settings → General tab open, for a few days of normal use. Then:

```bash
ls -lt /Library/Logs/DiagnosticReports/ | grep -i quip
```

Baseline to beat: 5 hangs + 3 cpu_resource reports between 2026-07-27 and
2026-08-01. **Any new `Quip_*.hang` — read its main-thread stack before
assuming it is one of the six open items above.**

## §18.2 multi-select — fixed 2026-08-03, plus what it exposed

Three defects, all found by driving a REAL Claude Code v2.1.220 AskUserQuestion
multi-select widget (not a hand-written fixture) and injecting keystrokes into
it. Fixed; the live captures are now regression fixtures in `tools/main.swift`.

1. **Return on an option row TOGGLES it, it does not submit.** The widget's
   footer says "Enter to select". The old choreography ended in a bare
   `"return"`, which flipped the last pick back OFF and left the prompt open —
   the "it only selects one at a time" report. Real submit = walk one row past
   the last option onto the unnumbered **Submit** row, Return there, then a
   review step ("Ready to submit your answers? ❯ 1. Submit answers / 2. Cancel").
2. **The checked box renders `[✔]` (U+2714)**, which no detector matched. A
   checked line stopped counting as a checkbox line (corrupting the option run)
   and `checkedOptions` came back empty (so the toggle diff flipped correct
   boxes).
3. **Terminals return the full window height**, so a prompt drawn near the top
   sits below dozens of blank lines — past `scanLineLimit`. Only the phone-facing
   broadcast trimmed them, so the Mac re-hashed padded content, got nil, and
   dropped every fingerprinted answer as "Prompt changed — not sent". Trim now
   lives in `KeystrokeInjector.readContent`, the single read choke point.

### Found in the same pass — also fixed

4. **A single-option tap typed the digit AND a Return.** Both interactive
   dialects act on the digit the instant it lands (verified live: "2" answered
   Claude's single-select outright; "3" picked a model in Codex's `/model` AND
   advanced to its next step), so the trailing Return answered whatever screen
   came next — it was silently confirming Codex's default reasoning level. The
   digit now goes in alone and a Return follows only when the screen still shows
   the same prompt, or shows Claude's review step.
5. **Terminal.app read the wrong window.** `readContent` asked for "contents of
   front window", so with two Terminal.app windows the answer re-validation, the
   mode poll, and the prompt scrape behind push notifications could all be
   looking at a different window than the one they were asked about. It turns out
   **Terminal.app's AppleScript `id of window` IS the CGWindowID** — verified
   against `CGWindowListCopyWindowInfo` on two live windows (72 and 968 matched)
   — so reads now target `window id <cgWindowNumber>` exactly, and read a
   non-frontmost window fine. iTerm2 has targeted by session id all along.
   (Injection still goes through the frontmost window via System Events, which is
   why `focusWindow` still runs before typing.)
6. **Fingerprint asymmetry.** The phone could only ever hash redacted content
   while the Mac re-hashed the raw buffer, so any prompt containing something
   `SecretRedactor` rewrites could never re-validate. Redaction moved into
   `readContent`, making it the one canonical form both peers hash.

### Noticed while in there

- **Meta rows are no longer offered as answers — done 2026-08-04.** Two rows,
  two different rules:
  - "Chat about this" sits BELOW the rule Claude draws under the options, so a
    divider ends the menu. Structural; no label text in any language involved.
  - "Type something" sits ABOVE the rule, inside the real option list, so the
    divider rule cannot reach it. Rather than guess from the label — the class
    of guess that broke this area twice — the rule came out of the shipped CLI
    binary (`strings` on `claude` 2.1.221), which builds the row list as
    `[...realOptions, {type:"input", value:"__other__", placeholder: multiSelect
    ? "Type something" : "Type something."}, ...chatRow]`. Three facts follow:
    the label is a fixed literal, there is exactly one such row, and it is
    always LAST in the option run. `freeTextOption` requires the literal AND the
    final position, so a real option that happens to carry that text stays
    answerable.
  - The row is dropped only from what gets OFFERED (`answerableOptions` — the
    phone's chips, the Mac's notification actions). Navigation still counts it:
    `lastOption` / `hasSubmitRow` / `MultiSelectSync.keystrokes` read the full
    run, because a walk that skipped the row would land the cursor ON it and
    Return would open the editor instead of submitting. Re-validation
    (`answerStillValid`) also stays on the wide `detect`, so a phone running an
    older build that still shows the chip keeps its current behaviour rather
    than getting "Prompt changed — not sent".
- **Codex has no checkbox multi-select at all** (checked on codex-cli 0.146.0:
  `/model` and approvals are single-select numbered pickers, correctly detected
  with cursor + fingerprint). A Codex prompt that "wouldn't submit" was defect 3
  or 4 above, not a missing multi-select path.

### Acceptance test

From the phone: open a Claude Code multi-select, tap 2+ options, Submit. The
terminal must show every pick in "Review your answers" and land on
`⏺ User answered Claude's questions`. Verified by direct injection on
2026-08-03; the phone→Mac leg still wants one hands-on run.

---

## Session log — 2026-08-06 (the gate lied; CI had never run; merge to main blocked)

One defect class, five instances: **a failure reported as a pass.** Found by
chasing why a commit landed after what looked like a failing check.

### Fixed

1. **`tools/check.sh` called a failing swiftc harness green** (`b994d97`). It ran
   `bash tools/run-multiselect-tests.sh | tail -2` and then tested `$?`, which is
   *tail's* status — always 0. The two Xcode gates already used
   `${PIPESTATUS[0]}`; the harness line did not. Proved by breaking a harness
   check deliberately: pre-fix "all green", post-fix "1 suite(s) ran, 1 FAILED",
   exit 1.
2. **CI's `changes` job failed CLOSED** (`ba07665`). If the scope mapper errored,
   `apple` came out unset, both 10×-billed macOS jobs skipped, and the run went
   green having built nothing. Now falls **open** — an unusable scope output runs
   everything. Note the tempting wrong fix: `exit 1` there produces the same
   outcome, because a failed `needs` *skips* its dependents rather than failing
   them.
3. **`tools/install-git-hooks.sh` printed "installed" after a failed `ln`** —
   no `set -e`, unconditional success line. (`ba07665`)
4. **`tools/quip-smoke.sh` called an unreadable log store a pass** — `log show |
   grep -q` cannot distinguish "no match" from "the query itself failed". Split
   into a status-checked query plus a grep, with an INCONCLUSIVE branch.
   (`ba07665`)
5. **`check.sh`'s `.github/` rule was a fallback, not unconditional** (`38482d9`).
   A CI edit shipped alongside a `tools/` edit matched the harness rule first, so
   the fallback never fired and a workflow change was "verified" by a 2-second
   swiftc run.

### The one that mattered — CI has been red since `f19760d`

`.gitignore` carried an unanchored `scripts/`. **An unanchored directory pattern
matches at ANY depth**, so it silently swallowed `.github/scripts/`. Both files
the workflow calls — `changed-scopes.sh` and `changed-scopes-test.sh` — were
never committed. Every run has failed at step one ever since, and it was
invisible locally because the files exist untracked on this machine and `git
status` never lists an ignored file.

Anchored to `/scripts/` and `/tasks/`, and both scripts committed (`889db83`).
Verified in a clean checkout, where untracked files do not exist: the files are
present and `changed-scopes-test.sh` passes 13 checks run exactly as a runner
would run it.

Local gate on the merged tree: 62 harness checks, 680 QuipMac, 746 QuipiOS, all
`TEST SUCCEEDED`.

### Blocked — the merge to `main`

`eb-branch` → `main` is a clean fast-forward and has been run locally; `main` is
at `889db83`. Pushing it is blocked: **`main` is protected** and rejects direct
pushes ("Changes must be made through a pull request"). `origin/main` is
untouched at `3269351`, `origin/eb-branch` at `731a20d`. Landing this needs
`eb-branch` pushed and a PR opened — an outward-facing action distinct from the
direct push that was approved, so it waits on the owner.

## Multi-display + any-app dictation — shipped 2026-09-08 (`c5aa63e`), hardware verification still open

Asked for: the phone must work across the apps on the desktop, and across the
screens on a Mac Studio — the terminal often lives on the second monitor, and
toggling back and forth has to be one tap.

Neither worked. Both were found by reading the broadcast path, then reproduced
with the reporting desk's real geometry (3440x1440 ultrawide primary, a
2560x1440 monitor to its right):

```
focus on primary:     second-screen window -> x = 1.047   OFF-CANVAS
focus on 2nd screen:  primary window       -> x = -1.266  OFF-CANVAS
per-own-display:      both                 -> 0.058 / 0.062  on-canvas
```

Four defects behind that:

1. `broadcastLayout` normalized EVERY window against one display, so anything on
   a second screen arrived outside the phone's 0-1 canvas. Second-screen windows
   still appeared in the list (tap worked) — they just drew off the thumbnail,
   which reads as "the phone can't see my other monitor".
2. "Which display" was `NSScreen.main` — the *focused* screen, not the primary.
   Clicking the other monitor re-based every window AND changed
   `LayoutUpdate.monitor`, which `BackendConnectionManager.isSameMac` treats as a
   same-Mac identity signal. A screen-focus change could read as a different Mac.
3. Nothing about displays existed on the wire at all, so there was no way to
   build a screen toggle: `LayoutUpdate` carried one `monitor` string, and the
   phone had no display filter.
4. `terminalAppForWindow` answers `.terminal` for every unrecognized bundle id,
   and that path runs `tell application "Terminal" to activate` + keystroke into
   `process "Terminal"`. Dictating into a Slack or Xcode card typed the
   transcript into Terminal.app's shell. Silently, in the wrong app.

Shipped:

- `Shared/DisplayGeometry.swift` — Foundation-only pure math both peers use:
  normalize a window against its own display, compute the desktop span, compose
  the two back for a merged canvas. The Mac splits, the phone composes; the
  round trip is pinned by test.
- Wire: `LayoutUpdate.displays` + `spanAspect`, `WindowState.displayID`, all
  optional so an older Mac or phone decodes and renders exactly as before.
- `DisplayInfo.isMain` → `isPrimary` (`NSScreen.screens.first`, the display CG
  measures from), and its id is now the `CGDirectDisplayID` rather than an
  enumeration index — an index re-points at a different monitor the moment
  displays are reordered, which would strand a saved phone selection.
- `applyWindowSnapshot` re-enumerates displays every poll tick and assigns each
  window a display by center point. Hot-plugging a monitor mid-session used to
  leave `displays` stale until a Quip window happened to appear, because only
  `MainWindow` / `MenuBarView` ever refreshed it.
- Phone: a compact chip row (one per screen + "All") filters the grid and
  switches the canvas aspect. Persists per backend; drops itself back to "All"
  when the pinned monitor is unplugged; hidden entirely on a one-screen Mac.
- Generic injection: `sendTextToApp` / `sendKeystrokeToApp` / `pasteImageToApp`
  address the target by **unix id** (a process's System Events name is not its
  app name) and raise it before typing. `send_text`, `image_upload`, and quick
  actions branch on `isFirstClassHost`; shell-only verbs (clear / restart /
  scrollback) are refused out loud instead of typed in as literal text.
- New Mac setting **"Mirror every app"** (off by default). Without it a
  non-terminal window can only reach the phone by being enabled by hand on the
  Mac, so there was no way to pick an app as a dictation target from the phone.

QuipMac 758 tests, QuipiOS 772 tests, `TEST SUCCEEDED` both. Mac Release built,
signed Developer ID `D2PM6R797Q` at build time, `ditto`'d to `/Applications`
(fresh pid, 14:17:02). iOS installed to the iPhone 17 Pro Max.

### Open — needs the second monitor plugged in

Only `C34J79x` was attached during this session, so every multi-display claim
rests on the pure-geometry tests, not on hardware. The acceptance flow:

1. Plug in monitor #2, move an iTerm window to it.
2. Force-quit the phone app from the app switcher and relaunch — `devicectl
   install` replaces the bundle but does not kill the running process.
3. Chip row appears above the grid. Tap monitor 2: only its windows, correctly
   placed. Tap back: the toggle is one tap each way.
4. Tap "All": both screens on one wide canvas, second-screen windows in the
   right-hand slot.
5. Click a window on monitor 2 **on the Mac** and confirm the phone grid does
   NOT jump — that is defect 2, and it is invisible on a single-screen desk.
6. Settings → Phone → Mirror every app on. Select a Slack/Xcode card, dictate,
   confirm the text lands in that app and not in a terminal.
7. With a non-terminal selected, tap Clear: expect the refusal toast and nothing
   typed anywhere.

Also needs a TCC re-grant this session: the Mac was rebuilt, so Accessibility
and Screen Recording may have to be re-checked before any keystroke lands.

### Open — the QuipiOS suite cannot run on this machine

`xcodebuild -scheme QuipiOS` fails before compiling anything:

```
This scheme builds an embedded Apple Watch app. watchOS 26.5 must be installed
in order to run the scheme
```

The watchOS **SDK** is installed; the watchOS **simulator runtime** is not
(`xcrun simctl list runtimes` lists no watch entry), and the scheme's
embedded-watch check wants a paired watch simulator for any iOS destination.
That means `tools/check.sh`'s QuipiOS gate is dead on this box — it reports a
build failure, not a skip.

Worked around by generating a watch-free project from `project.yml` (strip the
`QuipWatch` target and the `- target: QuipWatch` dependency, rename the project),
which builds and tests fine. The real fixes, either is fine:

- `xcodebuild -downloadPlatform watchOS` to install the simulator runtime (a
  large download, so it wants a deliberate go-ahead); or
- teach `check.sh` to fall back to a watch-free spec, so the iOS gate keeps
  working on a machine without watch runtimes instead of failing.

## Desktop (Spaces) chips — shipped 2026-09-10 (`6863c30`), row confirmed on hardware

Asked for during the multi-display acceptance walk above: the desk turned out to
be **Apple Spaces on a single display**, not two monitors, so the display chips
were hidden by construction and the feature actually under test was `b0280d7`'s
Space-aware window enumeration.

### The mechanism was wrong, not the parsing

`SpaceCatalog` read `com.apple.spaces` from UserDefaults, since macOS exposes no
public Space API. Two parsing defects were found and fixed first (`7e05ae4`):
`monitors.first` picked the live display only by luck on a machine that keeps
collapsed records for every display ever attached, and desktop ids synthesized
from `Space Properties` indices matched no window at all.

Both fixes were real. Neither made a chip appear, because the source itself is
wrong. Measured against the live window list on the reporting desk:

```
Space Properties[].windows   ->  30 distinct window ids
live layer-0 window list     -> 112 windows
overlap                      ->   9
```

The plist tracks desktop pictures and a handful of system surfaces. It does not
carry app windows. Nearly every `WindowState.spaceID` was nil, so the phone had
nothing to attribute to a desktop.

The measurement only got taken because the owner said "I could see it working at
one point" — which was true, and diagnostic. `03ef379` (a desktop needs a window
before it earns a chip) is a correct product rule that converted a *visibly*
broken feature into an *invisibly* broken one: before it, chips rendered off
`spaces.count > 1` regardless of whether the mapping worked.

### What shipped instead

Two `CGWindowListCopyWindowInfo` calls, differing by one option:

| Options | Yields |
|---|---|
| `.excludeDesktopElements` | every layer-0 window on every desktop |
| `.excludeDesktopElements` + `.optionOnScreenOnly` | only the active desktop |

The set difference is an honest two-way split: **This Desktop** / **Other
Desktops**, plus **All Desktops**. Same desk that measured 9-of-112 reports 16
windows here and 96 elsewhere, re-attributing as you switch Spaces. The row
hides entirely when everything is on one desktop.

`applyWindowSnapshot` derives `spaces` from the snapshot it already holds rather
than enumerating a second time, so a poll tick pays for one CG call instead of
two — relevant given this project's history of MainActor-blocking hangs.

### Tabled deliberately: per-desktop names

The public API cannot say *which* other desktop a window sits on. The private
`CGSCopySpacesForWindows` can. It was declined: two accurate chips beat five
chips that point at nothing, and a private API is a dependency this doesn't need.
Reopen only if the two-way split proves too coarse in daily use. The doc comment
on `SpaceCatalog` carries the 9-of-112 measurement so the plist route is not
re-attempted by someone reading only the code.

### Also fixed: the iOS gate on a machine with no watch runtime

`tools/check.sh` grew `ios_generate()`. When `xcrun simctl list runtimes` shows
no watchOS runtime, it generates from a QuipWatch-stripped spec and prints
`note: no watchOS simulator runtime — ran without the QuipWatch target` rather
than reporting a build failure as a test failure. The generated spec is deleted
*after* the suite runs — xcodegen records the spec path inside the project, so
deleting it first makes `xcodebuild` fail with "couldn't be opened".

### Open — the interactions past the row

The chip row renders; the owner confirmed it on hardware. Not yet walked:

1. Tap **Other Desktops** and confirm the grid filters to only those windows.
2. Tap a card that lives on another desktop, confirm macOS switches Space and
   raises that window. `activate(options: [.activateAllWindows])` + the AX raise
   is untested on hardware.
3. Tap **All Desktops** and confirm the full grid returns.

### Shipped and confirmed — auto-send dictation

`aac4a1e` added **Settings → Input → "Auto-send dictation"**, off by default. On,
`stopRecording` sends with `pressReturn: true` so a hands-free flow needs no tap;
off is today's behaviour. It rides the prefs backup as
`PreferencesSnapshot.dictationAutoSend`, optional so a Mac predating the field
decodes as nil and the phone keeps its own value instead of being reset on every
restore. Suites are green, and the owner confirmed on hardware that speaking
with the toggle on submits without a tap. The *off* path was not re-checked, but
off is the pre-existing behaviour.

### Open — the phone still never authenticates over LAN

Reconnect after the Mac rebuild showed one `ESTABLISHED` socket over Tailscale
(`100.x`, `auth=pin`, `client live`) while the LAN dial (`192.168.4.x`) was
reaped before handshake. Same symptom recorded against the persist-connections
work. Not chased this session.

2026-10-07 data point: after the Q-35 iOS install the phone authenticated over
LAN (`<mac-lan-ip>`, `auth=pin`, `client live` at 00:55:28Z) and held it. The
per-minute dials that followed (one Tailscale, one LAN) were reaped before
handshake, which is the 1dbd64b probe reaper working. One success does not
close this; watch whether LAN holds across a Mac restart.


## Session log — 2026-10-01 (prompt ranking + prompt variables)

Owner asks (dictated, decoded with them): rank prompts by real use, make
the ranking per agent, back usage up to the Mac, and let prompts carry
variables that the Mac fills in. Shipped as Q-33, Q-34a/b/c, plus Q-37 (gate
bug found on the way). See `board.md` for the details.

Still owed:
- **Q-33a** hardware: does the picker order follow the window's agent?
- **Q-34d** hardware: placeholders fill at paste. Needs a Mac install, which
  wipes TCC, so batch it.
- **Q-35** prompt generator seeded with the top-ranked prompts. Shipped 2026-10-02; hardware check is **Q-35a**.
- **Q-36** "pin a bomb": the owner said it is NOT pinning a prompt. Meaning unknown.
- `{{branch}}` needs the pane's real path plus a git call off the main actor.
  Not filed yet.

## Session log — 2026-10-27 (phone shows "No windows" after a Mac relaunch)

Owner report: after Quip.app is reinstalled or quit and reopened, the phone
"doesn't connect". `websocket.log` + `kokoro.log` showed the phone DID connect
and auth every time (PIN replayed, `device_identity`, heartbeats); what it got
was an empty layout. With "Mirror desktop terminals" off the Mac broadcasts only
windows whose `isEnabled` is on, and that flag lived in memory only
(`toggleWindow` never persisted it), so every relaunch emptied the grid.

Shipped: `WindowManager` remembers enabled window ids in `UserDefaults`
(`windowEnabledIDs`, keyed to `kern.boottime` so the memory never outlives a
reboot, where CG window numbers restart); a new window in a snapshot comes back
enabled if its id was enabled this boot, and is kept apart from the other
enabled windows' colors. Settings → General → Phone help text says so.
Tests: `WindowEnabledMemoryTests`.

Open:
- The Mac app in /Applications predates this; install it (each Mac install
  wipes Screen Recording + Accessibility grants, so the owner picks the moment).
- "Settings are very confusing": the Phone section mixes mirroring, any-app
  dictation and the Whisper status. Worth a pass that leads with "what does the
  phone show" and demotes the rest.
