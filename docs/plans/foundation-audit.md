# Foundation rebuild plan

> Incremental refactor behind stable interfaces (no rewrite in place). Core model, NDJSON/peer identity, and single-serial-queue server stay as-is.

## Status

| Slice | State |
| --- | --- |
| R0 Characterization goldens (`c-*`) | Done ([testing.md](../testing.md#local-validation)) |
| R1 Workspace-safe persistence (`PersistedFile`, `state.json` recovery) | Done for `state.json` + core state; Fleet/UserDefaults remain |
| R2 `MessageSpec`, `Capability`, unified auth step | Done |
| R3 Host-owned settings (`HostSettingsStore`) | All 4 groups moved; legacy follower still active |
| R4 `ShepherdHostServices` target | Not started (needs D3) |
| R5 Split `SessionServer` by component | Route table exists; most handlers still in switch |
| R6–R10 | Not started |

## Remaining slices

- **R1 Persistence:** guard `RemoteHostStore` UserDefaults (`shepherd.remote.hosts`, `.notInFleet`, `.appEnrollment`) and Fleet dispatch records with `PersistedFile` instead of defaulting empty on decode failure. Keep previous-release write compatibility (write envelopes only one release after reader ships). Treat damaged `changes/turns.json` as non-cache (repair/restore; deleting loses Undo/Redo history, not working tree).
- **R3 Retire legacy settings path:** remove `AppSettings.followed`, `reload()`, Darwin follower, and mapping copies only after (a) a release has shipped since the last group moved and (b) Mac Settings writes and `remoteListenerEnabled` (`onRemoteListenerChange`) no longer depend on the follower. Until then dual-write for downgrade safety (`HostPreferencesMigrationTests`). Device-only settings stay in `AppSettings`.
- **R4 `ShepherdHostServices` target:** extract `ShepherdHost.Services`, `WorktreeHosting`, and MCP hosting with zero SwiftUI/AppKit/`AppSettings` imports (use a settings-source protocol). Keep `Shepherd --host` as the same executable.
- **R5 Split `SessionServer`:** queue-confined components (Browser, Designs, Automations, Terminals, Fleet, Remote listener; decide fate of retired Logical Projects), then per-component `stateDidCommit` observers.
  - Keep route table in `SessionServer.swift`; use `remote<Family>` methods under `MARK`; delete old switch case in the same commit; move payload-scope checks in identical order; land refusal rows in `c-auth` first; move auth/pre-hello block last (keep extension peer-PID/`speaksFor` checks first).
  - Run `StartupTests`, `AgentRecoveryTests`, `LocalHostRuntimeTests`, `NativeThreadStoreTests`, plus area tests.
- **R6 Host-derived facts:** compute `ThreadSummary` (status, subagents, unseen Done, branch) on host behind an optional capability; have Mac composer use `NativeComposerPresentation`. Verify Fleet rows with two-Mac check.
- **R7–R8 Unified connection + split view model:** address threads by `(host, agentID)`, treat This Mac as a normal connection, remove local/remote duplication feature-by-feature without remounting the deck, delete `RemoteAgentRef` last, then split Designs/review/sidebar/Fleet into separate `@Observable` stores.
- **R9 `ComposerSession`:** shared Mac/iOS per-thread owner of draft, attachments, queue hold, and attached view count (test closing a second view mid-attachment).
- **R10 Hygiene:** enable strict concurrency warnings (`ShepherdRemote` → Sessions → App), adopt Swift 6 only at 0 warnings with no new `@unchecked`, remove test sleeps, profile transcript cost on optimized builds before simplifying.

## Constraints and open decisions

- **Constraints:** no new dependencies (hand-written codecs); preserve existing wire bytes and previous-release on-disk readability (only wire addition is R6); never regenerate `c-*` goldens to pass a refactor; every PR revertible and shippable on `nightly`; keep `ShepherdCore`, queue model, [rules.md](../rules.md), `ShepherdRemote` thread client, test isolation, and pi extensions intact.
- **D3:** add `ShepherdHostServices` target (changes `ARCHITECTURE.md` module graph) — recommended: yes.
- **D4:** keep shipping Design/Fleet features during R5 via the route table — recommended: yes.
