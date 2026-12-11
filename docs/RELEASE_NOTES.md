# Release Notes — eb-branch → 2026-12-11 (Mac live layout)

Mac-only batch (`65128c1..1015ea6`). No `Shared/` or iOS change: rebuild the
Mac only. Installed and running on the owner's Mac as 1.6.0 (build 1869,
`1015ea6`). Earlier notes follow below.

## Features

### Live layout: the Mac preview and the real windows move together
- **Live switch** (`↻ Live`, beside the layout modes, on by default, kept
  across launches). On: a preview change moves the real windows when the drag
  ends, and moving a real window moves its tile about 0.5 s after the mouse
  is released. Off: the preview is a plan until **Arrange**, as before.
- **Drag a tile to empty space** and the window moves there at the same
  size, kept on the display. **Drop a tile on another** and the two windows
  swap places and sizes. Resize handles (Custom → Drag to Resize) move the
  real window on release.
- **Arrange with Live on** lays the windows out by the selected layout
  (Columns, Rows, Grid, Custom). Picking a layout, applying a preset, or
  Reset sizes applies at once.
- **Read-back:** when an app refuses the exact size (iTerm's cell grid,
  minimum sizes) the preview shows where the window really landed.
- Screen moves never change the window order and never move another window,
  so two windows cannot chase each other.

### Under the hood
- One move path, `WindowManager.apply(frames:on:area:reason:)`, used by
  Arrange, presets, the preview, the menu-bar Arrange and the phone's
  arrange. Accessibility calls run off the main thread on one serial queue
  with a 0.5 s timeout.
- `WindowObserver`: one `AXObserver` per app (window moved / resized),
  settled after 250 ms with the mouse up; the 2 s poll covers apps without
  one. `LayoutState` holds the layout app-wide, so sync works with the main
  window closed.
- New log `~/Library/Logs/Quip/layout.log`: `LAYOUT_APPLY failed …` per
  window that could not be moved, `LAYOUT_OBSERVE failed …` per app left to
  the poll. Successes are not logged.

## Fixes
- **Windows jammed into part of the screen.** An enabled window on another
  desktop or minimized took a layout slot it could never fill, so five
  visible windows got ten 344 pt columns on the right half of a 3440 pt
  display. Only on-screen windows get a slot now (`ebdbcfb`). This predated
  the live layout work.
- **Moves no longer grab the wrong window.** Applies match each window by its
  live position, size and title and skip (with a log line) when unsure; the
  old fallback moved the app's first window. Affects the menu-bar and phone
  arrange too.

## Behaviour changes to know
- Main-window layouts use the display's visible area (below the menu bar,
  beside the Dock): windows land about 25 pt lower than before, and older
  saved custom presets come out slightly lower and shorter.
- With Live on, "Reset sizes" shows almost all the time (every window has
  its own frame).
- One hung app slows all live moves (shared queue, 0.5 s per call to it).

## Not yet verified on hardware
Real-window → tile timing for iTerm2 and Terminal, iTerm cell snapping
against the 2 pt tolerance, a preview drag cancelled mid-way, and a drag onto
a second display. Unit-tested only (1521 Mac tests green).

Spec: `docs/superpowers/specs/2026-12-11-mac-live-layout-sync-design.md`.

---

# Release Notes — eb-branch → 2026-10-09

For Jakob. Summarizes what eb-branch adds since the last push (`e5ed6ee`,
2026-10-07). Pull `eb-branch`. Earlier notes (2026-06-28) follow below.

