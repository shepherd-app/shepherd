# One UI across Mac and mobile

Discovery, December 2026, at `2cbb4735f`. Status: **mostly landed.** See "Where it stands".

> **Scope, from the owner:** unify the platforms. This is not a redesign of the mobile views. Direction A is the target because it suits that best. The Mac is the reference: where two platforms disagree, mobile follows the Mac, and the Mac does not change.

- Boards: the Shepherd design "Shepherd · one UI, phone first" (13 boards).
- Evidence: eight read-only audits of the code (foundations, navigation, thread, composer, work surfaces, settings, pages, phone journeys), and screens rendered from fixtures on an iPhone 18 Pro simulator, iOS 27.2.
- Feature gaps are in [platform-parity.md](platform-parity.md). This is about shape, words and trust.

## What we found

**The bottom layer is already one system.** Colors, spacing, motion, state words, the sidebar's data and most parts of a thread are shared. The split starts one layer up. Controls, page shells and presentation logic are written twice, and fixes land on one side only.

**The phone is the Mac's sidebar in a pocket.** On the rendered Home, "Needs you" starts 386 pt down an 874 pt screen, under navigation rows and an offline notice. The next agent, the diff, subagents and files all sit behind the ••• menu.

**Some of the drift is broken behavior, not styling.** Fix these first.

### Trust bugs, confirmed in code

| What happens | Where |
| --- | --- |
| A reply to an old notification answers whichever question is first now. The push carries no question ID. The Mac checks it. | `App/iOS/Push/PushActions.swift:29`, `PushPayload.swift:7` |
| A question asked within two minutes of using the Mac is marked as pushed, then skipped, never delayed. | `Sources/ShepherdSessions/PushNotifications.swift:362`, `SessionServer.swift:8520` |
| Reopening Changes can show an old diff. It reloads only on a new connection, PR side or error. | `App/iOS/Review/ReviewStore.swift:324` |
| After a reload, a review comment can sit under the wrong line. The Mac re-anchors comments; iOS never does. | `ReviewStore.swift:415`, `Sources/ShepherdApp/DiffReview.swift:199` |
| A loop's pick sheet shows only the last suggestion's options, while the host waits on all of them. | `App/iOS/Automations/LoopModels.swift:130`, `Sources/ShepherdSessions/LoopCycles.swift:484` |
| A thread's title still says "Running" when its Mac is offline. | `App/iOS/Thread/ThreadScreen.swift:841` |
| A blocked thread that is pinned is missing from the phone's badge. | `Sources/ShepherdRemote/FleetSidebar.swift:246` |
| Settings says a hidden slash command still runs when typed. The host refuses it. | `App/iOS/Settings/HostSettingsScreens.swift:622`, `RPCThreadState+Queue.swift:781` |
| Pairing says "No sign-ins and no settings". The paired phone offers both. | `App/iOS/Hosts/HostPairScreen.swift:133` |

Reported by the audits, not re-checked: closing New thread loses the prompt, Send waits for a git fetch, Stop on iOS leaves subagents running, and pairing never offers alerts.

## The target: A

The same facts, words, order and parts on every platform. Each platform keeps its own shell: the Mac its sidebar and density, the iPad its split view, the phone its tabs and stacks.

**What changes, and what it matches**

1. **Lists.** Needs you, Working and Done keep one order and one row everywhere. On the phone they come before the Designs and Loops lists and the rows its tabs already offer. Questions can be answered on Home, as the iPad Overview already allows.
2. **Around a thread.** Mobile shows what the Mac shows: the space beside the title, the branch's changes, and an offline notice where it can be seen, with Retry. The board also draws a "Next: 2 need you" line; the Mac has that only as a command, so mobile gets the command as a visible button and no new line is added.
3. **The side pane.** One list of tabs with the same names, icons, order and counts: Changes, Files, Terminal, Subagents, Browser. The phone shows them in a drawer, its form of the pane.
4. **The composer.** Words on top, controls below, as on the Mac. The phone already has this layout for narrow widths.
5. **iPad and Duo open.** An Overview row in the sidebar, since nothing leads back to it today.
6. **Controls.** One button, switch, segment, field, card, row and notice, in a Mac size and a touch size.

**What stays:** the phone's tabs and toolbar, every existing screen, the Mac's sidebar, shortcuts and density.

**Not chosen:** B (one agent at a time) and C (a ledger by space). **Parked** as phone-only ideas: review controls at the bottom and a shorter New thread. Both are drawn, neither is in scope.

## Where it stands

December 22, 2026.

| Landed on `nightly` | PR |
| --- | --- |
| An answer from a notification reaches the question it was asked for, or nothing | #1277 |
| Questions keep their answer buttons after a loop's push | #1314 |
| Review on iPhone and iPad follows the Mac's | #1268 |
| Shared thread views (`ShepherdViews`), one set of touch controls, the away bar, threads first on the phone's Home, iPad's Overview row, shared side pane tabs | #1316 |

