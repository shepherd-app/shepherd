# Thread scroll: one owner for the transcript's position

No code owns where a thread's transcript sits. Each symptom got another writer, plus a gate to stop it fighting the earlier ones. The plan is one pure decision-maker, one driver per platform, and no gates.

| Slice | State |
| --- | --- |
| 1 writer ledger (`thread.write.<id>`), 2a `ScrollIntent` capture | Done |
| 3 `ThreadScrollOwner` and its tests (`validate.py --case scroll-owner`) | Done, **not wired to any transcript** |
| 2b and 4 to 12 | Not started |
| [Measured-height history](#measured-height-history) slice 1 (Mac) | Built, Debug only and off (`SHEPHERD_SCROLL_MEASURED_HISTORY=1`) |

The current tail and eager-tail rules are in [rules](../rules.md). The F pairs below are read from code and were never all observed.

## 2. Actors

IDs name the ledger's `thread.write.*` events. Mac is `Sources/ShepherdApp/Thread/`, iOS is `App/iOS/Thread/`.

### 2.1 Writers: code that sets the position

| ID | Writer |
| --- | --- |
| M1 | Follower re-pin to the bottom (`NativeScrollFollower.observe`) |
| M2, M3 | Native bottom anchor for the initial offset, and for size changes while following (`ThreadTailAnchor`). M3 has no motion check |
| M4 | Native bottom anchor while a released thread restores |
| M5, M6 | History prepend: `ScrollPosition`, then a `clip.scroll` correction (`ThreadHistoryAnchor`) |
| M7, M8 | Mac tail guard: walk, `reachTheEnd`, `land`; then a scroll view rebuild (`ThreadTailGuard`) |
| M9, M10, M11 | Send, Jump to latest, turn jump and Find |
| M12 | Restore of a hidden thread |
| M13 | Top anchor while detached, only with `nativeTail` off (tests) |
| M14 | macOS 26 only: the guard pins a following view as the document resizes, or a short thread to its end |
| H1 | Measured-height correction |
| I1 | iOS position binding (`ComposerPresentation`) |
| I2 | iOS native anchors. They differ before and from iOS 27.1 |
| I3, I4 | iOS tail pin (`ThreadTailPin`) and tail guard |
| I5 | Tail hold hands the bottom marker back (`ThreadTailHold`) |
| I6, I7, I8 | iOS reader actions; mount, leave and new session; interactive keyboard dismiss |

Three platform behaviors result (Mac, iOS before 27.1, iOS from 27.1), so a fix on one can break another. `SubagentInspector`, `SubagentRunScreen` and `SentCommand` copy the follow logic.

### 2.2 Layout changes that move rows

A view with no anchor keeps its offset from the top, so a change above the reader moves what they see. A detached Mac reader has no anchor except during a history prepend.

| ID | Change |
| --- | --- |
| L1 | A lazy row's estimated height becomes its measured height |
| L2 | Rows cross between the eager tail and the lazy stack |
| L3 | Restore adds rows a step at a time |
| L4 | Live window or pane resize |
| L5 | The history stack is remounted |
| L6 | A page of older history joins at the top |
| L7 | A reply streams, or a finished turn settles |
| L8 | A large reply (over 8 KB) finishes parsing off the main thread |
| L9 | A disclosure opens or closes |
| L10 | Web content reports its height, or an image loads |
| L11 | The composer or keyboard changes height |
| L12 | The width changes |
| L13 | A notice or banner appears above the stack |
| L14 | The thread is switched, hidden or shown |

## 3. Pairs that can fight

| ID | Collision |
| --- | --- |
| F1 | M3 and M1 both aim at the tail on one layout change |
| F2 | M3 may hold the tail against the first frames of a drag up (unconfirmed) |
| F3, F4 | M6 writes under a scroller drag or key paging; M5 then M6 move twice |
| F5, F6 | Guard writes fight M3 and M1; M1, M7 and M12 each land against changing estimates |
| F7 | Structure changes (L2 to L5) gate on `follower.sticky`, which is stale early in a drag |
| F8 | Nothing holds a detached reader against L1, L2 and L6 to L10 |
| F9, F10, F11 | Restore re-attaches a reader who left; the rebuild resets every anchor; animated jumps meet history loads |
| F12, F13, F14 | iOS: binding, pin and anchor; guard walk and pin; a landing ends a keyboard-dismiss drag |

## 4. Design

### 4.1 The model

`ThreadScrollOwner` (in `ShepherdRemote`) holds `following`, `pinned(row, offset)` or `jumping(row)`. It takes geometry, row markers, the reader's intent and requests, and emits at most one command per layout turn. Its doc comment states the decision rules. The wiring rules are:

1. Only the per-platform driver (over `NSScrollView` or `UIScrollView`) writes a position. Every `scrollTo`, `clip.scroll`, `setContentOffset`, `ScrollPosition` and `defaultScrollAnchor` in 2.1 becomes a driver call or goes.
2. Intent has three moving states: `touching`, `coasting` (momentum) and `programmatic` (the driver's animation). No automatic write outside idle. The reader's own asks still act: at once on the Mac, after a finger lifts on iOS.
3. Layout shifts are compensated after layout, not fought.
4. History pages, restore steps, eager-tail crossings, stack remounts and live resize run as owner transactions: record the anchor, change, restore.
5. The tail guard only detects "no row in view" and asks the owner to reveal a row. The walks go; rebuild stays as a last resort.
6. A newer request replaces an older one. A mount or session change drops earlier requests, and a landing waits for idle.

### 4.3 Decisions

- **D1, open.** Keep the native `.bottom` size-change anchor as the way to hold `following`, or have the driver write after layout. Settle it with an A/B that switches only that anchor (`--scroll-anchor-off M3`); toggling `nativeTail` changes other anchors too.
- **D2.** While the reader moves, the owner records and does not write. If the correction afterwards is visible, slice 5 applies it once, on the frame the coast ends. Writing during the coast is the user's call.
- **D3.** The `pinned` anchor is the topmost row in view, by row ID. If that row is not realized or was rebuilt, reveal then compensate. If its ID is gone, use the nearest surviving row, else follow if it was at the tail. iOS `TailRowMarker` needs a real row ID first.
- **D4, open.** Slices 4 to 8 are Mac only and 9 to 12 iOS only, which [AGENTS.md](../../AGENTS.md) allows only if the user scopes it.
- **D5.** No feature flag for the owner migration: a flag would keep both writers alive.

## 5. Remaining slices

| # | Slice |
| --- | --- |
| 2b | M1, M6, M7, M8, M12, L5, I3 and I4 read `ScrollIntent`; `hasWheelIntent`, `decelerating`, `readerUntil` and `userScrolling` reads go |
| 4 | Mac following: M1, M9, M10, M12's landing, M11's bottom write and the guard's `land` become owner commands |
| 5 | Mac pinned: compensate layout shifts for every detached reader |
| 6 | Mac history and turn jumps: M5, M6 and `.scrollPosition` go |
| 7 | Mac structure changes become transactions, and their `sticky` gates go |
| 8 | Mac guard detects only |
| 9, 10, 11 | iOS following; iOS pinned and mount (I1, I2, I5, I7 and `NativeTranscriptPlace` go); iOS guard |
| 12 | Other transcripts, then delete the old follower types |

Order: 4 and 5 are independent; start with the one whose baseline shows more displacement or blank frames, otherwise 4. Slice 8 needs 4 to 7, and stops if any scenario still ticks `thread.tailRepair`. Slices 9 to 11 need 2b and 3 and can run beside the Mac slices. Slices 5 and 10 begin by measuring, with the render probe, what reading the row markers on every layout turn costs. Slice 2b keeps `inputRecent` (a CPU hint) and `historyAnchor.animating`. Slice 6 removes the latter. Slice 7 removes the `inputRecent` gates, and typing stays as a CPU hint outside the owner.

**Gate for every slice.** Run the scroll-stability case (`validate.py --case scroll-stability`) before and after. The writers a slice removes read zero, none are added, and migrated writers never write while the reader moves. Targets: displacement at most 1 pt, no blank frames, tail gap at most 4 pt. A slice that regresses a scenario is fixed or reverted before the next, and no slice adds a gate to pass. Keep `ThreadTailFlowTests`, `ThreadSendScrollTests`, `ThreadScrollingTests`, `ThreadBlankScreenTests` and `ScrollTrace` green. Update [rules](../rules.md) when a rule there changes.

The ledger cannot count native anchors (M2, M3, M4, M13, I2), so a zero there proves nothing. Compare the same scenario with the anchor on and off (`--scroll-anchor-off M2`, `M3`, `M4` or `M13`; I2 has no switch) and report the result as an inference. L7 counts changes of the thread version, not streamed chunks.

### Slice 4 driver contract and open checks

- Feed every geometry reading, including the first after a mount. Reconcile intent on release, cancel and remount, and call `turn()` on the first eligible lift when `wantsTurn` is true. Discard asks made stale by a mount, session change or newer request.
- The guard writes directly in two places: the walk (under `repairing`) and `reachTheEnd` (not under it). Route both through the driver or stand it down while they run, and force both in the check.
- The unit walk is open loop. Show on the real view that: a landing over 4 pt off converges; the post-send composer collapse is handled; each command shows in the next reading; `reveal` then `hold` terminates; a clamped jump reports its geometry before `jumpCompleted()`; the driver's animation reads `programmatic`.
- The `scroll-owner` walk does not cover `nativeAnchor: false`, a positive `markerGap`, a second jump to a different row, a prepend or replacement of every row (D3's last case), `quietPassed` and budget stalls, or rebuilding the owner from `kept`. After a drag, `measured()` can still anchor on a sliver of the previous row, which costs a `reveal` then a `hold`; leave that for slice 5.
- On a device, drag into history with a finger down, ask for the tail and send: lifting must land once. Also try two sends under one finger.

## Measured-height history

The aim is a document height that is a sum of heights Shepherd holds, never a lazy stack's guess, with each change to it paired with at most one offset write in the same layout pass. It does not need `ThreadScrollOwner` and comes before the owner slices. The owner stays the plan for merging M1 and M9 to M12 afterwards. Its `reveal` and D3's 'not realized' case then have nothing to do, because every row has a frame.

Why: with every history row built, the scroll scenarios measured 0 pt movement, but paging jumped because `ScrollPosition` applies one update late, and building every row cost 3.0 s and 737 MiB against 0.33 s and 115 MiB.

**Design.** `ForEach` over one slot per row, each holding the built row within two viewports or a clear placeholder at the height in `ThreadRowHeights`. A row measured above the anchor adds its difference to the clip origin in the same AppKit pass. Prepends add the placeholders' total the same way.

A custom `Layout` was rejected because it receives every subview. An AppKit list is the fallback. Replacing the clip view blanked the thread, and parking spare height to hold the position (#849) was abandoned.

| Remaining slice | Change | Stop if |
| --- | --- | --- |
| 2 | On by default; delete the lazy path, M5 and M6 | A suite needs a new gate |
| 3 | Freeze heights during live resize; one write at rest | Resize moves over 2 pt |
| 4 | One column: eager tail, crossings and `ThreadHistoryBuilt` go | Mount bar (380 ms, 127 MiB) or a blank test fails |
| 5 | Delete guard walks once `thread.tailRepair` reads zero | Any repair fires |
| 6 | Optional: better estimates | No gain |
| 7 | iPhone and iPad (own slot view and driver) | |

Every slice runs the nine `scroll-stability` scenarios three times, plus `ThreadTailFlowTests`, `ThreadSendScrollTests`, `ThreadScrollingTests`, `ThreadBlankScreenTests`, `ThreadTailGuardTests`, `ScrollTrace` and `--case scroll-owner`. No slice adds a gate to pass. Mount also needs a `ListPerformanceTests` budget for 5,000 slots.

Risks that end it: the same-pass write not landing, or `flick-and-stop` showing a residual from writing during a coast. Hold corrections while the scroller knob is held. A row leaving the built set loses its open disclosure.

Open questions for the user:

1. Mac first, iPhone and iPad after?
2. May the app adjust the offset while you scroll, only to keep text still as a row above gets its real height? This overrides D2.
3. If SwiftUI can't take that write in the same frame, rebuild the Mac list on AppKit, or stop?
