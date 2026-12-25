# Environment variables

> Read when you set, read or debug an environment variable: Shepherd's, a harness's, or the test isolation's.

## Set by you

| Variable | Effect |
| --- | --- |
| `SHEPHERD_SUPPORT_DIR` | Moves the support directory (socket, `state.json`, extensions, instructions, skills, subagent profiles, Pi and Kestrel homes, designs and the rest). Wins over the edition's `Shepherd` or `Shepherd Nightly` folder. With it set, the app never registers the background service and runs its own child host. |
| `SHEPHERD_MCP_CONFIG` | Moves the MCP servers file from `~/.config/mcp/mcp.json`. Set it in the Dev scheme to keep Dev's servers separate. |
| `SHEPHERD_THEME` | `shepherd-design-dark` or `shepherd-design-light` forces the appearance at launch (`shepherd-dark` still means dark). Resetting settings returns to it. |
| `SHEPHERD_TEXT_GENERATION_MODELS` | `provider/id,provider/id` (no slash matches any provider): the cheap models the namer tries first; the first also drafts commit messages. Settings ▸ Models ▸ Titles and commit messages wins over the shell; explicit picks carry a `pi:` or `kestrel:` prefix. |

No variable picks the host: every launch is a client of whoever owns `<support>/server.lock` (the
background service), else of its own `Shepherd --host --supervised` child. No variable turns a standard
build into the managed-engine trial. Pi starts enabled, Kestrel disabled; Muse Code, Claude
Code, Codex and Antigravity turn on when they are installed.

## Set by the host or app for agents

The app sets these and never reads them from the user's environment.

**Thread commands** (`CommandEnvironment.swift`)

- `_SHEPHERD_COMMAND_ENV`: in an ordinary thread, the script that replays your interactive login
  shell's environment before each command; empty in a restricted one. It reaches commands through
  Pi's `restore-env.sh`, Claude Code's `CLAUDE_CODE_SHELL_PREFIX`, and elsewhere `ZDOTDIR` and `BASH_ENV`.
  Helpers of an ordinary thread get it too, except Codex helpers and Muse Code helpers of another harness.
- The script replaces only what is unset, what the harness itself merely inherited, and Shepherd's
  private folders and stored keys, so a value set for an MCP server or one command stays. It puts your
  `PATH` first. It leaves `TMPDIR`, the terminal's variables and the harnesses' own folders alone.
- `_SHEPHERD_COMMAND_PATH`: your login `PATH`, which Claude Code is started with.

**Threads and Kestrel**

- `SHEPHERD_HARNESSES`: enabled harness IDs at launch, comma-separated; the host rechecks for
  `agent_spawn`.
- The Codex adapter (`Shepherd --codex-rpc`) gets `SHEPHERD_CODEX_*`: the access level, binary,
  home, session, model and what the thread starts with. A missing or unknown access level means
  restricted. `codex` itself gets none of them, no `SHEPHERD_*` value, and no `OPENAI_API_KEY`,
  `CODEX_API_KEY` or `CODEX_ACCESS_TOKEN`; its `CODEX_HOME` is `<support>/codex`. It gets the login
  shell's `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY` and `NO_PROXY` (and their lowercase forms), and
  `SSH_AUTH_SOCK` only in a thread with full access. A proxy's address can hold a password, so never log
  one or put it in an argument. Only the commands it runs get `SHEPHERD_OWNED_THREAD` and
  `SHEPHERD_OWNED_BASH` (below), which the adapter names in codex's `shell_environment_policy.set`, never
  in codex's own environment. An ordinary thread's codex also gets `_SHEPHERD_COMMAND_ENV`, `ZDOTDIR` and
  `BASH_ENV` (above); Muse Code's `muse` gets the same, with your login `PATH`, `SSH_AUTH_SOCK` and proxies.
  `SHEPHERD_CODEX_CHILD` lets Pi's children extension launch a Codex model. `SHEPHERD_CODEX_OPTIONS` holds
  what was changed on Settings ▸ Codex, as JSON, and is absent otherwise.
- The Muse Code adapter gets `SHEPHERD_MUSE_SHARE`, `_WEB_OFF`, `_USAGE_OFF` and `_ASK`, each `1` only when
  Settings ▸ Muse Code says so. It always tells `muse serve` `--contributor-mode on` or `off`.