> **Rebuild both peers.** Three things in this batch change the **Shared/**
> wire contract, all additive and optional: `PreferencesSnapshot.savedAt`
> (settings backups carry a stamp), `quip_option_labels` + `mutable-content`
> on waiting pushes, and `PushCoalescer.Wait.agentName` feeding the alert
> subtitle. An old Mac drops `savedAt` on re-encode, after which the phone
> treats that Mac's backup as unstamped and keeps its own settings (safe, but
> no restore from that Mac). The iOS app gains a **Notification Service
> Extension target** (`QuipNotificationService`, embedded); run
> `xcodegen generate` in `QuipiOS/` before building.

## Features

### Push: fewer, readable, answerable alerts (Q-56, Q-57, Q-60)
- **Batching (Q-56).** A window pushes once per prompt after it has waited
  10 s; windows that start waiting together share one alert (8 s bundle);
  one APNs collapse id per Mac. The owner had measured ~90 pushes an hour.
- **Answer from the alert (Q-57).** Categories `waiting.yn` (Yes, No, Reply),
  `waiting.12` / `waiting.123` (numbers + Reply), `waiting.1234`,
  `waiting.text` (Reply only), `waiting.many` (bundle, no actions). A button
  sends `quick_action` with the prompt fingerprint; Reply sends `send_text`
  with Return and requires an unlocked phone. `PushAnswerQueue` keeps an
  answer the phone cannot send yet (app killed from the lock screen), wakes
  the connection, sends on auth, for 10 minutes; after 25 s unreachable it
  posts "Couldn't reach your Mac". The notification delegate is installed in
  `didFinishLaunching`, so a cold-launch tap is never lost.
- **Descriptive alerts (Q-60).** Title = project, subtitle = who is asking
  with the call to action (`Claude is asking · hold to answer`), body = the
  question line (prompt text now **on by default**; an explicit off still
  wins) plus the answer legend (`1 Yes · 2 Yes, don't ask again · 3 No`).
  A wait with nothing to answer goes out passive and silent. The Mac marks
  numbered prompts `mutable-content` with `quip_option_labels`; the new
  **Notification Service Extension** registers a per-alert category so the
  long-press buttons read `Yes / Yes, don't ask again / No` instead of
  `1 / 2 / 3`. Registration merges on both sides (static set + up to 12
  recent dynamic categories) so neither the app nor the extension wipes the
  other's buttons. Alert text passes `SecretRedactor`.
- **Push diagnostics (Q-55).** The phone's Mac Permissions row says why
  pushes are off ("Push on Mac — missing Key ID"); Team ID defaults to the
  signing team; the Key ID rides on the key item (fixes the key/kid desync).
- Simulator-verified: lock-screen Yes with the app killed, Reply, the
  unreachable alert and the flush on relaunch. **Not yet seen on hardware:**
  the labelled buttons over real APNs (`simctl push` never runs a service
  extension).

### Phone: pins, card menu, colours, settings that stick (Q-58, Q-61, Q-62, Q-63)
- **Pinned window is first, top left (Q-58).** The phone honoured only its
  own drag order and ignored `isPinned`; now pins float to the front
  (`PhoneWindowOrder.display`), and the Mac lines a new pin up after the
  existing ones (`WindowPinOrder.placingNewPin`). Pinning from the phone
  also drops any free-drag position saved for that card and forces an
  arranged mode, the two things that could keep a pinned card in place.
- **Card menu you can find (Q-61).** Every card has a ⋯ button in its colour
  that opens the long-press menu; **Color** is a submenu of ten named
  swatches with the current one checked, plus Custom… and Reset. The ⋯
  hides on narrow cards (horizontal mode) and from VoiceOver, so the card
  stays one button with its actions rotor.
- **Design-audit fixes (Q-62).** Card titles in the text colour (four
  palette colours failed AA as text on their own tint), secondary line at
  full alpha, 44 pt tap targets on the prev/next chevrons without changing
  the row width, the mic as the only tinted tile in the main row (amber;
  red now means "no mic" only), "Loading windows…" between auth and the
  first layout instead of "No windows" + New Window. Full audit:
  `docs/superpowers/2026-10-09-ios-main-screen-design-audit.md`.
- **Settings survive updates (Q-63).** Every restore (iCloud at launch and
  on change, the Mac's copy on every auth) used to overwrite UserDefaults
  with no age check, so an older backup won and the quick row came back in
  its old order. Backups carry `savedAt`; the phone stamps its own edits and
  applies only a newer copy (`PreferencesFreshness`). Verified on the
  simulator against a deliberately stale backup: the old build reverted, the
  new one keeps the edit.
- **PIN field after a rejected PIN.** A saved PIN the Mac no longer accepts
  left the bar on "Authenticating…" with nothing to type into; the field
  now appears with the error.
- **Broadcast beside the mic.** The main row has a broadcast icon tile
  next to the mic (same sheet); the full-width bar is off by default and
  stays a toggle in Settings → Main Row Buttons. Search slash commands from
  the long-press palette (US-105).
- **Hold and drag to rearrange the keyboard (Q-65).** Hold any button in
  the main row or the quick row for 0.35 s, it lifts; drag it to a new slot
  and the others slide aside; release and the order sticks (main row in
  `mainRowOrderJSON`, synced in the preferences backup; quick row in the
  existing slot list). Dragging past the mic moves a button to the other
  side of it; the mic itself stays put. Release without moving and the
  button's hold action runs as before: Arrange realigns, Keyboard pastes
  the iPhone clipboard, a prompt pill pastes and submits, a slash pill opens
  the slash palette (now a sheet, since a context menu cannot share the long
  press). Touch handling for these rows moved to UIKit recognizers; the
  SwiftUI Buttons stay for VoiceOver. The row also measures itself and
  shrinks its tiles in proportion when every button is on, so it can no
  longer run off the screen edge.
- **Slash palette: most-used first, more commands (Q-66).** Holding a slash
  pill lists your most-used slash commands at the top (use decays over a
  week, so what you use now wins); the Search sheet follows the same order.
  The order is backed up with your prompt usage, so a reinstall keeps it.
  New built-ins in the palette: `/superpowers:brainstorming`,
  `/superpowers:writing-plans`, `/superpowers:executing-plans`, `/resume`,
  `/model`, `/context`. Add any other with Quick Buttons → + → Custom Button.
- **Edit a keyboard button where it is (Q-67).** Hold a quick-row button
  still and a menu opens: **Edit…** (its label, action and color),
  **Remove from Row**, plus
  **All Slash Commands…** on slash buttons and **Paste & Send** on prompt
  buttons (those were the hold itself before, so nothing is lost). Hold and
  move still drags. In Settings → Quick Buttons, tapping any Row Order entry
  now opens the same edit form (it used to do nothing). Editing a built-in
  turns it into your own custom button in the same spot, with its color,
  and the edit form's preview shows that color. Changing only the color
  leaves a built-in as it is. Prompt buttons, whose **Edit…** opens the
  prompt, keep **Color…** in the menu. **Edit…** on a prompt
  button opens the prompt editor (the Mac saves it, as from the Prompts
  hub). Slash group pills (`/x…`) keep their own menu. VoiceOver reaches
  the slash palette as a named action on slash buttons. Phone only, no Mac
  change, no new synced field.
- **Add a spacer from the keyboard (Q-68).** The hold menu has **Add Spacer
  After**: a gap appears right after that button, and you drag it to move
  it. Hold a gap for **Add Spacer After** (a wider gap) or **Remove from
  Row**. Gaps are still invisible, but now as tall as a button, so a finger
  can find them.
- **Send a button to another window (Q-51).** The hold menu has **Send
  to…**: pick a terminal (the current one is listed first and marked) and
  the button or prompt goes there while you stay on your window. Text that
  a tap only types, and prompts, get a Press Return switch (on by default).
  A short note confirms "Sent to api". **Remove from Row** now shows
  "Removed Y · Undo" for 8 seconds; tap the note to put it back. A photo
  waiting to be sent is not attached to a Send to…; it stays for the
  current window. In the **Prompts** list, swipe a prompt right for Send
  to…, Paste and Send or Broadcast…, and left for Delete…, Hide and Edit…;
  holding it lists every action. `{{folder}}` fills from the window it is
  sent to. The **Slash Commands** search list works the same way: hold a
  command for Send, Send to…, Pin to Row or Remove from Row, and Edit…
  (your own commands); swipe right for Send to…, left to pin, remove or
  edit. A pin marks the commands already in the row.
- **Prompts for one project (Q-69).** In the prompt editor, **Projects →
  Only show in <folder>** (or type another folder name) limits a prompt to
  windows of that project. The prompt selector lists prompts with no
  project everywhere, and a project's prompts only when the selected
  window's folder matches; the rest fold into **Other Projects (N)**, so
  nothing is lost. A small badge on the row names the project. Stored as a
  `project:<folder>` tag in the prompt file on the Mac, so no Mac update is
  needed. A VibeCut prompt keeps its projects when the next sync replaces
  its text (that part needs the updated Mac app).

### Broadcast and minimize (Q-49, Q-53)
- **Broadcast (US-106 to US-116).** Suggestions and a Most-used shelf,
  library prompts filled per window through `paste_prompt`, Broadcast from a
  prompt row or as a quick button, Press Return toggle, delivered N-of-N with
  retry, `quip://broadcast`. Mac: `paste_prompt` acks (`send_text_ack`),
  `error.messageId` so a failed target fails at once, `raiseWindow` so a
  broadcast no longer flashes every iTerm2 window; `{{clipboard}}` reads the
  user's own text; Terminal.app raises stay on the serial AppleScript queue.
- **Minimize from the phone (Q-53, GH #39).** `minimize_window`,
  `WindowState.isMinimized`, a tray above the grid while anything is
  minimized, Minimize/Restore in the card menu; restore via `select_window`.

### Mac: SwiftUI review applied as a Ralph PRD (Q-59, US-001 to US-007)
- One WebSocket port constant (`WebSocketServer.listenPort`), not a dead
  setting. Layout presets: save, apply, rename, delete (`LayoutPresetStore`).
  Menu-bar Arrange says why it did nothing (`ArrangeOutcome`). QR, Keychain,
  disk and `getifaddrs` work out of view bodies. Every icon button named,
  row actions reachable without a pointer, Reduce Motion honoured.
  Structured concurrency and current APIs in the views. Settings split one
  file per pane under `QuipMac/Views/Settings/`.

### Build and tests
- Every build stamps its commit and build time into Info.plist
  (`QuipBuildCommit`, `QuipBuildDate`, shown in Settings and the Mac menu
  panel); `-dirty` when tracked files differ from HEAD at build time
  (`*.pbxproj` and `*.db` excluded). Version 1.5.7.
- CI's unsigned iOS test host: Keychain-backed stores use an in-memory
  backing under XCTest (-34018 fix). Mac tests keep PINStore and the owner's
  network addresses out of the owner's defaults.
- `tools/fake-mac`: a fake Quip Mac for simulator QA (fixture windows,
  prompts, acks, error ids, `set_color`, `set_pin`, stored preference
  backups with `freeze`/`thaw` to replay a stale copy).

## Hardware checks still owed
Labelled alert buttons over APNs; pin from the phone's card menu on the real
Mac; hold-and-drag on the real phone (the simulator cannot hold a still finger,
UIKit recognizers were verified by log); Save Layout / Apply and the menu-bar Arrange message; VoiceOver and
Reduce Motion passes on the Mac. Everything else above was run on the QA
simulator against the fake Mac, with the full gate green (harness 15 checks,
QuipMac 1155 tests, QuipiOS 1171 tests).

---

# Release Notes — eb-branch → 2026-06-28

For Jakob. Summarizes what eb-branch adds since the last pull. Pull `eb-branch`.

> **Rebuild both peers.** The smart-answer work changes the **Shared/** detector
> contract, which drives fingerprint revalidation on *both* Mac and iOS. Ship Mac
> and iOS together or taps silently drop ("Prompt changed — not sent").

## Features

### Smart answers — inline bracketed choice prompts (§18.3)
Claude/Codex also prompt on a single **inline** line — `Continue? [yes/no]`,
`Approve which to delete? [all / 1 / 2 / 3 / none / pick]` — not line-prefixed
`N.` options. The old detector keyed only on per-line numbers, so these rendered
no buttons.
- **Shared detector:** new `detectInlineOptions(in:)` single-line scanner —
  trailing `[ … ]`, same-line choice cue, splits on `/`, accepts only
  charset-safe tokens with ≥1 digit or known anchor word (all/none/yes/no/pick/…).
  Rejects `array[0]`, `rm -rf [dir]`, `[docs](url)`, `[foo / bar]` prose.
  `fingerprint` gains an `inline:` branch (numbered wins ties).
- **iOS:** `InlineAnswerBar` — one chip per token, single tap. Digits reuse
  `select_N`; words send new `answer_text:<word>`.
- **Mac:** types token + Return; membership check (token must be in
  `detectInlineOptions(liveContent)`) is the real guard.

### Smart answers — multi-select for Claude `[ ]` checkbox menus (§18.2)
Claude checkbox menus are model-emitted **text**; user answers by typing picks.
- iOS `MultiSelectAnswerBar` accumulates picks → one `select_multi:1,3` submit.
- Mac toggles each digit + one Return. One-submit avoids per-tap drop (screen
  doesn't mutate until submit).
- Correctness follow-ups: text-submit keystroke fix + detector body-line/task-list
  guards.

### Phone grid drag-to-reorder fixed
Card drag never engaged — inner `onTapGesture` + `contextMenu` won as
descendants. Fixed via `.highPriorityGesture`. Plus follow-ups: cycle order,
override migration, tests.

## Chores / docs
- `swrm.md` — swrm project manifest.
- Session logs + handoffs (2026-06-23, 2026-06-24).

## Tests
Detector 48 (iOS), AnswerRevalidation 18 (Mac) — all green.

## Still pending (on-device, needs hardware)
- TUI keystroke path for multi-select (number = toggle) unverified live.
