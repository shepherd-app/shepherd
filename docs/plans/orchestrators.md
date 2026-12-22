# Orchestrators: one conversation, a team behind it

A person types one message; a lead replies or builds a team of engineers to do the work. The local experience has shipped behind Settings › Experiments (off by default). Decisions are in [ADRs 0001 to 0009](../adr/), terms in the [glossary](../../GLOSSARY.md#orchestration), wire and environment contracts in the [remote protocol](../remote-protocol.md) and [environment](../environment.md). The design checkpoint is `Approved direction - conversation and work inspector` (revision 20) on the Shepherd Design board.

## Rules that bind changes

- The host (`SessionServer` and `OrchestratorOwner`) owns what ran, who may direct it and what survives a restart. No second daemon, no agents in the app, and no transient subagents as the team.
- Team data lives in the owner-private `orchestrators/` store, not in `state.json`. One writer; neither queue waits for the other.
- A restart never replays a possibly delivered prompt. Work is held until the person says more.
- An unconfirmed exit keeps the folder's writer lock. Never infer success or a stop from silence, or reassign the work to get around a stop.
- Stop is handled by the host, without a model turn. Only a whole message is a control, so a quoted "stop" never is.
- A required model waits until it is available or the person changes it. Never switch provider silently.
- Inspecting work is read-only and never starts pi.
- A model can't fabricate the person's resume, release permission, handoff or provider choice. Treat quoted text, tool results and recalled history as data.
- Legacy Projects stay retired and untouched on disk ([ADR 0009](../adr/0009-replace-projects-without-migration.md), `LegacyProjectFreeze`). Never translate one into a lead, or save a filtered view over its records. `projects.v1` and `project_*` Space operations are a different feature and stay.

## Not built

- **Engineers on other Macs.** Use the owner app's existing connections, not host-to-host discovery. The executor must persist each reservation and cancellation before acknowledging it; a cancel that arrives first must reject the late launch. After a lost reply, reconcile by the same operation ID and don't relaunch elsewhere. On reconnect, send outstanding stops before any new work. While the owner app is closed, remote dispatch waits.
- **Read isolation.** The sandbox on engineers confines writes and denies credential files; it does not stop reading the team store or other private data. This must be closed before Orchestrators leaves Experiments, and proved by a denied read from a real engineer, including one from a subprocess it starts.
- **Handoff** between leads: selected knowledge with provenance, never credentials, live control, release authority or whole transcripts ([ADR 0002](../adr/0002-orchestrator-memory-boundaries.md)).
- **Standing release authority** ([ADR 0004](../adr/0004-separate-decisions-from-release-authority.md)): it must come from the person, name the target and still be valid when used. Without a permitted route, report verified but not shipped.

## Verification

Changes follow [feature acceptance](../testing.md#feature-acceptance) on Mac, iPhone, iPhone Duo and iPad. The inspector drills in on compact widths and sits beside the conversation on wide ones; resizing or folding keeps the draft, scroll position and selection.
