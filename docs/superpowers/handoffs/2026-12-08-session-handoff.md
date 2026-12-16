# Session handoff, 2026-12-08: bug sweep, reinstall, stale builds

**Resume:** "Continue from docs/superpowers/handoffs/2026-12-08-session-handoff.md:
collect Skepti Cal's review verdict and Reese Search's findings, act on what
they found, finish the stale-build cleanup, then update the board and wishlist."

Owner's request: "check to see if there's any bugs and reinstall the latest and
get rid of the stale version", then "git pull first" (already up to date), then
"you should have different, Agents" (a named team; see "Team" below).

## Today's commits (all on `origin/eb-branch`)

| Commit | Why |
|--------|-----|
| `53be01d` | The Mac app could not be built or tested here. xcodegen 2.49.0 (installed 2026-12-08 09:04) leaves the `path: .` source's folders in groups nothing parents; the build stopped at "Build input files cannot be found" in QuipClaudeHook. The Mac spec now names its folders, as Q-92 did for iOS. Also fixed the gate assertion `b473ade` left demanding `createIntermediateGroups: false`. |
| `7356fdf` | After a reboot the phone could not reach any iTerm2 window until Quip was restarted (16 hours on 2026-12-08; same after the reboots of 11-14 and 11-27). AppleScript remembers a failed by-NAME application lookup for the life of the process, and Quip starts at login before "iTerm2" resolves. All 40 scripts now say `application id "com.googlecode.iterm2"`. `SESSION_FETCH failed` lines end with `reason="…"`. |
| `a12a1f6` | The gate's default simulator `D8C5154B` was dead (its iOS 26.4 runtime is gone). New default `338581B4`, "Quip-only QA (iPhone 17 Pro Max, iOS 27.0)", created empty. |
| `35997ff` | A fresh clone, a new worktree and CI could not run `xcodegen generate`: both specs listed the gitignored, generated `Info.plist` as a source (iOS since `b473ade`; `53be01d` copied it to the Mac spec, and a clean-worktree Release build caught it). Its message ends "Gate: see below." with nothing below; the gate that ran at that commit was harness 23 assertions, QuipMac 1392 tests, QuipiOS 1578 tests, all green. |

## How the reboot fault was found

- `injection.log`: `SESSION_FETCH failed streak=29280`, one line a minute, from
  2026-12-08T02:59:46Z (boot was 02:58:12Z) until Quip was restarted at
  19:16:26Z. Every phone send in between: `DROPPED … kind=sessionNotFound`,
  `latency.log` `success=0`. First `success=1` at 19:20:20Z.
- The same script run from a new process returned all nine windows, so the
  fault lived in the old process.
- Probes (not in the repo; they were in `/tmp/quip-probe/`): a reused compiled
  script survives its target restarting (two hypotheses refuted). A throwaway
  scriptable app, unknown at the first compile and registered afterwards: the
  by-name compile kept failing with -2741 in that process, a new process
  compiled it, and in the stuck process `application id "…"` compiled.
- Not proven: that this is what happened at login. The login-time error was
  never logged. The `reason="…"` field exists so the next occurrence names it.

## Install state

| Where | Build | State |
|-------|-------|-------|
| Mac, `/Applications/Quip.app` | `35997ff` (1.6.0, build 1808), Developer ID, hardened runtime | Installed with `tools/install-mac.sh` from a clean worktree. Running under launchd since 12:44:20 MST. |
| Primary iPhone | `35997ff` (1.6.0), Debug, team D2PM6R797Q | Installed with `devicectl`. Not relaunched: the owner has to force-quit and reopen Quip to load it. |

## Verified on hardware vs installed only

| Change | Evidence | Still open |
|--------|----------|------------|
| iTerm2 by bundle id | Session fetch by id returns the same nine rows from the running iTerm2. ITermVerbSmokeTests ran the by-id form against it. No `SESSION_FETCH failed` line since the 12:44 launch. | The real test is a reboot: Quip must map iTerm2 windows without a restart. A send from the phone to iTerm2 on this build has not been observed yet. |
| `reason="…"` on fetch failures | Unit tests only. | No live failing line has been seen with it. |
| Mac project under xcodegen 2.49 | Release build from a clean worktree; bundle Resources and MacOS listings identical to the Nov 14 install. | xcodegen 2.44.1 (CI) not run locally. |
| Fresh-clone generation | Both projects generated in a new worktree with no Info.plist. | Same CI caveat. |
| New gate simulator | `tools/check.sh --all`: QuipiOS 1578 tests on it. | None. |
| iPhone build | Installed; `devicectl` lists 1.6.0 (1). | Not launched, nothing exercised on it. |

