# Shepherd design: the rules

These rules cover every UI change on Mac, iPhone and iPad. Design boards are PNGs in
`docs/design/boards/`, named after the board ([how to save one](docs/design/boards/README.md)).
The code is the spec for anything no board draws.

## Precedence

The first of these that speaks wins:

1. The design the user gives you in this thread: an image, board, design reference or words.
2. The design canvas's board, saved in `docs/design/boards/`.
3. The rules in this file.

A departure from a design is the user's call, never yours. Name each one, with its reason, in your
final message and the PR.

Values live in code: tokens and shared components in `Packages/ShepherdUI`, the Mac's surface
dimensions in `Sources/ShepherdApp/AppLayout+<Domain>.swift`.

## What the app is for

Shepherd supervises agents. It is not a chat app: each thread is a live agent process you watch.
Test every decision: does this help one person supervise ten working agents?

- An agent has a short task title it gave itself (`Fix plan mode`), a workplace and a lifecycle
  (working, needs you, done, failed, idle). It renders only as a native thread.
- Terminals are tabs under a thread, one terminal per tab, with no splits or global shells. Browser
  pages are tabs in the thread's Browser pane.
- A Space is the folder a thread runs in. A Project is the feature above Spaces and owns the word:
  copy never calls a folder a project.
- Copy says "the agent", not "pi", unless pi or another harness is itself the subject (Settings).
- Experiments (such as Orchestrators and Goals) are off by default. Turning one off never discards its
  data, and turning it back on never resumes work by itself.

## Principles, in priority order

1. **Readable measure.** On the Mac the thread column and agent prose are at most 720pt wide (iOS
   prose 640pt). The image viewer floats over the thread, its actions in a pill under the picture.
   Paging arrows sit beside the fitted image, not at the window edges.
2. **Shape, not labels.** No speaker labels or avatars. A user turn is a trailing bubble; agent
   output is unboxed prose.
3. **One line per phase of work** (`docs/design/boards/ActivityHeadlines.png`). The tool calls
   between two pieces of prose make one activity line per phase (exploring, editing, running).
   - Live, it says what the running call is doing. Finished, it is a past-tense headline in the
     agent's own words, with a quiet meta built from the calls' arguments and results.
   - Every tool has its own words, never "Used <tool>".
   - Thinking between a phase's calls folds into its line. Pictures a call returned stand where they
     happened, end the line before them, and stack one per row.
4. **One thing moves at a time.** The live line's shimmering words are the only motion in the
   thread. Nothing in Shepherd spins: busy work is words that shimmer (`SHBusyLabel` where a place
   has none).
5. **Nothing in the default view that isn't useful.** No repeated status text, menu footers,
   anything under the composer but its controls, or key-hint rows. The one exception is the
   question dock's 1–N and ↩ footer (QuestionDockRadio).

Also:

- **Flat surfaces, 1px lines.** Surfaces step `bgBase`, `bgWindow`, `bgRaised`, `bgSunken`, and a
  hairline separates them.
- **Shadows come from shared modifiers**: `.shPopover()` (menus, palette, popovers, toasts),
  `.shLift` (the composer and lifted cards), `.shFloatBackground` and `.shFloatShadow` (a pane,
  modal or row while it floats), `.shPinnedBackground` (a pinned file header) and `.shGlassPanel`
  (the sidebar). Don't invent others.
- **No decorative translucency or gradients** outside onboarding. Glass is the sidebar's
  `.shGlassPanel` and the system `glassEffect` on floating toolbars and buttons (iOS and the
  design canvas). A gradient only fades scrolling content into its surface.
- **Honest affordances.** Never draw a control that does nothing, an unwired shortcut, or sample
  data in place of real data. Hide what is unsupported, or say why.
- **Keep the reader's position.** Growth and completion follow the tail only while the reader
  follows it. A live reply shrinking does not move a detached reader to the tail.
- **No permission model.** Agent tool calls open no approval UI, including cross-thread calls and
  deletion. Questions keep the answers the asker offered. Settings has no agent-to-agent permission
  row, and legacy permission choices have no effect.
