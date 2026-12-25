# Environment variables

> Read when setting, reading, or debugging Shepherd, harness, or test-isolation environment variables.

## Set by you

| Variable | Effect |
| --- | --- |
| `SHEPHERD_SUPPORT_DIR` | Overrides `<support>` (socket, `state.json`, extensions, instructions, skills, profiles, Pi/Kestrel homes, designs). Disables launchd service registration and runs a child host. |
| `SHEPHERD_MCP_CONFIG` | Overrides `~/.config/mcp/mcp.json` (set in Dev scheme to isolate Dev servers). |
| `SHEPHERD_THEME` | Forces appearance: `shepherd-design-dark` (or `shepherd-dark`) / `shepherd-design-light`. |
| `SHEPHERD_TEXT_GENERATION_MODELS` | Comma-separated `provider/id` list for thread naming and commit drafts (Settings ▸ Models wins; explicit picks use `pi:` or `kestrel:` prefix). |

No variable picks the host (every launch connects to `<support>/server.lock` or spawns `Shepherd --host --supervised`) or enables managed engines. Pi starts enabled, Kestrel disabled; Muse Code, Claude Code, Codex, and Antigravity enable when installed.

## Set by the host or app for agents

Set by Shepherd; never read from the user's ambient environment.

### Non-Pi harnesses

| Harness | Environment rules |
| --- | --- |
| **All** | `SHEPHERD_HARNESSES` (comma-separated enabled IDs; host rechecks on `agent_spawn`). `SHEPHERD_CODEX_CHILD` / `SHEPHERD_KESTREL_CHILD` let Pi's children extension spawn those harnesses. |
| **Kestrel** | `SHEPHERD_AGENT_ID`, `SHEPHERD_SOCKET`, `SHEPHERD_HARNESS_SESSION`, `SHEPHERD_HOST_TOOLS=1` (marks host tools, not permission). Side chats add `--read-only` (no host tools/MCP). MCP secrets pass by env ref (`KestrelMCP`), never args; OAuth tokens are requested per call from host. |
| **Codex** (`--codex-rpc`) | Adapter gets `SHEPHERD_CODEX_*` (missing/unknown access = restricted). `codex` itself gets `CODEX_HOME=<support>/codex`, login-shell proxy vars (`HTTP_PROXY`/`HTTPS_PROXY`/`ALL_PROXY`/`NO_PROXY`, upper/lower — never log or pass as args), and `SSH_AUTH_SOCK` only with full access; **no** `SHEPHERD_*` or `OPENAI_API_KEY`/`CODEX_API_KEY`/`CODEX_ACCESS_TOKEN`. Only its child commands receive `SHEPHERD_OWNED_THREAD` and `SHEPHERD_OWNED_BASH` via `shell_environment_policy.set`. |
| **Claude Code** (`--claude-rpc`) | `HOME=<support>/ClaudeCode`, `CLAUDE_CONFIG_DIR=<support>/ClaudeCode/config`. `TMPDIR` is macOS per-user temp `sh-claude` (`sh-claude-nightly` for Nightly), mode `0700`, unaffected by `SHEPHERD_SUPPORT_DIR` or host `TMPDIR`. |
| **Antigravity** (`--antigravity-rpc`) | Starts from empty env. Adapter gets `SHEPHERD_ANTIGRAVITY_{BINARY,HOME,SESSION,MODEL,THINKING,SEED,MCP,INSTRUCTIONS,SKILLS}`, `SHEPHERD_ANTIGRAVITY_COMPACT_AT` (when chosen; sets `AGY_CLI_AUTO_COMPACT_OVERRIDE`, never read from your shell), and `SHEPHERD_ANTIGRAVITY_FULL_ACCESS=1` (ordinary threads with Ask before acting off, never inherited). `agy` gets only `PATH`, `HOME`, `TMPDIR`, `USER`, `LOGNAME`, `LANG`, `LC_ALL`, `SHELL`, `AGY_CLI_DISABLE_AUTO_UPDATE=true`, proxy vars (never log), `SSH_AUTH_SOCK` (full access only), `SHEPHERD_OWNED_THREAD`, and `SHEPHERD_OWNED_BASH=harness:<adapter pid>` (blanked for MCP servers it spawns). |