Skipped by the gate on this Mac, as always: QuipLinux, QuipAndroid, the Win32
UI tests.

## Team (owner asked for agents mid-session)

- Connie Ductor: lead and integrator (the main session). Owns the gate, the
  installs, the cleanup.
- Skepti Cal: independent, read-only adversarial review of `80bd701..35997ff`.
  Dispatched; **verdict not in at the time of writing.**
- Reese Search: read-only evidence on three things seen but not chased.
  Dispatched; **findings not in at the time of writing.**
  - Quip made about 4 Keychain reads a second (about 1,500
    `CSSMERR_DL_DATASTORE_DOESNOT_EXIST` log lines a minute in the old process).
  - A log sweep of everything but `audit.log`.
  - Whether the 2-second poll's iTerm2 scripts, which have no "is it running"
    guard, launch iTerm2 by themselves.
- Bill D. It, Tess Case: not assigned. Implementation was done before the team
  was named, and acceptance checks touch the one live Mac app and the phone.

A new session cannot read those agents' results. If they are lost, re-run the
two briefs from the bullet points above.

## Open threads

- Act on the review and the findings; re-run `tools/check.sh --all` once on the
  final tree if anything changes.
- Stale builds: the two install build outputs are unregistered and deleted.
  Still on disk: gate copies in `~/Library/Developer/Xcode/DerivedData/QuipMac-*`
  and `QuipiOS-*`, the scratch worktree `/tmp/quip-wt-35997ff` (run
  `git worktree remove`), and `/tmp/quip-probe`. Goal: `mdfind` finds only
  `/Applications/Quip.app`.
- Terminal.app, System Events and Claude are still addressed by name in
  AppleScript. Same hazard in principle; no evidence it has bitten.
- Dead simulators are still listed ("unavailable"): `D8C5154B`, `9A204976`,
  `1CA3EE21`, `85D87300`. Not deleted; they are the owner's to remove
  (`xcrun simctl delete unavailable`).
- `origin/main` has one commit `eb-branch` lacks (`ef4b5aa`, README trailer).
- Board and wishlist are not updated for today yet.
- The three untracked ruflo files at the repo root (`agentdb.rvf`,
  `agentdb.rvf.lock`, `ruvector.db`) were there before this session; untouched.

## Addendum, same day (after the agents reported)

**This supersedes parts of the text above.** Resume line now: "Continue from
docs/superpowers/handoffs/2026-12-08-session-handoff.md: pick up Q-93, Q-95,
Q-96, Q-97 or Q-98 from the board."

### Corrections to the above

- **The iTerm2 outage's cause is not proven** (Skepti Cal). It began
  2026-12-07T16:46:37Z, six seconds after iTerm2 updated itself to 3.7.9, not
  at the reboot, and lasted 26.5 hours, not 16. `injection.log` holds a
  `kind=tccDenied … Not authorized to send Apple events to iTerm.` inside it.
  -2741 was never seen in Quip. The 11-14 streak does not follow that reboot.
  `7356fdf`'s message states the by-name cause as fact; `073d1ec`'s message
  corrects it. Board: Q-93.
- **The build installed at 12:44 (`35997ff`) leaked 330 MB a minute** (Reese
  Search). Not caused by the day's changes, but it was live for 21 minutes and
  reached 6.0 GB. Replaced at 13:05.

### Commits after the first handoff

| Commit | Why |
|--------|-----|
| `82d370d` | Memory grew 330 MB a minute: the Claude-mode poll queued passes without bound and nothing drained the autorelease pool. One pass at a time; one pool per script. |
| `073d1ec` | A failed session fetch logs the AppleScript error number. Its message records why `7356fdf`'s root cause is unproven. |
| `8f1dec3` | The gate's guards run on QuipMac/ and QuipiOS/ changes; a dead simulator gets a clear error; comments no longer state the unproven cause as fact. |