- **Status is a dot or glyph plus a word**, colored by `AgentState`.
- **Amber means you.** `lantern` marks what needs you; the `primary` fill marks the primary action.
  Running blue marks work in progress, links and keyboard focus.
- **The sidebar is the primary navigation**; the command palette is a second way to jump. In the
  Spaces layout, a pinned space appears once, in Pinned (below Projects, above Spaces), whatever its
  stored parent. Unpinning restores its ordinary nesting.
- **One primary action per surface.** A destructive action is never the ⏎ default.
- **Native controls, Shepherd Design styles** on native `Button`, `Toggle`, `Picker` and
  `TextField`. Context menus are native `.contextMenu`. Shared views are `SH`-prefixed.

## Matching a design

- Draw what it draws: every element, in order, with its copy, glyph, size, spacing, radius and color
  as tokens. Add nothing and drop nothing.
- Draw every state it shows (rest, hover, pressed, focused, disabled, selected, loading, error,
  empty) in both appearances.
- A value with no token uses the nearest one, and you list the difference.
- Copy is the design's: sentence case in drawn UI, Title Case in native menus.
- Render from the real data path. A preview built from the board's strings hides copy bugs.

## Settings

The Settings boards (`docs/design/boards/Settings*.png`, `MobileSettings*.png`,
`iPadSettingsInstructions.png`; canvas pages "macOS - Settings" and "Components - Settings") are the
source of truth for every Settings page on all platforms.

- **Navigation** is a 220pt list with no icons. Its pages, order and groups are `SettingsCatalog`'s
  (`ShepherdRemote`), for the Mac and iOS. Keyboard is Mac only, and Apps is read-only on iPhone and iPad (runs
  and output; add and edit stay on the Mac). Esc leaves a sub-page for its parent, else leaves
  Settings.
- **Pages** are one centered 620pt column: an 18/600 title, then groups. A group has a sentence-case
  caption (optional links at its right), a card on `bgRaised` (radius `l`, 1px `lineSubtle`) and an
  optional footnote. Rows are 44pt with a one-line hint.
- A sub-page (profile, skill, server, space, editor) shows "‹ Parent" above its title.
- **Rows** of Models, Agents, Tools' Configuration and Shepherd tools, Git, and Pi's context, slash commands and
  subagents are described once, in `SettingsCatalog.Row`: title, one-line hint, group, choices and which Macs a change
  reaches. Both apps draw and search those; add or reword a row there. With several Macs paired, iOS says which one a
  page changes.
- A row exists only if changing it changes the app. Changes apply at once with no Save, except
  editors, which keep an explicit Save.
- On the Mac every multi-line text input has Open in ▾ at its top right (`ExternalDraft`): it opens
  the draft in an app for its type, and saves there come back into the draft. iOS has none.

## Shepherd Design

Never hardcode a color, font size, dimension, duration or curve in a view. Use a ShepherdUI
component before hand-rolling chrome. A reusable part goes in `Packages/ShepherdUI` with a
`#Preview` in both appearances. `DesignRulesTests` fails on literal font sizes, hand-tinted status
colors, raw colors, raw glyph names, spinners and renamed animatable symbols.

**Color** is `Color.sh.<role>`, dynamic per appearance (values in `ShepherdDesign.swift`):

| Group | Roles and use |
| --- | --- |
| Surfaces | `bgBase` chrome · `bgWindow` thread, toolbar, panes, dialogs · `bgRaised` cards, composer, menus, fields · `bgSunken` code, tool output, card headers · `bgBubble` user messages · `bgHover`, `bgSelected` · `bgGlass` sidebar panel |
| Lines | `lineSubtle` dividers and card borders · `lineStrong` control borders, popovers, composer |
| Text | `textPrimary` · `textSecondary` labels, previews · `textTertiary` meta, times, counts · `textOnPrimary`, `textOnLantern`, `textOnRunning` |
| Action and state | `primary` primary action · `lantern` (+`lanternText`, `lanternTint`) needs you · `running` (+Tint) work, links, focus · `done` (+Tint) · `failed` (+Tint) destructive |
| Syntax | `syn*` code blocks and diffs |