**Thread commands** (`CommandEnvironment.swift`): in an ordinary thread with Ask before acting off, `_SHEPHERD_COMMAND_ENV` names the script that replays your interactive login shell's environment before each command, and `_SHEPHERD_COMMAND_PATH` holds your login `PATH`; both are empty in a restricted or asking one. It reaches commands through Pi's `restore-env.sh`, Claude Code's `CLAUDE_CODE_SHELL_PREFIX`, and elsewhere `ZDOTDIR` and `BASH_ENV`. Values set for an MCP server or one command, `TMPDIR`, and the harnesses' own folders stay. Helpers of an ordinary thread get it too, except Codex helpers and Muse Code helpers of another harness.

### Every Pi agent and launcher

- **Base vars:** `SHEPHERD_AGENT_ID`, `SHEPHERD_SOCKET`, `SHEPHERD_EXT_STATUS`, `SHEPHERD_INSTRUCTIONS_DIR`, `SHEPHERD_PROMPTS_DIR` (`shepherd-prompts/`), `SHEPHERD_SUBAGENTS_DIR` (`<support>/agents`), `SHEPHERD_HOOKS_DIR` (`<support>/hooks`; empty for coordinators/side chats).
- **Process ownership markers:** `SHEPHERD_OWNED_THREAD` (random per launch) + `SHEPHERD_OWNED_BASH` (per managed Bash call or subagent attempt) let close/cancel/stop sweep escaped processes and keep idle agents on the old engine during in-place updates. User hooks and terminal tabs get neither.
- **Sign-in bridge:** gets `SHEPHERD_USAGE_EXTENSION=1` when Subscription usage is on.
- **Launcher (`<support>/pi/bin/pi`):** stashes incoming `PI_*`, `JITI_*`, `NODE_*`, `OPENSSL_CONF` as `_SHEPHERD_STASH_<name>` (`_SHEPHERD_STASH_NAMES`; `restore-env.sh` restores them for pi's shell commands). Pins `PI_CODING_AGENT_DIR` (`<support>/pi`), `PI_PACKAGE_DIR`, `PI_OFFLINE=1`, `PI_SKIP_VERSION_CHECK=1`, `PI_TELEMETRY=0`. Keeps user `NODE_EXTRA_CA_CERTS` (else points to keychain export).
- **Pi side chat (`/btw`):** `--tools read,grep,find,ls --no-mcp`, no MCP extension, `SHEPHERD_GOALS_ENABLED=0`, empty `SHEPHERD_HOOKS_DIR`.
- **Orchestrator (`SHEPHERD_ORCHESTRATOR=1`):** Orchestrator's own thread only (Pi and Kestrel); adds `orchestrator_*` tools from `shepherd-orchestrator.json`. Dispatched threads never get it.

### Feature-gated Pi variables

| Variable | When set / purpose |
| --- | --- |
| `SHEPHERD_EXT_PANES`, `SHEPHERD_SKILL_DIR` | Panes extension + built-in Shepherd skill (`shepherd-skill/`). |
| `SHEPHERD_EXT_BROWSER` | Settings ▸ Tools ▸ Browser (never design agents). |
| `SHEPHERD_COMPUTER_USE`, `SHEPHERD_COMPUTER_USE_HOME` | Computer use experiment: driver + `<support>/computer-use` (threads only). |
| `SHEPHERD_NATIVE_CHILDREN`, `SHEPHERD_EXT_CHILDREN`, `SHEPHERD_CHILD_{MODEL,THINKING,CONTEXT,CONCURRENCY}` | Native subagents settings (`SHEPHERD_CHILD_SCOPE` is retired/ignored). |
| `SHEPHERD_EXT_GOAL=1`, `SHEPHERD_GOALS_ENABLED` | Goal controller always loads; `SHEPHERD_GOALS_ENABLED=1` while Goals experiment is on. |
| `SHEPHERD_EXT_VISION`, `SHEPHERD_VISION_MODELS` | `shepherd-vision.ts` image describer (`provider/id`, unset = Automatic). |
| `SHEPHERD_MCP_EXECUTABLE`, `SHEPHERD_MCP_SECRET_<SERVER>_<NAME>`, `SHEPHERD_MCP_SECRETS`, `SHEPHERD_EXT_MCP_PROJECT=1` | MCP (`builtin:mcp` = Shepherd bridge), Keychain secrets (stripped from model shell), repo `.mcp.json` opt-in. |
| `SHEPHERD_EXT_CONTEXT`, `SHEPHERD_DEFER_TOOLS=1` | Context trimming; deferred tools for threads/automations, never design agents ([context-budget.md](context-budget.md#deferred-tools)). |
| `SHEPHERD_THREADS_START_THREADS=1` | Allows `agent_spawn` in non-user turns (also host-enforced). |
| `SHEPHERD_NEEDS_NAME`, `SHEPHERD_AUTOMATION`, `SHEPHERD_MODEL`, `SHEPHERD_SUGGEST_FILES` | Per-agent flags and `suggest_instruction` targets. |
| `SHEPHERD_DESIGN_ID`, `SHEPHERD_DESIGN_SKILL_DIR`, `SHEPHERD_DESIGN_TOOLS=1`, `SHEPHERD_DESIGN_REFS` | Design agent identity/skill; interactive design tools (`on`/`granted` for `design_get`/`design_note`). |

## Tests, debugging, and tooling

| Variable | Effect |
| --- | --- |
| `SHEPHERD_PI_ENGINE` | Debug only: override bundled engine executable (no `PATH` lookup). |
| `SHEPHERD_HOOKS_HOME` | Debug: override `HOME` for Settings ▸ Hooks. Host always passes resolved hooks home to pi agents under this name. |
| `SHEPHERD_YOUR_PI` | Decoy standalone pi dir in tests to prove isolation. |
| `SHEPHERD_COMMAND_LIMIT_SECONDS` | Replaces the 20-min pi bash timeout; set by the host when Settings ▸ Pi ▸ Command time limit is non-default, inherited by helpers. |
| `SHEPHERD_PREVIEW_DIR`, `SHEPHERD_PREVIEW_ONLY`, `SHEPHERD_LIVE_MODEL`, `SHEPHERD_PERF_REPORT` | Preview renders (comma-filtered), live-model suite, perf reports ([testing.md](testing.md)). |
| `SHEPHERD_REQUIRE_OCR=1`, `SHEPHERD_TIMING_TESTS=0` | Fail instead of skip on OCR; skip timing-sensitive tests. |
| `SHEPHERD_ENGINE_SMOKE` | App or `.build/pi-engine` path for engine smoke tests. |
| `SHEPHERD_START_TIMELINE`, `SHEPHERD_START_TIMING=1` | Startup trace file; start-timing benchmark (`_ENGINE`, `_RUNS`, `_SPACES`, `_APP`, `_OUT`, `_DUMP`). |
| `SHEPHERD_VALIDATION_DIR`, `SHEPHERD_BUILD_WRAPPER`, `SHEPHERD_GOLDEN_CAPTURE` | `validate.py` output dir, build wrapper, and `c-settings` golden capture file. |
| `SHEPHERD_DESIGN_CANVAS` | Design folder (`project/canvas.json`) for `DesignCanvasFidelityCheck` / `DesignStyleEditTests`. |

**`PI_CODING_AGENT_DIR`:** Shepherd always pins `<support>/pi` and ignores user env / `~/.pi/agent`. Terminal tabs blank `PI_CODING_AGENT_DIR`, `PI_CODING_AGENT_SESSION_DIR`, `PI_PACKAGE_DIR`, and `PI_OFFLINE` so a terminal's pi reads only the user's shell config.