### Install state now

- Mac: `/Applications/Quip.app` is `073d1ec`, running under launchd since
  13:05:14 MST. Memory 221 MB at 0:45, 370 MB at 6:11 and flat. HEAD adds
  comments and tools only.
- iPhone: `35997ff`, unchanged; not relaunched by the owner yet.
- Stale builds: none. `mdfind` finds only `/Applications/Quip.app`; no Quip
  DerivedData, no scratch worktree, no probes.

### Agents' outcomes

- Skepti Cal: **SHIP WITH FOLLOW-UPS.** Acted on: guards now run where needed,
  regex widened, error number logged, comments corrected. Not acted on: the Mac
  sidebar's by-name script, per-window errors still drop their AppleScript
  error, the hard-coded simulator UDID stays (with a clear failure now), no
  test wires `applyIterm2SessionFetch` to the log line. The commit-message
  claims it faulted cannot be changed (no history rewrite).
- Reese Search: the leak (fixed), and Q-95 to Q-98 (open).

### Final gate (at `8f1dec3`)

Harness 62 checks and 24 check-script assertions, fake-mac 49, watchdog 91,
QuipMac 1395 tests, QuipiOS 1578 tests: all pass. QuipWindows cargo last ran
green at the `--all` run before `53be01d` (no Windows change since). Skipped
here as always: QuipLinux, QuipAndroid, Win32 UI tests.

## Addendum 2, same day (round two: "commit to the fixes")

**This supersedes the install state and resume line above.** Resume line now:
"Continue from docs/superpowers/handoffs/2026-12-08-session-handoff.md: read
whisper.log and push.log for Q-96 and Q-95, then the review follow-ups."

### Team and outcomes

- Connie Ductor (lead): Q-96 logging, integration, one race fix, the gate, the
  install.
- Bill D. It: Q-98 and the Q-93 leftovers. Done. Did not see a failing test
  first.
- Penny Push: Q-97 and Q-95. Done. Did not see a failing test first for the
  final design.
- Skepti Cal (read-only, assigned at kickoff): challenged the plan before any
  code, then reviewed the combined diff. **Verdict: SHIP WITH FOLLOW-UPS**, no
  must-fix. It caught that both writers' worktrees had been created from
  `origin/main` (77 commits behind `eb-branch`); both redid their work on
  `4cb675a`.

### Commits (all pushed to `origin/eb-branch`)

| Commit | What |
|--------|------|
| `573f87d`, `a1dfe19`, `617ac25` | One `whisper.log` line per remote dictation, a line for audio dropped with no Whisper service, a line for audio never finished. `617ac25` corrects `a1dfe19`: the phone's 8 s wait starts after the final chunk, so `ms` is its clock and `recv_ms` includes the speaking. |
| `e231a02`, `ee4864f` | 60 s in-process cache for the APNs Keychain values; a read that raced a write cannot store its old answer. |
| `25124b4`, `6532147` | APNs reason and status logged on every removal; `DeviceTokenNotForTopic` keeps the device; the decision is one tested function. |
| `74c0d17` | Sidebar New terminal by bundle id; per-window AppleScript error numbers. |
| `59c689f`, `d92d16c` | Polls send nothing to an app that is not running; a "not running" answer with iTerm2 windows still on screen is logged. |

### Review points acted on and not

- Acted on: not-running is its own outcome that touches nothing; the cache
  expires and never stores an error; `hasKey` still reads the key; throttle
  per device and reason; the Whisper timing rule; the push decision under
  test; the contradiction line; the phone's wording.
- Not acted on (see the wishlist's "Review follow-ups not done"): an exit for
  a kept device, a test that pins the readers' call order, a test that
  compiles the scripts, a measurement of `isFinishedLaunching` at login, the
  probe running with no phone.
- Claims in pushed commit messages that are wrong and cannot be amended:
  `e231a02` says "under 6,000" reads a day (it is about 7,200); `59c689f`
  gives a reason for `isFinishedLaunching` that nothing measured; `a1dfe19`
  says the phone's wait starts when it starts sending (corrected by
  `617ac25`).

### Gate (once per snapshot)