- Views never branch on `colorScheme` for a color. A new color is a role on `ThemeColors`, filled in
  both variants, with an `SHPalette` property and a contrast rule if it carries text.
- Borders and hovers are theme roles, never ad-hoc alphas. Status colors come from `AgentState`:
  `textColor` for the word, `color` for dots and glyphs, `tint` for the fill. Never apply
  `.opacity(…)` to a role. Draw state with `SHStatusDot`, `SHStateGlyph` or `SHStatusPill`.

**Type** is SF Pro for prose and chrome, SF Mono for anything the agent touched. Use `Font.sh(_:)`
or `.shText(_:)`, which follow Settings ▸ Appearance ▸ Text size on the Mac and Dynamic Type on iOS.
Use `Font.shSans`/`shMono` only for a size a board gives outside the ramp. The ramp is
`SHTextStyle`: `display`, `title`, `headline`, `body` (prose, bubbles), `ui` (rows, buttons),
`caption` (secondary info), `code`, `mono` (paths, commands), `micro` (section labels, counts).

**Space** (`SH.Space`, 4pt grid): 2, 4, 6, 8, 12, 16, 24, 32. **Radius** (`SH.Radius`): 4 pills and
keycaps · 7 rows, icon buttons · 8 buttons, fields, output wells · 12 popovers, menus, sheets · 14
cards, composer, panes · 16 palette, toolbar capsule · 18 message bubble (20 on touch). **Height**
(`SH.Height`): rows 22 · 28 · 36 (scaled by Density), controls 24 · 28 · 32 (never scaled), touch
44. Hairlines are 1px (`SHHairline`, `.shBorder`).

**Elevation**: `.shCard()` is flat unless `lift` is set. **Focus**: `.shFocusRing()`, a 2pt ring for
keyboard focus only.

**Icons**: SF Symbols, monochrome, weight `.medium`, 13 to 16pt, never emoji. Use the exact symbol
and fill variant the design shows (`bolt` is not `bolt.fill`). An outline a board draws itself
(such as the Settings search and computer glyphs) ships as a vector in `SHGlyph.Settings`. A glyph
more than one view draws is an `SHGlyph` case.

**Motion** uses `SH.Motion` anchors, never a literal duration or curve:

- `hover`, `content` 120ms · `disclosure`, `list`, `pane`, `overlay` 180ms · `sheet`, `emphasis`,
  `scroll` 240ms, all springs. `glow` 1.6s (attention only), `shimmer` 1.8s (live text only),
  `pulse` 1.4s.
- A store-driven change uses `.shAnimation(_:value:)` and `.shTransition`; an action-driven change
  uses `withSHAnimation`. Never an ad-hoc `withAnimation`.
- Agent switches, keyboard navigation, selection, streaming text and terminal resizes land at once
  (`.shInstant()`). A SwiftUI animation left running after a switch lays the visible layout out
  again on every frame (`MountedSwitchTests`).
- Under Reduce Motion nothing travels: cross-fade in 120ms or stand still.
- Glows and the shimmer are Core Animation layers, never a view redrawn every frame.
- The Mac composer keeps one `lineStrong` line, focused or not, with no ring. On iOS its line
  darkens and a `bgSelected` ring appears while it has the keyboard.
- Never rename a symbol under any animation (a content transition, an ancestor's `shAnimation`,
  `withSHAnimation`): RenderBox then loads about 258 MB of drawing pool for over a second on every
  change. To swap glyphs (Send and Stop, copy and check), cross-fade two fixed images by opacity or
  key one image on its state. A disclosure chevron is `SHTurningChevron`. `DesignRulesTests` fails a
  name that follows state; a menu item, or a symbol fixed for its row, is allowlisted with why.

