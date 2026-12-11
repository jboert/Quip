# Session handoff — 2026-12-11 (Mac live layout sync)

## Commits (eb-branch, pushed)

| Hash | Why |
| --- | --- |
| `65128c1` | Spec: two-way live sync between the Mac layout preview and real windows |
| `a8f5675` | Feature: Live toggle, one `apply` path for all arranges, `WindowObserver` (AXObserver per pid), `LayoutState` app-wide, read-back, loop guard, `layout.log` |
| `7bf4450` | 20 unit tests for rules, loop guard, apply path |
| `bd01852` | Spec updated with the reviewer's 14 kickoff findings as binding decisions |
| `2a05b55` | Only `WindowObserver.shared` may register AX observers (unretained-pointer safety) |
| `b79f4f6` | Guarded poll keeps real moves; `interactingWindowId` can no longer stick after a cancelled gesture |
| `ea40167` | Tests no longer touch the real CG window list or mouse |
| `059fa0f` | Spec "Known costs": shared AX queue, visible-frame shift of old presets |

Gate on `059fa0f`: `tools/check.sh --since 65128c1` → QuipMac 1516 tests, 0 failures; harness green; iOS skipped (no iOS change). Independent reviewer verdict: ship (two nits left: delayed gesture-state clear, hand-tuned 1.5 s guard).

## Install state

- Mac `/Applications/Quip.app`: 1.6.0, build 1864, commit `059fa0f`, Developer ID D2PM6R797Q, installed 10:16 via `tools/install-mac.sh`. Quip relaunched at 10:17:04 (likely macOS reopening after an Accessibility re-grant; not confirmed).
- iPhone: not touched this session (feature is Mac-only).

## Verified on hardware vs install-only

| Behaviour | State |
| --- | --- |
| Preview seeds from real window positions (Live on) | Seen on hardware: screenshot of the Quip window matched real iTerm2 bounds |
| Preview tile drag/resize moves the real window | Install-only — not observed |
| Real window move updates tile (~0.5 s) | Install-only — not observed |
| Order unchanged by screen moves, second-display drop, cancelled-drag recovery, Live off = no moves | Install-only |
| `layout.log` failure lines | None written so far |

## Open threads

1. **Owner: "doesn't appear to be working" and "it's not intuitive."** Asked what they tried and expected; no answer yet. Likely UX problems seen in the screenshot:
   - Live toggle is an unlabeled ↻ icon next to "Custom"; easy to miss.
   - "Columns" stays highlighted while the preview shows the real (non-column) placement, so the mode picker lies.
   - Overlapping real windows show as overlapping tiles.
2. **Unanswered spec question:** the owner's original sentence ended at "two windows shouldn't mimic…". The spec reads it as "never chase each other"; it may have meant "never overlap" (resize pushes/shrinks the neighbour). Overlap visible on hardware makes this more likely.
3. Leftover branch `worktree-agent-a8d3c4f7ffb16e90a` (agent worktree base, reported unmerged by git); not force-deleted.

## Resume

Fresh session: "Read docs/superpowers/handoffs/2026-12-11-session-handoff.md, ask the owner what felt unintuitive in the Mac Live layout and whether 'two windows shouldn't mimic' meant no overlap, then fix the Live toggle label / mode-picker state accordingly."
