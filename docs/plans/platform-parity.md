# Platform parity: what iPhone, Duo and iPad still lack

Only open gaps are listed; check the code before relying on the list. [Testing](../testing.md#simulator-renders) covers Duo and simulator renders.

`MobileRoot` picks the shell from the horizontal size class alone: compact (iPhone, Duo outer, narrow iPad window) gets `PhoneShell`; regular (iPad, Duo inner) gets `PadShell`. A fold or window resize across that line rebuilds the screen, so keep anything that must survive outside screen-local `@State`.

All fold and hinge code is behind `#if canImport(SwiftUI, _version: 8.0.85)`. A build with an older Xcode succeeds but has no Duo behavior, so build and check Duo with Xcode 27.1 or later.

| Gap | What it needs |
| --- | --- |
| Fork a thread | Host work. `startThread` is local-only, so this needs a fork request a paired device may send, an `agent.fork.v1` capability, a host-side session copy and the full [contract](../rules.md). |
| Create, edit or delete an app definition | A new `apps.v3` request (`apps.v2` can't write one), with an integration test that a device can't edit another host's. Wait for an owner to ask. |
| Design thread notes (read, Resolve) | iPad and Duo inner only, and an iPad board first. Phone and Duo outer are deferred: no board draws them. `threadNotes` and `removeThreadNote` exist. A note write emits no `designChanged`, so refresh on open, on pull and after Resolve. |
| Design Git (publish, merge, conflicts) | A board, then client work over `designGit*`. |
| Agent drives the browser with the Mac app closed | An iOS viewer for `browserClaim` and `browserDrive`. Large. |
| Attach non-image files | Proof that an agent can read a file the host wrote. `session.upload.v1` works only against a live terminal. |
| Compact width: edit files, pick a browser element | Deferred. Both are wide-pane features and no board draws a compact one. |

Deliberately local: `spaceAction` and `projectRequest`. A paired device manages spaces only through the narrower `spaceLifecycle`, and a fleet peer may not.
