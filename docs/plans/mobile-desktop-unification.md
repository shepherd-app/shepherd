# One UI across Mac and mobile

> Status: **landed** on `nightly` (PRs #1268, #1277, #1289, #1314, #1316, #1319, #1320, #1322), with small follow-ups below. Feature gaps live in [platform-parity.md](platform-parity.md).

## Core principles

- **Mac is the reference:** unify facts, wording, order, and shared components; where platforms disagree, mobile follows Mac without changing Mac.
- **Platform shells stay native:** Mac keeps its sidebar/density/shortcuts, iPad its split view + Overview row, iPhone its tabs/stacks.
- **Decisions:** pinning wins over blocked (pinned blocked threads stay under Pinned and count in the badge, `SidebarPinnedTests`); amber means "needs you" only; use "Space" and "Loop" everywhere.

## View-sharing layers

| Layer | Owns | Knows app models? |
| --- | --- | --- |
| `ShepherdRemote`, `ShepherdSidebar` | Presentation values, rules, copy (unit-tested) | Yes (no views) |
| `ShepherdUI` | Tokens and primitives (buttons, rows, cards, notices) | No |
| `ShepherdViews` | Shared SwiftUI views (turns, errors, activity, list sections) | Yes |
| `ShepherdApp`, `App/iOS` | Windows, tabs, navigation, gestures, native menus, scrolling/editors/terminals | Yes |

Move a view to `ShepherdViews` when both apps render the same content from the same model. Pass platform-only actions (Reveal in Finder, swipe) as optional closures — never `#if` around layouts. Keep views separate only when interaction differs, not merely size.

## Remaining follow-ups

| Item | Notes |
| --- | --- |
| Questions asked while Mac is active never reach phone | `PushNotifications.send` returns early while marking pushed; changing this affects notification timing. |
| Direct entry to side-pane tabs on phone | Currently under `•••`; a visible button or drawer may be needed. |
| Shared `SettingsCatalog` for remaining pages | Hooks, Instructions, Skills, MCP, Experiments, Fleet, Notifications, and accounts are still written twice. |
| iPad window resize (~760 → 500 pt) closes Orchestrator Work | `OrchestratorDrillIn` measures width before entering the window. |
| Away bar at largest Dynamic Type | Cosmetic (9 pt shift on retry). |
