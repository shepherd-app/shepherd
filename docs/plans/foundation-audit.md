# Foundation rebuild plan

The `ShepherdCore` model, the NDJSON framing and peer-identity rules, and the one-serial-queue server are sound. The damage was in a few classes of bug around them. This plan replaces one piece at a time behind a stable interface, with no rewrite in place. Settings, persistence and message policy are largely done; the large objects are not.

## Status

| Slice | State |
| --- | --- |
| R0 characterization goldens | Done. See [testing](../testing.md#local-validation). |
| R1 persistence that can't lose the workspace (`PersistedFile`, `state.json` recovery) | Done for `state.json` and Shepherd's own state files. |
| R2 `MessageSpec`, `Capability`, one authorize step | Done. |
| R3 host-owned settings (`HostSettingsStore`) | All four groups moved. The old follow path remains. |
| R4 host services target | Not started. Needs D3. |
| R5 `SessionServer` by components | Route table exists; most requests are still in the switch. |
| R6 to R10 | Not started. |

## What is left

### R1. Persistence

- The paired-Mac lists and the app enrollment in UserDefaults (`shepherd.remote.hosts`, `.notInFleet`, `.appEnrollment`, all in `RemoteHostStore`) still read a damaged value as empty, and the next save replaces it.
- The Fleet files still default on a decode failure. Caches may rebuild; dispatch records can't, so they need `PersistedFile`.
- Writers must keep the shape the previous release reads. An envelope format may be written only a release after its reader ships.
- A damaged `changes/turns.json` holds Undo/Redo snapshots, so it is not a cache. Repair or restore it first. Deleting it loses past Undo/Redo and any interrupted operation, but not the working tree.

### R3. Retire the old settings path

Delete `AppSettings.followed`, `reload()`, the Darwin follower and the mapping copies only when both are true: a release has shipped since the last group moved, and every path that still depends on the follower has a tested replacement. Two still do: the Mac's own Settings writes, which reach the host only through it, and the Serve this Mac switch (`remoteListenerEnabled`), which is in no stored group and makes the host relisten through `onRemoteListenerChange`. Until then every host setting is written to both the new store and the old UserDefaults key, so a downgrade sees new values (C-MIGRATE, `HostPreferencesMigrationTests`). Device-only settings such as sidebar width stay in `AppSettings`.

### R4. Host services target

Move `ShepherdHost.Services`, `WorktreeHosting` and MCP hosting into a `ShepherdHostServices` target that imports no SwiftUI, AppKit or `AppSettings` (a settings-source protocol stands in). `Shepherd --host` stays the same executable; a separate one would change the launchd service and signing.

### R5. Split `SessionServer`

Components confined to the server queue, each given a small context (queue, `StateStore`, send, commit) and registering routes: Browser, Designs, Automations, Terminals, Fleet, Remote listener. Logical Projects are now retired on current hosts, so decide whether that code moves or goes. `stateDidCommit` becomes per-component observers, last.

Rules for moving a request family:

- The route table stays in `SessionServer.swift`. Handlers are `remote<Family>` methods under their own `MARK`, and a family with several kinds shares one.
- Delete the old case in the same commit and add the kind to the shared "moved" case.
- Payload-scope checks move with the handler, in the same order.
- The family's refusal rows in `c-auth` land first, in a test-only commit that passes on the unchanged server. A refused request must cause no mutation.
- The authentication and pre-hello block moves last, with its own `c-auth` gate. Extension routes keep their peer-PID and `speaksFor` checks in front.
- Run the lifecycle (`StartupTests`, `AgentRecoveryTests`, `LocalHostRuntimeTests`) and thread (`NativeThreadStoreTests`) suites, plus the area's.

### R6. Derive host facts once

Today Mac, iOS and Fleet each re-derive status (including running subagents), unseen Done, and branch. Compute a `ThreadSummary` on the host and add it to the thread digest as an optional field behind a new capability. An old host leaves the client's own rule as the fallback until every paired version sends it. Also have the Mac composer call `NativeComposerPresentation` for the model short name and thinking chip. Don't switch Fleet rows without the two-Mac check.

### R7 and R8. One connection type, then split the view model

Address a thread by host and agent ID, make This Mac a host connection like any other, and replace the local/remote twin state in `ShepherdViewModel` one feature at a time. Delete `RemoteAgentRef` last. Check each feature on a local and a paired host, without remounting the deck. Then move feature state (Designs, review, sidebar caches, Fleet) into its own `@Observable` stores.

### R9. Composer ownership

One `ComposerSession` per thread owns draft, attachments, queue hold and a count of attached views, shared by Mac and iOS. Independent of the others. Test closing a second view of a thread mid-attachment, which has dropped an attachment before.

### R10. Hygiene

Turn on strict concurrency as warnings, `ShepherdRemote` first, then Sessions and App. Move a module to Swift 6 mode only at zero warnings with no new `@unchecked`. Remove sleeps from tests. Measure transcript cost on an optimized build before simplifying it.

## Constraints for every slice

- No new dependencies, so no codec macros; keep hand-written codecs.
- No change to existing wire bytes, and no on-disk format the previous release can't read. R6's summary is the one wire addition.
- The `c-*` goldens stay green. They are never regenerated to make a replacement pass.
- Each PR is revertible and leaves `nightly` shippable.
- Keep as they are: `ShepherdCore`, the queue model, the security rules in [rules](../rules.md), `ShepherdRemote`'s shared thread client, test isolation and the pi extensions.

## Open decisions

- **D3.** A new `ShepherdHostServices` target changes the module graph in `ARCHITECTURE.md`. Recommended: yes.
- **D4.** Keep shipping Design and Fleet features while R5 moves code under them? Recommended: yes, with new requests going through the route table.
