# Security policy

## Reporting a vulnerability

Do not report suspected vulnerabilities in public issues, discussions, or pull requests. Use
[GitHub private vulnerability reporting](https://github.com/shepherd-app/shepherd/security/advisories/new).
If private reporting is unavailable, open a public issue that says only that you need a private
security contact, with no technical details.

Please include the Shepherd version or commit, the boundary you expected and what happened instead,
the potential impact, reproduction steps or a minimal reproducer, any prerequisites for exploitation,
and a proposed mitigation if you have one.

Use test credentials. Remove real tokens, private prompts, repository contents, and personal
information from anything you attach. Allow time for a fix before publishing details, and
coordinate disclosure through the private advisory.

## What Shepherd trusts

Shepherd runs coding agents with your permissions. Each agent is a harness process (`pi` by default)
started by Shepherd as your macOS user. The agent's tools, its extensions, and any native subagents
it starts can normally read and write whatever you can. The workflow runner in the native subagent extension
is restricted JavaScript execution, not an OS sandbox. Run untrusted work in an OS-contained
environment.

An Orchestrator and the threads it dispatches to are ordinary threads, with the same access as any
other. Each piece of work gets its own managed Git worktree and branch, which keeps changes apart
but is not a sandbox. The Orchestrator is told to dispatch changes rather than make them; that is an
instruction, not a restriction. The host decides which threads a call may act on: only those the
calling Orchestrator dispatched, and none while the person has it stopped.

Adding a space is the decision to run its configuration. A space's `.shepherd/` settings, skills,
prompts, extensions, MCP servers, hooks and subagent profiles, its `.agents/skills`, and the hooks
in its `.claude/settings.json`, `.claude/settings.local.json`, `.codex/hooks.json` and
`.codex/config.toml` load with no separate approval, so add only repos you would run yourself.
Settings ▸ Hooks can turn off reading the `.claude` and `.codex` files. Shepherd never loads
configuration from a space's `.pi/`. The home folder is never treated as a space.

The boundaries below are deliberate. A report about one should show behavior outside what is
described here, or a way around the protection it states.

### Commands get your terminal's environment

- In an ordinary thread, on every harness, commands run with your real `HOME`, settings folders, login
  `PATH`, SSH agent and exported variables, any keys and tokens among them. Shepherd reads these once
  from your interactive login shell (`$SHELL -ilc`, else `zsh -l`).
- It keeps them in `<support>/command-environment/environment.sh` (mode `0600`, rewritten at each
  launch), which the command's shell sources. Values that your startup files compute, such as a token
  fetched from a password manager, are therefore on disk there. Anything running as you can read it,
  restricted threads included, as it can your startup files.
- Claude's stored sign-in and Muse Code's stored key are removed from what commands get; a key you
  export yourself is given. Each harness keeps its own account folder.
- Muse Code and Antigravity document no way to give commands another environment. Their commands get the
  script only when they start zsh or bash and pass the environment on. Their own process is given your
  login `PATH`, SSH agent and proxies either way. A shell other than zsh or bash (fish, for one) is not
  restored on any harness but Pi and Claude Code.
- Restricted threads get none of this, and nor does a thread that asks before acting (below).

### Codex threads

- Shepherd downloads `codex` itself, from OpenAI's package on npm's registry and only when you ask. It
  checks the published checksum and size, and runs only that copy, only when it carries OpenAI's Developer
  ID signature. It never runs npm or an install script, and never looks for a copy you installed.
- Its `CODEX_HOME` is `<support>/codex` (mode `0700`), with its own sign-in and its MCP servers'
  sign-ins kept in files there, never in the Keychain. Codex threads don't use the sign-in, settings or history in `~/.codex`, except the hooks Shepherd
  reads while the `.codex` reader in Settings ▸ Hooks is on. Keys, `CODEX_HOME` and `SHEPHERD_*`
  values from your environment are not passed to it (an ordinary thread's commands get your keys, as above).
- **Ordinary threads run with full access and ask you for no approval** unless Settings ▸ Codex ▸ Ask before
  acting is on, on start and on resume: Codex
  may read, change and run anything you can, with network access and your SSH agent (`SSH_AUTH_SOCK`).
  Codex is told to ask before what it would otherwise hold back, which Shepherd allows, so that an MCP
  server's questions reach you.
  On a managed Mac, Codex may give such a thread less access than Shepherd asked for. Shepherd then shows
  a notice in the thread, and still allows whatever Codex asks for without asking you.
- Restricted threads (automations, loop steps, threads sent from another Mac, Project threads, every thread
  while Ask before acting is on, and any thread one of these starts) use Codex's workspace sandbox with network off, and ask you before going past it.
  Side chats are read-only. Helpers are read-only or limited to the workspace, are never given full
  access, and never ask: what would need approval is refused. None of these is given your SSH agent.
- The project's own `.codex` configuration, hooks and rules are not loaded by Codex
  (the folder is marked untrusted). Shepherd's own hooks still follow the settings above.
- To run those before and after tools, Shepherd gives each Codex thread one hook of its own, trusted
  for that thread with Codex's `bypass_hook_trust`, and switches off every other hook Codex lists,
  such as a `hooks.json` a command wrote into Shepherd's `CODEX_HOME`. A `config.toml` there that turns
  hooks off is overridden for the thread, so Codex still lists them for Shepherd to switch off. Hooks your administrator
  manages still run, and a managed Mac that allows only those runs none of Shepherd's. If Codex can't
  list its hooks, the thread gets none and says so.
- Questions meant for you are still shown.

### Muse Code threads

- Ordinary threads run with full access, and restricted ones ask first, as for Codex above: a model of
  Muse Code's reviews what a restricted thread asks for, except that Settings ▸ Muse Code ▸ Ask before acting
  makes the threads it restricts ask you. A helper that can edit has the full access of the Muse Code thread
  that started it, and none while the switch is on; a helper never asks you, so Muse Code's model reviews what a
  restricted one asks for, and a helper that reaches a question is stopped.
- Muse Code asks about neither profile for a file edit inside the thread's folder.
- Every `muse serve` Shepherd starts is told whether to share the session for training: off unless you turn it on.
- Muse Code starts no MCP server, Shepherd's own tools included, in a folder it isn't told to trust. The one
  Shepherd tells it to trust is a folder of Shepherd's, `<support>/muse/workspaces/<id>`, one for each folder
  threads work in, never your repo, so Muse Code loads none of a repo's MCP servers, hooks or skills itself.
  Each message names the repo to work in.
- That folder is read-only, and a thread gets no tools while it holds anything Shepherd didn't put there. Its
  `.agents/memory` is a link to the repo's. Muse Code's memory tools don't follow it, so a thread is told to keep
  project notes in the repo's `.agents/memory` as ordinary files.
- Shepherd's hook before and after tools is passed to `muse serve` on its command line, in place of
  any hooks in Muse Code's own settings, so a command that writes those settings can't change it.

### Hooks in Codex and Muse Code threads

The hook each is given runs Shepherd's own executable, which hands the call to the thread's adapter
over a private socket in `/tmp` (mode `0600`); your hooks then run in Shepherd, as for every other
harness. The socket takes only this app's own code started below that harness. Its path is in
arguments other processes can read, and is no secret: a thread's own command can run the same helper
and so have your hooks run on input it made up, but its answer reaches only that command, never a
real call. A call the helper can't ask about is blocked. A hook that fails in other ways (it is
killed, or can't start) lets the call run on Muse Code. Shepherd asks Codex to block it instead,
which Codex 0.174 and later does. On Muse Code and an older Codex these hooks are weaker than on pi.
A command the thread runs, as your user, can kill it. When it goes while Shepherd is deciding, the
thread says the call may have run unchecked; one ended before it reaches Shepherd shows nothing,
except on Codex 0.174 and later, where the call is blocked and the thread says so.
Hooks see the text `monitor` runs and `bash_input` types as `bash` commands. Typed text arrives as
the model sends it, so a command split over several writes is seen in pieces.

On Codex, tool hooks see less:

- Text typed into a command that is still running (`write_stdin`) reaches no hook, so a command they
  would deny can be typed into a running shell.
- Codex's own web search and tool search reach no hook.
- Nothing runs after a patch, an MCP tool or a Shepherd tool that failed. A failed command's after-hook
  does run, and is told it failed.
- A hook can't change a patch; one that tries blocks it.
- Codex runs the hook through your login shell. Shepherd keeps your own zsh startup files away from it
  (they still run for the thread's commands), but `/etc/zshenv` still runs first, and one that prints,
  reads input, exits or sets `ZDOTDIR` can block calls or keep a hook's answer from counting.
Helpers run no hooks.

### Antigravity threads

- Ordinary threads start `agy` with its full-access flag unless Settings ▸ Antigravity ▸ Ask before acting is
  on. Restricted threads, as for Codex above, never do, and ask before acting.

### Ask before acting

The switch is on the Codex, Muse Code and Antigravity pages only, is off by default, is read at every
launch, and can only make a thread ask more. A thread that one of those threads starts asks too where its
harness can; a Muse Code one asks you while any of the three switches is on. **Pi, Kestrel and Claude Code have no such setting**: a thread or helper on one of them runs
with its ordinary access whatever started it, so the switch is not a boundary around other harnesses.

### The local extension socket

pi extensions report to the app over a Unix socket, `shepherd.sock` in Shepherd's support
directory (by default `~/Library/Application Support/Shepherd`, or `Shepherd Nightly` for
Shepherd Nightly, or wherever `SHEPHERD_SUPPORT_DIR` points).

- The support directory is created mode `0700`, and the socket is `0600`.
- The socket has **no token**. Instead, a connection speaks only for the agent whose `pi`
  process opened it: for every message that names an agent, the app checks that the process on
  the other end (the pid the kernel recorded when it connected) is the `pi` it started for that
  agent. A process an agent starts, such as its bash tool, can read `SHEPHERD_SOCKET` and the
  other agents' ids, and is refused for status, names, terminals, messages to peers, review,
  design requests and the browser, and cannot displace the real connection.
- **What is not covered.** Automation requests name no agent. On the legacy host, any process
  running as the same macOS user that can reach the socket can list or change automations.
  On an Orchestrator host, listing stays unbound, but mutations require a live ordinary `pi`
  connection.
  A same-user process that takes over an agent's own `pi` (a debugger, injection) is that agent.
  This is same-user IPC, not a sandbox. Keep `SHEPHERD_SUPPORT_DIR` private and under your own
  control.
- `state.json`, the installed extensions, and native subagent artifacts live in the same
  directory.

### The remote listener

A Mac can serve its agents to other devices. The listener is **closed by default**. It is open while
Settings ▸ Fleet ▸ Serve this Mac ▸ Listener is on, and also whenever a Mac or device is paired or a
pairing code is showing, even with that switch off.

- **Binding:** it binds TCP on **all IPv4 interfaces**, port 7433 by default (7434 in Shepherd
  Nightly).
- **Authentication:** a token of the client's own. A phone, iPad or Mac pairs once with a 6 digit
  code the host shows (valid for five minutes, five tries), makes a 32 byte token itself and gives
  the host only its hash. The first frame must be a `hello` carrying that token. Any other first
  frame, or a token that is no paired device's or Mac's, closes the connection. There is no token
  shared by every client, and no `remote-token` file is created or read.
- **No TLS.** The token and all traffic, including prompts, transcripts, terminal input and
  output, and uploaded files, cross the network in cleartext. The design assumes a VPN or
  trusted network is the transport boundary. **Never expose the listener to the internet.** The
  tokens only keep other devices on that trusted network honest.
- **A token grants everything your user can do on the host.** A client can:
  - type into terminals
  - create agents that run pi with your credentials
  - send agents instructions
  - list host directories
  - read text files in a thread's folder, save over them and create new ones there (bounded, never
    outside that folder)
  - upload files (up to 32 MiB each, into a private `0700` directory)
  - review diffs and revert files
  - create and delete worktrees
- **Revoking:** Settings ▸ Fleet ▸ Phones and tablets ▸ Revoke ends that device's connections on every Mac of
  the fleet and refuses its token from then on. A device pairs again with a new code.
- **Bind errors** appear in Settings ▸ Fleet rather than being ignored.

### The Browser over the remote connection

A thread's Browser tab works across Macs, in two directions. Both ride the authenticated connection
(no TLS, so the same VPN or trusted network as above) and neither has a switch yet.

- **A client reaching the host's ports.** A connected client can ask the host to carry a connection
  to one of the host's own **loopback** ports (`127.0.0.1`, then `::1`, never another address, so the
  host is not a proxy to its LAN, a metadata service or the internet), for a thread the client sees.
  It is capped (64 tunnels per client, 256 per host) and closed when idle. A token already lets a
  client type into the host's terminals, so this adds no privilege. On the viewing Mac the page's
  traffic to `localhost:<port>` goes through a listener on that Mac's own loopback at the same
  port: any program or page on the viewing Mac can reach the host's port through it while it is
  held, as with `ssh -L`. The iPhone and iPad client does the same on the device's loopback, only
  while the host is connected (so never in the background), at most eight ports a page; the host's
  agent cannot drive that page, and the app's only App Transport Security exception is
  `NSAllowsLocalNetworking`.
- **A host's agent acting on the client's web view.** A client that shows a remote thread's Browser
  tab can own that thread's agent's browser, and then the host's agent drives a web view **on the
  client's Mac** (`browser.drive.v1`): it opens pages, reads them, clicks, types and runs script in
  them. What that lets a host (or anything that can make its agent say something, such as a page
  the agent reads) do to the client's Mac:
  - **It can** load the thread's host's own `localhost` ports (through the tunnel) and **public**
    addresses, and act on those pages as a person at a browser would, including accounts signed
    in to by any thread in that host's project on this viewer. Cookies and local storage persist
    across app restarts and are shared within that project, not with local projects or other hosts.
    Pages and agent controls remain thread-scoped. A public page it opens is an ordinary web page:
    it can send requests from the client's Mac to the client's own network, as any website can (blind requests; it cannot read the
    answers of another origin), and this is not blocked.
  - **It cannot** make the client open, read or act on a private, link-local, carrier-grade NAT,
    unique-local or reserved address, the client's own loopback or interface addresses, a
    local-network name, a hostname that resolves to any of those, or any scheme but `http`, `https`
    and `about:blank`. The client checks the address of the request, every redirect, every history
    step, every iframe and a script's own navigation, and a page it is on that is not allowed (an
    address or `file:` page the user opened) is never read back, not its text, title or address.
    The user's own address field is unbound. Only the host's own loopback ports, at most eight per
    page, are ever forwarded for an agent, and a port another program on the client already uses is
    refused.
  - **It cannot** drive a page the user has not left in front of it: ownership lasts while the tab is
    on screen and 30 seconds after, ends with the connection, is held by the most recent viewer to
    claim it, and the user's own click in the page, or Take over, stops the agent's actions until
    their next message. The ring and card are drawn over the page whenever the agent acts.
  - **Known gaps.** A name is resolved when it is checked and again when WebKit connects, so DNS
    rebinding is not caught by the check; subresource requests of a public page are not checked
    (WebKit's navigation policy does not see them); and a host can learn whether a loopback port is
    in use on the client's Mac by whether it may be forwarded. Do not connect a client Mac to a host
    you do not trust with the pages you open in that tab.

### Stored credentials on clients

- **macOS client:** host configurations, *including their tokens*, are stored as JSON in
  UserDefaults (`shepherd.remote.hosts`), not in the Keychain. Treat Shepherd's preferences as
  secrets.
- **iOS client (internal TestFlight):** the host's name, address, and
  port go in UserDefaults. The token goes in the Keychain, device-only, available when unlocked.

### MCP server secrets

- **Where they live.** A header or environment value written as `${keychain:<server>/<NAME>}` in the
  file behind Settings ▸ Tools ▸ MCP servers is stored in the Keychain on the host, never in the file. At an
  agent's launch the app puts the values the derived `mcp.json` refers to into pi's environment as
  `SHEPHERD_MCP_SECRET_<SERVER>_<NAME>`; the derived file in Shepherd's pi home holds only the
  names. OAuth tokens are pi's (`mcp-auth.json` in that home, mode `0600`), kept per space for a space's own servers.
- **Who can read them.** The model's shell commands run with every `SHEPHERD_MCP_SECRET_*`
  unset, and a local server is started so that it gets only the secrets its own entry names.
  Another process of the same user can still read a running process's environment (`ps eww`), and a
  server you point at a secret can do anything with it: this is the trust you gave the server.
  Native subagents and drafts get none.
- **A repo's own servers.** With Settings ▸ Tools ▸ Also use a repo's .mcp.json on (off by
  default) a repo's file can start any command as you, so turn it on only for repos you trust.
  Shepherd still keeps the app's values from it: its servers start with every Keychain value
  blanked, and its `env`, `headers` and `command` cannot refer to a `SHEPHERD_*` variable
  (`Tests/Extensions/mcp-project.pi.test.mjs`).

### Everything else Shepherd writes

- **Repository changes:** worktree creation and confirmed deletion can change
  checkouts, commits and branches. The Changes pane also
  supports confirmed per-file Revert, selected-file Commit with optional push/PR, and Undo/Redo
  of a recorded agent turn. Undo requires no extra confirmation and refuses when the turn's
  files changed afterward. Reading changes creates unreachable loose git objects through a
  private index; it does not write the user's index, working tree, HEAD, refs, stash or config.
  Shepherd removes or prunes worktrees it created. The one exception is Settings ▸ Git ▸ Worktree
  storage, where you can confirm one checkout linked to a space's repository, wherever it is:
  Shepherd removes it only if it is clean and merged, without force and keeping its branch, or moves
  its ignored compiler cache to Trash.
  [docs/rules.md](docs/rules.md#only-these-paths-mutate-repositories) lists everything that may change
  a repository.
- **pi configuration:** Shepherd runs its own pi, shipped inside the app, in its own home
  (`<support directory>/pi`: its settings, sign-ins, models and conversations). It never runs your `pi` or `npm`, and never writes your pi's
  folder (`~/.pi/agent`, or wherever your `PI_CODING_AGENT_DIR` points), lock folders included.
  It reads it only as plain files: to copy an agent's earlier conversation into its own home once;
  at its first launch, to copy your logins (API keys and subscription sign-ins, as stored),
  custom providers, default model, trusted folders, instructions, skills, prompts, themes and
  extensions (these switched off) into its own home once (again only when you choose Re-import in
  Settings ▸ Pi); after that its pi reads only its own home. A copied subscription sign-in is a
  second holder of the same grant: when either pi refreshes it, the other may be signed out.
  Signing in (Settings ▸ Pi ▸ Sign-in, `/login`) runs pi's own login in Shepherd's home through a
  small script on the bundled node: the credential goes from pi straight into Shepherd's
  `auth.json`, and what you type (a key, a pasted code) goes to that script and nowhere else.
  Sign out removes only Shepherd's credential. Shepherd never logs a credential's value and shows
  a key only masked (its prefix and last four). Its launcher sets aside your shell's `PI_*`, `JITI_*` and `NODE_*`
  variables for pi itself and gives them back to an agent's shell commands. Extensions load
  through per-session `-e` flags, and Shepherd's pi loads no pi packages. It does not edit your
  shell startup files; terminals get theirs from Shepherd's support directory, and `pi` in a
  terminal is your own.