At `6532147`'s tree: harness 24 check-script assertions and 49 fake-mac
checks, QuipMac 1439 tests, QuipiOS 1578 tests, all pass. Not run: QuipWindows
(no change in this round), QuipLinux, QuipAndroid, Win32 UI tests.

### Install state

- Mac: `/Applications/Quip.app` is `6532147`, Developer ID, under launchd
  since 2026-12-08 14:14:18 MST.
- Seen live in the first minutes: Whisper model loaded; nine iTerm2 windows
  read (their states reached `push.log`), so the running check and the changed
  fetch script work; no `SESSION_FETCH` or `DROPPED` line; Terminal.app stayed
  closed.
- Not seen: any phone connection (the restart dropped it; nothing reconnected
  in the first minutes), any push actually sent (every device skipped on
  `selection_mismatch`), any dictation. So Q-95's reason and Q-96's line are
  still unread, and the phone's Mac Permissions row is unchecked.
- iPhone: `35997ff`, unchanged.
- Stale builds: none.

## Addendum 3, same day (the push cause)

**Supersedes the install state in Addendum 2.**

- The owner reopened the phone app at 21:21:50Z. A send to iTerm2 landed
  (`send_text … success=1`, no `DROPPED`, no `SESSION_FETCH` line).
- `push.log` then named Q-95's cause: `push rejected (prefix=4294A09D)
  reason=DeviceTokenNotForTopic topic=<the Mac's default bundle id>
  action=kept-device count=1`. The topic, not the environment.
- Fix `26a8680` (pushed): `register_push_device` carries an optional
  `bundleId`; the Mac validates it, stores it with the device and sends that
  device's pushes under it. Old peers both ways are unaffected.
- Gate on that tree: harness 24 + 49, QuipMac 1445 tests, QuipiOS 1580 tests,
  all pass. Not run: QuipWindows, QuipLinux, QuipAndroid.
- Skepti Cal on `26a8680`: **SHIP WITH FOLLOW-UPS**, no must-fix. Follow-ups
  are on the board's Q-95 row.
- Installed: Mac `26a8680` under launchd since 2026-12-08 14:41:26 MST;
  primary iPhone `26a8680`, 1.6.0 (1), Debug, team D2PM6R797Q. Stale builds:
  none.
- Seen after the installs: `device topic set (prefix=4294A09D)` at 21:41:38Z,
  so the phone is on the new build and the Mac has its topic.
- Not seen yet: a `push sent to 4294A09D…`, a banner on the phone, a
  dictation line in `whisper.log`.

## Addendum 4, same day ("please do more testing")

**Supersedes the install state in Addendum 3.**

- Testing the push fix found a second cause (board Q-99): after any restart
  of the Mac app the phone's selected window was nil, so every device was
  skipped `selection_mismatch … selected=nil` until a window was tapped on the
  phone. Fixed on the Mac (`c55c77c`, `a74f717`): the selection is stored with
  its owning pid and the boot time and taken back once at launch.
- Tess Case (acceptance tests) closed three gaps the reviewer had found
  (`7179a63`, `74a3e01`, `65f50bc`); each test was seen red with its fix
  reverted.
- Skepti Cal on `ea63146..65f50bc`: **SHIP WITH FOLLOW-UPS**, no must-fix.
  Taken before install: the boot-time guard and the logged drop. Left: see the
  board's Q-99 row.
- Gate: `tools/check.sh --all` at `65f50bc`: harness 24 + 49, QuipMac 1467,
  QuipiOS 1580, QuipWindows cargo 638, all pass. With `a74f717`: QuipMac 1470,
  all pass. Skipped: QuipLinux, QuipAndroid, Win32 UI tests.
- Installed: Mac `a74f717` under launchd since 2026-12-08 15:07:25 MST.
  iPhone `26a8680`. Stale builds: none.
- Seen live on `a74f717`:
  - `clientSelectedWindowId restored after restart — com.googlecode.iterm2.136`
    at 22:07:26Z. The stored value for this first run was written by hand
    (`defaults write com.quip.mac phoneSelection.*`) from the phone's last
    `select_window` in `push.log` (21:29:14Z), because the build before it had
    no memory to restore from.
  - `push sent to 4294A09D… for com.googlecode.iterm2.136 (1 window)` at
    22:08:00Z: APNs accepted a push to the phone's current token, for the
    first time in the logs.
  - Keychain log traffic from Quip about 130 lines a minute (was about 1,650).
    Terminal.app never launched. No `SESSION_FETCH` or `DROPPED` line.
- Not seen: the banner on the phone itself (only the owner can), a dictation
  line in `whisper.log`, iTerm2 staying quit after a quit.

## Addendum 5, same day ("did u test", "and fix")

**Supersedes the install state in Addendum 4.**

- Q-96, the Mac's Whisper answering almost no remote dictation, has a cause
  and a fix (`155568c`, `952873e`, `cfcedd6`). The decode was seeded with the
  Quip vocabulary as a prompt, and with WhisperKit 0.18.0 a prompt empties the
  transcript: a sentence spoken by `say` gave 107 characters with no prompt
  and 0 with any prompt, every time. The prompt is removed.
- Found while testing that fix, both fixed before the install:
  - Silence is answered with "Thank you." (twice for 45 s). The phone types
    any non-empty Mac transcript, so `WhisperSilenceGuard` sends a transcript
    made only of such phrases as empty and the phone's captions decide.
  - The model was not loaded at `state=ready`; the first dictation after each
    launch paid for the load. It loads at setup now.
- Skepti Cal on `155568c`: **SHIP WITH FOLLOW-UPS**. It showed the commit's
  explanation was wrong (of 81 dictations Whisper answered, 73 were not the
  first after a launch) and raised the silence and load risks, which were then
  measured and fixed. On `952873e`: **SHIP WITH FOLLOW-UPS**; its repeated
  phrase finding was measured (45 s of silence) and fixed in `cfcedd6`, which
  it has not read. No must-fix in either.
- Wrong statements in pushed messages that cannot be amended: `155568c` says
  the first dictation after each launch worked and the rest were empty, and
  that its live test never downloads (it fetched a tokenizer into
  `~/Documents/huggingface`; that copy is removed). `952873e` says "81 real
  dictations did get text with the prompt" (73) and counts all 2660 empty
  transcripts as the prompt's doing. Each later commit says so.
- Gate at `cfcedd6`: harness 24 + 49, QuipMac 1480 (1 skipped, the opt-in
  real-model test, which passes when run), all pass. QuipiOS and QuipWindows
  unchanged since the full gate in Addendum 4. Skipped: QuipLinux,
  QuipAndroid, Win32 UI tests.
- Installed: Mac `cfcedd6` under launchd since 2026-12-08 15:52:21 MST.
  iPhone `26a8680`. Stale builds: none.
- Seen live on `cfcedd6`: `model=… loaded load_ms=3431` then `state=ready`;
  `clientSelectedWindowId restored after restart`, this time from the value
  the app stored itself.
- Not seen: a dictation from the phone (no `transcribe` line exists yet), the
  push banner on the phone.
- Open, all on the board's Q-96 row: an invented sentence that is not on the
  guard's list; the phone-side rule that would close it; no caption length in
  the phone log; the model in memory from launch; a failed load pins small.en;
  a hung load has no retry.

## Addendum 6, same day (live dictation by the owner)

**Supersedes the install state in Addendum 5.**

- Q-96 is confirmed on real dictations. After the Mac install of `cfcedd6`:
  8 `transcribe` lines, none empty, no errors, 894 to 1182 ms; the phone
  logged `used=whisper` for each one that resolved.
- That traffic showed a phone bug (board Q-100): a dictation vanished when the
  next press began before the Mac answered. Fixed in `736899a`
  (`RemoteDictationLedger`), 9 tests, the suite fails with the keeping line
  removed. Gate: harness 24 + 49, QuipiOS 1589, all pass.
- Skepti Cal on `736899a`: **SHIP WITH FOLLOW-UPS**, no must-fix. It confirmed
  the reading of the old failure and added one cause the commit message
  omits: the old completion also returned early on a token mismatch.
  Follow-ups are on the Q-100 row. It also recounted the commit's numbers:
  3689 presses and 2746 results are right; "919 followed by another press"
  is 953 by a plain scan, and 919 + 50 does not equal the 943 unresolved, so
  those two counts are not reliable.
- The phone build was installed on the owner's word before that verdict came
  back. Installing replaces the running app, which the owner saw as a crash
  at 23:18:01Z. It was not one: no new crash report on the phone, and the
  relaunched app (same process since) dictated at 23:18:08Z.
- New and open (board Q-101): on the new phone build, one of the first two
  dictations lost its final audio chunk (Mac: `purged … reason=no-final-chunk`;
  phone: 8 s wait, then captions). Cause not known. Nothing in the chunk
  sending code changed in `736899a`, but that is not proof.
- Also seen once: the Mac's text was shorter than the phone's captions (27
  against 41 characters, 12 s after a relaunch, the Mac had 2.9 s of audio).
  The new `caption_chars` field is there to watch this.
- Installed: Mac `cfcedd6`; iPhone `736899a`, 1.6.0 (1), Debug, team
  D2PM6R797Q. Stale builds: none (the gate's two DerivedData folders removed).
- Not seen: a `late=1` line (the double press on the fixed build), the push
  banner on the phone.

## Addendum 7, 2026-12-09 UTC (the owner's rapid-press test)

**Supersedes the phone install state in Addendum 6.**

- iPhone is on `fe73e1b`. Mac still `cfcedd6`. Stale builds: none.
- Q-100 (lost dictation on a fast second press) seen working: three `late=1`
  lines, each typed.
- New, board Q-102: the Mac's text was missing the start of 6 of the first 14
  dictations that logged both lengths, and that clipped text was being typed.
  `fe73e1b` types the phone's captions when they are 5 or more characters
  longer. The cause (probably the pre-roll not reaching the Mac) is open.
- Q-101 (final chunk lost) has more evidence and no fix: one instance was a
  Tailscale to LAN swap mid-press; two had no connection event; one press the
  Mac transcribed was never typed. `fe73e1b` logs `sent=`/`unsent=` and
  `ptt preroll` to tell these apart. The next step is one rapid-press test
  and reading those fields.
- `fe73e1b` was not read by Skepti Cal. Its rule is a pure function with the
  measured pairs as tests; the gate was green (QuipiOS 1590).
- Not verified on the device: `why=mac-shorter`, `sent=`, `ptt preroll` (no
  dictation since the install at about 00:14Z).

## Addendum 8, 2026-12-09 UTC ("can't you automate this?")

The owner, after being asked for a third round of hand dictation: "how many
more tests I have to run can't you automate this? I need you to automate this.
You're wasting my time." From here on dictation is tested by a harness, not by
the owner.

### What was found

The Mac read at most 10 messages a second from each phone
(`WebSocketServer`, `ClientConnection.allowMessage`) and dropped the rest with
no log line. Dictation audio is 100 ms chunks: 10 a second, plus a burst of 5 at
the press (the pre-roll), plus state, log and heartbeat messages. So every
dictation lost audio.

- Real logs: all 20 `transcribe` lines between the Mac build of
  2026-12-08T22:52Z and the fix have `audio_s` minus `recv_ms`/1000 between
  -0.47 and +0.12 s; nothing lost would give about +0.4 to +0.5 s.
- Reproduced without a person: `PTTRapidPressHarnessTests` with
  `TEST_RUNNER_QUIP_PTT_HARNESS_OLD_MAC_LIMIT=1`: 29 chunks dropped over ten
  presses, a hole in every press, one press without its final chunk (resolved by
  the 8 s timeout). Without the limit: all ten whole.
- This is the likely cause of Q-102 (Mac text missing words), Q-101 (final chunk
  lost) and the dictation that was transcribed but never typed. None of the
  three is confirmed on the live Mac yet.

Also measured, and ruled out as the cause: Whisper itself. Five synthetic
sentences through the real model with the first 150 ms or 300 ms cut off lose
only the first word or two, and half a second of silence in front lets it
recover a word cut at 150 ms. The model was not what dropped 14 characters.

### Commits

- `af191ca` fix(shared): lock on the pre-roll ring buffer (a real data race,
  found by reading; not shown to cause anything seen).
- `7e88516` fix(mac): `InboundRateLimiter`: audio chunks 60 a second, everything
  else 10; drops logged once per second (`rate limit: dropping type=…`).
- `0ace3f0` test(ios): the harness, and two test seams
  (`WebSocketClient.audioChunkSink`, `SpeechService.authorizeForTesting()`).

### Gate and install state

- Gate: harness 24 + 49, QuipMac 1487 (1 skipped), QuipiOS 1592 (1 skipped).
- Mac `/Applications/Quip.app` = `7e88516`, launchd, started 01:01:59Z, Whisper
  ready 01:03:31Z (cold load 92 s).
- Phone = `0ace3f0`, installed 01:05:56Z. The app closes on install; it had not
  reconnected when this was written.
- Stale builds removed; `mdfind` finds only `/Applications/Quip.app`.

### Still to do

- Read the next real dictations (the owner's normal use is enough):
  `audio_s` about 0.4 s above `recv_ms`/1000, no `purged`, no `rate limit:`
  line, no `why=mac-shorter`.
- Skepti Cal's read of `af191ca`, `7e88516`, `0ace3f0` was running when this was
  written; `cfcedd6` and `fe73e1b` were never reviewed.
- QuipWindows has the same limit of 10 (`ws_server.rs`), unchanged.
- A press still sends on the connection it started on after a mid-press swap.

## Addendum 9, 2026-12-09 UTC (the reviewer's read of the rate-limit work)

Skepti Cal read `af191ca`, `7e88516` and `0ace3f0`. Verdict: **SHIP WITH
FOLLOW-UPS**, no correctness bug in the limiter or the lock. Every count in the
`7e88516` message matched the reviewer's own recount. Builds were forbidden to
the reviewer, so the gate counts and harness numbers were not rechecked.

### What the reviewer corrected

- **Addendum 8 overstates the cause.** It reads as if the limit explains all of
  Q-101. Of the 5 purged dictations, 2 were the socket lost mid-press
  (`Connection reset by peer` 23:08:08Z; `dedup: dropping older connection`
  00:08:15Z). Those are a separate fault and are not fixed.
- Of the two dictations transcribed but never typed, the 84-character one
  (23:08:23Z) was the phone bug fixed in `736899a`; only the 36-character one
  (00:08:33Z) fits the limit.
- The "+0.4 to +0.5 s with nothing lost" baseline is from the simulator only.
  No `ptt preroll` or `sent=` line exists in `phone.log` yet.
- The new drop log line took the peer's message type unsanitised, before the
  PIN check (my defect in `7e88516`).

### Commits

- `0a503ba` fix(mac): the log line only after the PIN check, type cleaned
  (`InboundRateLimiter.logSafe`), `from=` added, 3 drops a second logged,
  other messages 20 a second (was 10, by reading, not measured), a clock set
  back starts a new window, comments and CLAUDE.md reworded to "likely",
  QuipWindows comments corrected.
- `23a4f8b` test(ios): seams and harness inside `#if DEBUG`, upper bound on
  audio per press.

