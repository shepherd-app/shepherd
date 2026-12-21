# Environment variables

> Read when you set, read or debug an environment variable: Shepherd's, a harness's, or the test isolation's.

**Environment variables:**

- **`SHEPHERD_SUPPORT_DIR`** moves the support directory: the socket, `state.json`, installed
  extensions, `automation-runs.json`, Settings ▸ Instructions' files
  (`instructions/`), shared skills (`skills/installed/`), their state and git caches (`skills/`), shared subagent profiles (`agents/`), the Pi and Kestrel homes (`pi/`, `kestrel/`), designs (`designs/`), design systems (`design-systems/`), and subagent artifacts. It wins over the edition's own folder
  (`Shepherd`, or `Shepherd Nightly` in Shepherd Nightly).
- No variable picks the host: every launch is a client of the host that owns
  `<support>/server.lock` (launchd's background service), else of the app's own
  `Shepherd --host --supervised` child, which `HostSupervisor` restarts on a crash and stops at
  Quit. Shepherd and Shepherd Nightly register the service (`BackgroundService`); Dev, or any
  launch with `SHEPHERD_SUPPORT_DIR` set, never registers and always runs its own child.
- **`SHEPHERD_MCP_CONFIG`** moves the MCP servers file (Settings ▸ Tools) away from
  `~/.config/mcp/mcp.json`. Test isolation points it at a scratch file; setting it in the Dev
  scheme keeps Dev's servers apart from the everyday app's.
- **`SHEPHERD_THEME=shepherd-design-dark|shepherd-design-light`** forces an appearance at launch (the
  older `shepherd-dark` still means dark), which is handy for screenshots. Resetting settings
  returns to it.
- **Harness selection:** Standard builds bundle Pi and link Kestrel (`Shepherd --kestrel-rpc`).
  Pi starts enabled, Kestrel disabled. The private managed-engine trial is a separate build
  with separately installed runtimes; setting a variable at launch cannot turn a standard build
  into the trial. Neither build looks for a user's harness on `PATH`.
- **Set by the host for threads:** `SHEPHERD_HARNESSES` lists enabled harness IDs at launch,
  comma-separated. The host rechecks availability for `agent_spawn`. With Kestrel on,
  `SHEPHERD_KESTREL_CHILD` lets Pi's children extension launch a Kestrel model.
  Kestrel gets `SHEPHERD_AGENT_ID`, `SHEPHERD_SOCKET` and `SHEPHERD_HARNESS_SESSION`;
  `SHEPHERD_HOST_TOOLS=1` marks host-provided tools, not permission to act for a thread.
  A Kestrel side chat uses `--read-only`, without host tools or MCP servers. `KestrelMCP`
  passes server values by environment reference, not in arguments. The host supplies MCP
  OAuth credentials on request; those tokens go in neither the arguments nor the environment.
- **Set by the app for pi, never read from the user's environment:**
  - Always: `SHEPHERD_AGENT_ID`, `SHEPHERD_SOCKET`, `SHEPHERD_EXT_STATUS`,
    `SHEPHERD_INSTRUCTIONS_DIR` (where the instructions extension reads Settings ▸ Instructions'
    `AGENTS.md` and `APPEND_SYSTEM.md`), and `SHEPHERD_OWNED_THREAD`, a random marker per thread pi
    launch used to find processes that left tracked groups. Managed Bash adds `SHEPHERD_OWNED_BASH`
    per call. A subagent inherits the thread marker and gets one Bash scope per launch attempt.
    Only an explicit child or workflow cancel, or a Stop that aborts the child, requests a sweep of
    that attempt. A child exit, pause, deadline or other system stop leaves escaped jobs for thread
    teardown. User hooks and terminal tabs get neither marker.
  - The sign-in bridge alone gets `SHEPHERD_USAGE_EXTENSION=1` when Settings ▸ Pi ▸ Subscriptions ▸
    Subscription usage is on; without it `shepherd-usage.mjs` does nothing.
  - By the launcher (`<support>/pi/bin/pi`), after setting aside every `PI_*`, `JITI_*`, `NODE_*`
    and `OPENSSL_CONF` it was started with under `_SHEPHERD_STASH_<name>` (listed in
    `_SHEPHERD_STASH_NAMES`, and put back for pi's shell commands by `restore-env.sh`):
    `PI_CODING_AGENT_DIR` (Shepherd's home), `PI_PACKAGE_DIR` (the engine's package),
    `PI_OFFLINE=1`, `PI_SKIP_VERSION_CHECK=1`, `PI_TELEMETRY=0`, and,
    when the user set no `NODE_EXTRA_CA_CERTS` of their own and the home's keychain export
    (`PiHome.keychainCertificatesFile`, private CAs the Mac's keychain trusts — an internal proxy
    or MCP server's root) isn't empty, `NODE_EXTRA_CA_CERTS` pointing at it (the sign-in bridge,
    which runs the engine's node directly, falls back the same way).
  - With the matching extension on: `SHEPHERD_EXT_PANES` with `SHEPHERD_SKILL_DIR` (the built-in skill on working in
    Shepherd, which the app writes to the support directory's `shepherd-skill/`), `SHEPHERD_EXT_BROWSER` (the installed
    `shepherd-browser.ts`, for Settings ▸ Tools ▸ Browser; never in a design's agent),
    `SHEPHERD_COMPUTER_USE` and `SHEPHERD_COMPUTER_USE_HOME` (the driver in the bundled `Contents/Helpers/ShepherdComputerUse.app` and
    `<support>/computer-use`, for Settings ▸ Experiments ▸ Computer use; threads only, never an automation, a design's
    agent or a coordinator),
    `SHEPHERD_NATIVE_CHILDREN`,
    `SHEPHERD_EXT_CHILDREN`, and `SHEPHERD_CHILD_*`. The retired `SHEPHERD_CHILD_SCOPE` is
    ignored; `SHEPHERD_SUBAGENTS_DIR` points at `<support>/agents`, the same profiles the
    host reads for Kestrel. `SHEPHERD_CHILD_MODEL`,
    `SHEPHERD_CHILD_THINKING`, `SHEPHERD_CHILD_CONTEXT` and `SHEPHERD_CHILD_CONCURRENCY` retain
    their Settings ▸ Pi ▸ Subagents settings; `SHEPHERD_EXT_GOAL=1` loads the
    conversation-goal controller after the child controller, even while the experiment is off
    so it can switch live. `SHEPHERD_GOALS_ENABLED` is explicitly `0` by default, `1` only while
    Settings > Experiments > Goals is on. The host's internal configure command updates running
    controllers without restarting pi; off pauses/cancels goal work without aborting tools.
    There is no checker model; the worker finishes a goal itself. `SHEPHERD_HOOKS_DIR` (every agent but a project
    coordinator and a side chat) is `<support>/hooks`, where the hooks runtime reads `settings.json`.
  - A Pi side chat (`/btw`, `Agent.sideChatOf`) launches with `--tools read,grep,find,ls --no-mcp` (pi registers no other tool, so
    no extension or codemode script can turn one on), no MCP extension, `SHEPHERD_GOALS_ENABLED=0` and an empty `SHEPHERD_HOOKS_DIR`.
    For Settings ▸ Tools ▸ MCP servers (loaded on demand while Settings ▸ Pi ▸ Load MCP tools on demand is on), pi's own MCP
    (`-e builtin:mcp`, no variable) and `SHEPHERD_MCP_SECRET_<SERVER>_<NAME>`, one per Keychain
    secret the derived `mcp.json` refers to, with `SHEPHERD_MCP_SECRETS` naming them (the launcher keeps them from the model's shell and the servers that don't name them), and `SHEPHERD_EXT_MCP_PROJECT=1` (the installed
    `shepherd-mcp-project.ts`) while Settings ▸ Tools ▸ Also use a repo's .mcp.json is on.
  - For Settings ▸ Pi ▸ Context and tools: `SHEPHERD_EXT_CONTEXT` (the installed `shepherd-context.ts`) while Trim old tool
    output is on, and `SHEPHERD_DEFER_TOOLS=1` while Defer rarely used tools is on, for a thread's and an automation's
    agent and never a design's (docs/context-budget.md). The extensions register the browser, other-thread,
    automation, review and ordinary-thread design tools `deferred` when they read it, and the launch adds `-e builtin:tool-search`,
    which `shepherd-status.ts` turns on only where codemode is off.
  - `SHEPHERD_THREADS_START_THREADS=1` while Settings ▸ Agents ▸ Threads can start threads is on: `agent_spawn`'s words let the
    agent start a thread for separate work unasked. Off, the host also refuses agent_spawn in a turn a person didn't start.
  - `SHEPHERD_COMMAND_LIMIT_SECONDS`: a test seam, never set by the app. A bash call with no timeout gets 20 minutes
    (`shepherd-status.ts` for an agent, `shepherd-children.ts` for a helper); this variable replaces that number.
  - Every agent: `SHEPHERD_PROMPTS_DIR`, the support directory's `shepherd-prompts/`, the slash commands Shepherd ships
    (`/issue`), which `shepherd-status.ts` hands pi as prompt templates.
  - Per agent: `SHEPHERD_NEEDS_NAME`, `SHEPHERD_AUTOMATION`, `SHEPHERD_MODEL`,
    `SHEPHERD_SUGGEST_FILES` (the files its `suggest_instruction` may draft a line for, while
    Settings ▸ Experiments ▸ Suggested instructions is on for its kind of agent), and, for an
    agent that draws a design, `SHEPHERD_DESIGN_ID` and `SHEPHERD_DESIGN_SKILL_DIR` (the design
    skill the app writes to the support directory's `design-skill/`).
    Ordinary interactive threads get `SHEPHERD_DESIGN_TOOLS=1` and the skill directory while the
    Design tool experiment is on. Their design tools require an explicit design ID on each call,
    except `design_list`, `design_create` and `system_create`.
    `SHEPHERD_DESIGN_REFS` (`on`, or `granted` for a thread that already holds a design
    reference) loads design_get and design_note in a thread that draws no design, while Settings ▸
    Experiments ▸ Design tool and Settings ▸ Tools ▸ Design references are on.
- **`SHEPHERD_TEXT_GENERATION_MODELS`** (`provider/id,provider/id`; an entry without a slash
  matches any provider) overrides the cheap models the namer tries before the agent's own, and
  its first entry is the model a commit-message draft runs on. Settings ▸ Models ▸ Titles and
  commit messages takes precedence over the shell value. Explicit picker choices include a
  `pi:` or `kestrel:` prefix so matching provider/model IDs use the selected account.
  Automatic leaves the existing fallback order in place.
- **`SHEPHERD_EXT_VISION`** (the installed `shepherd-vision.ts`, every Pi agent) turns on image
  describing for a model whose catalog input kinds lack images: each image in what the model
  is sent is swapped for a description, and the design and browser tools keep their picture
  for it instead of stripping it. **`SHEPHERD_VISION_MODELS`** (same shape as
  `SHEPHERD_TEXT_GENERATION_MODELS`) is the describer Settings ▸ Models ▸ Describe images for
  picked; unset is Automatic, the cheapest signed-in model that takes images.
- **`SHEPHERD_ORCHESTRATOR_ROLE`** (`lead` or `engineer`; the installed `shepherd-orchestrator.ts`, an
  Orchestrator's agents only) picks the tools it registers. A lead gets team, recall, report, assign,
  follow-up and review tools plus host-checked, Space-scoped read, search, edit, write and read-only
  shell operations, never pi's unrestricted builtins; an engineer gets progress and evidence for its own
  attempt. Any other value registers nothing. It sends its requests to `SHEPHERD_SOCKET` as
  `SHEPHERD_AGENT_ID`, and the host decides what that agent may do.
- **`SHEPHERD_PI_ENGINE`** (Debug builds only: `swift test` and the Dev scheme) names one
  executable that takes pi's arguments, which the launcher then starts instead of the engine the
  app ships (`PiEngine`). The tests point it at a stand-in. Release builds ignore it, and a set
  value is never looked up on PATH.
- **`SHEPHERD_HOOKS_HOME`** (Debug builds only) names the home folder whose This Mac hooks files
  (`.shepherd/hooks.json`, `.claude/settings.json`, `.codex/…`) Settings › Hooks reads and writes,
  instead of `HOME`. The test isolation sets it. Every agent's pi is given the home Settings › Hooks
  reads under this name, in any build, and its hooks runtime (`shepherd-hooks.ts`) reads it instead
  of `HOME`.
- **`SHEPHERD_YOUR_PI`** (Debug builds only) names a decoy standalone pi folder in tests: what a
  user's `~/.pi/agent` would be, planted to prove Shepherd never reads it. Shepherd sets no home
  from it and copies nothing from it; the test isolation points it at a scratch folder.
- **`SHEPHERD_PREVIEW_DIR`**, **`SHEPHERD_LIVE_MODEL`**, and **`SHEPHERD_PERF_REPORT`** switch on
  the preview renders, the live-model run, and the long-list timing report (see Testing).
  **`SHEPHERD_PREVIEW_ONLY`** (comma-separated words) limits a suite's `everySurfaceRenders` to the surfaces whose name has one.
  **`SHEPHERD_REQUIRE_OCR=1`** fails the tests that read the screen with Vision, rather than skipping them, on a Mac where Vision can't read text.
  **`SHEPHERD_ENGINE_SMOKE`** names a built app (or `.build/pi-engine`) for the engine smoke.
  **`SHEPHERD_BENCHMARK`** switches on the benchmarks that print timings: `ComposerMenuBenchmarkTests`
  (the composer's menus over a full model catalog), `DataPathBenchmarks` (the server's data path),
  and `PiSessionFileTests`' runtime-state check.
- **`SHEPHERD_START_TIMELINE`** names a file; with it set, the host appends a line (`uptime-ns`, name, detail)
  for each step of its start and of a thread's start (`StartTimeline`). Unset, each is one signpost event
  (subsystem `com.shepherd.sessions`, category "Start") and nothing is written. `HostStartTimingTests` sets it
  on a scratch host; **`SHEPHERD_START_TIMING=1`** runs its benchmark (with `SHEPHERD_START_TIMING_ENGINE`,
  `_RUNS`, `_SPACES`, `_APP`, `_OUT` and `_DUMP` to choose the engine, run count, spaces, a built app, and where the
  table and each scenario's marks go).
- **`SHEPHERD_VALIDATION_DIR`** is set by `scripts/validate.py` to the run's `mac/` artifact directory.
  The named tests write step records and any other evidence there.
- **`SHEPHERD_BUILD_WRAPPER`** is an optional executable for `scripts/validate.py` to run build and
  test commands through. Without it, the validator calls the tools directly.
- **`SHEPHERD_GOLDEN_CAPTURE`** is a file path: the `c-settings` case writes its observations there instead of comparing them with `Tests/Fixtures/settings-write-paths.json`. Set it by hand to capture a golden.
- **`SHEPHERD_DESIGN_CANVAS`** points `DesignCanvasFidelityCheck` at a design folder (one holding
  `project/canvas.json`): it renders every board at its canvas size, with Google Fonts, reports
  what each drew, and with `SHEPHERD_PREVIEW_DIR` set writes each snapshot to
  `design-canvas/<board>.png` there, to compare by eye against the canvas's own thumbnails.
  `DesignStyleEditTests` reads it too, to splice every element of every board of that canvas
  (the folder, or its `project/`).
- **`SHEPHERD_TIMING_TESTS=0`** skips the timing-sensitive tests, which run everywhere else, CI included
  (see Testing).
- **`PI_CODING_AGENT_DIR`** is pi's own: it moves pi's config and sessions away from
  `~/.pi/agent`. Shepherd is isolated from standalone pi: every launch pins it to Shepherd's
  home (`<support>/pi`, never inherited from an agent shell's value), and Shepherd never reads
  the folder it names in the environment, nor `~/.pi/agent`. Terminals blank it, with
  `PI_CODING_AGENT_SESSION_DIR`, `PI_PACKAGE_DIR` and `PI_OFFLINE`, so a
  terminal's pi takes them from the user's startup files only.
