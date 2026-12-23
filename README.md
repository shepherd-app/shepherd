# Shepherd

Run coding agents on your Mac and supervise them from Mac, iPhone or iPad. Each thread runs on
[Pi](https://github.com/earendil-works/pi-coding-agent),
[Kestrel](https://github.com/bailycase/kestrel), Meta's Muse Code, Anthropic's Claude Code, OpenAI's
Codex or Google's Antigravity. The harness runs the agent loop; Shepherd manages the workspace and
the tools.

Each agent has a status, a name it gives itself and a space it works in. Its thread shows the
transcript, tool calls, questions and subagents, with a composer for follow-ups. The sidebar is
where you supervise: it groups threads by who needs you, who is working and who is done.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme-dark.webp">
  <img alt="Shepherd on the Mac: the sidebar groups agents by who needs you, who is working and who is done; the open thread shows an agent's reply, its edited files and its branch." src="docs/images/readme-light.webp">
</picture>

Shepherd is opinionated software. It is built around one workflow and favors staying small and
coherent over covering every use case.

## What it does

- **Spaces and threads.** A space is a project folder, with its threads beneath it. Press ⌘N and
  describe the task. The thread names itself and reports whether it is working, waiting on you or
  done. ⇧⌘↓ jumps to the next thread that needs you.
- **Native threads.** Every harness uses the same SwiftUI thread:
  - each stretch of tool work is one line that expands to its calls and output
  - a turn that edited files ends with a changes card, one click from review
  - timed thinking, questions answered in place, slash commands, model and thinking pickers, and
    image attachments
  - messages sent during a turn wait in a queue you can edit, reorder or delete; Steer now (⌘↩)
    stops the agent and sends at once
- **Terminals.** Open terminals as tabs under a thread with ⌘D and show or hide them with ⌘J.
  Agents can open and drive their own. Rendered with [libghostty](https://ghostty.org).
- **Subagents.** An agent can start child agents and script workflows, shown as live cards you
  can inspect. A subagent asks its parent, not you.
- **Agents working together.** Agents can list, message, start, steer and wait for each other.
  When you ask an agent to delete another, it does so without a second confirmation. Worktrees and
  branches stay.
- **Review.** Read the working-tree or PR diff beside the thread, comment inline, and send
  "request changes" or "commit" back to the agent.
- **Worktrees.** Give a thread its own git worktree, branched from a fresh `origin/<default>`.
  Commit, push, open a PR and delete it from the branch card.
- **Issues & PRs.** Browse a repository's issues and pull requests, start a thread from an issue,
  or hand a PR to an agent for review.
- **Browser.** Each thread has a Browser pane where the agent can browse, click, type, take
  screenshots and read the console, while you watch or take over.
- **Loops.** A Run loop is a saved prompt that runs as its own thread at launch, on a schedule or
  on GitHub activity, and notifies you when it needs you. A Goal loop works toward a measurable
  goal in cycles: it suggests changes, drafts options for you to pick from, builds the pick and
  learns from the result. `shepherd-cli loop list`, `context` and `signal` read a loop and feed
  it from a script.
- **Apps.** Add dev servers, Storybook or the Simulator to a space in Settings ▸ Apps and run them
  from the thread header. Agents you allow can start them and read their output.
- **Instructions, skills, tools and hooks.** Edit the `AGENTS.md` every agent reads, install
  skills from skills.sh or a repository, add MCP servers (or opt into a repository's
  `.mcp.json`), and add hooks, including ones written for Claude Code or Codex.
- **Fleet.** Pair several Macs and see their threads in one sidebar. See
  [Fleet and remote access](#fleet-and-remote-access).
- **iPhone and iPad.** Follow and answer threads, review changes, manage Issues & PRs,
  automations, apps and settings, and get notified when an agent needs you.
- **Keyboard-first.** A command palette (⌘K) with transcript search, and rebindable shortcuts.

Settings ▸ Experiments holds features that are off until you turn them on. They include:

- **Design tool.** Draw HTML design boards with an agent, comment on, tweak, present and export
  them, and share a design through Git.
- **Orchestrators.** Talk to a long-lived lead that creates engineers and directs their work.
- **Goals.** `/goal <condition>` keeps a thread working until the condition holds.
- **Computer use.** Agents can see and operate apps on their Mac, with Accessibility and Screen
  Recording permission.
- **Screen capture and dictation.** Record an app while you talk and draw and send it to a
  thread, or dictate into the composer.

### When you quit

Shepherd and Shepherd Nightly run agents in a background service, so they keep working after you
quit. If you turn Shepherd off in System Settings ▸ General ▸ Login Items & Extensions, agents run
inside the app and stop when you quit. Either way, relaunching restores the workspace.

## Requirements

- A Mac with Apple silicon on macOS 26 or later. Intel Macs are not supported.
- Pi and Kestrel are included; you don't need to install either CLI. Muse Code,
  Claude Code, Codex and Antigravity are downloaded from their makers if you install them, and Shepherd
  updates and removes them.

## Install

Download `Shepherd.dmg` from the [latest release](../../releases/latest), open it and drag
Shepherd to Applications. Choose an update channel in Settings ▸ General ▸ Updates:

- **Stable:** tagged releases.
- **Beta:** pre-releases, plus newer stable builds so you are never stranded behind a hotfix.

**Shepherd Nightly** is a separate, least-tested app built from every push to the `nightly`
branch. Download `Shepherd-Nightly.dmg` from the newest
[nightly release](../../releases?q=nightly&expanded=true). It runs beside Shepherd with its own
agents, settings and support folder (`~/Library/Application Support/Shepherd Nightly`), and
updates only to newer Nightly builds.

The iPhone and iPad client is distributed through internal TestFlight builds.

## Choose a harness

Pi is on by default. Enable Kestrel in **Settings ▸ Kestrel**, or install Muse Code, Claude Code,
Codex or Antigravity on its own page in Settings, and sign in there. Antigravity signs in from a terminal, with a
command its page copies. Shepherd keeps its own Codex sign-in: Codex threads don't use the sign-in, settings or
history in `~/.codex`, except its hooks while the `.codex` reader in Settings ▸ Hooks is on. Ordinary
Muse Code, Codex and Antigravity threads run with full access and ask for no approval. Each harness has its own accounts: choosing the same
model on another one doesn't carry your sign-in.

In the model picker, choose a harness on the left, then a model. If you switch mid-turn, Shepherd
waits for a safe point and continues the conversation on the new harness, in the same thread and
folder. A subagent can use a different harness from its parent.

**Settings ▸ Models** sets defaults. **Settings ▸ Instructions** edits the shared `AGENTS.md`.

## Fleet and remote access

Every Mac runs its own agents. Settings ▸ Fleet joins Macs into a fleet and pairs phones and
tablets.

- **Another Mac:** on the new Mac, Settings ▸ Fleet ▸ Join a fleet shows a 6 digit code. On a Mac
  already in the fleet, Add a Mac finds it on the local network and takes the code. For a Mac that
  isn't nearby, use the pairing link or SSH.
- **An iPhone or iPad:** on a Mac, Settings ▸ Fleet ▸ Add a device shows a code and a QR. On the
  device, Add a Mac takes it.

There is no address or token to type. Each device gets its own token, which you can revoke in
Settings ▸ Fleet. A fresh Mac listens to nothing; the listener opens once something is paired or
a code is showing, and Serve this Mac keeps it open. It uses TCP port 7433 on all interfaces
(Shepherd Nightly: 7434).

From a connected device you can manage threads, open terminals, inspect subagents, search,
review diffs and manage worktrees on another Mac. Dropped files upload to the Mac running the
thread, up to 32 MiB each. New threads can go to the Mac with the most room, and agents can send
work to another Mac if you allow it. Disconnecting never stops an agent.

**There is no TLS.** The token keeps out other devices on a trusted network, but traffic is not
encrypted. Use a VPN or trusted network, and never expose the listener to the internet. See
[SECURITY.md](SECURITY.md).

## pi in terminals

Terminals run your login shell. Shepherd doesn't wrap `pi`, inject a theme, or edit your shell rc
files or pi settings. A pi you start by hand there has no Shepherd agent identity, so it has no
agent tools, status, naming or subagent reporting. Use a Shepherd thread for those.

## Build from source

You need Xcode 27 or later. Stage Pi, and repeat after its pin changes
([docs/pi-engine.md](docs/pi-engine.md)):

```sh
python3 scripts/pi_engine.py stage
```

Then open `Shepherd.xcodeproj`, pick `Shepherd (Dev)`, choose My Mac and Run. The Dev build has its own
bundle id and state directory and never updates itself, so it leaves your everyday copy alone.
[docs/build-and-run.md](docs/build-and-run.md) lists the other schemes.

`Shepherd iOS` builds the iPhone and iPad client. From the command line:

```sh
xcodebuild -project Shepherd.xcodeproj -scheme 'Shepherd (Dev)' -destination 'platform=macOS' \
  -onlyUsePackageVersionsFromResolvedFile build
scripts/check.py ShepherdCoreUnitTests PaneNodeTests   # one test target, filtered
```

See [docs/testing.md](docs/testing.md) for the tests.

Coming from herdr? With Shepherd quit, `swift run shepherd-cli --import herdr` imports your herdr
workspaces and pi sessions.

## Documentation

- [ARCHITECTURE.md](ARCHITECTURE.md): modules, ownership and where each feature lives.
- [DESIGN.md](DESIGN.md): the rules for UI changes.
- [AGENTS.md](AGENTS.md): the working guide for coding agents and contributors.
- [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE). The vendored terminal package in `Vendor/libghostty-spm` is MIT
([Lakr233/libghostty-spm](https://github.com/Lakr233/libghostty-spm)). It bundles a prebuilt
libghostty from [Ghostty](https://ghostty.org), which carries its own license terms.
