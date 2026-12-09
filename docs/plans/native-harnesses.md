# Native harnesses instead of pi

> Research note. Nothing here is decided or built.

Question: what would it take to drop the bundled pi engine and drive Codex, Claude Code and
Antigravity directly, and how does T3 Code (pingdotgg/t3code, checked at `0b07a9f`) do it?

## How Shepherd depends on pi today

pi is the runtime under every thread, not just a model provider.

| Area | Where | What depends on pi |
| --- | --- | --- |
| Process and wire | `ShepherdSessions/RPCSession.swift`, `PiLaunch.swift`, `ShepherdProtocol/RPCWire.swift` | One `pi --mode rpc` process per agent, JSONL commands and events |
| Thread state | `RPCThreadState.swift` (`handle(_:)`), `ShepherdProtocol/NativeThread.swift` | pi events projected into the client contract. `NativeThread` itself is Shepherd's own model and could stay |
| Shepherd tools | `Extensions/*.ts` (34 files, ~13k lines; 14 call `registerTool`) | ask_user, terminals, children, browser, designs, review, instructions, project context, hooks, goals. They use pi lifecycle events and commands, then talk to the host over `SHEPHERD_SOCKET` |
| Persistence | pi JSONL sessions under Shepherd's pi home, `PiSessionPreview`, `Agent.effectivePiSessionID` | History, fork, resume, Fleet transfer all assume pi's session file |
| Models and sign-in | `PiModelCatalog`, `PiConfig`, `PiHome`, `PiSignIn` | Every provider, key and subscription login goes through pi |
| Engine patches | `docs/pi-engine.md`, `scripts/pi-engine-patches/` | History paging, image refs, stream-idle timeout, checkpoint recovery, skill watching |

Rough size: 39 Swift files named `Pi*`/`RPC*` (~16k lines), 112 Swift files referencing the RPC or
pi launch types, and `SessionServer.swift` at 12k lines. There is no backend abstraction today.

## How T3 Code does it

T3 Code keeps pi. It is one provider among many: Codex, Claude, Antigravity, OpenCode, Cursor, Pi,
Kiro and others, plus any Agent Client Protocol (ACP) agent from a registry or a local command.

```mermaid
flowchart LR
  UI[Web / desktop / mobile] -- RPC --> Orch[Orchestration + event store]
  Orch --> Adapter[ProviderAdapter V2 events]
  Adapter --> Codex["codex app-server (JSON-RPC stdio)"]
  Adapter --> Claude["Claude Agent SDK query()"]
  Adapter --> ACP["ACP: agy acp, registry agents"]
  Adapter --> Pi[pi SDK]
  Orch -. per-thread MCP server .-> Codex & Claude & ACP
```

- **One normalized event model.** `packages/provider-core/src/server/ProviderAdapter.ts` defines
  `ProviderAdapterV2Event` (`message.updated`, `turn_item.updated`, `plan.updated`,
  `runtime_request.updated`, `subagent.updated`, ...). Approvals and questions become
  `runtime_request`s that keep the native request ID so the answer goes back to the harness.
- **Codex:** spawns `codex app-server` and speaks its JSON-RPC (`packages/effect-codex-app-server`,
  `Adapters/CodexAdapterV2.ts`). One app-server per instance, shared by threads. T3's permission
  modes map onto Codex `approvalPolicy` and `sandboxPolicy`.
- **Claude:** `@anthropic-ai/claude-agent-sdk` `query()` with `canUseTool`, permission modes,
  `resume`/`resumeSessionAt`, `forkSession` and `getSessionMessages`. The SDK launches Claude Code.
- **Antigravity:** `agy acp`, through the generic ACP runtime (`packages/provider-acp`). The
  adapter is only ~450 lines because ACP does the work.
- **Its own tools:** each thread gets an authenticated T3 MCP server, passed to Codex's MCP config,
  Claude's `mcpServers`, and ACP's MCP bridge (`apps/server/src/mcp/`). Turns must keep working if
  that server is down (`docs/internals/03_providers.md`).
- **History is owned twice.** T3 stores its own event log (`OrchestrationEventStore`) for display;
  the harness keeps its native session for resume.
- **Sign-in:** reuses the user's CLI logins (ChatGPT for Codex, Claude subscription), with API keys
  as an alternative.
- **Gaps they accept and declare:** adapters must report unsupported fork, rollback, steering or
  subagents rather than fake them. ACP agents can't rewind, so after a rollback the next turn starts
  a fresh session seeded with the kept history.
- **Cost:** `ClaudeAdapterV2.ts` is ~17k lines, `CodexAdapterV2.ts` ~10k. The bespoke adapters are
  where the effort goes.

## What a Shepherd version would look like

1. **Put a harness boundary under `RPCThreadState`.** Keep `NativeThread` as the client contract
   and make pi RPC one source of thread events. This is the step that makes everything else
   possible, and it changes no user-visible behavior.
2. **Move Shepherd tools to one MCP server on the host.** The tools that only call the host socket
   (ask_user, terminals, notify, browser, designs, children, fleet) port to MCP mostly as-is. The
   extensions that hook pi's lifecycle (instructions, project context, naming, hooks, goals,
   prompt injection) have no MCP equivalent; each harness needs its own route (Claude SDK system
   prompt and hooks, Codex developer instructions, `AGENTS.md`).
3. **Add Codex app-server first.** Best-documented protocol, closest to pi RPC (items, turns,
   approvals), and reuses the user's ChatGPT login.
4. **Then Claude via the Agent SDK.** It needs Node, which Shepherd already ships.
5. **Then generic ACP** for Antigravity and anything else that speaks it. Cheapest per agent, but
   weakest on rewind and fork.
6. **Remove pi last, if ever.** T3 Code didn't, and pi is what gives Shepherd any-provider models
   (DeepSeek, OpenRouter, local), codemode and the engine patches above.

## What breaks or gets weaker without pi

- Fork, tree and history paging become per-harness; ACP agents can't rewind at all.
- Fleet transfer assumes a pi session file; each harness stores sessions differently.
- Model catalog and sign-in become per-harness (no single provider list).
- The pi patches (stream-idle timeout, checkpoint recovery, history pages for 270 MB threads) are
  gone; the harness's own behavior applies.
- Every user-facing change still has to land on Mac, iPhone, iPhone Duo and iPad, and approvals
  become a new UI surface pi never needed (pi runs with `--approve`).
