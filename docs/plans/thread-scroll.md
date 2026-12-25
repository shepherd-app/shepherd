# Thread scroll: single owner plan

> Goal: replace competing scroll writers and gates with one pure decision-maker (`ThreadScrollOwner`) and one platform driver per OS. Current tail/eager-tail rules live in [rules.md](../rules.md).

## Status

| Slice | State |
| --- | --- |
| 1 Writer ledger (`thread.write.<id>`), 2a `ScrollIntent` | Done |
| 3 `ThreadScrollOwner` + tests (`validate.py --case scroll-owner`) | Done (**not yet wired to transcripts**) |
| 2b, 4–12 | Not started |
| [Measured-height history](#measured-height-history) slice 1 (Mac) | Built, Debug-only, off (`SHEPHERD_SCROLL_MEASURED_HISTORY=1`) |

## Current actors and collisions

**Writers (`thread.write.*`):**
- **Mac (`Sources/ShepherdApp/Thread/`):** `M1` follower re-pin; `M2`/`M3`/`M4` native bottom anchor (initial / size-change / restore); `M5`/`M6` history prepend (`ScrollPosition` + `clip.scroll`); `M7`/`M8` tail guard walk/land + rebuild; `M9`–`M11` send/jump/find; `M12` hidden restore; `M13` top anchor (tests); `M14` macOS 26 guard pin; `H1` measured-height correction.
- **iOS (`App/iOS/Thread/`):** `I1` position binding; `I2` native anchors (differs pre/post iOS 27.1); `I3`/`I4` tail pin/guard; `I5` tail hold; `I6`–`I8` reader actions/mount/keyboard dismiss.
- `SubagentInspector`, `SubagentRunScreen`, and `SentCommand` duplicate follow logic.

**Layout shifts (`L1`–`L14`):** lazy estimate → measured (`L1`), eager/lazy crossing (`L2`), incremental restore (`L3`), live resize (`L4`), stack remount (`L5`), history prepend (`L6`), streaming/turn settle (`L7`), async >8 KB markdown parse (`L8`), disclosure toggle (`L9`), web/image load (`L10`), composer/keyboard height (`L11`), width change (`L12`), top banner (`L13`), thread switch (`L14`).

**Collisions (`F1`–`F14`):** `M3` vs `M1` (`F1`), `M3` vs drag start (`F2`), `M5`/`M6` double-move or fighting drag (`F3`/`F4`), guard vs `M1`/`M3`/`M12` (`F5`/`F6`), stale `follower.sticky` gates (`F7`), unanchored detached reader (`F8`), restore/rebuild/jump races (`F9`–`F11`), iOS binding/pin/guard/keyboard fights (`F12`–`F14`).

## Target design (`ThreadScrollOwner`)

Pure state machine in `ShepherdRemote` (`following`, `pinned(row, offset)`, `jumping(row)`) emitting ≤ 1 command per layout turn:

1. **Single writer:** only the platform driver (`NSScrollView` / `UIScrollView`) writes scroll offsets.
2. **Intent gating:** `touching`, `coasting`, `programmatic` block automatic writes; user requests act immediately on Mac and on finger lift on iOS.
3. **Compensate after layout:** never fight layout shifts preemptively.
4. **Transactions:** history prepend, restore steps, eager-tail crossings, remounts, and live resize run as record-anchor → mutate → restore transactions.
5. **Passive guard:** tail guard only detects "no row in view" and asks owner to reveal; walks are removed (rebuild stays last resort).
6. **Last request wins:** mount/session change clears prior requests; landings wait for idle.

**Decisions:**
- **D1 (open):** keep native `.bottom` anchor (`M3`) for `following` or drive post-layout? Decide via `--scroll-anchor-off M3` A/B.
- **D2:** record without writing during movement; apply once on coast end if visible.
- **D3:** `pinned` anchors on topmost visible row ID (fallback: nearest surviving row, else `following` if at tail; iOS `TailRowMarker` needs real row IDs first).
- **D4 (open):** Mac (4–8) and iOS (9–12) slices are separate (requires user scope approval).
- **D5:** no feature flag for migration (avoids running two writers).

## Remaining slices and gates

| Slice | Scope |
| --- | --- |
| 2b | Wire `M1/M6/M7/M8/M12/L5/I3/I4` to `ScrollIntent`; delete legacy scroll-state flags |
| 4 | Mac `following` (`M1/M9/M10/M11/M12`/guard `land` → driver; feed all geometry, reconcile on lift/cancel/remount, handle guard `walk`/`reachTheEnd`, verify convergence & composer collapse on real view) |
| 5 | Mac `pinned` (measure row-marker read cost first) |
| 6 | Mac history & turn jumps (delete `M5`, `M6`, `.scrollPosition`) |
| 7 | Mac structural transactions (delete `sticky`/`inputRecent` gates) |
| 8 | Mac guard detect-only (requires 4–7 and zero `thread.tailRepair` ticks) |
| 9–11 | iOS `following`, `pinned`/mount (delete `I1/I2/I5/I7`/`NativeTranscriptPlace`), guard |
| 12 | Other transcripts + delete legacy follower types |

- **Gate per slice:** `validate.py --case scroll-stability` before/after (≤ 1 pt displacement, 0 blank frames, ≤ 4 pt tail gap, removed writers at 0, 0 writes during motion, no new gates). Keep `ThreadTailFlowTests`, `ThreadSendScrollTests`, `ThreadScrollingTests`, `ThreadBlankScreenTests`, and `ScrollTrace` green. Native anchors (`M2/M3/M4/M13`) aren't counted by the ledger — verify via `--scroll-anchor-off`. Update [rules.md](../rules.md) when rules change.

## Measured-height history

Comes **before** owner slices (removes lazy-stack height guesses; owner still merges `M1`/`M9`–`M12` afterwards). Each row gets a slot in `ForEach` holding either the built row (within 2 viewports) or a placeholder sized from `ThreadRowHeights`; height deltas above the anchor adjust `clip.origin` in the same AppKit layout pass.

| Remaining slice | Change | Stop if |
| --- | --- | --- |
| 2 | Enable by default; delete lazy path, `M5`, `M6` | Any suite needs a new gate |
| 3 | Freeze heights during live resize; 1 write at rest | Resize moves > 2 pt |
| 4 | Single column: delete eager tail, crossings, `ThreadHistoryBuilt` | Mount exceeds 380 ms / 127 MiB or blank test fails |
| 5 | Delete guard walks once `thread.tailRepair == 0` | Any repair fires |
| 6 | Optional: improved height estimates | No gain |
| 7 | iPhone & iPad slot view + driver | — |

- Run 3× `scroll-stability` + thread scroll test suites + `scroll-owner` per slice; add 5,000-slot `ListPerformanceTests` mount budget. Hold corrections while scroller knob is held.
- **Open user questions:** (1) Mac first, then iOS? (2) Allow offset adjustments during scroll solely to keep text still as rows above measure (overrides D2)? (3) If SwiftUI drops same-frame writes, rebuild Mac list in AppKit or stop?
