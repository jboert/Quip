# Mac layout preview ↔ real windows, live, both ways

Date: 2026-12-11 · Status: amended by lead decisions (see "Lead decisions" below, which win over anything above them) · Scope: QuipMac only

## Intent

The owner arranges terminal windows (for example five iTerm2 columns side by
side) from the Quip Mac app's layout preview.
Today the preview is a plan: dragging or resizing a tile changes the picture,
and the real windows move only when Arrange is pressed. Moving a real window
on screen changes nothing in the preview. The owner wants the two to be one
thing:

1. **Preview → screen.** Drag or resize a tile in the preview, and the real
   window moves and resizes to match, and stays that size.
2. **Screen → preview.** Move or resize a real window with the mouse, and the
   preview tile follows.

This fits the product goal of mobile continuity ("know your place"): the Mac's
picture of the layout should be the truth, not a wish.

## Goals

- G1. A finished tile drag (reorder) or resize handle drag in the preview
  applies to the real window(s) on release, with no Arrange press.
- G2. A real window moved or resized on screen updates its preview tile within
  about 0.5 s of the user letting go.
- G3. The size a window ends up at is the size the preview shows. When an app
  refuses the exact size (minimum size, iTerm's character-cell snapping), the
  preview shows what the window really did, not what was asked.
- G4. No feedback loop: Quip's own move must not be read back as a user move
  and re-applied, and two windows must never chase each other.
- G5. Arrange, presets, "Reset sizes" and the layout modes keep working.

## Non-goals

- The phone's layout view (`WindowRectangle` drag, §40). It already gets real
  window bounds from the Mac's `layout_update`; anything it gains here is a
  side effect, not a goal.
- Moving windows between displays from the preview. A window dragged onto
  another display on screen leaves this display's preview (see Behaviour).
- Persisting hand-placed frames across a Quip relaunch. `customFrames` is
  `@State` today and stays so; saved presets remain the way to keep a layout.
- QuipLinux / QuipWindows parity (not this team's lane).

## Anti-goals (a failure even if it "works")

- Windows jitter, snap back, or fight the mouse while the user is dragging a
  real window.
- A move in the preview shoves some *other* window the user did not touch.
- A main-actor hang: AX calls are slow on a busy Mac (Quip "crashes" are hangs,
  see project memory). Nothing added here may block the main actor on an AX
  round trip per frame.
- A silent no-op when the Accessibility grant is gone. Same alert Arrange uses.

## How it works today (what this changes)

- `QuipMac/Views/LayoutPreview.swift` draws tiles from `frames`
  (`MainWindow.currentFrames`: preset frames, overridden per window by
  `customFrames[id]`, all `NormalizedRect` in the selected display).
  Reorder drag calls `onReorder` → `WindowManager.swapOrder`. Resize handles
  write `customFrames[id]` via `LayoutResize.resize`.
- `MainWindow.arrangeWindows()` (`QuipMac/Views/MainWindow.swift:572`) turns
  `currentFrames` into CG rects for the selected display
  (`WindowManager.cgFrame(for:)`) and calls
  `WindowManager.arrangeWindows(frames:)` → `moveAndResize(pid:windowNumber:to:)`
  over AX, then `refreshWindowList()` 0.3 s later.
- Real bounds land in `ManagedWindow.bounds` from the 2.0 s CG window poll
  (`QuipMacApp.swift:865`). Nothing compares them to the preview.
- The same frame→CG loop is duplicated in `MenuBarView.swift:487` and
  `QuipMacApp.swift:3134` (phone-triggered arrange).

## Approaches

**A. Poll-only.** On each 2.0 s poll, compare `bounds` to the preview frame and
write `customFrames`. Preview → screen calls the existing arrange on release.
Cheap, no new AX plumbing. Lag of up to 2 s on screen → preview, and the poll
cannot tell "user is mid-drag" from "user let go", so a slow drag can be
captured half-way.

**B. AX observers + poll fallback (recommended).** One `AXObserver` per watched
app pid, subscribed to `kAXMovedNotification` / `kAXResizedNotification` on
each enabled window. Notifications are debounced (settle ~250 ms after the
last one) so a mouse drag is read once, when it ends. The 2.0 s poll stays as
the backstop for apps whose AX notifications are unreliable and for missed
events. Preview → screen goes through one shared apply function.
Costs: observer lifecycle (windows come and go, apps relaunch), and run-loop
sources on the main run loop, but the callbacks are cheap and the AX reads
they trigger are off the main actor.

**C. Preview becomes a pure mirror.** Drop the plan/actual split entirely:
tiles are always drawn from real bounds, presets are one-shot "apply" buttons.
Cleanest model, but it removes the ability to sketch a layout before applying
it and rewrites the preview, sidebar and preset code at once. Too large a
change for the ask.

**Pick: B.** It is the only one that meets G2's half-second bar without
capturing mid-drag states. Builder's call unless the owner says otherwise.

## Behaviour

### Live sync switch

A "Live" toggle beside the existing drag-to-resize toggle in the layout
toolbar, **on by default**. Off = today's behaviour exactly (plan + Arrange).
The switch exists so the owner can still sketch a layout without moving
anything. Icon-only per the compact-UI rule, with an accessibility label.

### Preview → screen (G1, G3)

- **Resize handle released:** apply that one window's frame.
- **Reorder drag released:** `swapOrder` as today, then apply the two windows
  whose slots changed. Only those two.
- During the drag nothing is applied (no per-frame AX calls; anti-goal on
  hangs).
- Apply = one new `WindowManager.apply(frames:reason:)` that the three
  existing arrange call sites also move onto, so the frame→CG conversion lives
  in one place. It records each target as an **expected frame** (see loop
  guard) and runs the AX work off the main actor.
- **Read-back:** ~300 ms after applying, read the window's real AX frame. If it
  differs from the target by more than 2 pt on any edge (minimum size, cell
  snapping), write the real frame into `customFrames[id]` so the preview shows
  the truth (G3). This is what "stay sized correctly" means in practice: the
  preview never claims a size the window does not have.

### Screen → preview (G2)

- On a settled move/resize notification for an enabled window on the selected
  display, convert its real frame to a `NormalizedRect` in that display and
  write `customFrames[id]`. `layoutMode` is left alone; `currentFrames`
  already lets `customFrames` override any mode.
- ~~**Order follows position**~~ dropped (lead decision 4): screen events
  never change the order.
- **Moved to another display:** the window keeps its id, its `customFrames`
  entry is removed, and it drops out of this display's preview, the same as
  the existing off-display handling.
- **Minimised / closed:** existing window-list handling; its `customFrames`
  entry is dropped with it.

### Loop guard (G4)

- Every apply registers `expected[id] = (frame, deadline = now + 1.5 s)`.
- A move/resize notification for that id before the deadline, whose frame is
  within 2 pt of the expected frame, or of what the app snapped it to on
  read-back, is Quip's own and is consumed: no write to `customFrames`, no
  re-apply.
- Screen → preview never triggers an apply. Only a preview gesture, Arrange, a
  preset or a phone arrange command applies frames. That one rule makes a
  chase between two windows impossible: nothing ever moves a window in
  response to another window moving.
- While the user is dragging inside the preview, incoming screen notifications
  for the window being dragged are ignored.

### Failure handling

- Accessibility not granted: the toggle stays on, and each apply raises the
  same alert `ArrangeOutcome` raises today. No silent no-op.
- AX move fails for one window (window closed mid-apply): one line per failure
  via `QuipLog` to a new `~/Library/Logs/Quip/layout.log` (path added to
  `LogPaths.swift` and the CLAUDE.md log list), in the `injection.log` style:
  `LAYOUT_APPLY failed window=<id> app=<app> reason="…"`. Successes are not
  logged.
- An observer that cannot be created for a pid (app not AX-enabled) falls back
  to the 2.0 s poll for that pid, logged once.

## Constraints

- Swift 6 language mode on QuipMac: AX observer callbacks are C function
  pointers; state they touch must be isolated correctly (build with
  `xcodebuild`, SourceKit under-reports).
- Deployment target macOS 14.
- Do not rebuild/reinstall the Mac app more than needed: each rebuild can drop
  the Accessibility and Screen Recording grants this feature depends on.
- Install with `tools/install-mac.sh` (launchd owns Quip).

## Tests

- Unit (no AX): normalised ⇄ CG conversion for a non-primary display; loop
  guard consumes an echo inside tolerance and deadline, passes a real user
  move outside either; order-follows-position swap; read-back replaces a
  frame only beyond the 2 pt tolerance; reorder applies exactly two windows.
- `WindowManager` apply path behind a protocol so tests can record calls
  instead of moving real windows.
- Manual, on the owner's Mac, once: five iTerm2 columns; drag a preview edge,
  drag a real window, drag a real window over its neighbour's slot, drag one to
  the second display, toggle Live off and confirm nothing moves.

## Left to the builder

- Debounce and tolerance numbers (250 ms settle, 1.5 s expected-frame
  deadline, 2 pt) are starting points; tune on hardware.
- Where the observer manager lives (new `WindowObserver` service vs inside
  `WindowManager`); `WindowManager.swift` is already 2,400 lines, so a new file
  is preferred.
- Toggle icon choice.

## Open question for the owner

- The 2026-12-11 request trailed off at "two windows shouldn't mimic…". This
  spec reads it as "two windows must not mirror or chase each other" (G4). If
  it meant something else, for example that two windows must never overlap
  when one is resized, that is a different rule: resizing one tile would push
  or shrink its neighbour. Not in this spec until confirmed.

## Lead decisions (2026-12-11, binding)

Adopted after review of this spec against the code. Where they disagree with
the sections above, these win.

1. Apply never trusts `ManagedWindow.bounds` (the stale 2 s poll) and never
   falls back to the app's first AX window. The target is resolved from
   `liveBounds(for:)` plus `resolveAXWindow`; ambiguous or no match is logged
   (`LAYOUT_APPLY failed … reason="ax-match-…"`) and skipped.
2. `customFrames`, `layoutMode` and `selectedDisplayId` (and the custom
   template) move from `MainWindow` `@State` into an app-wide
   `@Observable @MainActor LayoutState`, so screen → preview works with the
   main window closed.
3. A live reorder swaps the two windows' effective rects
   (`customFrames[a] = rect(b)`, `customFrames[b] = rect(a)`), swaps order
   for numbering, then applies both. Frames are keyed by id, so `swapOrder`
   alone does nothing once frames are custom.
4. In Live mode the preview is seeded from real bounds for every enabled
   window on the display, so drawing no longer depends on order. "Order
   follows position" is dropped: screen events never call
   `swapOrder`/`setOrder` and never flip `usesManualOrder`.
5. One coordinate space both ways: the display's `visibleFrame`, flipped
   through `cgRect(forDisplayFrame:primaryFrame:)`, for frame → CG and
   CG → frame. Main-window Arrange output therefore sits below the menu bar
   (about 25 pt lower than before; accepted). Save Layout with Live frames in
   a non-custom mode saves as `.custom` with the frames.
6. Display membership and normalisation use `ManagedWindow.displayID` /
   `DisplayGeometry` + `cgDisplayRects()`, not `windows(for:)` (wrong flip).
   Unit test: a secondary display above the primary.
7. Only preview-initiated applies (main window: gestures, Arrange, presets,
   layout tab, Reset sizes) register expected frames. Phone and menu-bar
   arranges register nothing; their results reach the preview as ordinary
   screen moves. Their targeting stays as before (full display frame).
8. AX write order: size, position, size. The guard compares the frame re-read
   after settle, not per-notification frames. Screen → preview commits only
   with the mouse button up (`NSEvent.pressedMouseButtons & 1 == 0`); otherwise
   the settle is re-armed.
9. An AX notification is mapped to a window by reading the element's frame
   after settle and matching it against the live bounds of that pid's tracked
   windows with `resolveAXWindow` tolerances; ambiguous is ignored.
10. AX messaging timeout about 0.25–0.5 s on elements used. AX reads, writes
    and read-back run on one serial queue; pid and window number are copied on
    main first. The post-apply refresh uses the off-main fetch + apply pair the
    poll uses, not main-thread `refreshWindowList()`.
11. One `AXObserver` per pid on the application element:
    `kAXWindowMovedNotification`, `kAXWindowResizedNotification`,
    `kAXUIElementDestroyedNotification`. Reaped against the snapshot's pid set,
    run-loop source removed on reap. Context reaches the long-lived manager
    through `Unmanaged`; the callback uses `MainActor.assumeIsolated`.
12. Live on (at launch or toggle-on) seeds frames from real bounds and never
    moves windows. In Live mode, preview actions apply immediately: switching
    layout tab or template, applying a preset, and "Reset sizes" (clears the
    frames, then applies the preset).
13. `clampToDisplay` behaviour for windows hanging off an edge is accepted.
14. Preview aspect ratio: out of scope.

## Known costs (accepted at final review, 2026-12-11)

- **One hung app delays all live sync.** Every live-layout AX read, write and
  read-back runs on one serial queue, and each round trip to an app can wait
  up to the 0.5 s messaging timeout. An app that stops answering therefore
  holds up applies and settle reads for every other window behind it, by up
  to 0.5 s per call to it, until it answers or quits. Nothing blocks the main
  actor.
- **Old custom presets land lower and shorter.** Presets saved before this
  change were laid out in the display's full frame; they are now applied in
  the visible frame (below the menu bar, beside the Dock), so their windows
  sit about 25 pt lower and come out shorter by the menu bar's height (plus
  the Dock's, when it is at the bottom).
- **"Reset sizes" is nearly always visible with Live on.** Live mode gives
  every enabled window on the display its own frame, and the button shows
  whenever any window has one. With Live on it means "lay the windows out by
  the selected preset now".