**Density**: Settings ▸ Appearance sets sidebar row height (22 · 28 · 36) and a Density of 80 to 150
that scales row heights, never controls. Text size scales type only.

## Interaction and keyboard

- In Spaces, dragging an inactive thread onto a space moves its conversation and working directory
  there. The thread menu's Move to Space is the keyboard-accessible alternative.
- The Activity sidebar's sections go in the person's own order, kept on each device: drag a header
  (on touch, hold it first), or use its menu's Move to Top, Move Up, Move Down and Reset Section
  Order, which are also VoiceOver actions. Needs you is always first and never moves. The standard
  order is Designs, Loops, Projects, Orchestrators, Groups, Working, Done, Pinned, Recents.
- The keyboard is first-class and the fast path never needs a dialog. The workplace menu's ↑↓
  includes its visible Base row, and Return opens the branch picker.
- Every action is a menu-bar item. Chords follow the
  [keybinding rules](docs/rules.md#keybindings-resolve-through-the-store).
- Keycaps (`SHKeycap`) put modifiers in Apple's order, ⌃⌥⇧⌘, one cap per key.
- The Mac's image-capable composers handle native Paste (⌘V, Edit and the text menu) in their own
  field editor, reusing dropped-image resizing and attachment chips. Text paste, selection, undo and
  input-method composition stay native; other fields and terminals are unchanged.
- Opening Choose Model gives Search models the keyboard after the previous menu releases it; a
  simultaneous pane-focus claim never takes it back.
- In a sheet, ⏎ confirms and ⎋ cancels. Esc closes a menu, then the command list, then stops the
  agent while it works. It never stops the agent while a question waits.
- Status events are banners inside the pane they concern, never a modal alert.

## Accessibility

- Every control is a real `Button`, `Toggle` or field, or has button traits and an action.
  Icon-only buttons have an `accessibilityLabel`. A hover-only affordance is also reachable as a
  button or named action. Rows read as one element ("title, running").
- Color is never the only signal: it comes with a word or a glyph shape.
- Text needs 4.5:1 contrast and dots, glyphs and bars need 3:1, in both appearances.
  `ThemeContrastTests` checks this. A pair the design draws below its minimum (`textTertiary` on
  every surface, some state words on their tints) is listed there in `exceptions` with its measured
  ratio, not recolored.
- A value the design draws without its unit is still read with it ("100 percent").
- iOS keeps 44pt touch targets. One exception: the sidebar's rows on iPad and iPhone Duo open stay
  40pt (`SHSidebarMetrics.touchRowHeight`), as the touch boards draw them.

## Performance

A list is as fast with three hundred rows as with thirty. `ListPerformanceTests` budgets pin each
rule below; add one with any new long list.

- Anything that can outgrow a screen is a lazy stack with stable ids.
- A lazy `ForEach` makes exactly one view per element: wrap an `if` or `switch` in a container.
- Rows are plain `Equatable` values. Closures stay out of `==`, highlight and selection arrive as a
  `Bool`, and hover lives in the row. Stores derive rows once per change, never in `body`.
- Hidden agents stay out of the visible one's updates (switching is a visibility flip).
- Paging older thread rows completes pending native layout before measuring its viewport anchor.
- A cached visible bottom marker never overrides a following thread's measured gap from its tail.
  Cached current-row IDs require a live, nonhidden native row probe intersecting the Mac viewport;
  physical placement is not proof of compositor paint.
- Motion no one sees costs nothing (`shMotionPaused`).

## Verifying visuals

Visual preview renders are opt-in: run them when requested, when debugging layout/appearance, or
before a release ([fast default](AGENTS.md#test-fast-by-default),
[heavy and release checks](docs/testing.md#heavy-and-release-checks)).

```sh
SHEPHERD_PREVIEW_DIR=<scratch dir> scripts/check.py ShepherdPreviewTests '<preview suite or test>'
```

`SHEPHERD_PREVIEW_ONLY=<surface name>` renders one surface of a suite's `everySurfaceRenders`.
Tests use `ControlPress`, never posted input or the installed app.
