# Platform parity: iPhone, Duo, and iPad gaps

> Open mobile gaps only; verify against code before acting. See [testing.md](../testing.md#simulator-renders) for simulator/Duo checks.

- `MobileRoot` selects `PhoneShell` (compact: iPhone, Duo outer, narrow iPad) vs `PadShell` (regular: iPad, Duo inner) from horizontal size class alone. Resizing/folding across that boundary rebuilds the screen — keep persistent state outside screen-local `@State`.
- Fold/hinge code sits behind `#if canImport(SwiftUI, _version: 8.0.85)`; build and check Duo with Xcode 27.1+.

| Gap | Needed |
| --- | --- |
| Fork a thread | Host-side session copy + `agent.fork.v1` capability + paired-device request ([rules.md](../rules.md)). |
| Create/edit/delete app definitions | New `apps.v3` request + integration test preventing cross-host edits (wait for owner ask). |
| Design thread notes (read, Resolve) | iPad / Duo inner only (needs iPad board first; phone/Duo outer deferred). Refresh on open/pull/Resolve (no `designChanged` event). |
| Design Git (publish, merge, conflicts) | Design board, then client UI over `designGit*`. |
| Agent drives browser with Mac app closed | iOS viewer for `browserClaim`/`browserDrive` (large). |
| Attach non-image files | Prove agent can read host-written files (`session.upload.v1` needs a live terminal). |
| Compact width: edit files, pick browser element | Deferred (wide-pane features, no compact board). |

Deliberately local-only: `spaceAction` and `projectRequest` (paired devices use `spaceLifecycle`; fleet peers cannot).