### State

- Gate: harness 24 + 49, QuipMac 1490 (1 skipped), QuipiOS 1592 (1 skipped),
  QuipWindows cargo 638. Win32 UI tests skipped.
- Mac `/Applications/Quip.app` = `23a4f8b`, launchd, installed 01:26Z.
- Phone = `0ace3f0` (installed 01:05:56Z). Not reinstalled: `23a4f8b` differs
  from it only in test code. The app closed on that install and had not
  reconnected by 01:26Z, so no dictation has run on either fix.
- `eb-branch` = `origin/eb-branch`. Stale builds removed.

### Open

- Confirm from the owner's normal use, without asking for a test: `audio_s`
  about 0.4 s above `recv_ms`/1000, no `rate limit:` line, no `purged` without
  a connection event next to it.
- Socket lost mid-press (board Q-101, open part).
- No cap on audio chunk size; `send_text` has no ack or retry; QuipWindows
  still limits everything to 10 a second.
- `cfcedd6` and `fe73e1b` have still not had a reviewer's read.

## Addendum 10, 2026-12-09 UTC (confirmed live; the next tickets)

The owner, after the model switch to Opus: "go to the next ticket that's
logical for the next improvement and make sure you're doing all the testing
and Bug fixes on the way improve the app".

### Confirmed live

