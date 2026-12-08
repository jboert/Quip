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