- `SHEPHERD_EXT_ANSWER_STYLE`: the file a pi agent's answer-style extension rereads on each request; no
  file is pi's own default.
- `SHEPHERD_KESTREL_CHILD`: with Kestrel on, lets Pi's children extension launch a Kestrel model.
- Kestrel gets `SHEPHERD_AGENT_ID`, `SHEPHERD_SOCKET` and `SHEPHERD_HARNESS_SESSION`.
  `SHEPHERD_HOST_TOOLS=1` marks host-provided tools, not permission to act for a thread. A Kestrel side
  chat uses `--read-only`, without host tools or MCP servers.
- Never put an MCP secret in an argument: `KestrelMCP` passes server values by environment reference.
  Never put an MCP OAuth token in an argument or in the environment: Kestrel asks the host for it on
  each request.

**Claude Code threads** (`Shepherd --claude-rpc`, and the `claude` it starts)

- `HOME` is `<support>/ClaudeCode` and `CLAUDE_CONFIG_DIR` is `<support>/ClaudeCode/config`: sign-in and
  saved sessions depend on both. Commands get your `HOME` (above); a restricted thread's only where you
  have git or gh settings.
- `TMPDIR` is `sh-claude` (`sh-claude-nightly` for Shepherd Nightly) in macOS's per-user temporary folder,
  mode 0700, made when needed. It is outside the support directory because agents delete scratch copies
  there recursively. `SHEPHERD_SUPPORT_DIR` doesn't move it, and the host's own `TMPDIR` is ignored.
  Shepherd leaves an older `<support>/ClaudeCode/tmp` alone.

**Antigravity threads** (`Shepherd --antigravity-rpc`, which starts from an empty environment)

- `SHEPHERD_ANTIGRAVITY_BINARY`, `_HOME` (`<support>/antigravity`), `_SESSION`, `_MODEL`, `_THINKING`:
  the verified `agy`, Shepherd's files and what the thread runs.
- `SHEPHERD_ANTIGRAVITY_FULL_ACCESS=1`: ordinary threads only, decided on every launch and never
  inherited. The adapter then starts `agy acp` with its full-access flag.
- `SHEPHERD_ANTIGRAVITY_COMPACT_AT`: Settings ▸ Antigravity ▸ Compact at, when chosen; the adapter gives `agy`
  `AGY_CLI_AUTO_COMPACT_OVERRIDE`, which is never taken from your own environment.
- `SHEPHERD_ANTIGRAVITY_SEED` (another harness's conversation), `_MCP` (Settings' MCP servers, secrets
  included), `_INSTRUCTIONS` (a file) and `_SKILLS` (folders).
