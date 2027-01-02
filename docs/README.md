# Docs index

> Quick map of `docs/`. Check [AGENTS.md](../AGENTS.md) for workflow rules and [ARCHITECTURE.md](../ARCHITECTURE.md) for code ownership.

## Core references

| Doc | Read when |
| --- | --- |
| [rules.md](rules.md) | Touching contracts, extensions, server queues, UI state, terminals, browser, layouts, git mutations, or unattended features |
| [remote-protocol.md](remote-protocol.md) | Changing the remote listener, wire messages, capabilities, auth, or Fleet |
| [testing.md](testing.md) | Writing tests, choosing a test tier, running `verify.py`/`check.py`, or touching CI |
| [build-and-run.md](build-and-run.md) | Building/running Mac or iOS apps, picking schemes, or staging the engine |
| [environment.md](environment.md) | Setting or debugging Shepherd, harness, or test-isolation env vars |
| [pi-engine.md](pi-engine.md) | Changing, staging, upgrading, or debugging the bundled Pi engine |
| [releases.md](releases.md) | Branching, cutting releases, signing, notarization, appcasts, or TestFlight |
| [context-budget.md](context-budget.md) | Adding/editing tools, prompts, or instructions, or debugging compaction |
| [orchestrator-diagnostics.md](orchestrator-diagnostics.md) | Running developer-only orchestrator benchmarks, synthetic lifecycle diagnostics, or baseline regression checks |
| [gotchas.md](gotchas.md) | Hitting subtle limits (sockets, frames, replay, skills, Pi homes, quit) |
| [design/boards/README.md](design/boards/README.md) | Implementing or reviewing against saved design boards |

## Plans and ADRs

- **Active plans (`docs/plans/`):** [foundation-audit.md](plans/foundation-audit.md), [thread-scroll.md](plans/thread-scroll.md), [screen-capture.md](plans/screen-capture.md), [platform-parity.md](plans/platform-parity.md), [mobile-desktop-unification.md](plans/mobile-desktop-unification.md), [validation-tools.md](plans/validation-tools.md)
- **ADRs (`docs/adr/`):** `0001`–`0010` document Orchestrator design decisions ([0010-orchestrators-are-threads.md](adr/0010-orchestrators-are-threads.md) is current and supersedes `0003`, `0006`, `0007`).