The Mac rate-limit fix (`7e88516`, `0a503ba`) held on the owner's normal use:
34 dictations from 02:21Z, 0 `purged`, 0 `rate limit:` lines, 0 unsent.
24 had the full pre-roll; the 10 short ones all had `ptt preroll buffers=0` (first written as 26 and 8; the reviewer recounted).

### Commits

- `faf9c1f` fix(ios): diagnostics for an empty pre-roll (`armed=`, `running=`,
  `ring_total=`, `newest_age_ms=` on `ptt preroll`; `ptt armed/disarmed/arm
  failed`; engine configuration-change log). No behaviour change.
- `af52993` fix(ios): `RemoteChunkDelivery`: final chunk rescued onto the
  phone's other connection when the press's own drops, else the press ends at
  once from the captions; late send errors counted (`failed=`). 6 tests.
- `978f218` fix(ios): `HardwareButtonHandler.rearmIfMonitoring()` on
  `didBecomeActive`. Cause seen once: `ptt arm failed: engine did not start`
  at 07:52:54Z on return to the app. 2 tests.

### State

- Gate: QuipiOS 1601 (1 skipped). Harness rerun on the simulator after
  `af52993`: ten presses whole.
- Phone = `978f218`, installed 08:02:56Z (it was not connected).
- Mac = `23a4f8b` (unchanged).
- One gate run reported a harness-suite failure once with both test suites
  green; three reruns passed; which check failed is not known.