- `agy` itself gets only `PATH`, `HOME`, `TMPDIR`, `USER`, `LOGNAME`, `LANG`, `LC_ALL`, `SHELL`,
  `AGY_CLI_DISABLE_AUTO_UPDATE=true` and the login shell's `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY` and
  `NO_PROXY` (and their lowercase forms), and `SSH_AUTH_SOCK` only in a thread with full access. A proxy's
  address can hold a password, so never log one or put it in an argument. It gets no API key and no other
  `SHEPHERD_*` value (an ordinary thread's also gets `_SHEPHERD_COMMAND_ENV`, `ZDOTDIR` and `BASH_ENV`), except that `agy acp` gets the thread's `SHEPHERD_OWNED_THREAD` marker and
  `SHEPHERD_OWNED_BASH=harness:<adapter pid>`, which its commands inherit. The MCP servers it starts get
  an empty `SHEPHERD_OWNED_BASH`.

**Every pi agent**

- `SHEPHERD_AGENT_ID`, `SHEPHERD_SOCKET`, `SHEPHERD_EXT_STATUS`.
- `SHEPHERD_INSTRUCTIONS_DIR`: where Settings ▸ Instructions' `AGENTS.md` and `APPEND_SYSTEM.md` are.
- `SHEPHERD_PROMPTS_DIR`: `shepherd-prompts/`, the slash commands Shepherd ships.
- `SHEPHERD_SUBAGENTS_DIR`: `<support>/agents`, the profiles Kestrel also reads.
- `SHEPHERD_HOOKS_DIR`: `<support>/hooks`; empty for a project coordinator or a side chat.
- `SHEPHERD_OWNED_THREAD`: a random marker per pi launch, used to find processes that left tracked
  groups. Managed Bash adds `SHEPHERD_OWNED_BASH` per call. A subagent inherits the thread marker and
  gets one Bash scope per launch attempt. Only an explicit child or workflow cancel, or a Stop that
  aborts the child, sweeps that attempt; other child exits leave escaped jobs for thread teardown. User
  hooks and terminal tabs get neither marker. A Codex thread's commands carry its adapter's thread
  marker and one Bash scope per launch, a Codex subagent's its attempt. With both, a command is found
  when its thread closes, and one still running keeps its idle agent on the old engine after an
  in-place host update.
- The sign-in bridge alone gets `SHEPHERD_USAGE_EXTENSION=1`, while Settings ▸ Pi ▸ Subscription usage
  is on.

**The launcher (`<support>/pi/bin/pi`)** sets aside every `PI_*`, `JITI_*`, `NODE_*` and `OPENSSL_CONF`
it was given as `_SHEPHERD_STASH_<name>` (listed in `_SHEPHERD_STASH_NAMES`; `restore-env.sh` gives
them back to pi's shell commands). It then pins `PI_CODING_AGENT_DIR` (Shepherd's home),
`PI_PACKAGE_DIR` (the engine's package), `PI_OFFLINE=1`, `PI_SKIP_VERSION_CHECK=1` and
`PI_TELEMETRY=0`. The user's own `NODE_EXTRA_CA_CERTS` is kept; without one it points at the home's
non-empty keychain export, so Node trusts private CAs (the sign-in bridge does the same).

**With the matching feature on**

| Variable | Set when and what it does |
| --- | --- |
| `SHEPHERD_EXT_PANES`, `SHEPHERD_SKILL_DIR` | The panes extension and the built-in skill about working in Shepherd (`shepherd-skill/`). |
| `SHEPHERD_EXT_BROWSER` | Settings ▸ Tools ▸ Browser; never a design's agent. |
| `SHEPHERD_COMPUTER_USE`, `SHEPHERD_COMPUTER_USE_HOME` | Settings ▸ Experiments ▸ Computer use: the bundled driver and `<support>/computer-use`. Threads only, never an automation, design agent or coordinator. |
| `SHEPHERD_NATIVE_CHILDREN`, `SHEPHERD_EXT_CHILDREN`, `SHEPHERD_CHILD_*` | Native subagents. `SHEPHERD_CHILD_MODEL`, `_THINKING`, `_CONTEXT` and `_CONCURRENCY` carry Settings ▸ Pi ▸ Subagents. The retired `SHEPHERD_CHILD_SCOPE` is ignored. |
| `SHEPHERD_EXT_GOAL=1`, `SHEPHERD_GOALS_ENABLED` | The goal controller always loads so the experiment can switch live. `SHEPHERD_GOALS_ENABLED` is `1` only while Settings ▸ Experiments ▸ Goals is on; off pauses goal work without aborting tools. |
| `SHEPHERD_EXT_VISION`, `SHEPHERD_VISION_MODELS` | `shepherd-vision.ts` replaces images with descriptions for models that can't view them. `SHEPHERD_VISION_MODELS` (`provider/id`) is the describer picked in Settings ▸ Models ▸ Describe images for; unset is Automatic, the cheapest signed-in model that takes images. |
| `SHEPHERD_MCP_EXECUTABLE` | With MCP on: the executable the Pi adapter starts with `--thread-mcp` (`builtin:mcp` selects Shepherd's bridge). |
| `SHEPHERD_MCP_SECRET_<SERVER>_<NAME>`, `SHEPHERD_MCP_SECRETS` | Keychain secrets the derived `mcp.json` references, and their names so they are removed from the model's shell. |
| `SHEPHERD_EXT_MCP_PROJECT=1` | Settings ▸ Tools: opt into a repository's `.mcp.json`. |
| `SHEPHERD_EXT_CONTEXT` | Settings ▸ Pi ▸ Context and tools ▸ Trim old tool output. |
| `SHEPHERD_DEFER_TOOLS=1` | Load rarely used tools on demand, for threads and automations, never a design's agent ([context budget](context-budget.md#deferred-tools)). |
| `SHEPHERD_THREADS_START_THREADS=1` | Settings ▸ Agents ▸ Threads can start threads. Off, the host also refuses `agent_spawn` in a turn no person started. |
| `SHEPHERD_NEEDS_NAME`, `SHEPHERD_AUTOMATION`, `SHEPHERD_MODEL` | Per agent. |
| `SHEPHERD_SUGGEST_FILES` | Settings ▸ Experiments ▸ Suggested instructions: files `suggest_instruction` may draft a line for. |
| `SHEPHERD_DESIGN_ID`, `SHEPHERD_DESIGN_SKILL_DIR` | An agent drawing a design (`design-skill/`). |
| `SHEPHERD_DESIGN_TOOLS=1` | Ordinary interactive threads while the Design tool experiment is on; calls need an explicit design ID except `design_list`, `design_create` and `system_create`. |
| `SHEPHERD_DESIGN_REFS` (`on` or `granted`) | Loads `design_get` and `design_note` in a thread drawing no design, while the Design tool and Settings ▸ Tools ▸ Design references are on. |

A Pi side chat (`/btw`) launches with `--tools read,grep,find,ls --no-mcp`, no MCP extension,
`SHEPHERD_GOALS_ENABLED=0` and an empty `SHEPHERD_HOOKS_DIR`.

**`SHEPHERD_ORCHESTRATOR`** (`1`; an Orchestrator's own thread only) adds the `orchestrator_*` tools and
its way of working on Pi and Kestrel alike, both from `shepherd-orchestrator.json`. The thread keeps every
other tool. The threads it dispatches to never have it set.

## Tests, debugging and tooling

| Variable | Effect |
| --- | --- |
| `SHEPHERD_PI_ENGINE` | Debug builds only: one executable the launcher starts instead of the bundled engine; never looked up on `PATH`. |
| `SHEPHERD_HOOKS_HOME` | Debug builds: the home whose hooks files (`.shepherd/hooks.json`, `.claude/settings.json`, `.codex/…`) Settings ▸ Hooks reads and writes, instead of `HOME`. The host also passes the resolved home to every pi agent under this name, in any build. |
| `SHEPHERD_YOUR_PI` | A decoy standalone pi folder in tests, planted to prove Shepherd never reads it. |
| `SHEPHERD_COMMAND_LIMIT_SECONDS` | Replaces the 20-minute limit on a pi bash call with no timeout. The host sets it only when Settings ▸ Pi ▸ Command time limit is not the default, and helpers inherit it. |
| `SHEPHERD_PREVIEW_DIR`, `SHEPHERD_LIVE_MODEL`, `SHEPHERD_PERF_REPORT` | Enable preview renders, the live-model run and timing reports ([testing](testing.md)). |
| `SHEPHERD_PREVIEW_ONLY` | Comma-separated words limiting `everySurfaceRenders` to matching surfaces. |
| `SHEPHERD_REQUIRE_OCR=1` | Fail, rather than skip, tests where Vision can't read text. |
| `SHEPHERD_TIMING_TESTS=0` | Skip timing-sensitive tests. |
| `SHEPHERD_ENGINE_SMOKE` | A built app or `.build/pi-engine` for the engine smoke. |
| `SHEPHERD_START_TIMELINE` | A file the host appends each startup and thread-start step to (`uptime-ns`, name, detail). Unset, only signposts. |
| `SHEPHERD_START_TIMING=1` | Runs the start-timing benchmark; `SHEPHERD_START_TIMING_ENGINE`, `_RUNS`, `_SPACES`, `_APP`, `_OUT` and `_DUMP` configure it. |
| `SHEPHERD_VALIDATION_DIR` | Set by `scripts/validate.py`: the run's `mac/` artifact directory. |
| `SHEPHERD_BUILD_WRAPPER` | Optional executable `scripts/validate.py` runs build and test commands through. |
| `SHEPHERD_GOLDEN_CAPTURE` | A file the `c-settings` test writes observations to instead of comparing with `Tests/Fixtures/settings-write-paths.json`. |
| `SHEPHERD_DESIGN_CANVAS` | A design folder (holding `project/canvas.json`) for `DesignCanvasFidelityCheck` and `DesignStyleEditTests`. With `SHEPHERD_PREVIEW_DIR`, snapshots go to `design-canvas/<board>.png`. |

**`PI_CODING_AGENT_DIR`** is pi's own variable. Shepherd always pins it to `<support>/pi` and never reads
the folder named in the environment or `~/.pi/agent`. Terminals blank it,
`PI_CODING_AGENT_SESSION_DIR`, `PI_PACKAGE_DIR` and `PI_OFFLINE`, so a terminal's pi takes them only
from the user's startup files.