| Left | Notes |
| --- | --- |
| Loops and Orchestrators | #1289, open. An independent check found a dismiss reason and a pick carried into the next cycle; both have fixes that need checking. |
| Orchestrator screens freeze on iPhone when opened | Also on `nightly`. They are pushed with nested `navigationDestination(isPresented:)`. Pushing the chat and Work on `projectsPath` took about 0.3 s in 12 of 12 tries, against over 1 s in 12 of 20. Evidence, Back and Duo are untried. |
| A hook can be approved from a notification without its command showing | Also on `nightly`. |
| A question asked while the Mac is in use never reaches the phone | `PushNotifications.send` returns early, and the question already counts as pushed. |
| A visible way to the side pane's tabs on the phone | The ••• menu has them all; a button may be enough instead of the drawer. |
| One description of the rest of Settings | `SettingsCatalog` holds the pages, their order and groups, search, and the rows of Models, Agents, Tools, Git and Pi's own. Hooks, Instructions, Skills, MCP, Experiments, Fleet, Notifications and accounts still write theirs twice. |
| The away bar at the largest text size, and its 9 pt shift on each try | Cosmetic. |

## How views are shared

| Layer | Holds | Knows the app's models? |
| --- | --- | --- |
| `ShepherdRemote`, `ShepherdSidebar` | Values, rules and words, with unit tests | Yes, no screens |
| `ShepherdUI` | Parts: buttons, rows, cards, tokens | No |
| `ShepherdViews` (new) | SwiftUI views built from both: a turn, an error, an activity line, a list section | Yes |
| `ShepherdApp`, `App/iOS` | Windows, tabs, navigation, gestures, menus | Yes |

A view moves to `ShepherdViews` when both apps draw the same content from the same model. Size, type and touch targets come from `ShepherdUI`'s tokens, which already differ per platform. What a platform alone can do (Reveal in Finder, swipe) is passed in as an optional action, never an `#if` around a layout. A view stays separate when the interaction differs, not merely the size.

## What becomes one, and what stays separate

| Make one | Share the model, draw per platform | Keep separate |
| --- | --- | --- |
| Buttons, switch, segments, field, card, touch row, notice, status word | Home and sidebar; places and commands (⌘K, Search) | Navigation bars, sheets, native menus |
| "Needs you": one count for the badge and Next | Question dock and panel; review rows and comments | Composer geometry; Return on Mac, tap on touch |
| Thread menu; side pane tabs; activity line, error and hook rows | Settings pages, from one description of each row and which Mac it changes | Scrolling engines, text editors, terminals |
| Loop pick, orchestrator work and model picker state | Designs, Fleet and Loops lists | Mac hover, density, windows and Keyboard settings |

## Order of work

Each row is one or more PRs, covering Mac, iPhone, Duo and iPad together. Shared logic goes in `ShepherdRemote`, with unit tests. Shared parts go in `ShepherdUI`. S, M and L are relative size.

| # | Slice | Size | Needs |
| --- | --- | --- | --- |
| 1 | **Same behavior.** Review reloads and re-anchors comments like the Mac; notification replies match the question; complete loop picks; offline status; false copy | M, several PRs | nothing; the question ID needs a host and possibly a relay change |
| 2 | **Same rules.** One "Needs you" count, thread menu, pane tab list, model picker state and set of names | M | nothing |
| 3 | **Same parts.** One touch and Mac control set in `ShepherdUI`; retire the copies in Settings and Review; correct `DESIGN.md` | M | land after `chore/shared-ui-components` |
| 4 | **Same lists.** Home, iPad sidebar and Overview, Mac sidebar | M | 2, 3 |
| 5 | **Same thread.** Header, line above the composer, composer rows, activity, error and hook rows | M | 2, 3; overlaps the thread details and goal lanes |
| 6 | **Same pane.** The phone's drawer | L | 2; test terminal and diff gestures in a sheet first |
| 7 | **Same settings.** One description per row, and which Mac each page changes | L | 3 |

Start with 1: it needs no design. For each slice, check the same fixture on Mac, iPhone and iPad side by side, light and dark.

## Decided

1. A pinned thread that is blocked stays under Pinned, as on the Mac ("Pinning wins", `SidebarPinnedTests`), and counts in the badge. The phone's badge left it out.
2. The shipped code is the rulebook, so `DESIGN.md` is corrected to it. Amber means "needs you" only.
3. "Space" and "Loop" are the words everywhere.

## Limits

- The agents and I couldn't view images here. Renders and boards were checked with text recognition and layout diagnostics, not by eye. Please judge the look yourself.
- Not measured: real reach, speed, VoiceOver, Dynamic Type and Duo poses. No Duo board is drawn; closed follows the phone, open follows the iPad.
- Boards are drawings. The drawer's gestures and the glass bars need a prototype.