- Another session works in `~/Projects/Quip-wt-win-ratelimit` (branch
  `win-rate-limit`, `c84b947`, QuipWindows Q-103). Not touched.
- Skepti Cal's resume on `faf9c1f`/`af52993` stopped on a usage limit; a
  fresh reviewer was reading all three when this was written.

### Open

- Confirm from normal use: no `ptt preroll buffers=0` after returning to the
  app, and how often `final=rerouted|lost` appears.
- The rescue needs a second live connection to the same Mac; how often the
  phone has one is not known.

## Addendum 11, 2026-12-09 UTC (reviewer's read of the phone commits, and a privacy fix)

Reviewer (fresh agent; the old one hit its usage limit) on `faf9c1f`,
`af52993`, `978f218`: **SHIP WITH FOLLOW-UPS** each. Acted on in `0f0f31f`:

- The `ptt arm failed` line `978f218` cited was at a launch, which its
  `didBecomeActive` re-arm does not cover; and 3 empty pre-rolls came
  mid-session (an engine stopped while marked armed, which `arm()` skipped).
  Now `arm()` restarts a stopped engine, retries a failed start twice,
  re-arms after a configuration change and at the end of a press;
  `startForwarding` starts an armed-but-stopped engine.
- `af52993` could send a final chunk to a different Mac (the phone's other
  client is usually another Mac). Reroute removed; a final chunk that cannot
  be sent still ends the press at once from the captions.
- Counts corrected: 10 of 34 without pre-roll, not 8.

The automated security review of `0f0f31f` found that the new automatic
re-arms could turn the microphone on after the app disarmed it for the
background. Fixed in `7b73c2f` (`wantsArmed` intent flag, generation counter
for retries; `armAction(wanted: false)` is always `.none`, tested). `0f0f31f`
was on the phone from 08:14Z to 08:18Z, not connected to the Mac.

State: phone = `7b73c2f` (08:18:26Z); Mac = `23a4f8b`; QuipiOS 1602 tests
(1 skipped); microphone harness on the simulator: ten presses whole. Not
tested on a device: an engine that fails or stops (the simulator's never
does).

## Addendum 12, 2026-12-09 UTC (Q-95 follow-up: stale push registrations)

With the phone idle and the dictation fixes waiting on live use, the next
ticket was Q-95's follow-ups. `44ffc02` drops push registrations not refreshed
for 30 days (the phone re-registers at every launch), at load and before each
push. Mac installed 08:58Z: 18 of 19 rows dropped (135 to 217 days old,
including `80D4075B`, which APNs still accepted, so a push could reach the
phone twice); only `4294A09D` remains. Backup of the old list (tokens and
their preferences, mode 600):
`~/Library/Application Support/Quip/backups/push-devices-2026-12-09-before-prune.plist`.
QuipMac 1494 tests (1 skipped). Not reviewed by an independent reader yet.
Still owed by the owner: whether the lock-screen banner arrives.

