// @ts-nocheck -- loaded by pi/jiti; no separate Node workspace is required.
// Execution belongs to this extension. shepherd-subagents.ts is the only setAgentChildren publisher.
import { spawn, execFileSync } from "node:child_process";
import * as fs from "node:fs";
import * as net from "node:net";
import { described, managedBash, registerDescribed } from "./shepherd-bash.mjs";
import { textLines } from "./shepherd-lines.mjs";
import * as path from "node:path";
import * as os from "node:os";
import { createHash, randomUUID } from "node:crypto";
import { StringDecoder } from "node:string_decoder";
import { stripVTControlCharacters } from "node:util";
import { SessionManager, createBashTool, createEditToolDefinition, createFindToolDefinition, createGrepToolDefinition, createLsToolDefinition, createReadToolDefinition, createWriteToolDefinition, getAgentDir, getPackageDir, resolveCliModel } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import { bundledAgents as ROLES, childDefaults, discoverChildAgents, childSkills, childTargetContext, defaultChildTools, childUserExtensions, thinkingLevels, parentAllows, designRelayedTools as DESIGN_RELAYED, designTools as DESIGN_TOOLS } from "./shepherd-children-config.ts";
import { executeWorkflow, lifecycleWaiters } from "./shepherd-workflow.ts";
import { registerCliBash, expandCliPrompt, cliRelayAllowed, withoutCliDispatch } from "./shepherd-cli.ts";
import { StringEnum, validateToolArguments } from "@earendil-works/pi-ai";

const EVENT = "shepherd:children:v1";
const KEPT_RUNS = 64; // What a thread keeps, never how many helpers it runs.
const MAX_TEXT = 16 * 1024;
const MAX_FRAME = 8 * 1024 * 1024;
// The most recently started call still in flight owns the card and stall guard.
// Keep each call's arguments until its own end for previews and edit statistics.
export function trackChildTool(run, event) {
  if (event.type === "tool_execution_start") {
    run.currentTool = clip(event.toolName, 160); run.latestTool = run.currentTool;
    run.lastActivity = { kind: "running", tool: clip(event.toolName, 80), preview: toolPreview(event.args), at: Date.now() };
    run.toolArgs.set(event.toolCallId, { args: event.args, tool: run.currentTool, activity: run.lastActivity });
    return;
  }
  const args = run.toolArgs.get(event.toolCallId)?.args; run.toolArgs.delete(event.toolCallId);
  const activeTool = [...run.toolArgs.values()].at(-1);
  run.currentTool = activeTool?.tool;
  run.lastActivity = activeTool?.activity;
  return args;
}
// The child frames receive() acts on; an oversized frame of any other type (agent_end, turn_end) is dropped.
const TURN_FRAMES = new Set(["agent_start", "turn_start", "tool_execution_start", "tool_execution_end", "message_start", "message_end", "agent_settled"]);
const RECEIVED_FRAMES = new Set(["response", "extension_ui_request", ...TURN_FRAMES]);
// User-started queued helpers use the existing tick and Stop path, without a new scheduler.
export function queuedChildLimit(run, now = Date.now()) {
  if (!run.queueRequestID || !["running", "queued"].includes(run.state)) return;
  if (now - run.startedAt >= 30 * 60 * 1000) return "Queued subagent reached its 30-minute limit";
  if (run.turns - (run.launchCounts?.turns ?? 0) >= 256) return "Queued subagent reached its 256-turn limit";
  // This launch's tokens without cached reads, which `tokens` counts again on every request.
  if (run.launchTokens >= 1_000_000) return "Queued subagent reached its 1,000,000-token limit";
}
// A helper waiting on its model never waits silently forever, the same bound as a thread's turn (RPCThreadState+Stall.swift):
// a running helper whose pi has written nothing for this long, with no tool running, not paused and not asking, is stuck.
// The tick stops it as failed with this reason, so its row says so, its parent hears it, and a Project task it held settles.
export const CHILD_STALL_MS = 600_000;
export function stalledChild(run, now = Date.now(), bound = CHILD_STALL_MS) {
  if (run.state !== "running" || !run.proc || run.exited || run.stopping || run.openingSession || run.paused || run.currentTool || run.needsReply) return;
  if (now - (run.lastOutputAt ?? run.startedAt) >= bound) {
    const span = bound >= 60_000 ? `${Math.round(bound / 60_000)} minutes` : `${Math.round(bound / 1000)} seconds`;
    return `No response from the model in ${span}, so Shepherd stopped waiting. Start it again to retry.`;
  }
}
// The tick runs every second, so a far longer gap is time the Mac slept (or this process was held), not a helper's silence.
export function excuseSleep(runs, since, now) {
  const slept = now - since - 1000;
  if (slept < 4000) return;
  for (const run of runs) if (run.lastOutputAt) run.lastOutputAt = Math.min(now, run.lastOutputAt + slept);
}
// Pause is a command of the pi child extension; another harness would take it as words for its model.
export function pauseRefusal(run) {
  if (run.engine && run.engine !== "pi") return "This helper’s harness can’t pause.";
}
// A helper's process, and the background jobs it started, end with the turn that asks its parent.
const ASKED_JOBS_NOTE = "Background jobs you started before asking were stopped when that turn ended; start again any you still need.";
// Whether the process a writer lease names still writes: "live", "gone" or "unknown". A lease written before this boot
// names a pid that may be another process by now; a folder with no owner file is a launch cut off before it wrote one,
// once it is not brand new.
function leaseOwner(dir) {
  const owner = path.join(dir, "owner.json");
  let text, written;
  try { text = fs.readFileSync(owner, "utf8"); written = fs.statSync(owner).mtimeMs; }
  catch (error) {
    if (error.code !== "ENOENT") return "unknown";
    try { return Date.now() - fs.statSync(dir).mtimeMs > 10_000 ? "gone" : "unknown"; } catch { return "unknown"; }
  }
  let pid;
  try { pid = JSON.parse(text).pid; } catch { return "unknown"; }
  if (!Number.isInteger(pid)) return "unknown";
  if (written < Date.now() - os.uptime() * 1000 - 1000) return "gone";
  return alive(pid) ? "live" : "gone";
}
const clip = (text, limit = MAX_TEXT) => {
  const value = String(text ?? "");
  return Buffer.byteLength(value) <= limit ? value : Buffer.from(value).subarray(0, limit).toString("utf8").replace(/\uFFFD$/, "");
};
// A cut that says so and where the rest is. The marker fits inside the limit, so a later clip keeps it.
const clipMarked = (text, rest, limit = MAX_TEXT) => {
  const value = String(text ?? "");
  if (Buffer.byteLength(value) <= limit) return value;
  const mark = `\n[Cut at ${limit / 1024} KiB. ${rest}]`;
  return clip(value, limit - Buffer.byteLength(mark)) + mark;
};
const clipAnswer = (text, run) => clipMarked(text, `The full conversation is in ${run.sessionFile}`);
// A question's sidebar reason ("retention?"): one line, or undefined when not given.
const shortReason = (value) => typeof value === "string" && value.trim() ? clip(value.trim().replace(/\s+/g, " "), 120) : undefined;
const result = (data) => ({ content: [{ type: "text", text: JSON.stringify(data) }], details: data });

// A child never reaches the user. What it is told about questions (its prompt, and the guideline of its tool) and
// what its parent is told when one arrives: the parent answers it or asks the user itself, then passes the answer down.
export const CHILD_ASK_RULE = "You never talk to the user: nothing you write reaches them. When you are blocked on a question, or on a decision that is not yours to make, ask your parent, never the user: call shepherd_parent_message with needsReply: true and your question (options: when it has a few possible answers), then finish your turn. Your parent answers it, or asks the user and passes the answer down, and your work continues with the answer. A question inside your final answer is read as a result, not as a question. Don't guess when the answer matters, and don't ask what you can find out yourself.";
// How a helper keeps its round trips few and stays reachable. Helpers made one tool call per model request in more than
// nine requests out of ten, and re-read a file they already had in one read out of five.
export const CHILD_PACE_RULE = "Work in few round trips: put independent reads, searches and commands in one message so they run together, and don't read a file again unless it changed.";
export const CHILD_WAIT_RULE = "Your parent's messages reach you only between tool calls, so keep each call short: never wait with sleep. Run a long job in the background with its output in a file, then call wait.";
export const CHILD_UI_REFUSAL = "A child never reaches the user: ask your parent with shepherd_parent_message (needsReply: true) and finish your turn.";
export const PARENT_QUESTION_GUIDE = "Each child above that needs a reply asked you, its parent, a question it cannot settle itself. It never reaches the user, so it is waiting on you.\n"
  + "- Answer it yourself if you can, from what you know, the files or your tools: call shepherd_child_resume with the child's id, your answer as message and its questionID (shepherd_child_message takes the same arguments).\n"
  + "- Only if you cannot, ask the USER yourself, in your own reply: your question tool if you have one, otherwise a plain question in your message. Then end your turn; the question stays pending. When the user answers, pass the answer down the same way, with the same id and questionID.\n"
  + "- Do not ignore a question, and do not ask the user what you can answer. With several questions, answer what you can and put the rest in one message to the user, naming each child.";
// How a child is named to its parent: its label and profile ("card-network-rules · worker"), or the profile alone.
const runTitle = (run) => run.name ? `${run.name} · ${run.role}` : run.role;
// One asking child as its parent reads it: the question, the answers it offered, and the ids to answer with.
function askLine(run) {
  const options = run.questionOptions?.length ? `\nOptions it offered: ${run.questionOptions.join(" | ")}` : "";
  return `Child ${run.id} (${runTitle(run)}): Needs reply: ${run.questionText ?? clip(run.output, 600)}${options}\nAttempt: ${run.attempt ?? "unknown"}\nquestionID: ${run.questionID}`;
}
// What a result tells the parent about a child that asked, with the exact call that answers it.
const parentAction = (run) => `This child asked its parent (you) a question and waits on you; it never reaches the user. Answer it yourself if you can: shepherd_child_resume {id: "${run.id}", message: <your answer>, questionID: "${run.questionID}"}. If you cannot, ask the USER yourself in your reply, end your turn, and pass their answer down with the same call. Do not ask the user what you can answer.`;
// Same rule as the desktop tool row preview: an obvious action field first, then the first result line.
export function toolPreview(args, resultText) {
  const first = (value) => typeof value === "string" && value.trim() ? value.split("\n")[0].slice(0, 120) : undefined;
  return first(args?.path) ?? first(args?.command) ?? first(args?.pattern) ?? first(args?.url) ?? first(args?.query)
    ?? first((resultText ?? "").split("\n").find((line) => line.trim()));
}
// Multiset line difference per edit, so moved lines cancel (mirrors NativeDiffStat).
// pi's edit names its texts oldText/newText; Kestrel's, old_string/new_string.
const editPair = (edit) => typeof edit?.oldText === "string" && typeof edit?.newText === "string" ? [edit.oldText, edit.newText]
  : typeof edit?.old_string === "string" && typeof edit?.new_string === "string" ? [edit.old_string, edit.new_string] : undefined;
export function editDiff(args) {
  const edits = Array.isArray(args?.edits) ? args.edits : editPair(args) ? [args] : [];
  let added = 0, removed = 0;
  for (const edit of edits) {
    const pair = editPair(edit);
    if (!pair) continue;
    const [oldText, newText] = pair;
    const counts = new Map();
    for (const line of oldText ? oldText.split("\n") : []) counts.set(line, (counts.get(line) ?? 0) + 1);
    for (const line of newText ? newText.split("\n") : []) counts.set(line, (counts.get(line) ?? 0) - 1);
    for (const value of counts.values()) { if (value > 0) removed += value; else added -= value; }
  }
  return edits.length ? { added, removed } : undefined;
}
// First two sentences of a child's final output, ≤ 240 chars, for the ledger row and RESULT block.
export function summarize(text, limit = 240) {
  const flat = String(text ?? "").replace(/\s+/g, " ").trim();
  if (!flat) return undefined;
  // A sentence ends at punctuation followed by space or the end, so "View.swift" or "v1.2" stay whole.
  const sentences = flat.match(/.+?[.!?]+(?=\s|$)|.+$/g) ?? [flat];
  const out = sentences.slice(0, 2).map((s) => s.trim()).join(" ");
  return out.length > limit ? out.slice(0, limit - 1).trimEnd() + "…" : out;
}
// Drop a collection's oldest entries past `limit` (insertion order): fences and dropped-run
// notes for scopes and helpers long finished, which a pi running for weeks would otherwise
// keep one of for every activation it ever served.
export function trimOldest(collection, limit) {
  while (collection.size > limit) collection.delete(collection.keys().next().value);
}
const alive = (pid) => { try { process.kill(pid, 0); return true; } catch (e) { return e.code !== "ESRCH"; } };
const signalPID = (pid, signal) => { try { process.kill(pid, signal); } catch (e) { if (e.code !== "ESRCH") throw e; } };

// A descendant that leads its own group is enough to identify that group, even if Bash
// already returned and its jobs were reparented. Never signal the child's shared PTY group.
function descendantTargets(pid) {
  const rows = execFileSync("/bin/ps", ["-axo", "pid=,ppid=,pgid="], { encoding: "utf8", timeout: 10_000, maxBuffer: 4 * 1024 * 1024 })
    .trim().split("\n").map((line) => line.trim().split(/\s+/).map(Number));
  const owned = new Map([[pid, pid]]);
  for (let changed = true; changed;) {
    changed = false;
    for (const [child, parent, group] of rows) {
      if (!owned.has(parent) || owned.has(child)) continue;
      owned.set(child, child === group ? -child : child);
      changed = true;
    }
  }
  owned.delete(pid);
  return [...owned.values()].reverse();
}

// `skip(type)` names the frames a reader can do without: one of those over the cap is dropped, not fatal. A child's pi
// ends every run with an `agent_end` frame that repeats the whole run's messages, which passes 8 MiB in a long run
// with screenshots; nothing here reads it, and failing on it stopped helpers that had already written their answer.
const FRAME_TYPE = /^\s*\{\s*"type"\s*:\s*"([^"]{1,64})"/;
export function jsonLines(onEvent, onError, { skip } = {}) {
  const decoder = new StringDecoder("utf8");
  let parts = [], bytes = 0, head = "", failed = false, skipping = false;
  const fail = (error) => { failed = true; parts = []; bytes = 0; onError(error); };
  return (chunk) => {
    if (failed) return;
    const text = decoder.write(chunk);
    // Scan/count only new decoded text; joining earlier fragments here would flatten a growing rope.
    let start = 0;
    while (start < text.length) {
      const end = text.indexOf("\n", start);
      if (skipping) {
        if (end < 0) return;
        skipping = false; start = end + 1;
        continue;
      }
      const part = text.slice(start, end < 0 ? text.length : end);
      if (head.length < 128) head += part.slice(0, 128 - head.length);
      bytes += Buffer.byteLength(part);
      if (bytes > MAX_FRAME) {
        const type = FRAME_TYPE.exec(head)?.[1];
        if (!skip || !type || !skip(type)) { fail(new Error(`RPC frame exceeds 8 MiB${type ? ` (${type})` : ""}`)); return; }
        parts = []; bytes = 0; head = "";
        if (end < 0) { skipping = true; return; }
        start = end + 1;
        continue;
      }
      parts.push(part);
      if (end < 0) return;
      const line = parts.join("");
      parts = []; bytes = 0; head = "";
      start = end + 1;
      if (!line.trim()) continue;
      try { onEvent(JSON.parse(line)); }
      catch (error) { fail(error); return; }
    }
  };
}

function atomic(file, data) {
  const tmp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(data), { mode: 0o600 });
  fs.renameSync(tmp, file);
}


// A fork is the active branch through the last complete tool batch. In-flight
// tool calls and their partial results are omitted, including the spawning call.
export function forkSession(manager, cwd, file) {
  // Entries a compaction summarized are skeletons in memory; the child's session file gets their full payloads from disk.
  const branch = structuredClone((manager as any).getHydratedBranch?.() ?? manager.getBranch());
  let cut = branch.length;
  const pending = new Map();
  for (let i = 0; i < branch.length; i++) {
    const message = branch[i].message;
    if (message?.role === "assistant") {
      for (const item of message.content ?? []) if (item.type === "toolCall") pending.set(item.id, i);
    } else if (message?.role === "toolResult") pending.delete(message.toolCallId);
  }
  if (pending.size) cut = Math.min(...pending.values());
  const entries = branch.slice(0, cut);
  const snapshot = SessionManager.inMemory(cwd, { parentSession: manager.getSessionFile() }, entries);
  if (entries.length) snapshot.createBranchedSession(entries.at(-1).id);
  // Serialize the supported manager's extracted branch, not a raw parent file.
  const header = { ...snapshot.getHeader(), cwd, parentSession: manager.getSessionFile() };
  fs.writeFileSync(file, [header, ...snapshot.getEntries()].map((e) => JSON.stringify(e)).join("\n") + "\n", { mode: 0o600 });
  return { omittedInFlight: branch.length - cut };
}

const textSchema = Type.String({ minLength: 1, maxLength: MAX_TEXT });
const idSchema = Type.String({ minLength: 1, maxLength: 80 });

// What a helper is started with: its arguments and its environment, built from the parent's.
// Pure (it reads files only to name them), so a test can pin exactly which `-e` and which
// SHEPHERD_* variables a helper gets. `inherited` are the user's enabled extensions, `relay` the
// design tools its bridge proxies to the parent (relaySpecs).
export function childLaunch({ run, bridge, inherited = [], parentEnv = process.env, relay = [] }) {
  // Only Codex routes carry account binding the host can verify: every other Fast, including Kestrel, is excluded
  // fail-closed before any launch. Omitted and standard speeds still flow everywhere.
  if (run.speed === "fast" && run.engine !== "codex") throw Error("Fast requires Codex.");
  if (run.engine === "claude") return claudeChildLaunch(run, parentEnv);
  if (run.engine === "muse") return museChildLaunch(run, parentEnv);
  if (run.engine === "codex") return codexChildLaunch(run, parentEnv);
  if (run.engine === "kestrel") return kestrelChildLaunch({ run, parentEnv });
  if (run.engine && run.engine !== "pi") throw Error(`Unknown helper harness: ${run.engine}.`);
  const env = { ...parentEnv };
  // The parent's agent id, socket, design, session and model are its own. Only its process
  // ownership marker crosses into the child, with a fresh scope for this launch attempt.
  for (const key of Object.keys(env)) if (key.startsWith("SHEPHERD_") || ["PI_SESSION_ID", "PI_SESSION_FILE", "PI_PROVIDER", "PI_MODEL", "PI_REASONING_LEVEL"].includes(key)) delete env[key];
  if (parentEnv.SHEPHERD_OWNED_THREAD && run.attempt) {
    env.SHEPHERD_OWNED_THREAD = parentEnv.SHEPHERD_OWNED_THREAD;
    env.SHEPHERD_OWNED_BASH = run.attempt;
  }
  env.SHEPHERD_CHILD = "1"; env.PI_OFFLINE = "1";
  // Settings ▸ Pi ▸ Command time limit applies to helpers as to their parent.
  if (parentEnv.SHEPHERD_COMMAND_LIMIT_SECONDS) env.SHEPHERD_COMMAND_LIMIT_SECONDS = parentEnv.SHEPHERD_COMMAND_LIMIT_SECONDS;
  // A helper that can start jobs (bash) can wait on them without blocking its parent's messages. A Pi subprocess
  // (run.cliCommand) runs inside its parent's own bash call, where no message reaches it anyway.
  const own = ["shepherd_parent_message", ...(run.tools.includes("bash") && !run.cliCommand ? [WAIT_TOOL] : [])];
  if (own.includes(WAIT_TOOL)) env.SHEPHERD_CHILD_WAIT = "1";
  env.SHEPHERD_CHILD_TOOLS = JSON.stringify([...run.tools, ...own]);
  // Settings ▸ Agents ▸ Trim old tool output applies to helpers as to their parent: the same extension and limits.
  const trim = parentEnv.SHEPHERD_EXT_CONTEXT;
  if (trim) {
    env.SHEPHERD_EXT_CONTEXT = trim;
    for (const [key, value] of Object.entries(parentEnv)) if (key.startsWith("SHEPHERD_CONTEXT_")) env[key] = value;
  }
  if (relay.length) env.SHEPHERD_CHILD_RELAY = JSON.stringify(relay);
  if (run.cliCommand) env.SHEPHERD_CHILD_CLI = "1";
  const args = ["--mode", "rpc", "--no-extensions", "--no-skills", "--no-prompt-templates", "--no-themes", childTargetContext({}, run.cwd).isProjectTrusted() ? "--approve" : "--no-approve",
    "-e", bridge, "--session", run.sessionFile, "--model", run.model, "--thinking", run.thinking,
    "--tools", [...run.tools, ...own].join(","),
    run.systemPromptMode === "replace" ? "--system-prompt" : "--append-system-prompt", path.join(run.dir, "prompt.md")];
  if (run.inheritProjectContext === false) args.push("--no-context-files");
  for (const skill of run.skills ?? []) args.push("--skill", skill);
  const loaded = new Set([fs.realpathSync(bridge)]);
  const load = (extension) => {
    const real = fs.realpathSync(extension);
    if (loaded.has(real)) return;
    loaded.add(real); args.push("-e", extension);
  };
  if (trim && fs.existsSync(trim)) load(trim);
  // Resolved at each launch, including resume, so Pi resource enable/disable changes apply.
  for (const extension of new Set([...inherited, ...(run.extensions ?? [])])) load(extension);
  for (const name of run.localToolExtensions ?? []) args.push("-e", `builtin:${name}`);
  return { args, env };
}


const CLAUDE_PREFIX = "claude:anthropic/";
const claudeThinking = level => level === "minimal" ? "low" : level;
function claudeSetup(model, parentEnv) {
  let setup;
  try { setup = JSON.parse(parentEnv.SHEPHERD_CLAUDE_CHILD); } catch { /* not enabled */ }
  if (!setup?.tools || ![setup.command, setup.binary, setup.home].every(value => typeof value === "string" && path.isAbsolute(value))) {
    throw Error("Install and enable Claude Code before starting a Claude helper.");
  }
  // ClaudeAccount.validModel also allows aliases with a bracketed context size.
  if (!model.startsWith(CLAUDE_PREFIX) || !/^(?!-)[a-zA-Z0-9_.\[\]-]{1,80}$/.test(model.slice(CLAUDE_PREFIX.length))) {
    throw Error("Choose a Claude Code model as claude:anthropic/id.");
  }
  return setup;
}

// Match ClaudeHarness.helper: use only profile tools allowed by the parent, never Claude's default tool set.
function claudeChildLaunch(run, parentEnv) {
  const { command, binary, home, tools } = claudeSetup(run.model, parentEnv);
  if (run.extensions?.length || run.cliCommand) throw Error("Claude Code helpers cannot load Pi extensions or run Pi subprocesses.");
  const selected = run.tools.filter(name => name !== "shepherd_parent_message");
  const missing = selected.filter(name => !Object.hasOwn(tools, name));
  if (missing.length) throw Error(`Claude Code helper cannot use: ${missing.join(", ")}.`);
  const native = [...new Set(selected.map(name => tools[name]))].sort().join(",");
  const env = { HOME: home, PATH: parentEnv.PATH || "/usr/bin:/bin:/usr/sbin:/sbin", SHEPHERD_CHILD: "1", SHEPHERD_HOST_TOOLS: "1" };
  if (parentEnv.SHEPHERD_OWNED_THREAD && run.attempt) {
    env.SHEPHERD_OWNED_THREAD = parentEnv.SHEPHERD_OWNED_THREAD;
    env.SHEPHERD_OWNED_BASH = run.attempt;
  }
  // Where the person's programs, git and gh settings are, for the helper's commands (ClaudeCommandShell).
  for (const name of ["XDG_CONFIG_HOME", "GH_CONFIG_DIR", "GIT_CONFIG_GLOBAL"]) if (parentEnv[name]) env[name] = parentEnv[name];
  Object.assign(env, commandAccess(parentEnv));
  if (run.skills?.length) env.SHEPHERD_CLAUDE_SKILLS = JSON.stringify(run.skills.map(file => path.basename(file) === "SKILL.md" ? path.dirname(file) : file));
  let prompt = fs.readFileSync(path.join(run.dir, "prompt.md"), "utf8");
  if (run.inheritProjectContext !== false) prompt += "\n" + kestrelInstructions(run.cwd, parentEnv.SHEPHERD_INSTRUCTIONS_DIR);
  prompt += `\nWork in ${run.cwd} using absolute paths. Use mcp__shepherd__shepherd_parent_message to ask the parent.`;
  const instructions = path.join(run.dir, "instructions.md");
  fs.writeFileSync(instructions, prompt, { mode: 0o600 });
  const args = ["--claude-rpc", "--executable", binary, "--session", run.sessionFile, "--model", run.model.slice(CLAUDE_PREFIX.length),
    "--instructions", instructions, "--workspace", run.cwd, "--tools", native, "--helper", selected.join(",")];
  if (run.seed) args.push("--seed-history", run.seed);
  if (run.thinking && run.thinking !== "off") args.push("--thinking", claudeThinking(run.thinking));
  return { command, args, env };
}

const MUSE_PREFIX = "muse:";
const CODEX_PREFIX = "codex:";
// Muse Code and Codex helpers run behind Shepherd's adapter: no pi tools, and nothing they ask.
function usesAdapter(engine) { return engine === "muse" || engine === "codex"; }
function childSessionFile(dir, engine) {
  if (engine === "claude") return path.join(dir, "messages.jsonl");
  return path.join(dir, usesAdapter(engine) ? "sessions/session.harness-transcript" : engine === "kestrel" ? "session.harness-transcript" : "session.jsonl");
}
function museSetup(model, parentEnv) {
  let setup;
  try { setup = JSON.parse(parentEnv.SHEPHERD_MUSE_CHILD); } catch { /* not enabled */ }
  if (![setup?.command, setup?.binary, setup?.home].every(value => typeof value === "string" && path.isAbsolute(value))) {
    throw Error("Enable and install Muse Code before starting a Muse helper.");
  }
  if (!/^muse:meta\/[a-zA-Z0-9_.-]{1,256}$/.test(model)) throw Error("Choose a Muse Code model as muse:meta/id.");
  return setup;
}
// An adapter helper's page settings as they are when it starts (`ChildLauncher.writeOptions`), else as its parent launched.
function adapterOptions(setup, harness) {
  try {
    const chosen = JSON.parse(fs.readFileSync(setup.options, "utf8"))?.[harness];
    if (chosen && typeof chosen === "object") return chosen;
  } catch { /* not written */ }
  return setup.env;
}
// The two tool sets an adapter's sandbox can enforce (ChildLauncher.adapterReadOnly): true for the read-only one.
function adapterReadOnly(run, harness) {
  const tools = new Set(run.tools);
  const matches = names => tools.size === names.length && names.every(name => tools.has(name));
  const readOnly = matches(ROLES.scout.tools);
  if ((!readOnly && !matches(ROLES.worker.tools)) || run.extensions?.length || run.skills?.length || run.cliCommand ||
      run.inheritProjectContext === false || run.systemPromptMode === "replace") {
    throw Error(`${harness} requires the standard read-only or worker tools, project context and an appended prompt, without Pi extensions or skills. Choose a built-in profile or another harness.`);
  }
  return readOnly;
}
function adapterEnvironment(run, parentEnv) {
  const env = { SHEPHERD_CHILD: "1" };
  for (const key of ["PATH", "HOME", "TMPDIR", "USER", "LOGNAME", "LANG", "LC_ALL", "SHELL"]) if (parentEnv[key]) env[key] = parentEnv[key];
  if (parentEnv.SHEPHERD_OWNED_THREAD && run.attempt) {
    env.SHEPHERD_OWNED_THREAD = parentEnv.SHEPHERD_OWNED_THREAD;
    env.SHEPHERD_OWNED_BASH = run.attempt;
  }
  return env;
}
// The parent's script of the person's environment (CommandEnvironment.swift), for a helper's own commands.
function commandAccess(parentEnv) {
  const script = parentEnv._SHEPHERD_COMMAND_ENV;
  if (!script) return {};
  return { _SHEPHERD_COMMAND_ENV: script, _SHEPHERD_COMMAND_PATH: parentEnv._SHEPHERD_COMMAND_PATH ?? "",
    ZDOTDIR: path.join(path.dirname(script), "zsh"), BASH_ENV: script };
}
function adapterInstructions(run, parentEnv, name) {
  const prompt = fs.readFileSync(path.join(run.dir, "prompt.md"), "utf8");
  const file = path.join(run.dir, name);
  fs.writeFileSync(file, `${prompt}\n\n${kestrelInstructions(run.cwd, parentEnv.SHEPHERD_INSTRUCTIONS_DIR)}`, { mode: 0o600 });
  return file;
}
// Match ChildLauncher.museCommand: only the two tool sets MSP can enforce, and never the parent's MCP or credentials.
function museChildLaunch(run, parentEnv) {
  const setup = museSetup(run.model, parentEnv), { command, binary, home } = setup;
  const readOnly = adapterReadOnly(run, "Muse Code");
  const env = { ...adapterEnvironment(run, parentEnv), ...adapterOptions(setup, "muse"), SHEPHERD_MUSE_BINARY: binary, SHEPHERD_MUSE_HOME: home, SHEPHERD_MUSE_CHILD_DIR: run.dir,
    SHEPHERD_MUSE_SESSION: "session", SHEPHERD_MUSE_MODEL: run.model.slice("muse:meta/".length), SHEPHERD_MUSE_THINKING: run.thinking,
    MUSE_HOME: home, MUSE_SHELL_DROP_META_API_KEY: "1" };
  for (const kind of ["CONFIG", "STATE", "DATA", "CACHE"]) env[`XDG_${kind}_HOME`] = path.join(home, kind.toLowerCase());
  if (readOnly) env.SHEPHERD_MUSE_READ_ONLY = "1";
  if (run.seed) env.SHEPHERD_MUSE_SEED = run.seed;
  env.SHEPHERD_MUSE_INSTRUCTIONS = adapterInstructions(run, parentEnv, "muse-prompt.md");
  return { command, args: ["--muse-rpc"], env };
}

function codexSetup(model, parentEnv) {
  let setup;
  try { setup = JSON.parse(parentEnv.SHEPHERD_CODEX_CHILD); } catch { /* not enabled */ }
  if (![setup?.command, setup?.binary, setup?.home].every(value => typeof value === "string" && path.isAbsolute(value))) {
    throw Error("Enable and install Codex before starting a Codex helper.");
  }
  if (!/^codex:openai\/[a-zA-Z0-9_.-]{1,256}$/.test(model)) throw Error("Choose a Codex model as codex:openai/id.");
  return setup;
}
// Match ChildLauncher.codexCommand: never full access, and never the parent's MCP, keys or SSH agent.
function codexChildLaunch(run, parentEnv) {
  const setup = codexSetup(run.model, parentEnv), { command, binary, home } = setup;
  const readOnly = adapterReadOnly(run, "Codex");
  const env = { ...adapterEnvironment(run, parentEnv), ...adapterOptions(setup, "codex"), SHEPHERD_CODEX_ACCESS: readOnly ? "readOnly" : "restricted",
    SHEPHERD_CODEX_BINARY: binary, SHEPHERD_CODEX_HOME: home, SHEPHERD_CODEX_CHILD_DIR: run.dir, SHEPHERD_CODEX_SESSION: "session",
    SHEPHERD_CODEX_MODEL: run.model.slice("codex:openai/".length), SHEPHERD_CODEX_THINKING: run.thinking };
  for (const name of ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"]) {
    for (const key of [name, name.toLowerCase()]) if (parentEnv[key]) env[key] = parentEnv[key];
  }
  // No tier from parent environment or adapter settings, even on a legacy launch.
  delete env.SHEPHERD_CODEX_SERVICE_TIER;
  delete env.SHEPHERD_CODEX_REQUIRE_FAST;
  if (run.speed) env.SHEPHERD_CODEX_SERVICE_TIER = run.speed;
  if (run.speed === "fast") env.SHEPHERD_CODEX_REQUIRE_FAST = "1";
  if (run.seed) env.SHEPHERD_CODEX_SEED = run.seed;
  env.SHEPHERD_CODEX_INSTRUCTIONS = adapterInstructions(run, parentEnv, "codex-prompt.md");
  return { command, args: ["--codex-rpc"], env };
}

// ---- Helpers on Kestrel (a `kestrel:provider/id` model) ----
//
// Shepherd hands a pi thread how it starts Kestrel (SHEPHERD_KESTREL_CHILD: the command, Kestrel's provider for each
// catalog provider, the endpoint providers and the environment a launch adds). Kestrel runs the helper natively in its
// child mode (`--child`): shepherd_parent_message, wait, pause, the profile's tools by the same names, on the same wire.
export const KESTREL_PREFIX = "kestrel:";
export function kestrelSetup(env = process.env) {
  try { const value = JSON.parse(env.SHEPHERD_KESTREL_CHILD ?? ""); return Array.isArray(value?.command) && value.command.length ? value : undefined; }
  catch { return undefined; }
}
// The Kestrel provider and model a catalog id names, or why Kestrel can't run it.
export function kestrelModel(id, setup = kestrelSetup()) {
  if (!setup) throw Error("Kestrel is off in Settings ▸ Kestrel, so a kestrel: model can't run a helper.");
  const slash = id.indexOf("/");
  if (slash <= 0 || slash === id.length - 1) throw Error(`Kestrel needs a model as kestrel:provider/id, not "${id}". ${modelRoutes}`);
  const label = id.slice(0, slash), provider = setup.providers?.[label] ?? ((setup.endpointProviders ?? []).includes(label) ? label : undefined);
  if (!provider) throw Error(`Kestrel can't use ${label} models yet. Check the provider in Settings ▸ Kestrel. ${modelRoutes}`);
  return { provider, label, id: id.slice(slash + 1) };
}
// What a Kestrel thread reads that pi reads itself: Settings ▸ Instructions' AGENTS.md, then each folder's AGENTS.md (or
// CLAUDE.md) from the outermost down to cwd, then APPEND_SYSTEM.md (KestrelLaunch.instructions).
export function kestrelInstructions(cwd, dir = process.env.SHEPHERD_INSTRUCTIONS_DIR, home = os.homedir()) {
  const read = (file) => { try { return fs.readFileSync(file, "utf8").trim(); } catch { return ""; } };
  const sections = [], root = dir ? read(path.join(dir, "AGENTS.md")) : "";
  if (root) sections.push(`## Your instructions\n\n${root}`);
  const folders = [];
  let folder = (() => { try { return fs.realpathSync(cwd); } catch { return cwd; } })();
  const stop = (() => { try { return fs.realpathSync(home); } catch { return home; } })();
  while (folder !== "/" && folder !== stop && folders.length < 64) { folders.push(folder); folder = path.dirname(folder); }
  for (const each of folders.reverse()) {
    for (const name of ["AGENTS.md", "CLAUDE.md"]) {
      const text = read(path.join(each, name));
      if (!text || text === root) continue;
      sections.push(`## ${path.join(each, name)}\n\n${text}`);
      break;
    }
  }
  let prompt = sections.length ? "# Project context\n\nInstructions for working here. More specific files come later and win.\n\n" + sections.join("\n\n") : "";
  const append = dir ? read(path.join(dir, "APPEND_SYSTEM.md")) : "";
  if (append) prompt += (prompt ? "\n\n" : "") + append;
  return prompt;
}
export function kestrelChildLaunch({ run, parentEnv = process.env, setup = kestrelSetup(parentEnv) }) {
  const model = kestrelModel(run.model.slice(KESTREL_PREFIX.length), setup);
  const env = { ...parentEnv };
  for (const key of Object.keys(env)) if (key.startsWith("SHEPHERD_") || key.startsWith("PI_")) delete env[key];
  Object.assign(env, setup.environment ?? {}, commandAccess(parentEnv));
  env.SHEPHERD_CHILD = "1";
  const own = ["shepherd_parent_message", ...(run.tools.includes("bash") ? [WAIT_TOOL] : [])];
  let prompt = fs.readFileSync(path.join(run.dir, "prompt.md"), "utf8");
  if (run.inheritProjectContext !== false) { const context = kestrelInstructions(run.cwd, parentEnv.SHEPHERD_INSTRUCTIONS_DIR); if (context) prompt += `\n\n${context}`; }
  const promptFile = path.join(run.dir, "kestrel-prompt.md");
  fs.writeFileSync(promptFile, prompt, { mode: 0o600 });
  const [command, ...lead] = setup.command;
  const args = [...lead, "--provider", model.provider, "--provider-label", model.label, "--model", model.id,
    "--session-dir", run.dir, "--session-id", "session", "--cwd", run.cwd, "--max-turns", "100000",
    "--child", "--tools", [...run.tools, ...own].join(","),
    run.systemPromptMode === "replace" ? "--system-prompt-file" : "--append-system-prompt-file", promptFile];
  // Kestrel reports no account identity the host could check: its Fast is excluded fail-closed, however the model
  // is offered. The childLaunch guard above already refuses it; this keeps a direct call from carrying it.
  if (run.speed === "fast") throw Error("Fast isn't supported on this helper harness.");
  if (run.thinking && run.thinking !== "off") args.push("--thinking", run.thinking);
  if (run.seed) args.push("--seed-messages", run.seed);
  if (run.skills?.length) {
    // Kestrel reads folders of skills: one holding just the helper's.
    const folder = path.join(run.dir, "skills");
    fs.rmSync(folder, { recursive: true, force: true }); fs.mkdirSync(folder, { recursive: true, mode: 0o700 });
    for (const skill of run.skills) { const dir = path.basename(skill) === "SKILL.md" ? path.dirname(skill) : skill; try { fs.symlinkSync(dir, path.join(folder, path.basename(dir))); } catch {} }
    args.push("--skills", folder);
  }
  return { command, args, env };
}
// The parent's branch as wire messages (what `get_messages` carries), cut before its first call without a result, for a
// Kestrel helper's `--seed-messages`.
export function forkMessages(manager) {
  const branch = (manager as any).getHydratedBranch?.() ?? manager.getBranch();
  const messages = [];
  for (const entry of branch) {
    if (entry.type === "message" && ["user", "assistant", "toolResult"].includes(entry.message?.role)) messages.push(entry.message);
    else if (entry.type === "custom_message") messages.push({ role: "custom", customType: entry.customType, content: entry.content, display: entry.display === true });
    else if (entry.type === "compaction") messages.push({ role: "compactionSummary", summary: entry.summary });
  }
  const pending = new Map();
  messages.forEach((message, index) => {
    if (message.role === "assistant") for (const item of message.content ?? []) { if (item.type === "toolCall") pending.set(item.id, index); }
    else if (message.role === "toolResult") pending.delete(message.toolCallId);
  });
  const cut = pending.size ? Math.min(...pending.values()) : messages.length;
  return { messages: messages.slice(0, cut), omittedInFlight: messages.length - cut };
}

// ---- Errors that say what to do ----

const nameTokens = (name) => new Set(String(name).toLowerCase().split(/[^a-z0-9]+/).filter(Boolean));
const within = (a, b) => [...a].every((token) => b.has(token));
const editDistance = (a, b) => {
  let row = Array.from({ length: b.length + 1 }, (_, i) => i);
  for (let i = 1; i <= a.length; i++) {
    const next = [i];
    for (let j = 1; j <= b.length; j++) next[j] = Math.min(row[j] + 1, next[j - 1] + 1, row[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
    row = next;
  }
  return row[b.length];
};

// The profiles a name could be a misspelling or a longer form of: the same words in either direction
// ("design-editor" for design-composer-editor, "trust-scout" for scout) or a couple of letters off ("reviewr").
// A start with a name like these is refused, never run as another profile, whose tools may differ.
export function closeAgents(name, agents) {
  const wanted = nameTokens(name), lower = String(name).toLowerCase();
  return agents.map((a) => a.name).filter((other) => {
    const tokens = nameTokens(other);
    return within(wanted, tokens) || within(tokens, wanted) || editDistance(lower, other.toLowerCase()) <= (other.length > 4 ? 2 : 1);
  }).slice(0, 3);
}

// A role or profile that isn't one thing: every name that would work, and the nearest to what was passed.
export function unknownAgentMessage(name, agents, matches = []) {
  if (matches.length > 1) {
    return `Ambiguous agent "${name}". It names ${matches.map((a) => `${a.name} (${a.source}${a.filePath ? `, ${a.filePath}` : ""})`).join(" and ")}. Pass agent as one profile's full name.`;
  }
  const roles = Object.keys(ROLES).filter((name) => agents.some((a) => a.name === name));
  const profiles = agents.filter((a) => !Object.hasOwn(ROLES, a.name)).map((a) => a.name);
  const close = closeAgents(name, agents);
  return `Unknown agent "${name}". `
    + (close.length ? `Did you mean ${close.join(" or ")}? Pass agent: "${close[0]}"${close.length === 1 ? "" : " (or another)"}, and name: "${name}" if it is only a label. `
      : `agent picks a profile; a label goes in name. `)
    + `Roles: ${roles.join(", ") || "none (the default files were removed)"}. `
    + `Profiles: ${profiles.join(", ") || "none discovered"}. shepherd_child_agents lists each with its source.`;
}

// A Pi protocol error can explain why a model was refused. Harness stderr is drained separately and
// never included in a command result, since it can contain secrets.
export function missingProviderHint(model, message) {
  return /Model ".*" not found/.test(String(message ?? ""))
    ? ` ${model} resolves in this Pi, so its provider is one the helper doesn't load: a helper loads the user's enabled extensions and a profile's own extensions, not a project's or another CLI-only one.`
    : "";
}

const modelRoutes = "Use harness:provider/id on a ready harness: pi:provider/id, codex:openai/id, claude:anthropic/id, kestrel:provider/id or muse:meta/id. Use actual IDs; ask before switching.";
const THINKING_SUFFIX = /:(off|minimal|low|medium|high|xhigh|max)$/;

// A model the Pi that would run it can't see: which provider prefixes it does have, where the same
// id does exist. `models` is that Pi's catalog.
export function modelNotFound(requested, models, { origin, where = "this Pi" } = {}) {
  const named = String(requested).replace(/^pi:/, "").replace(THINKING_SUFFIX, "");
  const providers = [...new Set(models.map((model) => model.provider))].sort();
  const slash = named.indexOf("/");
  const provider = slash > 0 ? named.slice(0, slash) : undefined, id = slash > 0 ? named.slice(slash + 1) : named;
  const shown = providers.length > 24 ? `${providers.slice(0, 24).join(", ")} and ${providers.length - 24} more` : providers.join(", ");
  const said = (problem) => origin ? `${origin} names ${requested}, but ${problem}.` : `${problem[0].toUpperCase()}${problem.slice(1)}.`;
  const parts = [];
  if (provider && !providers.includes(provider)) {
    parts.push(said(`provider "${provider}" isn't loaded in ${where}`));
    const elsewhere = models.filter((model) => model.id === id).map((model) => `${model.provider}/${model.id}`).slice(0, 3);
    if (elsewhere.length) parts.push(`Did you mean ${elsewhere.join(" or ")}?`);
  } else if (provider) {
    const first = id.toLowerCase().split(/[^a-z0-9]+/)[0] ?? "";
    const similar = models.filter((model) => model.provider === provider && first && model.id.toLowerCase().includes(first)).map((model) => model.id).slice(0, 5);
    parts.push(said(`provider "${provider}" has no model "${id}" in ${where}`));
    if (similar.length) parts.push(`Its models that look like it: ${similar.join(", ")}.`);
  } else {
    parts.push(said(`no provider of ${where} lists "${requested}"; name a model as provider/id`));
  }
  parts.push(providers.length ? `Providers ${where} has: ${shown}.` : `No providers listed in ${where}. Other harnesses have separate catalogs.`);
  return parts.join(" ");
}

// ---- A design agent's helpers: its design tools, through their parent ----
//
// A helper has none of its parent's identity (every SHEPHERD_* variable is stripped), and Shepherd serves
// a design message only on a connection the design agent's own pi opened, so a helper can't call the
// design tools itself. The parent's pi can, and this extension runs in it, beside shepherd-design.ts, which
// publishes its tools on `globalThis[RELAY_KEY]` (only a design agent's pi does, and only the tools in
// DESIGN_RELAYED). A helper whose profile lists some in `tools:` gets a proxy for each, registered by its
// bridge; a call goes up the channel a helper already has to its parent (an `input` request on its RPC
// stdout, answered on its stdin) and runs here, through the design extension's own tool, on its connection.
// The parent holds the allowlist: a call for a tool the profile didn't list is refused.

const RELAY_KEY = Symbol.for("shepherd.design.relay.v1");
// The design tools a helper may use (DESIGN_RELAYED, in shepherd-children-config.ts). comment_reply and
// markup_propose are the design agent's own voice toward the viewer (it answers a comment once every
// helper has finished), and checkpoint_restore rewinds every board, siblings' work included, so none of
// the three is ever relayed.
const RELAY_TITLE = "shepherd-relay:v1:";
// A request or a result: the extension socket's own frame cap, since a board is at most 900,000 bytes.
const MAX_RELAY_BYTES = 1024 * 1024;
const MAX_RELAY_CALLS = 8;
const RELAY_TIMEOUT_MS = 120_000;

// The registry a live design agent's pi published, for its own design; else nothing.
export function designRelay(env = process.env) {
  const relay = globalThis[RELAY_KEY];
  return relay && relay.active?.() === true && typeof relay.designID === "string" && relay.designID === env.SHEPHERD_DESIGN_ID ? relay : undefined;
}

// Why a profile's design tools can't be given to a helper, or undefined when they can.
export function designToolsProblem(names, relay) {
  if (!relay) return `${names.join(", ")}: design tools are relayed only to the helpers of a design agent, and this session draws no design. Drop them from the profile's tools.`;
  const own = names.filter((name) => !DESIGN_RELAYED.includes(name));
  if (own.length) return `${own.join(", ")} can't be relayed to a helper: the design agent answers the viewer's comments, proposes their markup and restores checkpoints itself, once its helpers are done. Relayed: ${DESIGN_RELAYED.join(", ")}.`;
  const absent = names.filter((name) => !relay.tools.has(name));
  if (absent.length) return `${absent.join(", ")} isn't available from this design agent's extension.`;
  return undefined;
}

// What a helper's bridge registers for each relayed tool: its name and schema, as JSON (no function crosses).
export function relaySpecs(names, relay) {
  return names.map((name) => {
    const tool = relay.tools.get(name);
    return { name, label: tool.label ?? name, promptSnippet: tool.promptSnippet,
      description: `${tool.description} (Relayed: your parent draws this design and runs the call for you.)`,
      parameters: JSON.parse(JSON.stringify(tool.parameters)) };
  });
}

// The helper's side of a relayed call: one `input` request to the parent, answered with the tool's result.
export async function relayedCall(tool, params, signal, ctx) {
  signal?.throwIfAborted();
  const callId = randomUUID();
  const payload = JSON.stringify({ tool, params });
  if (Buffer.byteLength(payload) > MAX_RELAY_BYTES) throw new Error(`${tool}: the call is larger than the ${MAX_RELAY_BYTES} byte relay limit; send less at once`);
  if (typeof ctx?.ui?.input !== "function") throw new Error(`${tool}: this helper has no channel to its parent`);
  const answer = await ctx.ui.input(RELAY_TITLE + callId, payload, { signal, timeout: RELAY_TIMEOUT_MS });
  if (typeof answer !== "string") {
    // Cancelled or timed out: tell the parent, which is running the call, to drop it.
    try { ctx.ui.notify(JSON.stringify({ shepherdRelayCancel: callId }), "info"); } catch { /* The parent drops it when this helper exits. */ }
    signal?.throwIfAborted();
    throw new Error(`${tool}: the parent did not answer within ${RELAY_TIMEOUT_MS / 1000} seconds`);
  }
  let reply;
  try { reply = JSON.parse(answer); } catch { throw new Error(`${tool}: the parent's answer was not understood`); }
  if (!reply?.ok) throw new Error(typeof reply?.error === "string" ? reply.error : `${tool} failed`);
  if (reply.isError) throw new Error((reply.content ?? []).filter(part => part.type === "text").map(part => part.text).join("\n") || `${tool} failed`);
  return { content: Array.isArray(reply.content) ? reply.content : [], details: reply.details,
    ...(reply.structuredContent === undefined ? {} : { structuredContent: reply.structuredContent }), ...(reply.isError ? { isError: true } : {}) };
}

function registerRelayTools(pi) {
  let specs;
  try { specs = JSON.parse(process.env.SHEPHERD_CHILD_RELAY); } catch { return; }
  for (const spec of Array.isArray(specs) ? specs : []) {
    // The helper registers only names the parent may relay, whatever its environment says.
    const permitted = process.env.SHEPHERD_CHILD_CLI === "1" ? cliRelayAllowed(spec?.name ?? "") : DESIGN_RELAYED.includes(spec?.name);
    if (typeof spec?.name !== "string" || !permitted || !spec.parameters || typeof spec.parameters !== "object") continue;
    pi.registerTool({ name: spec.name, label: String(spec.label ?? spec.name), description: String(spec.description ?? spec.name),
      exposure: spec.exposure, namespace: spec.namespace, outputSchema: spec.outputSchema, annotations: spec.annotations,
      promptSnippet: typeof spec.promptSnippet === "string" ? spec.promptSnippet : undefined, parameters: spec.parameters,
      async execute(_id, params, signal, _update, ctx) { return pictureForModel(await relayedCall(spec.name, params, signal, ctx), ctx); } });
  }
}

// A picture (board_render) is for a model that can view one: the helper's own, which the parent can't know. A
// helper whose model's input kinds are known and lack images gets the words alone.
export function pictureForModel(result, ctx) {
  const kinds = ctx?.model?.input;
  if (!Array.isArray(kinds) || kinds.includes("image")) return result;
  const content = result.content.filter((part) => part?.type !== "image");
  if (content.length === result.content.length) return result;
  return { ...result, content: [...content, { type: "text", text: "This helper's model can't view images, so the picture is not attached. Read the board's markup instead." }] };
}

// The parent's side: serves one relayed call (a helper's `input` request) and answers it on the helper's
// stdin. `run.relayTools` is what the helper's profile listed, `run.relays` its calls in flight; a call
// for anything else, past the cap, or once the session draws no design is refused. Never throws.
export async function serveRelay(run, event, { relay, ctx, answer }) {
  const reply = (value) => { try { answer(JSON.stringify(value)); } catch { /* The helper is gone. */ } };
  const fail = (error) => reply({ ok: false, error });
  run.relays ??= new Map();
  const callId = String(event.title).slice(RELAY_TITLE.length);
  if (!/^[\w-]{1,64}$/.test(callId) || run.relays.has(callId)) return fail("invalid or repeated relay call id");
  const payload = typeof event.placeholder === "string" ? event.placeholder : "";
  if (Buffer.byteLength(payload) > MAX_RELAY_BYTES) return fail(`the call is larger than the ${MAX_RELAY_BYTES} byte relay limit; send less at once`);
  let request;
  try { request = JSON.parse(payload); } catch { return fail("the relayed call is not JSON"); }
  const name = request?.tool;
  if (typeof name !== "string" || !(run.relayTools ?? []).includes(name) || !(relay?.cli ? cliRelayAllowed(name) : DESIGN_RELAYED.includes(name))) {
    return fail(`${typeof name === "string" ? name : "that tool"} is not relayed to this helper (${relay?.cli ? "allowed" : "its profile's design tools"}: ${(run.relayTools ?? []).join(", ") || "none"})`);
  }
  const tool = relay?.tools.get(name);
  if (!tool) return fail("this session no longer draws a design, so its design tools can't be relayed");
  if (run.relays.size >= MAX_RELAY_CALLS) return fail(`${MAX_RELAY_CALLS} design calls are already in flight for this helper; wait for one to finish`);
  const controller = new AbortController();
  run.relays.set(callId, controller);
  try {
    const params = validateToolArguments({ name, parameters: tool.parameters }, { id: callId, name, arguments: request.params ?? {} });
    // The parent's own model is no judge of what a helper's can see: the picture goes, and the helper's side decides.
    const callCtx = ctx && typeof ctx === "object" ? Object.create(ctx, { model: { value: undefined } }) : ctx;
    const result = await tool.execute(`relay-${run.id}-${callId}`, params, controller.signal, undefined, callCtx);
    // A cancelled call has no one left to answer.
    if (controller.signal.aborted) return;
    // Text, and a picture (board_render) as long as it is a small base64 image: nothing else crosses.
    const content = (result?.content ?? []).flatMap((part) => {
      if (part?.type === "text") return [{ type: "text", text: String(part.text ?? "") }];
      if (part?.type === "image" && typeof part.data === "string" && typeof part.mimeType === "string" && /^image\/(png|jpeg)$/.test(part.mimeType)) {
        return [{ type: "image", data: part.data, mimeType: part.mimeType }];
      }
      return [];
    });
    const size = content.reduce((total, part) => total + Buffer.byteLength(part.type === "text" ? part.text : part.data), 0);
    if (size > MAX_RELAY_BYTES) return fail(`${name}'s result is ${size} bytes; the relay carries at most ${MAX_RELAY_BYTES}`);
    const response = { ok: true, content, details: result?.details, structuredContent: result?.structuredContent, isError: result?.isError };
    if (Buffer.byteLength(JSON.stringify(response)) > MAX_RELAY_BYTES) return fail(`${name}'s full result exceeds the ${MAX_RELAY_BYTES} byte relay limit`);
    reply(response);
  } catch (error) {
    if (!controller.signal.aborted) fail(clip(error?.message ?? String(error), 4000));
  } finally { run.relays.delete(callId); }
}

// A helper cancelled a call of its own (its tool call was aborted, or the parent never answered): the
// notice it sends names the call, and the parent drops it. Anything else is not one, and is ignored.
export function relayCancel(run, message) {
  try {
    const data = JSON.parse(message);
    if (typeof data?.shepherdRelayCancel !== "string") return false;
    run.relays?.get(data.shepherdRelayCancel)?.abort();
    return true;
  } catch { return false; }
}

// The built-in tools other than bash, each with the optional `description` (shepherd-bash.mjs `described`): the full definitions, so
// their prompt snippets and renderers stay pi's own. Registering a tool activates it, and pi offers grep, find and ls only when its
// settings or `--tools` say so: the returned function extends those, when the session starts and they are on.
function registerDescribedBuiltins(pi) {
  const cwd = process.cwd();
  registerDescribed(pi, [createReadToolDefinition(cwd), createEditToolDefinition(cwd), createWriteToolDefinition(cwd)]);
  return () => {
    try {
      const active = new Set(pi.getActiveTools());
      const operations = helperFindOperations();
      registerDescribed(pi, [createGrepToolDefinition(cwd), createFindToolDefinition(cwd, operations ? { operations } : undefined), createLsToolDefinition(cwd)].filter((tool) => active.has(tool.name)));
    } catch { /* they stay as pi has them */ }
  };
}

// An executable on PATH or in pi's own bin folder, where pi keeps the fd and rg it downloads.
export function commandPath(name, env = process.env) {
  const dirs = [...String(env.PATH ?? "").split(path.delimiter), path.join(getAgentDir(), "bin")].filter(Boolean);
  for (const dir of dirs) {
    const file = path.join(dir, name);
    try { fs.accessSync(file, fs.constants.X_OK); if (fs.statSync(file).isFile()) return file; } catch {}
  }
}

// A glob as fd reads one, as a regular expression: `*` and `?` stay within a folder and match dotfiles, `**` crosses
// folders, `{a,b}` is either, `[...]` a class; an all-lowercase pattern ignores case (fd's smart case).
export function globRegex(pattern) {
  let source = "", i = 0;
  while (i < pattern.length) {
    const c = pattern[i];
    if (pattern.startsWith("**/", i)) { source += "(?:.*/)?"; i += 3; }
    else if (pattern.startsWith("**", i)) { source += ".*"; i += 2; }
    else if (c === "*") { source += "[^/]*"; i++; }
    else if (c === "?") { source += "[^/]"; i++; }
    else if (c === "{") { const close = pattern.indexOf("}", i); if (close < 0) { source += "\\{"; i++; } else { source += `(?:${pattern.slice(i + 1, close).split(",").map((part) => part.replace(/[.+^$()|\\]/g, "\\$&").replace(/\*/g, "[^/]*").replace(/\?/g, "[^/]")).join("|")})`; i = close + 1; } }
    else if (c === "[") { const close = pattern.indexOf("]", i + 1); if (close < 0) { source += "\\["; i++; } else { source += pattern.slice(i, close + 1).replace(/^\[!/, "[^"); i = close + 1; } }
    else { source += c.replace(/[.+^$()|\\\]]/g, "\\$&"); i++; }
  }
  return new RegExp(`^${source}$`, pattern === pattern.toLowerCase() ? "i" : "");
}

// pi's find runs fd and downloads it the first time, but a helper runs offline (PI_OFFLINE), so without an installed
// fd every find failed. Then find lists files with ripgrep, which pi's grep needs anyway (hidden files included,
// .gitignore honored), and matches them as fd would: a pattern without a slash against the file name, one with a
// slash against the path, anywhere below the folder.
export function helperFindOperations(lookup = commandPath) {
  if (lookup("fd") || lookup("fdfind")) return undefined;
  const rg = lookup("rg");
  if (!rg) return undefined;
  return {
    exists: async (file) => fs.existsSync(file),
    glob: (pattern, root, { ignore = [], limit = 1000 } = {}) => new Promise((resolve, reject) => {
      const byPath = pattern.includes("/");
      const matcher = globRegex(byPath && !pattern.startsWith("/") && !pattern.startsWith("**/") ? `**/${pattern}` : pattern);
      const args = ["--files", "--hidden", "--no-require-git", "--glob", "!.git", ...ignore.map((glob) => `--glob=!${glob}`), "."];
      const proc = spawn(rg, args, { cwd: root, stdio: ["ignore", "pipe", "pipe"] });
      const found = []; let rest = "", errors = "";
      const take = (line) => {
        const relative = line.replace(/^\.\//, "");
        if (relative && found.length < limit && matcher.test(byPath ? relative : path.basename(relative))) found.push(path.join(root, relative));
      };
      proc.stdout.setEncoding("utf8");
      proc.stdout.on("data", (text) => {
        const lines = (rest + text).split("\n"); rest = lines.pop();
        for (const line of lines) take(line);
        if (found.length >= limit) proc.kill();
      });
      proc.stderr.on("data", (text) => { errors = (errors + text).slice(-2000); });
      proc.once("error", reject);
      // rg exits 1 when it lists nothing, and is killed once enough matched.
      proc.once("close", (code) => {
        if (rest) take(rest);
        code === 2 && !found.length ? reject(new Error(errors.trim() || "rg failed")) : resolve(found);
      });
    }),
  };
}

// ---- Waiting without going deaf ----
//
// A parent's message reaches a helper only between tool calls (pi delivers a steer after the running tools end), and
// helpers waited for builds and timers with `sleep 1500; tail log` in bash: about 40% of all helper time, during which
// a correction sat queued for up to an hour. `wait` watches a file or a process instead, and returns within a second
// of a parent's message arriving.
export const WAIT_TOOL = "wait";
export const MAX_WAIT_SECONDS = 3600;
const WAIT_TICK_MS = 1000;
const WAIT_SCAN_BYTES = 4 * 1024 * 1024;
// The seconds a bash command spends in `sleep` before it returns, or 0. `sleep 2m`, `sleep 1e2`, `sleep infinity` and
// chains like `sleep 30; sleep 40` count. Quoted text (a commit message) doesn't, nor a sleep in a job put in the
// background (`sleep 90 &`, `(sleep 90; kill $pid) &`), which returns at once. `sleep $N` can't be read, so it passes.
export function sleepSeconds(command) {
  let total = 0;
  const text = String(command ?? "").replace(/'[^']*'|"(?:[^"\\]|\\.)*"/g, "''")
    .replace(/\d*[<>]&\d*|&[<>]/g, " ")              // redirections (2>&1, &>), not background jobs
    .replace(/\([^()]*\)[^;&|()\n]*&(?!&)/g, " ");    // a backgrounded subshell
  const parts = text.split(/(&&|\|\||;|\||&|\n)/);
  for (let i = 0; i < parts.length; i += 2) {
    if (parts[i + 1] === "&") continue;
    for (const match of parts[i].matchAll(/(?:^|[\s(])sleep\s+(infinity|\d+(?:\.\d+)?(?:e\d+)?)([smhd]?)(?=$|[\s)])/g)) {
      total += match[1] === "infinity" ? Infinity : Number(match[1]) * ({ "": 1, s: 1, m: 60, h: 3600, d: 86400 })[match[2]];
    }
  }
  return total;
}
export const LONG_SLEEP_SECONDS = 60;
export const SLEEP_REFUSAL = `This command sleeps for a minute or more. While a command runs, your parent's messages can't reach you. Start the long job in the background with its output in a file (cmd > /tmp/job.log 2>&1 &), then call ${WAIT_TOOL} with that file and a pattern, or its pid; ${WAIT_TOOL} also takes plain seconds. It returns as soon as the condition holds or your parent writes.`;

// Whether the condition holds: the file exists or (with a pattern) has the pattern, or the process is gone.
export function waitCheck({ file, pattern, pid }, state = {}) {
  if (pid !== undefined) {
    try { process.kill(pid, 0); return false; } catch (error) { return error.code === "ESRCH"; }
  }
  if (!file) return false;
  let size;
  try { size = fs.statSync(file).size; } catch { return false; }
  if (!pattern) return true;
  // Only what was appended since the last look, with an overlap so a match across two reads is seen.
  state.offset ??= 0;
  if (size < state.offset) state.offset = 0;
  const from = Math.max(0, state.offset - 4096, size - WAIT_SCAN_BYTES);
  if (size <= from) return false;
  const buffer = Buffer.alloc(size - from);
  const fd = fs.openSync(file, "r");
  try { fs.readSync(fd, buffer, 0, buffer.length, from); } finally { fs.closeSync(fd); }
  state.offset = size;
  state.regex ??= new RegExp(pattern, "m");
  return state.regex.test(buffer.toString("utf8"));
}

function tailOf(file, lines = 15) {
  try {
    const size = fs.statSync(file).size, length = Math.min(size, 16 * 1024), buffer = Buffer.alloc(length);
    const fd = fs.openSync(file, "r");
    try { fs.readSync(fd, buffer, 0, length, size - length); } finally { fs.closeSync(fd); }
    return buffer.toString("utf8").split("\n").slice(-lines - 1).join("\n").trimEnd();
  } catch { return undefined; }
}

export function waitTool({ tick = WAIT_TICK_MS } = {}) {
  return {
    name: WAIT_TOOL, label: "wait",
    description: `Wait for a background job without going deaf to your parent: until a file exists, a file contains a pattern (a regular expression, e.g. "Test run with|error:"), a process exits, or the seconds pass, at most ${MAX_WAIT_SECONDS}. Returns within a second when your parent sends you a message, so you can read it and decide whether to keep waiting. With a file it ends with the file's last lines. Use it instead of sleep in bash.`,
    promptSnippet: "Wait for a background job (file, pattern, pid or seconds); returns early when your parent writes",
    parameters: Type.Object({
      seconds: Type.Number({ minimum: 1, maximum: MAX_WAIT_SECONDS, description: "The most to wait, in seconds." }),
      file: Type.Optional(Type.String({ minLength: 1, maxLength: 4096, description: "Wait until this file exists, or contains pattern." })),
      pattern: Type.Optional(Type.String({ minLength: 1, maxLength: 500, description: "A regular expression to wait for in file." })),
      pid: Type.Optional(Type.Integer({ minimum: 2, description: "Wait until this process exits." })),
    }),
    async execute(_id, params, signal, _update, ctx) {
      if (params.pattern && !params.file) throw Error("pattern needs file: the file to look for it in.");
      if (params.pattern) try { new RegExp(params.pattern, "m"); } catch (error) { throw Error(`pattern isn't a regular expression: ${error.message}`); }
      const file = params.file ? path.resolve(ctx?.cwd ?? process.cwd(), params.file) : undefined;
      const condition = { file, pattern: params.pattern, pid: params.pid }, state = {};
      const watching = file !== undefined || params.pid !== undefined;
      const started = Date.now(), deadline = started + params.seconds * 1000;
      let outcome, goneAtStart = false;
      for (let first = true; ; first = false) {
        if (signal?.aborted) throw Error("Wait cancelled");
        if (watching && waitCheck(condition, state)) { outcome = "met"; goneAtStart = first && params.pid !== undefined; break; }
        if (ctx?.hasPendingMessages?.()) { outcome = "message"; break; }
        if (Date.now() >= deadline) { outcome = "timeout"; break; }
        await new Promise((resolve) => setTimeout(resolve, Math.min(tick, Math.max(0, deadline - Date.now()))));
      }
      const waited = Math.round((Date.now() - started) / 1000);
      const what = params.pid !== undefined ? `process ${params.pid} exited` : params.pattern ? `${params.file} has /${params.pattern}/` : file ? `${params.file} exists` : undefined;
      const text = goneAtStart ? `Process ${params.pid} was not running when this wait began. It may have finished, or been stopped when your last turn ended; check its output.`
        : outcome === "met" ? `Done after ${waited}s: ${what}.`
        : outcome === "message" ? `Stopped after ${waited}s: your parent sent you a message, which you'll read next. Decide from it whether to wait again.`
        : what ? `Timed out after ${waited}s; not yet: ${what}.` : `Waited ${waited}s.`;
      const tail = file ? tailOf(file) : undefined;
      return { content: [{ type: "text", text: tail ? `${text}\nLast lines of ${params.file}:\n${tail}` : text }], details: { outcome, waited } };
    },
  };
}

// Drops every call a helper has in flight: it was stopped, it exited, or the session ended.
function abortRelays(run) {
  for (const controller of run.relays?.values() ?? []) controller.abort();
  run.relays?.clear();
}

// The slash commands a Shepherd thread lists. The tray, the inspector and Stop cover the rest, and
// Shepherd's pi runs in RPC mode, so each reports as a displayed message that starts no turn
// (a notify there reaches the host as a toast the thread never draws).
export const commandNames = ["subagents", "run", "subagents-models", "subagents-doctor", "workflows"];
const cleanText = (value) => stripVTControlCharacters(String(value ?? "")).replace(/[\x00-\x08\x0b-\x1f\x7f-\x9f]/g, "").replace(/\t/g, "  ");
export function nativeCommandNames(commands) {
  const occupied = new Set(commands.map((c) => c.name.split(":")[0]));
  const collisions = commandNames.some((name) => occupied.has(name));
  return Object.fromEntries(commandNames.map((name) => {
    let chosen = collisions ? `shepherd-${name}` : name;
    while (occupied.has(chosen)) chosen = `shepherd-${chosen}`;
    return [name, chosen];
  }));
}
export function parseRunCommand(args) {
  let text = args.trim(), background = false, fork = false;
  for (;;) {
    const flag = text.match(/(?:^|\s)(--bg|--fork)$/);
    if (!flag) break;
    if (flag[1] === "--bg") background = true; else fork = true;
    text = text.slice(0, flag.index).trimEnd();
  }
  const match = text.match(/^(\S+)(?:\s+([\s\S]*))?$/);
  if (match?.[1].includes("[") || match?.[1].includes("]") || /^\s*\[[^\]]*=/.test(match?.[2] ?? "")) throw Error("Inline [config] is unsupported by native /run. Put supported settings in an agent file.");
  if (!match?.[2]?.trim()) throw Error("Usage: /run <agent> <task...> [--bg] [--fork]");
  if (match[1].startsWith("--")) throw Error("Specify an agent before the task; flags belong at the end.");
  if (match[1].length > 80 || match[2].length > 16384) throw Error("Agent or task exceeds the native input limit");
  const params = { agent: match[1], task: match[2].trim(), ...(fork ? { context: "fork" } : {}) };
  return { task: params.task, async: background, workflowScript: `return await runs.run("run", ${JSON.stringify(params)});` };
}
const oneArgument = (args) => {
  const words = args.trim().split(/\s+/).filter(Boolean);
  if (words.length > 1) throw Error("Expected one optional name or id");
  return words[0];
};
const profileNamed = (agents, name) => {
  const exact = agents.filter((a) => a.name === name);
  const matches = exact.length ? exact : agents.filter((a) => a.aliases?.includes(name));
  if (matches.length !== 1) throw Error(`Unknown or ambiguous agent: ${name}`);
  return matches[0];
};
const diagnosticLines = (catalog) => catalog.diagnostics.map((d) => `${d.name ?? d.source}: ${d.error ?? d.warning}${d.filePath ? ` · ${d.filePath}` : ""}`);
function profileLines(profile, defaults) {
  return [profile.name, profile.description ?? "", `source · ${profile.source}${profile.filePath ? ` · ${profile.filePath}` : ""}`,
    `model · ${profile.model ?? defaults.model ?? "inherit parent"}`, `thinking · ${profile.thinking ?? defaults.thinking ?? "inherit parent"}`,
    `context · ${profile.context ?? defaults.context}`, `tools · ${Array.isArray(profile.tools) ? profile.tools.join(", ") || "none" : profile.tools ?? "Pi builtin defaults"}`,
    ...(profile.disabled ? ["disabled"] : []), ...(profile.error ? [`error · ${profile.error}`] : []), "", profile.prompt ?? ""].map(cleanText);
}
export function registerNativeCommands(pi, runtime) {
  const names = nativeCommandNames(pi.getCommands());
  const aliasNote = names.run !== "run" ? `command collision detected · native commands use /${names.run} and /${names.workflows}; existing commands are unchanged` : "native command names available without aliases";
  const report = (text) => pi.sendMessage({ customType: "shepherd-native-report", content: cleanText(text), display: true }, { triggerTurn: false });
  const register = (name, handler) => pi.registerCommand(names[name], {
    description: `Native ${name} · ${name === "run" ? "launch child workflow" : "inspect owned runtime"}`,
    handler: async (args, ctx) => { try { await handler(args, ctx); } catch (error) { report(`error · ${error.message}`); } },
  });
  register("subagents", async (args, ctx) => {
    const catalog = runtime.catalog(ctx), name = oneArgument(args);
    if (!name && !catalog.agents.length) { report(["no native agents", ...diagnosticLines(catalog)].join("\n")); return; }
    if (name) report([...profileLines(profileNamed(catalog.agents, name), runtime.defaults), ...diagnosticLines(catalog)].join("\n"));
    else report([...catalog.agents.map((a) => `${a.name} · ${a.source} · ${a.error ?? a.description ?? ""}`), ...diagnosticLines(catalog)].join("\n") || "no native agents");
  });
  register("run", async (args, ctx) => {
    const params = parseRunCommand(args);
    const value = await runtime.workflow(params, ctx, (value) => { try { report(`workflow ${value.id} · ${value.state}\n${value.error ?? JSON.stringify(value.output) ?? ""}`); } catch { /* Workflow status remains retrievable. */ } });
    report(`workflow ${value.id} · ${value.state}${params.async ? ` · /${names.workflows} ${value.id}` : `\n${value.error ?? JSON.stringify(value.output) ?? ""}`}`);
  });
  register("subagents-models", (args, ctx) => {
    const name = oneArgument(args), catalog = runtime.catalog(ctx);
    const profiles = name ? [profileNamed(catalog.agents, name)] : catalog.agents;
    report(["native models · local catalog only · isolated child verifies availability at launch", ...profiles.map((p) => {
      try { const model = runtime.resolveModel(p, ctx); return `${p.name} · ${model.model.provider}/${model.model.id} · ${p.model ?? runtime.defaults.model ?? "inherit parent"}${p.error ? ` · error: ${p.error}` : ""}`; }
      catch (error) { return `${p.name} · error: ${error.message}`; }
    })].join("\n"));
  });
  register("subagents-doctor", (args, ctx) => {
    if (args.trim()) throw Error("Doctor takes no arguments");
    let diagnostics;
    try { diagnostics = diagnosticLines(runtime.catalog(ctx)); }
    catch (error) { diagnostics = [`discovery error · ${error.message}`]; }
    report(["NATIVE SUBAGENTS", ...runtime.doctor(ctx), aliasNote, ...commandNames.map((n) => `/${names[n]}`), ...diagnostics].join("\n"));
  });
  register("workflows", (args) => {
    const id = oneArgument(args), records = runtime.workflows(id);
    report(id ? JSON.stringify(records, null, 2) : records.map((w) => `${w.id} · ${w.state} · ${w.children.length} children${w.error ? ` · ${w.error}` : ""}`).join("\n") || "no retained workflows · previous workflows are not replayed");
  });
  return names;
}

// `timers` lets tests observe the control tick (and shorten a helper's stall bound); pi passes only `pi`.
export default function shepherdChildren(pi, timers = { setInterval, clearInterval }) {
  // Registration is also the codemode boundary: hidden tools can still be called directly.
  // A Project coordinator delegates through Project threads, never helpers. A Project worker
  // starts helpers like any thread; the host scopes them to its activation (authorizeScope).
  if (process.env.SHEPHERD_PROJECT_COORDINATOR === "1") return;
  if (process.env.SHEPHERD_CHILD === "1") {
    // Cooperative pause at the next model-request boundary. In-flight tools finish normally;
    // the RPC reader remains available for continue/cancel while the context hook waits.
    let paused = false, releasePause;
    const continueRun = () => { paused = false; releasePause?.(); releasePause = undefined; };
    pi.registerCommand("shepherd-child-pause", { description: "Pause before the next model request", handler: async () => { paused = true; } });
    pi.registerCommand("shepherd-child-continue", { description: "Continue a paused child", handler: async () => { continueRun(); } });
    pi.on("context", async (_event, ctx) => {
      if (!paused) return;
      await new Promise((resolve) => {
        const done = () => { ctx.signal?.removeEventListener("abort", done); resolve(); };
        releasePause = done;
        if (ctx.signal?.aborted) done(); else ctx.signal?.addEventListener("abort", done, { once: true });
      });
    });
    pi.on("session_shutdown", continueRun);
    // A helper's own pi loads this file and nothing of the status extension's, so it sets the command limit itself (see shepherd-status.ts).
    pi.on("tool_call", (event) => {
      try {
        const input = event.input as { timeout?: unknown } | undefined;
        if (event.toolName === "bash" && input && typeof input === "object" && input.timeout == null) {
          input.timeout = Number(process.env.SHEPHERD_COMMAND_LIMIT_SECONDS) > 0 ? Number(process.env.SHEPHERD_COMMAND_LIMIT_SECONDS) : 20 * 60;
        }
      } catch {}
    });
    if (process.env.SHEPHERD_CHILD_WAIT === "1") {
      pi.registerTool(waitTool());
      pi.on("tool_call", (event) => {
        try {
          if (event.toolName === "bash" && sleepSeconds(event.input?.command) >= LONG_SLEEP_SECONDS) return { block: true, reason: SLEEP_REFUSAL };
        } catch {}
        return undefined;
      });
    }
    if (process.env.SHEPHERD_CHILD_CLI !== "1") {
      pi.registerTool(described(createBashTool(process.cwd(), { operations: managedBash() })));
      pi.on("session_start", registerDescribedBuiltins(pi));
    }
    if (process.env.SHEPHERD_CHILD_RELAY) registerRelayTools(pi);
    if (process.env.SHEPHERD_CHILD_TOOLS) {
      const allowed = new Set(JSON.parse(process.env.SHEPHERD_CHILD_TOOLS));
      pi.on("tool_call", (event) => allowed.has(event.toolName) ? undefined : { block: true, reason: "Tool exceeds the parent child allowlist" });
      const constrainTools = () => {
        const selected = pi.getActiveTools().filter((name) => allowed.has(name));
        pi.setActiveTools(selected);
        return selected;
      };
      pi.on("session_start", (_event, ctx) => ctx.ui.notify(JSON.stringify({ shepherdChildTools: constrainTools() }), "info"));
      pi.on("before_agent_start", () => { constrainTools(); });
    }
    pi.registerTool({
      name: "shepherd_parent_message", label: "message parent",
      description: "Ask your parent, or update your child record with progress. You never reach the user: when you are blocked on a question or a decision that is not yours to make, ask your parent, never the user. Set needsReply: true with your question (options: when it has a few possible answers) and finish this turn; the parent is notified, then answers it or asks the user and passes the answer down, and you continue with it. Without needsReply this only updates your child record, without interrupting the parent. Your final answer is delivered automatically; do not also send it here.",
      promptSnippet: "Ask your parent a question (needsReply), never the user, or record progress",
      promptGuidelines: ["Never ask the user anything: you cannot reach them. When you are blocked on a question, ask your parent with shepherd_parent_message (needsReply: true, options when it has a few answers) and finish your turn; the answer arrives as your next message."],
      parameters: Type.Object({ message: textSchema, needsReply: Type.Optional(Type.Boolean()), options: Type.Optional(Type.Array(Type.String({ minLength: 1, maxLength: 200 }), { maxItems: 6 })),
        short: Type.Optional(Type.String({ description: "For a question: what you need in 1-3 words, shown beside your parent's thread in Shepherd's sidebar while you wait (e.g. \"retention?\", \"approve plan\")." })) }),
      async execute(_id, params) { return result({ shepherdParentMessage: params.message, needsReply: params.needsReply === true, options: params.needsReply === true ? params.options : undefined, short: params.needsReply === true ? shortReason(params.short) : undefined }); },
    });
    return;
  }
  if (!process.env.SHEPHERD_AGENT_ID || !process.env.SHEPHERD_SOCKET) return;
  const nativeChildren = process.env.SHEPHERD_NATIVE_CHILDREN === "1";

  const runs = new Map(), workflows = new Map(), cliRuns = new Map(), dropped = new Map();
  const stopWithParent = new Set();
  const admission = lifecycleWaiters(), savedStates = new WeakMap();
  let cancelCli;
  function requestBashSweep(bashScope) {
    try {
      if (control && !control.destroyed) control.write(JSON.stringify({ type: "stopBashProcesses", agentID: process.env.SHEPHERD_AGENT_ID, bashScope }) + "\n");
    } catch { /* Only tracked cleanup is available without the host. */ }
  }
  const bash = managedBash(requestBashSweep);
  const projectWorker = !!process.env.SHEPHERD_PROJECT_CONTEXT;
  // Tests shorten it, as SessionServer.threadStallBound does a turn's.
  const stallBound = timers.stallBound ?? CHILD_STALL_MS;
  const closedScopes = new Set(), scopeStops = new Map(), scopeRequests = new Map(), scopeTimers = new Map();
  const continuationScopes = new Set(), settleWaiters = new Set();
  const wakeSettlements = () => { for (const resolve of settleWaiters) resolve(); settleWaiters.clear(); };
  let scopeSequence = 0, admissionVersion = 0, userTimestamp;
  const scopeKey = (scope) => scope ? [scope.key.ownerID, scope.key.projectID, scope.key.operationID, scope.workerAgentID, scope.sessionID, scope.generation, scope.epoch ?? 0].join(":") : undefined;
  const checkScope = (scope) => {
    if (scope && closedScopes.has(scopeKey(scope))) throw Error("Project helper admission is closed for this activation.");
  };
  pi.on("message_start", (event) => { if (event.message?.role === "user") userTimestamp = event.message.timestamp; });
  // The host checks its own live parent and model listing and asks the person if needed.
  // Only this launch consumes the reply. A stored speed requests a fresh check on resume.
  async function authorizeFast(engine, model, cwd, prompt, signal) {
    signal?.throwIfAborted();
    // Only Codex routes carry account binding the host can verify: Kestrel Fast is excluded fail-closed before the
    // host is asked, so no listing or approval can authorize it.
    if (engine !== "codex" || !model.startsWith(engine + ":")) throw Error("Fast requires a listed Codex model offering Fast. Do not retry.");
    const socket = control, sessionID = owner;
    if (!socket || socket.destroyed) throw Error("Fast helper authorization unavailable. Do not retry.");
    const id = ++scopeSequence;
    const abort = () => scopeRequests.get(id)?.reject(Error("Fast helper authorization cancelled. Do not retry."));
    const timer = setTimeout(abort, 90000);
    timer.unref();
    try {
      await new Promise((resolve, reject) => {
        scopeRequests.set(id, { resolve, reject, timer, fast: true });
        signal?.addEventListener("abort", abort, { once: true });
        socket.write(JSON.stringify({ type: "childFast", id, agentID: process.env.SHEPHERD_AGENT_ID, sessionID, model, cwd, prompt }) + "\n");
      });
    } finally {
      signal?.removeEventListener("abort", abort);
      clearTimeout(timer);
      scopeRequests.delete(id);
    }
    if (!active || control !== socket || sessionID !== owner) throw Error("Fast helper authorization expired. Do not retry.");
  }
  async function authorizeScope() {
    checkScope();
    if (!projectWorker) return undefined;
    const timestamp = userTimestamp, version = admissionVersion;
    const scope = await new Promise((resolve, reject) => {
      if (!control || control.destroyed) { reject(Error("Native child controller is disconnected; admission is unknown.")); return; }
      const id = ++scopeSequence;
      const timer = setTimeout(() => { scopeRequests.delete(id); reject(Error("Native helper admission timed out.")); }, 15000); timer.unref();
      scopeRequests.set(id, { resolve, reject, timer });
      control.write(JSON.stringify({ type: "childScope", id, agentID: process.env.SHEPHERD_AGENT_ID, sessionID: owner, userTimestamp: timestamp }) + "\n");
    });
    if (timestamp !== userTimestamp) throw Error("Native user turn changed during helper admission.");
    if (scope && (scopeStops.get(scopeKey({ ...scope, epoch: 0 })) ?? 0) > version) throw Error("Project helper admission closed while authorization was pending.");
    checkScope(scope);
    return scope;
  }
  const requestedThinking = params => params.thinking ?? THINKING_SUFFIX.exec(params.model ?? "")?.[1];
  // Negotiated at Pi launch. Older hosts never see a new frame. Saved bare picker
  // rows mean Pi, but a new call's bare provider/id must be routed by the host.
  async function resolveStart(profile, ctx, params, signal) {
    const requested = params.model ?? profile.model ?? defaults.model ?? "inherit";
    const suffix = THINKING_SUFFIX.exec(requested);
    const name = requested.replace(THINKING_SUFFIX, "");
    const qualified = /^[^/:]+:/.test(name);
    const inherits = requested === "inherit";
    const effort = requestedThinking(params);
    if (inherits && (!ctx.model || !effort)) return resolveModel(profile, ctx, params.model);
    if (qualified && !/^(pi|claude|codex|muse|kestrel):/.test(name)) {
      return resolveModel(profile, ctx, params.model); // local thread-only/unknown harness diagnostic
    }
    const bareCall = params.model != null && !qualified && !inherits;
    if (process.env.SHEPHERD_CHILD_MODEL_ROUTE !== "1") {
      if (bareCall) throw Error(`This host cannot resolve unqualified helper model "${name}". No helper started. ${modelRoutes}`);
      return resolveModel(profile, ctx, params.model);
    }
    const model = inherits ? `pi:${ctx.model.provider}/${ctx.model.id}` : qualified || bareCall ? name : "pi:" + name;
    const socket = control;
    if (!socket || socket.destroyed) throw Error("Helper model check requires the connected Shepherd host.");
    const id = ++scopeSequence;
    const routed = await new Promise<string>((resolve, reject) => {
      let sent = false;
      const agentID = process.env.SHEPHERD_AGENT_ID;
      const send = () => {
        if (!scopeRequests.has(id)) return;
        socket.write(JSON.stringify({ type: "resolveChildModel", id, agentID, model, thinking: effort }) + "\n");
        sent = true;
      };
      const clean = () => {
        scopeRequests.delete(id); clearTimeout(timer);
        socket.off("connect", send); signal?.removeEventListener("abort", abort);
      };
      const fail = error => { clean(); reject(error); };
      const abandon = error => {
        // Never disconnect a shared controller or cancel another caller's lookup.
        if (sent && control === socket && !socket.destroyed && process.env.SHEPHERD_CHILD_MODEL_CANCEL === "1") {
          socket.write(JSON.stringify({ type: "cancelChildModel", id, agentID }) + "\n");
        }
        fail(error);
      };
      const abort = () => abandon(signal.reason);
      // Allow the host’s 40-second inventory bound to report the actual refusal first.
      const timer = setTimeout(() => abandon(Error("Helper model check timed out. No helper started.")), timers.modelBound ?? 45_000);
      timer.unref();
      scopeRequests.set(id, { timer, model, resolve: value => { clean(); resolve(value); }, reject: fail });
      signal?.addEventListener("abort", abort, { once: true });
      if (socket.connecting) socket.once("connect", send); else send();
    });
    signal?.throwIfAborted();
    if (control !== socket || typeof routed !== "string" || !/^(pi|claude|codex|muse|kestrel):/.test(routed)
      || (bareCall ? routed.slice(routed.indexOf(":") + 1) !== model : routed !== model)) {
      throw Error("Host did not verify the requested helper model. No helper started.");
    }
    const choice = resolveModel(profile, ctx, inherits ? "inherit" : routed + (suffix?.[0] ?? ""));
    const actual = `${choice.engine ?? "pi"}:${choice.model.provider}/${choice.model.id}`;
    if (actual !== routed) throw Error(`Helper resolved ${actual} instead of ${routed}. No helper started.`);
    return choice;
  }
  async function projectChildren(frame) {
    const scope = frame.scope;
    if (!scope?.key?.operationID || scope.workerAgentID !== process.env.SHEPHERD_AGENT_ID || scope.sessionID !== owner || !scope.generation) throw Error("Wrong Project helper scope.");
    if (!["stop", "drain"].includes(frame.action)) throw Error("Unsupported Project helper command.");
    const key = scopeKey(scope), matches = (value) => scopeKey(value.projectScope) === key;
    const stopping = frame.action === "stop", sweep = frame.sweepChildren === true;
    if (stopping) {
      if (!closedScopes.has(key)) scopeStops.set(scopeKey({ ...scope, epoch: 0 }), ++admissionVersion);
      closedScopes.add(key); // Synchronous admission fence, before any await.
      // Fences for activations long over go oldest-first; the host's own scope fence still
      // refuses a stale admission whose key was trimmed here.
      trimOldest(closedScopes, 512); trimOldest(scopeStops, 512);
      for (const value of [...runs.values(), ...workflows.values()].filter(matches)) forgetNotice(value.id);
      continuationScopes.delete(key); wakeSettlements();
      clearTimeout(scopeTimers.get(key)?.timer); scopeTimers.delete(key);
    }
    // Already answered authorizations install their queued run/controller before the snapshot.
    await Promise.resolve();
    const ownedWorkflows = [...workflows.values()].filter(matches);
    if (stopping) for (const w of ownedWorkflows) {
      forgetNotice(w.id);
      if (sweep) cancelWorkflow(w); else w.controller.abort();
    }
    await Promise.all(ownedWorkflows.map((w) => w.done));
    for (;;) {
      if (stopping) await Promise.all([...runs.values()].filter(matches).map((run) => stop(run, "Project activation stopped", { sweep })));
      await Promise.allSettled([...runs.values()].filter(matches).map((run) => run.starting));
      const live = [...runs.values()].filter(matches).filter((run) => run.proc);
      if (stopping) {
        await Promise.all(live.map((run) => stop(run, "Project activation stopped", { sweep })));
        for (const run of [...runs.values()].filter(matches)) { dismissQuestion(run, { sweep: false }); forgetNotice(run.id); }
      } else await Promise.all(live.map((run) => run.closed));
      if (![...runs.values()].some((run) => matches(run) && (run.proc || run.state === "queued")) && ![...workflows.values()].some((w) => matches(w) && !w.cleaned)) {
        const noticeWillWake = !userInputWaiting && !directInputWaiting && [...pendingNotices].some(([id, n]) => n.wake && matches(runs.get(id) ?? workflows.get(id) ?? {}));
        if (frame.action === "drain" && !closedScopes.has(key) && !parentInterrupted && (parentWorking || continuationScopes.has(key) || noticeWillWake)) {
          await new Promise(resolve => settleWaiters.add(resolve));
          continue;
        }
        return;
      }
      await Promise.all([...workflows.values()].filter((w) => matches(w) && !w.cleaned).map((w) => w.done));
    }
  }
  const defaults = childDefaults();
  let owner, active = false, timer, sessionContext;
  // Inspector requests even while no tick runs: run id -> watcher of its control dir.
  const controlWatchers = new Map();
  const root = path.join(path.dirname(process.env.SHEPHERD_SOCKET), "children");
  const bridge = process.env.SHEPHERD_EXT_CHILDREN;
  let supported = false;
  try {
    const version = JSON.parse(fs.readFileSync(path.join(getPackageDir(), "package.json"), "utf8")).version.split(".").map(Number);
    supported = version[0] > 0 || version[1] > 85 || (version[1] === 85 && version[2] >= 1);
  } catch { /* Unknown distributions must establish the supported Pi version. */ }
  const current = (run) => active && run.owner === owner;
  // Per-path edit/write totals in first-touched order, capped at 32 entries.
  const fileChanges = (run) => [...(run.files ?? new Map())].slice(0, 32).map(([path, diff]) => ({ path, ...diff }));
  // The child's pi session id from its JSONL header (first line only; cached once read).
  const sessionID = (run) => {
    if (usesAdapter(run.engine) || run.engine === "claude") return "session";
    if (run.sessionID) return run.sessionID;
    let fd; try {
      fd = fs.openSync(run.sessionFile, "r"); const head = Buffer.alloc(4096); const n = fs.readSync(fd, head, 0, 4096, 0);
      const line = head.subarray(0, n).toString("utf8").split("\n")[0];
      if (line) run.sessionID = JSON.parse(line).id;
    } catch { /* No header yet; the card publishes without it. */ } finally { if (fd !== undefined) fs.closeSync(fd); }
    return run.sessionID;
  };
  const summary = (run) => ({ id: run.id, name: run.name, role: run.role, state: run.state, task: run.task, startedAt: run.startedAt, endedAt: run.endedAt, currentTool: run.currentTool, latestTool: run.latestTool, model: run.model, cwd: run.cwd,
    workflowId: run.workflowId, delivery: run.delivery ?? "continue", settled: run.settled, speed: run.speed, thinking: run.thinking, context: run.context, tools: run.tools, sessionFile: run.sessionFile, output: run.output, error: run.error, needsReply: run.needsReply, stopReason: run.lastStop, omittedInFlight: run.omittedInFlight,
    turns: run.turns, toolCalls: run.toolCalls, tokens: run.tokens, contextPercent: run.contextPercent, files: fileChanges(run), added: run.added, removed: run.removed, lastActivity: run.lastActivity, questionOptions: run.questionOptions, questionText: run.questionText, questionShort: run.questionShort,
    projectScope: run.projectScope, attempt: run.attempt, questionID: run.questionID, exitCode: run.exitCode, toolCallID: run.toolCallID, stepIndex: run.stepIndex,
    relaying: run.relays?.size || undefined, uncertainty: run.uncertainty, promptMayHaveBeenConsumed: run.promptMayHaveBeenConsumed });
  // What start, resume and cancel hand back: the record with the task the parent just wrote cut short and at most a
  // little of the output. Returning both whole put about 10 KB into the parent's context on every call.
  const brief = (run) => ({ ...summary(run), task: clip(run.task, 200), output: run.output ? clip(run.output, 1000) : run.output,
    ...(Buffer.byteLength(run.output ?? "") > 1000 ? { outputNote: "Cut short here; shepherd_child_result returns up to 16 KiB of it." } : {}) });
  // A result as the parent model reads it: a child that asked also says what to do about it.
  const forParent = (run, extra = {}) => ({ ...summary(run), ...extra, ...(run.needsReply && run.questionID ? { parentAction: parentAction(run) } : {}) });
  // Card projection for the native thread. Every field
  // past asyncDir is optional on the Swift side; undefined keys vanish in JSON.stringify.
  function card(run) {
    const workflow = run.workflowId ? workflows.get(run.workflowId) : undefined;
    return {
      runID: run.id, attempt: run.attempt, projectScope: run.projectScope, label: `${run.name ?? run.role}: ${clip(run.task, 100)}`, name: run.name, state: run.state,
      startedAt: run.startedAt, endedAt: run.endedAt, currentTool: run.currentTool,
      needsAttention: run.needsReply === true, attentionText: run.needsReply ? clip(run.questionText ?? run.output, 160) : undefined, asyncDir: run.dir,
      role: run.role, model: run.model, thinking: run.thinking, context: workflow?.async ? "async" : "background",
      step: workflow && run.stepIndex ? { index: run.stepIndex, total: Math.max(workflow.claims.size, run.stepIndex) } : undefined,
      turns: run.turns, toolCalls: run.toolCalls, tokens: run.tokens, contextPercent: run.contextPercent, lastActivity: run.lastActivity,
      paused: run.paused === true,
      question: run.needsReply ? { text: run.questionText ?? clip(run.output, 600), options: run.questionOptions, short: run.questionShort } : undefined,
      result: run.state === "complete" ? { files: run.files?.size ?? 0, added: run.added ?? 0, removed: run.removed ?? 0, tools: run.toolCalls ?? 0, tokens: run.tokens ?? 0 } : undefined,
      exitReason: run.state === "failed" ? [run.exitCode ? `exit ${run.exitCode}` : undefined, clip(run.error, 200)].filter(Boolean).join(" · ") : undefined,
      toolCallID: run.toolCallID, task: clip(run.task, 600), output: run.state === "complete" ? clip(run.output, 600) : undefined,
      sessionFile: run.sessionFile, cwd: run.cwd,
      files: run.files?.size ? fileChanges(run) : undefined,
      summary: run.state === "complete" ? summarize(run.output) : undefined,
      sessionID: ["complete", "failed", "stopped"].includes(run.state) ? sessionID(run) : undefined,
    };
  }
  function publish(noticeHandled = false) {
    if (!active) return;
    // The goal controller must not race a pending follow-up, or kick off before a
    // report is in context. These flags stay on the local bus, not the tray wire.
    const noticePending = [...pendingNotices.values()].some((n) => !n.restored)
      || [...workflows.values()].some((w) => w.async && !w.cleaned);
    pi.events.emit(EVENT, { owner, noticePending, noticeHandled, children: [...runs.values()].sort((a, b) =>
      Number(b.state === "running" || b.state === "queued") - Number(a.state === "running" || a.state === "queued")
      || Number(b.needsReply === true) - Number(a.needsReply === true) || b.startedAt - a.startedAt).slice(0, 20).map(card) });
    syncTick();
  }
  // The one-second tick (inspector controls, then a publish) runs only while a run is live, so
  // an idle parent never wakes. Keep control watches throughout the parent session: closing and
  // reopening them at each live/idle transition can lose pending filesystem notifications.
  function syncTick() {
    const live = active && [...runs.values()].some((run) => run.state === "running" || run.state === "queued");
    if (live && !timer) {
      let ticked = Date.now();
      timer = timers.setInterval(() => {
        const now = Date.now();
        excuseSleep(runs.values(), ticked, now);
        ticked = now;
        for (const run of runs.values()) {
          const limit = queuedChildLimit(run), stalled = limit ? undefined : stalledChild(run, Date.now(), stallBound);
          // Either way it was stopped for the person, so it failed and its row says why.
          if (limit || stalled) run.stalled = true;
          if (limit || stalled) void stop(run, limit || stalled); else void controls(run);
        }
        publish();
      }, 1000);
      timer.unref?.();
    } else if (!live && timer) {
      timers.clearInterval(timer); timer = undefined;
    }
    if (!active) {
      for (const watcher of controlWatchers.values()) watcher?.close();
      controlWatchers.clear();
      return;
    }
    for (const run of runs.values()) {
      if (controlWatchers.has(run.id)) continue;
      let watcher = null;
      try {
        watcher = fs.watch(path.join(run.dir, "control"), { recursive: true, persistent: false }, () => void controls(run));
        watcher.on("error", () => { watcher.close(); controlWatchers.set(run.id, null); });
      } catch { /* A run without a control directory takes no inspector requests. */ }
      controlWatchers.set(run.id, watcher);
      // A request written since the last tick raises no watch event.
      void controls(run);
    }
  }
  // A busy child's tool starts and ends (several a second) write status.json and republish the
  // cards once per 250 ms; state transitions and questions still save at once.
  const saveTimers = new Map();
  function saveSoon(run) {
    if (saveTimers.has(run.id)) return;
    const pending = setTimeout(() => { saveTimers.delete(run.id); save(run); }, 250);
    pending.unref?.();
    saveTimers.set(run.id, pending);
  }
  function save(run) {
    if (savedStates.get(run) !== run.state) {
      savedStates.set(run, run.state);
      admission.notify();
    }
    const pending = saveTimers.get(run.id);
    if (pending) { clearTimeout(pending); saveTimers.delete(run.id); }
    try {
      atomic(path.join(run.dir, "status.json"), { runId: run.id, state: run.state, startedAt: run.startedAt,
        ...summary(run), owner: run.owner, controlNotice: run.controlNotice, controlRequestID: run.controlRequestID,
        steps: [{ label: run.task, agent: run.role, model: run.model, status: run.state, sessionFile: run.sessionFile,
          startedAt: run.startedAt, endedAt: run.endedAt, recentTools: run.currentTool ? [{ tool: run.currentTool }] : [] }] });
    } catch (error) { run.error = `Cannot persist child status: ${clip(error.message)}`; }
    publish();
  }
  let parentWorking = false, parentInterrupted = false, parentInputVersion = 0, userInputWaiting = false;
  let directInputWaiting = false;
  function parentInput(waiting) {
    userInputWaiting = waiting !== false; // Older hosts send no field.
    if (userInputWaiting) parentInputVersion += 1;
    else scheduleNotices();
  }
  pi.on("input", (event) => {
    if (event.streamingBehavior) { parentInputVersion += 1; directInputWaiting = true; }
  });
  pi.on("message_end", (event) => { if (event.message?.role === "user") directInputWaiting = false; });
  const pendingNotices = new Map();
  let noticeTimer, noticeFile, startingNotice, retryDelay = 250, sendFailures = 0, checkpointFailures = 0;
  // One bounded outbox per parent session, including workflow results. Never revive
  // a Project activation. A restart supplies context only, not authority to wake.
  function checkpointNotices() {
    if (!active) return;
    const entries = [...pendingNotices].filter(([id]) => !(runs.get(id) ?? workflows.get(id))?.projectScope);
    try {
      if (entries.length) atomic(noticeFile, { owner, entries });
      else fs.rmSync(noticeFile, { force: true });
    } catch { checkpointFailures++; } // Keep the in-memory outbox and the child's own status.
  }
  function forgetNotice(id) {
    if (!pendingNotices.delete(id)) return false;
    checkpointNotices(); wakeSettlements();
    return true;
  }
  function consume(batch, handled) {
    for (const [id, n] of batch) if (pendingNotices.get(id) === n) pendingNotices.delete(id);
    retryDelay = 250; checkpointNotices(); wakeSettlements(); publish(handled);
  }
  function scheduleNotices(delay = 0) {
    if (!active || noticeTimer || !pendingNotices.size) return;
    noticeTimer = setTimeout(flushIdleNotices, delay); noticeTimer.unref();
  }
  // A host queue can be withdrawn even after settle. Don't consume its wake until
  // the actual turn takes the result, or the host releases the queue fence.
  const available = () => [...pendingNotices].filter(([, n]) => !n.restored && !(userInputWaiting && n.wake));
  // The host is about to move this idle thread to another harness, which ends this process. A result that a Stop, a
  // failed turn or a queued message keeps from waking the parent goes in as context, or it would hold the move forever.
  // The host asks again until nothing is pending, so a wake on its way is left alone until its timer has judged it.
  function deliverForMove() {
    if (!(parentInterrupted || userInputWaiting) || (startingNotice && noticeTimer) || sessionContext?.isIdle?.() === false) return;
    flushIdleNotices(true);
  }
  function flushIdleNotices(moving = false) {
    if (moving) clearTimeout(noticeTimer);
    noticeTimer = undefined;
    if (!active || parentWorking || (parentInterrupted && !moving)) return;
    if (sessionContext?.isIdle?.() === false) { scheduleNotices(250); return; }
    // Pi's void sendMessage catches asynchronous preflight failures internally. Idle
    // again without a matching before_agent_start means it never started the turn.
    if (startingNotice) { startingNotice = undefined; sendFailures++; }
    const batch = moving ? [...pendingNotices] : available();
    if (!batch.length) return;
    const notices = batch.map(([, n]) => n);
    const triggerTurn = !moving && !directInputWaiting && notices.some((n) => n.wake);
    const message = noticeMessage(compose(notices));
    const deliveryID = randomUUID();
    message.details.deliveryID = deliveryID;
    try {
      if (triggerTurn && sessionContext.isIdle) startingNotice = { deliveryID, batch };
      pi.sendMessage(message, { triggerTurn, deliverAs: "followUp" });
      if (triggerTurn && sessionContext.isIdle) {
        if (startingNotice) { scheduleNotices(retryDelay); retryDelay = Math.min(5000, retryDelay * 2); }
        return;
      }
      // A non-triggering idle append is synchronous, but its failure is also swallowed.
      const manager = sessionContext.sessionManager;
      if (!triggerTurn && manager.getLeafEntry && manager.getLeafEntry()?.details?.deliveryID !== deliveryID) {
        throw Error("Report was not appended");
      }
    } catch {
      startingNotice = undefined; sendFailures++; scheduleNotices(retryDelay); retryDelay = Math.min(5000, retryDelay * 2);
      return;
    }
    delivered(batch, triggerTurn, moving);
  }
  function delivered(batch, triggerTurn, moving = false) {
    if (triggerTurn) for (const [id, notice] of batch) {
      const scope = (runs.get(id) ?? workflows.get(id))?.projectScope;
      if (scope && notice.wake) continuationScopes.add(scopeKey(scope));
    }
    consume(batch, triggerTurn || moving || userInputWaiting || directInputWaiting);
  }
  const noticeMessage = (content) => ({ customType: "shepherd-child", content,
    display: false, details: { backgroundReport: true } });
  // Everything delivered together, with the parent's instructions for the questions in it said once.
  const compose = (notices) => notices.map((n) => n.content).join("\n\n") + (notices.some((n) => n.question) ? `\n\n${PARENT_QUESTION_GUIDE}` : "");
  function notify(run, message, closedQuestion = false) {
    if (!current(run) || run.workflowId || closedScopes.has(scopeKey(run.projectScope))) return;
    const content = `Child ${run.id} (${runTitle(run)}): ${message}\nAttempt: ${run.attempt ?? "unknown"}\nUse this result to continue the task. Do not acknowledge receipt or repeat it unless it changes the user's outcome.`;
    enqueueNotice(run.id, content, closedQuestion || run.delivery !== "report");
  }
  // A child's question goes to its parent in either delivery mode, and wakes an idle one; it notifies once.
  function notifyQuestion(run) {
    if (!current(run) || run.workflowId || closedScopes.has(scopeKey(run.projectScope))) return;
    enqueueNotice(run.id, `${askLine(run)}\nDo not acknowledge receipt: act on it.`, true, true);
  }
  function enqueueNotice(id, content, wake = true, question = false) {
    pendingNotices.set(id, { content, wake, question, attempt: runs.get(id)?.attempt });
    checkpointNotices(); scheduleNotices();
  }
  pi.on("before_agent_start", (event) => {
    const sent = startingNotice;
    startingNotice = undefined;
    clearTimeout(noticeTimer); noticeTimer = undefined;
    if (sent && event?.message?.details?.deliveryID === sent.deliveryID) delivered(sent.batch, true);
    userInputWaiting = false; directInputWaiting = false;
    if (!pendingNotices.size) return;
    const batch = [...pendingNotices];
    consume(batch, true);
    return { message: noticeMessage(compose(batch.map(([, n]) => n))) };
  });
  pi.on("agent_start", () => { parentWorking = true; parentInterrupted = false; });
  pi.on("agent_settled", () => {
    parentWorking = false; continuationScopes.clear(); wakeSettlements();
    // A notice can arrive after the final actionable boundary but before settled.
    scheduleNotices();
  });
  // The actionable boundary batches unread results into one continuation, not one queued
  // follow-up turn per child. Explicit result reads remove their pending notices.
  pi.on("agent_before_settle", (event) => {
    if (event.outcome !== "completed") { parentInterrupted = true; return; }
    const batch = available();
    if (!batch.length) return;
    const notices = batch.map(([, n]) => n);
    const content = compose(notices);
    consume(batch, true);
    return { entries: [...event.entries, { type: "custom_message", ...noticeMessage(content) }],
      continue: event.continue || (!userInputWaiting && !directInputWaiting && notices.some((n) => n.wake)) };
  });
  function command(run, type, fields = {}, timeout = 10_000, resumingQuestion) {
    if (!run.proc || run.exited) return Promise.reject(new Error("Child is not running"));
    if (run.pending.size >= 20) return Promise.reject(new Error("Child command queue is full"));
    const id = randomUUID();
    return new Promise((resolve, reject) => {
      // Only the first prompt owns this turn. A steer can't take credit for a turn already in flight.
      const first = type === "prompt" && !fields.streamingBehavior && !resumingQuestion;
      const steer = type === "prompt" && !!fields.streamingBehavior && !resumingQuestion;
      if (first) { run.launchPromptID = id; }
      if (resumingQuestion) { run.resumePrompt = { command: id, question: resumingQuestion }; run.resumeRejection = undefined; }
      const unanswered = reason => {
        // Stop wins for a fresh launch. An interrupted answer still needs a possible-consumption warning
        // so its parent does not blindly send the same answer again.
        if (run.cancelled || !current(run)) {
          if (run.cancelled && current(run) && run.resumePrompt?.command === id) {
            run.uncertainty = "resumeAnswer";
            run.error = clip(`The answer may have been consumed: the helper exited or stopped before acknowledging the answer to its pending question. Inspect ${run.sessionFile} before sending it again.`, 2048);
            clearQuestion(run); save(run);
          }
          reject(Error(run.error || "Parent session ended or dispatch cancelled")); return;
        }
        if (first) {
          reason = clip(`The helper's start is uncertain: whether it began the task is unknown. It may have read or changed files. Inspect ${run.sessionFile} and the working folder before deciding what to do next.`, 2048);
          run.error = reason; run.uncertainty = "launch"; run.stalled = true;
        } else if (run.resumePrompt?.command === id) {
          reason = clip(`The answer may have been consumed: the helper exited or stopped before acknowledging the answer to its pending question. Inspect ${run.sessionFile} before sending it again.`, 2048);
          run.error = reason; run.uncertainty = "resumeAnswer"; run.stalled = true; clearQuestion(run); save(run);
        }
        reject(Error(reason));
      };
      const timer = setTimeout(() => {
        const pending = takeCommand(run, id);
        if (!pending) return;
        if (first && run.launchRejection) {
          const rejection = run.launchRejection;
          run.launchRejection = undefined;
          pending.reject(Error(rejection));
          return;
        }
        if (!run.cancelled && current(run) && run.resumeRejection?.command === id) {
          const rejection = run.resumeRejection.error;
          run.resumeRejection = undefined; run.resumePrompt = undefined;
          pending.reject(new Error(rejection));
          return;
        }
        pending.unanswered(`Child ${type} acknowledgement timed out`);
      }, timeout);
      timer.unref();
      run.pending.set(id, { resolve, reject, unanswered, timer });
      if (steer && run.launchPromptID && run.pending.has(run.launchPromptID)) run.launchSteers.set(id, "pending");
      run.proc.stdin.write(JSON.stringify({ id, type, ...fields }) + "\n", (error) => {
        if (error) {
          clearTimeout(timer); run.pending.delete(id);
          if (run.launchSteers.get(id) === "pending") {
            run.launchSteers.set(id, "rejected");
            settleAttributedLaunchEvidence(run);
          }
          reject(error);
        }
      });
    });
  }
  function sweepAttempt(attempt) {
    if (attempt && process.env.SHEPHERD_OWNED_THREAD) requestBashSweep(attempt);
  }
  const cancel = (run, reason) => stop(run, reason, { sweep: true });
  async function stop(run, reason = "Cancelled", { sweep = false, failed = false } = {}) {
    if (run.stopping) return run.stopping;
    if (!run.proc) {
      if (run.preparing) run.cancelled = true;
      return;
    }
    abortRelays(run);
    run.cancelled = true; run.failedStop = failed; run.paused = false; run.error = reason; run.state = "running";
    if (run.needsReply) { clearQuestion(run); save(run); }
    const attempt = run.attempt;
    run.stopping = (async () => {
      try { await command(run, "clear_queue", {}, 500); await command(run, "abort", {}, 1000); } catch { /* Escalate below. */ }
      if (!run.exited) {
        // Snapshot while the child engine is still ours.
        let owned = [];
        try { owned = descendantTargets(run.proc.pid); } catch (error) { run.error += `; descendant cleanup unavailable: ${clip(error.message, 200)}`; }
        for (const target of owned) { try { signalPID(target, "SIGKILL"); } catch {} }
        run.proc.kill("SIGTERM");
        await Promise.race([run.closed, new Promise((r) => setTimeout(r, 500))]);
        if (!run.exited) {
          try { for (const target of descendantTargets(run.proc.pid)) signalPID(target, "SIGKILL"); } catch {}
          run.proc.kill("SIGKILL");
        }
      }
      await run.closed;
      if (sweep) sweepAttempt(attempt);
    })();
    return run.stopping;
  }
  // Stop on a child that finished its turn to ask has no process to stop: it closes the question instead, so nothing
  // waits on an answer, and an answer the parent sends later is refused as obsolete.
  function dismissQuestion(run, { sweep = true } = {}) {
    if (run.proc || !run.needsReply) return;
    if (sweep && !run.cancelled) sweepAttempt(run.attempt);
    clearQuestion(run);
    run.state = "stopped"; run.error = "Cancelled"; run.endedAt ??= Date.now();
    save(run);
  }
  function clearQuestion(run) {
    run.needsReply = false; run.questionID = undefined; run.questionText = undefined; run.questionShort = undefined; run.questionOptions = undefined;
    run.resumeRejection = undefined;
    if (pendingNotices.get(run.id)?.question) forgetNotice(run.id);
  }
  function releaseWriter(run) {
    const dir = path.join(run.dir, "writer"), owner = path.join(dir, "owner.json");
    try {
      const lease = JSON.parse(fs.readFileSync(owner, "utf8"));
      if (lease.token !== run.token) return;
      fs.unlinkSync(owner);
    } catch (error) { if (error.code !== "ENOENT") return; }
    try { fs.rmdirSync(dir); } catch {}
  }
  // A stopped or failed helper's last answer goes with its error: a run that wrote its answer and then failed (its
  // process died, the parent stopped it) still hands that answer over. One whose first model request failed failed on
  // its model or provider, which a second start with the same model repeats.
  function noticeBody(run) {
    const uncertain = run.uncertainty != null;
    if (uncertain) return run.error;
    const body = run.error && run.output && run.output !== run.error ? `${run.error}\nIts last message before that:\n${run.output}` : run.error || run.output || "No text result";
    const idle = !uncertain && !run.promptMayHaveBeenConsumed && run.state === "failed" && run.lastStop === "error"
      && run.toolCalls === run.launchCounts?.toolCalls && (run.turns ?? 0) === (run.launchCounts?.turns ?? 0);
    return idle ? `${body}\nIt failed before doing any work, so the cause is its model or provider (sign-in, version, model id), not the task. Starting it again with the same model fails the same way: tell the user, or use another model they named.` : body;
  }
  function finish(run, code, signal) {
    if (run.exited) return;
    run.exited = true;
    abortRelays(run);
    clearTimeout(run.drainTimer);
    run.exitCode = code ?? undefined;
    const launchPending = run.launchPromptID ? run.pending.get(run.launchPromptID) : undefined;
    const interruptedResume = run.resumePrompt;
    const resumePending = interruptedResume ? run.pending.get(interruptedResume.command) : undefined;
    const resumeRejected = interruptedResume && run.resumeRejection?.command === interruptedResume.command;
    const resumeUnanswered = !!interruptedResume && !!resumePending && !resumeRejected;
    if (run.cancelled && !run.stalled && resumeUnanswered) {
      run.uncertainty = "resumeAnswer";
      run.error = clip(`The answer may have been consumed: the helper exited or stopped before acknowledging the answer to its pending question. Inspect ${run.sessionFile} before sending it again.`, 2048);
    }
    if (!run.cancelled && launchPending && !run.launchRejection) {
      run.uncertainty = "launch";
      run.error = clip(`The helper's start is uncertain: whether it began the task is unknown. ${run.engine ?? "The helper"} exited before acknowledging and may have read or changed files. Inspect ${run.sessionFile} and the working folder before deciding what to do next.`, 2048);
    } else if (!run.cancelled && resumeUnanswered) {
      run.uncertainty = "resumeAnswer";
      run.error = clip(`The answer may have been consumed: the helper exited before acknowledging the answer to its pending question. Inspect ${run.sessionFile} before sending it again.`, 2048);
    }
    if (run.cancelled && !run.stalled && !run.failedStop) run.state = "stopped";
    else if (run.stalled || !run.settled || run.error || (code !== 0 && code !== null) || signal || launchPending || resumeUnanswered || run.launchRejection) {
      run.state = "failed";
      if (!run.error) {
        if (run.launchRejection) run.error = run.launchRejection;
        else if (launchPending) run.error = clip(`The helper's start is uncertain: whether it began the task is unknown. ${run.engine ?? "The helper"} exited before acknowledging and may have read or changed files. Inspect ${run.sessionFile} and the working folder before deciding what to do next.`, 2048);
        else if (resumeUnanswered) run.error = clip(`The answer may have been consumed: the helper exited before acknowledging the answer to its pending question. Inspect ${run.sessionFile} before sending it again.`, 2048);
        else run.error = `Child exited before clean settlement (${signal ?? code})`;
      }
    } else run.state = "complete";
    for (const [id, pending] of run.pending) {
      clearTimeout(pending.timer);
      const resumeRejection = !run.cancelled && run.resumeRejection?.command === id ? run.resumeRejection.error : undefined;
      pending.reject(Error(id === run.launchPromptID && run.launchRejection && !run.cancelled ? run.launchRejection : resumeRejection || run.error || "Child exited"));
    }
    run.pending.clear();
    run.endedAt = Date.now(); run.currentTool = undefined; run.paused = false;
    if (run.lastActivity?.kind === "running") run.lastActivity = { ...run.lastActivity, kind: "tool" };
    releaseWriter(run);
    run.proc = undefined;
    run.toolArgs.clear();
    run.launchPromptID = undefined; run.launchRejection = undefined; run.resumePrompt = undefined; run.resumeRejection = undefined;
    run.launchSteers.clear(); run.launchUntaggedEvidenceCandidates = [];
    const closedQuestion = run.state === "failed" && run.needsReply;
    if (run.state !== "complete") clearQuestion(run);
    // A failure superseding a question must reach its parent even in report mode.
    // Publish terminal state only once the goal controller can see who owns the wake.
    if (!run.needsReply && !cliRuns.has(run.id)) {
      const closure = closedQuestion ? "The child failed and its question is closed. Do not answer it.\n" : "";
      notify(run, `${run.state}\n${closure}${clipAnswer(noticeBody(run), run)}\nSession: ${run.sessionFile}`, closedQuestion);
    }
    save(run); run.resolveClosed();
  }
  function takeCommand(run, id) {
    const pending = run.pending.get(id);
    if (!pending) return;
    clearTimeout(pending.timer);
    run.pending.delete(id);
    if (run.launchPromptID === id) {
      run.launchPromptID = undefined;
      run.launchSteers.clear(); run.launchUntaggedEvidenceCandidates = [];
    }
    return pending;
  }
  function settleLaunchEvidence(run, launchID) {
    if (!run.pending.has(launchID)) return;
    run.launchRejection = undefined;
    run.promptMayHaveBeenConsumed = true;
    run.launchUntaggedEvidenceCandidates = [];
    takeCommand(run, launchID)?.resolve(undefined);
  }
  function settleAttributedLaunchEvidence(run) {
    const launchID = run.launchPromptID;
    if (!launchID || !run.pending.has(launchID)) return;
    const remaining = [];
    let attributed = false;
    for (const candidates of run.launchUntaggedEvidenceCandidates) {
      const outcomes = [...candidates].map(id => run.launchSteers.get(id));
      if (outcomes.includes("accepted")) continue;
      if (outcomes.length === candidates.size && outcomes.every(outcome => outcome === "rejected")) {
        attributed = true;
        break;
      }
      remaining.push(candidates);
    }
    run.launchUntaggedEvidenceCandidates = remaining;
    if (attributed) settleLaunchEvidence(run, launchID);
  }
  function receive(run, event) {
    if (run.exited) return;
    const launch = run.launchPromptID;
    if (!run.cancelled && launch && run.pending.has(launch) && TURN_FRAMES.has(event.type)
      && (event.operationID === launch || event.operationID == null)) {
      if (event.operationID === launch) {
        settleLaunchEvidence(run, launch);
      } else {
        const acceptedSteer = [...run.launchSteers.values()].includes("accepted");
        const pendingSteers = new Set([...run.launchSteers].filter(([, outcome]) => outcome === "pending").map(([id]) => id));
        if (!acceptedSteer) {
          if (pendingSteers.size) run.launchUntaggedEvidenceCandidates.push(pendingSteers);
          else settleLaunchEvidence(run, launch);
        }
      }
    }
    const resume = run.resumePrompt;
    if (!run.cancelled && resume && run.pending.has(resume.command) && TURN_FRAMES.has(event.type)
      && (event.operationID == null || event.operationID === resume.command)) {
      run.resumePrompt = undefined;
      run.resumeRejection = undefined;
      run.promptMayHaveBeenConsumed = true;
      takeCommand(run, resume.command)?.resolve(undefined);
    }
    const cli = cliRuns.get(run.id);
    if (cli) {
      try {
        if (event.type === "message_end" && event.message?.role === "assistant") {
          const usage = event.message.usage ?? {};
          cli.output = (event.message.content ?? []).filter(p => p.type === "text").map(p => p.text).join("\n");
          cli.budget.add({ turns: 1, tokens: usage.totalTokens ?? (usage.input ?? 0) + (usage.output ?? 0) + (usage.cacheRead ?? 0) + (usage.cacheWrite ?? 0), cost: usage.cost?.total ?? 0 });
        }
        if (/^(?:message_|tool_execution_|agent_|turn_)/.test(event.type)) cli.emit(event);
      } catch (error) { void stop(run, String(error.message)); }
    }
    if (event.type === "response") {
      const inFlight = run.pending.get(event.id);
      if (event.id === run.resumePrompt?.command && event.success !== true && inFlight) {
        run.resumeRejection = { command: event.id, question: run.resumePrompt.question, error: clip(event.error ?? "failed") };
        return;
      }
      if (event.id === run.launchPromptID && event.success !== true && run.pending.has(event.id)) {
        // A negative launch acknowledgment does not prove the task was rejected before it was read.
        // Hold it until turn evidence arrives or the bounded launch wait expires.
        run.launchRejection = clip(event.error ?? "failed");
        return;
      }
      if (event.id === run.launchPromptID) {
        run.launchRejection = undefined;
        run.promptMayHaveBeenConsumed = true;
      }
      if (run.launchSteers.get(event.id) === "pending") {
        run.launchSteers.set(event.id, event.success === true ? "accepted" : "rejected");
        if (event.success === true) {
          run.launchUntaggedEvidenceCandidates = run.launchUntaggedEvidenceCandidates.filter(candidates => !candidates.has(event.id));
        } else {
          settleAttributedLaunchEvidence(run);
        }
      }
      const pending = takeCommand(run, event.id);
      if (pending) {
        if (run.resumePrompt?.command === event.id) {
          run.resumePrompt = undefined; run.resumeRejection = undefined;
          if (event.success === true) run.promptMayHaveBeenConsumed = true;
        }
        event.success ? pending.resolve(event.data) : pending.reject(new Error(clip(event.error)));
      }
    } else if (event.type === "tool_execution_start") {
      trackChildTool(run, event);
      saveSoon(run);
    } else if (event.type === "tool_execution_end") {
      run.toolCalls = (run.toolCalls ?? 0) + 1;
      const args = trackChildTool(run, event);
      const text = (event.result?.content ?? []).filter((p) => p.type === "text").map((p) => p.text).join("\n");
      const diff = event.toolName === "edit" && !event.isError ? editDiff(args) : undefined;
      if (diff) { run.added = (run.added ?? 0) + diff.added; run.removed = (run.removed ?? 0) + diff.removed; }
      if (["edit", "write"].includes(event.toolName) && !event.isError && typeof args?.path === "string" && (run.files.has(args.path) || run.files.size < 32)) {
        const entry = run.files.get(args.path) ?? { added: 0, removed: 0 };
        run.files.set(args.path, { added: entry.added + (diff?.added ?? 0), removed: entry.removed + (diff?.removed ?? 0) });
      }
      run.lastActivity ??= { kind: "tool", tool: clip(event.toolName, 80), preview: toolPreview(args, text), diff, at: Date.now() };
      if (event.toolName === "shepherd_parent_message") {
        // pi carries the record as the result's details; a harness without details (Kestrel), as its text.
        let details = event.result?.details;
        if (details === undefined) try { details = JSON.parse(text); } catch {}
        if (!event.isError && !run.cancelled && typeof details?.shepherdParentMessage === "string") {
          run.output = clipAnswer(details.shepherdParentMessage, run);
          if (details.needsReply === true) {
            run.needsReply = true;
            run.questionID = `${run.attempt}/${event.toolCallId}`;
            run.questionOptions = Array.isArray(details.options) ? details.options.filter((o) => typeof o === "string").slice(0, 6) : undefined;
            run.questionText = clip(run.output, 600);
            run.questionShort = shortReason(details.short);
            notifyQuestion(run);
          }
        }
        save(run);
      } else {
        saveSoon(run);
      }
    } else if (event.type === "message_end" && event.message?.role === "assistant") {
      const message = event.message;
      const text = (message.content ?? []).filter((p) => p.type === "text").map((p) => p.text).join("\n");
      // A request that failed or was aborted says nothing; what the helper said before it stays its last message.
      if (text || !["error", "aborted"].includes(message.stopReason)) run.output = clipAnswer(text, run);
      // A stop gave its own reason ("Child requested unsupported human interaction…"); the abort it caused is not the cause.
      if (!run.cancelled) run.error = ["error", "aborted"].includes(message.stopReason) ? clip(message.errorMessage || message.stopReason) : undefined;
      run.lastStop = message.stopReason;
      run.turns = (run.turns ?? 0) + 1;
      if (Number.isFinite(message.usage?.totalTokens)) {
        run.tokens = (run.tokens ?? 0) + message.usage.totalTokens;
        run.launchTokens = (run.launchTokens ?? 0) + Math.max(0, message.usage.totalTokens - (message.usage.cacheRead ?? 0));
      }
      // Context fill is the child's own estimate; best-effort, the card renders without it.
      command(run, "get_session_stats", {}, 2000).then((stats) => {
        if (Number.isFinite(stats?.contextUsage?.percent)) { run.contextPercent = stats.contextUsage.percent; saveSoon(run); }
      }).catch(() => {});
      save(run);
    } else if (event.type === "extension_ui_request" && event.method === "notify") {
      try { const data = JSON.parse(event.message); if (Array.isArray(data.shepherdChildTools)) run.availableTools = data.shepherdChildTools; } catch {}
      relayCancel(run, event.message);
    } else if (event.type === "extension_ui_request" && event.method === "input" && typeof event.title === "string" && event.title.startsWith(RELAY_TITLE)) {
      // A design tool a helper's profile listed, relayed through this process (see serveRelay).
      void serveRelay(run, event, { relay: cliRuns.get(run.id)?.relay ?? designRelay(), ctx: sessionContext, answer: (value) => {
        if (run.proc && !run.exited) run.proc.stdin.write(JSON.stringify({ type: "extension_ui_response", id: event.id, value }) + "\n");
      } });
    } else if (event.type === "extension_ui_request" && ["select", "confirm", "input", "editor"].includes(event.method)) {
      run.proc.stdin.write(JSON.stringify({ type: "extension_ui_response", id: event.id, cancelled: true }) + "\n");
      void stop(run, `Child requested unsupported human interaction (${event.method}): ${clip(event.title, 200)}. ${CHILD_UI_REFUSAL}`);
    } else if (event.type === "agent_settled" && !run.cancelled && !run.settled) {
      run.settled = true;
      if (run.lastStop === "length") run.error ||= "Incomplete answer: child reached its output token limit; resume to continue";
      else if (run.lastStop !== "stop") run.error ||= "Child settled without a final assistant response";
      // EOF shuts RPC down and flushes its session. Resume only after actual exit.
      run.proc.stdin.end();
      run.drainTimer = setTimeout(() => { void stop(run, "Child did not exit after settlement"); }, 3000);
      run.drainTimer.unref();
    }
  }
  // Once a process exits finish() owns the terminal state. In particular, its
  // launch rejection after Stop must not turn a cancellation into a failure.
  function recordLaunchError(run, error, signal) {
    if (run.proc || run.state === "stopped") return;
    if (run.state !== "failed") run.state = run.cancelled || signal?.aborted ? "stopped" : "failed";
    run.endedAt ??= Date.now();
    run.error = clip(error.message);
    save(run);
  }
  async function launch(run, message, signal, { images, parentTool = false, workflow } = {}) {
    const resumingQuestion = run.questionID;
    run.cancelled = false; run.preparing = true;
    signal?.throwIfAborted();
    checkScope(run.projectScope);
    if (!current(run) || runs.get(run.id) !== run || run.cancelled) throw Error("Parent session ended or dispatch cancelled");
    const inherited = await childUserExtensions(run.cwd);
    signal?.throwIfAborted(); checkScope(run.projectScope);
    if (!current(run) || runs.get(run.id) !== run || run.cancelled) throw Error("Parent session ended or dispatch cancelled");
    run.preparing = false;
    run.pending = new Map(); run.exited = false; run.cancelled = false; run.settled = false;
    run.launchPromptID = undefined; run.launchRejection = undefined; run.resumePrompt = undefined; run.resumeRejection = undefined;
    run.launchSteers = new Map(); run.launchUntaggedEvidenceCandidates = [];
    run.uncertainty = undefined; run.promptMayHaveBeenConsumed = false;
    run.paused = false;
    run.stopping = undefined; run.output = ""; run.error = undefined; run.lastStop = undefined; run.availableTools = undefined;
    run.attempt = randomUUID();
    run.exitCode = undefined; run.endedAt = undefined; run.startedAt = Date.now(); run.state = "running";
    // The get_state and catalog requests have their own deadlines. No model request exists yet.
    run.openingSession = true;
    run.stalled = false; run.failedStop = false; run.lastOutputAt = run.startedAt;
    run.toolArgs = new Map(); run.files ??= new Map(); run.launchCounts = { toolCalls: run.toolCalls ?? 0, turns: run.turns ?? 0 }; run.launchTokens = 0;
    run.closed = new Promise((resolve) => { run.resolveClosed = resolve; });
    // A design agent's helper gets a proxy for each design tool its profile listed (the parent's tool
    // allowlist already narrowed run.tools), and the parent's allowlist for what it may relay.
    const cli = cliRuns.get(run.id);
    const relayTools = cli ? [...cli.relay.tools.keys()] : run.tools.filter((name) => DESIGN_RELAYED.includes(name));
    let relay = cli?.specs ?? [];
    if (relayTools.length && !cli) {
      const registry = designRelay();
      const problem = designToolsProblem(relayTools, registry);
      if (problem) throw new Error(problem);
      relay = relaySpecs(relayTools, registry);
    }
    run.relayTools = relayTools; run.relays = new Map();
    // Relayed tools and their hooks execute in the parent. Loading their extension a second
    // time in the child would register duplicate tools and lose host-owned credentials.
    const childExtensions = cli ? inherited.filter(file => !cli.toolExtensions.has(fs.realpathSync(file))) : inherited;
    const { args, env, command: harnessCommand } = childLaunch({ run, bridge, inherited: childExtensions, relay });
    // The parent's own engine: the node it runs on and its pi's bundle, never a `pi` from PATH
    // (Shepherd's pi ships both; its launcher pins the rest, which the child inherits). A Kestrel helper runs Kestrel.
    const script = process.argv[1] && path.basename(process.argv[1]) === "cli.mjs"
      ? process.argv[1] : path.join(getPackageDir(), "dist", "bundle", "cli.js");
    if (!harnessCommand && (!/^node(\.exe)?$/i.test(path.basename(process.execPath)) || !fs.existsSync(script))) {
      throw new Error(`Native subagents run on pi's own node and bundle, and this pi has none (${process.execPath}, ${script})`);
    }
    const leaseDir = path.join(run.dir, "writer");
    try { fs.mkdirSync(leaseDir, { mode: 0o700 }); }
    catch (error) {
      if (error.code !== "EEXIST") throw error;
      const owner = leaseOwner(leaseDir);
      if (owner === "live") throw new Error("Child session already has a live writer");
      if (owner !== "gone") throw new Error(`Child has an interrupted writer lease at ${leaseDir}. Verify the old process has exited before removing that lease directory.`);
      // A crash or power loss left it: take it over.
      fs.rmSync(path.join(leaseDir, "owner.json"), { force: true });
      fs.rmdirSync(leaseDir);
      fs.mkdirSync(leaseDir, { mode: 0o700 });
    }
    run.token = randomUUID();
    try {
      if (!current(run) || runs.get(run.id) !== run || signal?.aborted) throw Error("Parent session ended or dispatch cancelled");
      atomic(path.join(leaseDir, "owner.json"), { pid: process.pid, token: run.token });
      run.proc = harnessCommand ? spawn(harnessCommand, args, { cwd: run.cwd, env, detached: false, stdio: ["pipe", "pipe", "pipe"] })
        : spawn(process.execPath, [script, ...args], { cwd: run.cwd, env, detached: false, stdio: ["pipe", "pipe", "pipe"] });
    } catch (error) { releaseWriter(run); throw error; }
    const proc = run.proc;
    // Preparation can still refuse a lease. Only supersede the prior question once we own a new process.
    forgetNotice(run.id); clearQuestion(run);
    proc.stdin.on("error", () => {});
    const receiveChunk = jsonLines((event) => receive(run, event), (error) => { void stop(run, `Invalid child protocol: ${clip(error.message)}`, { failed: true }); },
      { skip: (type) => !RECEIVED_FRAMES.has(type) });
    proc.stdout.on("data", chunk => {
      if (run.proc !== proc) return;
      run.lastOutputAt = Date.now();
      receiveChunk(chunk);
    });
    // Drain stderr so the child cannot block on a full pipe. Raw harness diagnostics may contain secrets.
    proc.stderr.on("data", () => {});
    proc.once("error", (error) => { if (run.proc === proc) { run.error = clip(error.message); finish(run, 1, null); } });
    proc.once("exit", () => {
      // Drain buffered protocol bytes before finalizing; don't wait indefinitely
      // for a command that intentionally left inherited stdio open.
      const drain = setTimeout(() => { proc.stdout.destroy(); proc.stderr.destroy(); }, 500);
      drain.unref(); proc.once("close", () => clearTimeout(drain));
    });
    proc.once("close", (code, signal) => { if (run.proc === proc) finish(run, code, signal); });
    const abort = () => { void stop(run, undefined, { sweep: workflow?.explicitCancel }); };
    signal?.addEventListener("abort", abort, { once: true });
    if (parentTool) stopWithParent.add(run);
    try {
      if (proc.pid) atomic(path.join(leaseDir, "owner.json"), { pid: proc.pid, token: run.token });
      save(run);
      const state = await command(run, "get_state", {}, 20_000);
      // An adapter opens the selected model before answering get_state. Its tool modes are enforced at launch.
      const adapter = usesAdapter(run.engine);
      const harness = { muse: "Muse Code", codex: "Codex", claude: "Claude Code", kestrel: "Kestrel" }[run.engine] ?? "Pi";
      if (adapter && state?.sessionFile !== run.sessionFile) throw Error(`${harness} did not open the helper's isolated session.`);
      const catalog = adapter ? undefined : await command(run, "get_available_models");
      const expected = run.engine && run.engine !== "pi" ? run.model.slice(run.engine.length + 1) : run.model;
      const missingTools = adapter ? [] : run.tools.filter((name) => !run.availableTools?.includes(name));
      if (missingTools.length) throw Error(`Tools unavailable in child ${harness}: ${missingTools.join(", ")}. Supply their explicit local extension providers.`);
      if (!state?.model || `${state.model.provider}/${state.model.id}` !== expected
        || (!adapter && !catalog?.models?.some((model) => `${model.provider}/${model.id}` === expected))) {
        if (adapter || run.engine === "claude") throw Error(`${harness} did not open the requested helper model ${expected}.`);
        // The parent could resolve it; the helper's own harness can't. Its catalog is what names the providers it has.
        const hint = run.engine === "pi" ? "Check the model id and enabled Pi user extensions; project or CLI-only providers require an explicit profile extension." : "Check the model and provider in Settings ▸ Kestrel.";
        throw new Error(`Model ${expected} is unavailable in isolated ${harness}. ${modelNotFound(expected, catalog?.models ?? [], { where: `the helper's ${harness}` })} ${hint} ${modelRoutes}`);
      }
      if (run.requestedThinking != null) {
        const { levels } = await command(run, "get_available_thinking_levels") ?? {};
        if (!Array.isArray(levels) || !levels.includes(run.requestedThinking) || state.thinkingLevel !== run.requestedThinking) {
          throw Error(`${harness} did not confirm support and selection of thinking ${run.requestedThinking} for ${expected}. The task was not sent.`);
        }
      }
      if (!current(run) || signal?.aborted || run.cancelled) throw new Error("Parent session ended or dispatch cancelled");
      run.lastOutputAt = Date.now();
      if (run.speed && (state.serviceTier ?? "standard") !== run.speed) throw Error("Helper did not open at the requested speed. Do not retry.");
      run.openingSession = false;
      await command(run, "prompt", { message, ...(images?.length ? { images } : {}) }, timers.promptBound, resumingQuestion);
      // The acknowledgement may have landed while a stop was already under way. A prompt that only
      // finished because its waiter settled reports the stop, like the host runtime, after it ends.
      if (!current(run) || signal?.aborted || run.cancelled) throw new Error(run.error || "Parent session ended or dispatch cancelled");
    } catch (error) {
      const hint = run.engine === "pi" ? missingProviderHint(run.model, error.message) : "";
      if (hint) error = new Error(error.message.trimEnd() + hint);
      // Cancellation takes precedence over every startup diagnosis: a negative response or a write
      // error that lands mid-stop or mid-shutdown reports that instead of its own reason.
      if (!current(run) || signal?.aborted || run.cancelled) error = new Error(run.error || "Parent session ended or dispatch cancelled");
      await stop(run, clip(error.message), { failed: !signal?.aborted && current(run) }); throw error;
    }
    finally { signal?.removeEventListener("abort", abort); stopWithParent.delete(run); }
    return brief(run);
  }
  function get(id) {
    const run = runs.get(id);
    if (!run) throw new Error(dropped.has(id) ? droppedNote(id) : "Unknown child id in this parent session");
    return run;
  }
  const droppedNote = (id) => `Child ${id} finished and was dropped from this thread to make room for newer helpers. Its full conversation is in ${dropped.get(id)}.`;
  // Past what is kept, the oldest finished helper whose result the parent has taken makes room: never one that is live,
  // asking, or still has an unread notice. Its session file and status.json stay; only the thread's list forgets it.
  const finished = (run) => ["complete", "failed", "stopped"].includes(run.state) && (!run.proc || run.exited) && !run.needsReply && !pendingNotices.has(run.id);
  const oldest = (items) => items.sort((a, b) => (a.endedAt ?? a.startedAt) - (b.endedAt ?? b.startedAt))[0];
  function dropRun(run) {
    runs.delete(run.id); cliRuns.delete(run.id); dropped.set(run.id, run.sessionFile); trimOldest(dropped, 512);
    controlWatchers.get(run.id)?.close(); controlWatchers.delete(run.id);
    clearTimeout(saveTimers.get(run.id)); saveTimers.delete(run.id);
    // The restore loop reads this marker, so a relaunch doesn't bring the helper back.
    pi.appendEntry("shepherd-child-dropped", { owner, id: run.id, sessionFile: run.sessionFile });
    publish();
  }
  const makeRoom = () => {
    while (runs.size >= KEPT_RUNS) {
      const victim = oldest([...runs.values()].filter(finished));
      if (!victim) return;
      dropRun(victim);
    }
  };
  async function send(run, message, mode = "steer") {
    checkScope(run.projectScope);
    if (!run.proc || run.exited || run.cancelled || run.settled) throw new Error("Child is not accepting messages; use shepherd_child_resume after it exits");
    const question = run.questionID;
    await command(run, "prompt", { message, streamingBehavior: mode });
    if (question && run.questionID === question) {
      clearQuestion(run); save(run);
    }
    return { id: run.id, delivery: "accepted or queued", mode };
  }
  async function controls(run) {
    if (!current(run)) return;
    // A watch event during an in-flight receipt must be rescanned, not dropped.
    if (run.controlBusy) { run.controlsPending = true; return; }
    run.controlBusy = true;
    try {
      const stopFile = path.join(run.dir, "control", "stop.json");
      if (fs.existsSync(stopFile)) {
        let requestID;
        try {
          if (fs.statSync(stopFile).size > 1024) throw new Error("Control request too large");
          const request = JSON.parse(fs.readFileSync(stopFile, "utf8"));
          if (typeof request.id === "string" && /^[\w-]{1,80}$/.test(request.id)) requestID = request.id;
          fs.unlinkSync(stopFile);
          await cancel(run); dismissQuestion(run);
          run.controlNotice = `stop accepted · ${run.state}`;
        } catch (error) { run.controlNotice = `control failed: ${clip(error.message)}`; try { fs.unlinkSync(stopFile); } catch {} }
        run.controlRequestID = requestID;
        save(run);
        return;
      }
      const inbox = path.join(run.dir, "control", "steer-requests");
      for (const name of fs.readdirSync(inbox).filter((name) => /^[\w-]+\.json$/.test(name)).slice(0, 20)) {
        const file = path.join(inbox, name);
        try {
          if (fs.statSync(file).size > MAX_TEXT + 1024) throw new Error("Control request too large");
          const request = JSON.parse(fs.readFileSync(file, "utf8"));
          fs.unlinkSync(file);
          if (typeof request.message !== "string" || !request.message.trim() || request.message.length > MAX_TEXT) throw new Error("Invalid control message");
          const receipt = await messageChild(run, request.message, "steer", sessionContext);
          run.controlNotice = `${receipt.mode === "reply" ? "reply" : "message"} accepted or queued`;
        } catch (error) { run.controlNotice = `control failed: ${clip(error.message)}`; try { fs.unlinkSync(file); } catch {} }
        // Launch can save intermediate state. Publish this ID only with its own outcome.
        run.controlRequestID = name.slice(0, -5);
        save(run);
      }
    } catch { /* The inspector may not have created an inbox yet. */ }
    finally {
      run.controlBusy = false;
      if (run.controlsPending) { run.controlsPending = false; void controls(run); }
    }
  }
  // The app's native thread cards drive children over the extension socket: Shepherd sends
  // childCommand frames, this replies childCommandResult, calling the same functions the tools use.
  // The parent model is never involved. Failures reconnect; nothing here can throw into pi.
  let control, controlRetry;
  const queueStarts = new Map();
  async function childStart(frame) {
    if (typeof frame.requestID !== "string" || !/^[0-9a-f-]{36}$/i.test(frame.requestID)
      || typeof frame.text !== "string" || Buffer.byteLength(frame.text) > 64 * 1024
      || !Array.isArray(frame.images) || frame.images.length > 4) throw Error("Invalid queued subagent request");
    let bytes = 0;
    const images = frame.images.map((image) => {
      if (typeof image?.data !== "string" || typeof image?.mimeType !== "string" || !image.mimeType.startsWith("image/")) throw Error("Invalid queued image");
      const size = Buffer.from(image.data, "base64").length;
      if (size > 2 * 1024 * 1024) throw Error("Queued image exceeds 2 MiB");
      bytes += size;
      return { type: "image", mimeType: image.mimeType, data: image.data };
    });
    if (bytes > 5 * 1024 * 1024 || (!frame.text.trim() && !images.length)) throw Error("Invalid queued message");
    // Reconnects and a lost acknowledgement must not launch the same message twice.
    const existing = [...runs.values()].find((run) => run.queueRequestID === frame.requestID && run.owner === owner);
    if (existing) {
      if (existing.starting) await existing.starting;
      else if (existing.state === "failed" || existing.state === "stopped") throw Error(existing.error || "Previous queued launch stopped; inspect its subagent before retrying.");
      return;
    }
    if (queueStarts.has(frame.requestID)) return await queueStarts.get(frame.requestID);
    const input = { text: frame.text, images, requestID: frame.requestID };
    const pending = start({ task: frame.text.slice(0, MAX_TEXT) || "Inspect the attached images.", context: "fork", delivery: "report", model: "inherit" },
      AbortSignal.timeout(45_000), sessionContext, undefined, undefined, undefined, input);
    queueStarts.set(frame.requestID, pending);
    try { await pending; } finally { queueStarts.delete(frame.requestID); }
  }
  async function childCommand(frame) {
    const run = get(String(frame.runID ?? ""));
    const text = typeof frame.text === "string" ? frame.text : "";
    if (frame.action === "cancel") { await cancel(run); dismissQuestion(run); return; }
    if (frame.action === "resume") { await resume(run, run.task, undefined, sessionContext); return; }
    if (frame.action === "pause" || frame.action === "continue") {
      if (pauseRefusal(run)) throw Error(pauseRefusal(run));
      if (!run.proc || run.exited || run.settled || run.cancelled) throw Error("Child is not running");
      await command(run, "prompt", { message: `/shepherd-child-${frame.action}`, streamingBehavior: "steer" });
      if (!run.exited && !run.settled) { run.paused = frame.action === "pause"; save(run); }
      return;
    }
    if (frame.action !== "message") throw new Error("Unsupported child command");
    if (!text.trim() || text.length > MAX_TEXT) throw new Error("Invalid child message");
    await messageChild(run, text, frame.mode === "followUp" ? "followUp" : "steer", sessionContext);
  }
  function connectControl() {
    if (!active || control) return;
    try {
      const s = net.createConnection(process.env.SHEPHERD_SOCKET);
      control = s; s.unref();
      s.on("connect", () => { try { s.write(JSON.stringify({ type: "helloChildren", agentID: process.env.SHEPHERD_AGENT_ID, projectScopes: true }) + "\n"); } catch { s.destroy(); } });
      s.on("data", jsonLines((frame) => {
        if (frame?.type === "stopManagedBash") {
          if (frame.sweepChildren === true) {
            // The host's Stop is explicit. Abort signals also carry deadlines, disconnects and interrupts.
            for (const run of stopWithParent) void cancel(run);
            for (const cli of cliRuns.values()) void cancel(cli.run, "Pi subprocess cancelled");
            for (const w of workflows.values()) if (!w.async) cancelWorkflow(w);
          }
          bash.stopAll(); return;
        }
        if (frame?.type === "parentInput") {
          if (control === s) { if (frame.moving === true) deliverForMove(); else parentInput(frame.waiting); }
          return;
        }
        if (control === s && ["childModel", "childScope", "ok", "error"].includes(frame?.type) && scopeRequests.has(frame.id)) {
          const request = scopeRequests.get(frame.id); scopeRequests.delete(frame.id); clearTimeout(request.timer);
          if (frame.type === "error") {
            const hint = String(frame.message).includes("harness:provider/id") ? "" : " " + modelRoutes;
            request.reject(Error(request.model == null ? frame.message : `Helper model ${request.model}: ${frame.message} No helper started.${hint}`));
            return;
          }
          if (request.model != null || frame.type === "childModel") {
            if (request.model == null || frame.type !== "childModel") request.reject(Error("Unexpected helper controller response."));
            else request.resolve(frame.model);
            return;
          }
          if (request.fast || frame.type === "ok") {
            if (request.fast && frame.type === "ok") request.resolve();
            else request.reject(Error("Unexpected admission reply."));
            return;
          }
          if (frame.scope) {
            const key = scopeKey(frame.scope);
            if ((frame.deadline != null && !Number.isFinite(frame.deadline)) || closedScopes.has(key)) { request.reject(Error("Project helper admission is closed or has an invalid deadline.")); return; }
            // Reuse the host's activation deadline locally too: losing the control socket must
            // not leave background helpers running beyond their authorized task's bound. A local
            // Project task has no deadline, like any thread's turn.
            if (frame.deadline != null && (!scopeTimers.has(key) || frame.deadline < scopeTimers.get(key).deadline)) {
              clearTimeout(scopeTimers.get(key)?.timer);
              const expire = () => { void projectChildren({ scope: frame.scope, action: "stop" }).catch(() => {}); };
              if (frame.deadline <= Date.now()) { expire(); request.reject(Error("Project helper activation deadline reached.")); return; }
              const timer = setTimeout(expire, Math.min(frame.deadline - Date.now(), 1800_000)); timer.unref();
              scopeTimers.set(key, { deadline: frame.deadline, timer });
            }
          }
          request.resolve(frame.scope);
          return;
        }
        if (!["childCommand", "childStart", "projectChildren"].includes(frame?.type) || !Number.isSafeInteger(frame.id)) return;
        (frame.type === "projectChildren" ? projectChildren(frame) : frame.type === "childStart" ? childStart(frame) : childCommand(frame)).then(() => undefined, (error) => clip(error.message, 500)).then((error) => {
          if (control === s) { try { s.write(JSON.stringify({ type: "childCommandResult", id: frame.id, error }) + "\n"); } catch {} }
        });
      }, () => s.destroy()));
      s.on("error", () => {});
      s.on("close", () => {
        if (control !== s) return;
        control = undefined;
        for (const request of scopeRequests.values()) { clearTimeout(request.timer); request.reject(Error("Native controller disconnected; helper admission is unknown.")); }
        scopeRequests.clear();
        if (active) { controlRetry = setTimeout(connectControl, 2000); controlRetry.unref(); }
      });
    } catch { control = undefined; }
  }
  pi.on("session_start", (_event, ctx) => {
    describeOptionalBuiltins();
    owner = ctx.sessionManager.getSessionId(); active = true; sessionContext = ctx;
    userTimestamp = ctx.sessionManager.getBranch().filter((e) => e.type === "message" && e.message?.role === "user").at(-1)?.message.timestamp;
    parentWorking = false; parentInterrupted = false; userInputWaiting = false; directInputWaiting = false; parentInputVersion += 1; pendingNotices.clear(); clearTimeout(noticeTimer); noticeTimer = undefined;
    connectControl();
    fs.mkdirSync(root, { recursive: true, mode: 0o700 });
    noticeFile = path.join(root, `.notices-${createHash("sha256").update(owner).digest("hex")}.json`);
    startingNotice = undefined; retryDelay = 250; sendFailures = 0; checkpointFailures = 0;
    dropped.clear();
    for (const entry of ctx.sessionManager.getEntries()) {
      const data = entry.data;
      if (entry.type === "custom" && entry.customType === "shepherd-child-dropped" && data?.owner === owner && typeof data.id === "string") dropped.set(data.id, data.sessionFile);
    }
    trimOldest(dropped, 512);
    for (const entry of ctx.sessionManager.getEntries()) {
      if (entry.type !== "custom" || entry.customType !== "shepherd-child" || entry.data?.owner !== owner || dropped.has(entry.data?.id)) continue;
      const data = entry.data;
      if (!/^native-[\w-]+$/.test(data.id) || typeof data.role !== "string") continue;
      const dir = path.join(root, data.id);
      try {
        const status = JSON.parse(fs.readFileSync(path.join(dir, "status.json"), "utf8"));
        let interrupted = !["complete", "failed", "stopped"].includes(status.state);
        if (interrupted) {
          try { const lease = JSON.parse(fs.readFileSync(path.join(dir, "writer", "owner.json"), "utf8")); if (alive(lease.pid)) interrupted = false; } catch {}
        }
        runs.set(data.id, { ...data, dir, sessionFile: childSessionFile(dir, data.engine), output: clip(status.output), error: status.error,
          uncertainty: status.uncertainty, promptMayHaveBeenConsumed: status.promptMayHaveBeenConsumed === true,
          needsReply: status.needsReply === true, lastStop: status.stopReason,
          turns: status.turns, toolCalls: status.toolCalls, tokens: status.tokens, contextPercent: status.contextPercent, added: status.added, removed: status.removed,
          files: new Map((Array.isArray(status.files) ? status.files : []).map((f) => typeof f === "string" ? [f, { added: 0, removed: 0 }] : [f.path, { added: f.added ?? 0, removed: f.removed ?? 0 }])), lastActivity: status.lastActivity?.kind === "running" ? { ...status.lastActivity, kind: "tool" } : status.lastActivity, questionOptions: status.questionOptions, questionText: status.questionText, questionShort: shortReason(status.questionShort), attempt: status.attempt, questionID: status.questionID, exitCode: status.exitCode,
          tools: Array.isArray(status.tools) ? data.tools.filter((name) => status.tools.includes(name)) : data.tools,
          state: ["complete", "failed", "stopped"].includes(status.state) ? status.state : "stopped", startedAt: status.startedAt ?? data.startedAt, endedAt: status.endedAt, latestTool: status.latestTool });
        const restored = runs.get(data.id);
        if (restored.state !== "complete") clearQuestion(restored);
        if (interrupted) {
          restored.endedAt ??= Date.now(); restored.error = "Interrupted with previous parent; explicit resume required";
          save(restored);
        }
      } catch { /* Missing artifacts cannot be resumed. */ }
    }
    try {
      const saved = JSON.parse(fs.readFileSync(noticeFile, "utf8"));
      if (saved.owner === owner && Array.isArray(saved.entries)) for (const [id, n] of saved.entries) {
        const run = runs.get(id);
        if (typeof n?.content !== "string" || typeof id !== "string") continue;
        if (run ? run.attempt !== n.attempt || (n.question && !run.needsReply) : !/^workflow-[\w-]+$/.test(id)) continue;
        pendingNotices.set(id, { ...n, restored: true, wake: false });
      }
    } catch { /* No unread notices in an older or clean session. */ }
    publish();
    if (nativeChildren) registerCommands();
  });
  pi.on("session_shutdown", async () => {
    cancelCli?.();
    bash.stopAll();
    active = false; pendingNotices.clear(); parentWorking = false; continuationScopes.clear(); wakeSettlements(); clearTimeout(noticeTimer); noticeTimer = undefined; syncTick(); clearTimeout(controlRetry);
    const socket = control; control = undefined; socket?.destroy();
    for (const request of scopeRequests.values()) { clearTimeout(request.timer); request.reject(Error("Parent session ended.")); }
    scopeRequests.clear();
    for (const { timer } of scopeTimers.values()) clearTimeout(timer);
    scopeTimers.clear();
    for (const workflow of workflows.values()) workflow.controller.abort();
    await Promise.all([...workflows.values()].map((w) => w.done));
    await Promise.all([...runs.values()].map((run) => stop(run, "Parent session ended")));
  });

  // What the model sees: agent picks the profile and name labels the helper. `role` (an old alias of agent) is
  // still accepted, so startSchema, which checks every call, has it and the tool's own schema does not.
  const startFields = { task: textSchema,
    delivery: Type.Optional(StringEnum(["report", "continue"], { description: "report stores the result without starting a parent turn; continue resumes the parent to finish dependent work (default). Blocking questions may notify in either mode." })),
    agent: Type.Optional(Type.String({ minLength: 1, maxLength: 80, description: "Profile: scout, reviewer, planner, worker (default), or one from shepherd_child_agents. Labels go in name." })),
    name: Type.Optional(Type.String({ minLength: 1, maxLength: 80, description: "Label, e.g. card-network-rules." })), context: Type.Optional(StringEnum(["fresh", "fork"])),
    cwd: Type.Optional(Type.String({ maxLength: 4096 })), model: Type.Optional(Type.String({ maxLength: 256, description: modelRoutes })),
    speed: Type.Optional(StringEnum(["standard", "fast"], { description: "Fast costs more; listed Codex only, requires host approval. Never retry a refusal." })),
    thinking: Type.Optional(StringEnum(thinkingLevels)) };
  const startParameters = Type.Object(startFields);
  const startSchema = Type.Object({ ...startFields, role: Type.Optional(idSchema) }, { additionalProperties: false });
  function checked(schema, params) { return validateToolArguments({ name: "shepherd", parameters: schema }, { id: "check", name: "shepherd", arguments: params }); }
  function resolveModel(profile, ctx, explicit) {
    const requestedModel = explicit ?? profile.model ?? defaults.model ?? "inherit";
    if (requestedModel.startsWith("claude:")) {
      const named = requestedModel.replace(THINKING_SUFFIX, "");
      claudeSetup(named, process.env);
      return { engine: "claude", model: { provider: "anthropic", id: named.slice(CLAUDE_PREFIX.length) }, thinkingLevel: THINKING_SUFFIX.exec(requestedModel)?.[1] };
    }
    if (requestedModel.startsWith("antigravity:")) throw Error(`Helpers can't run on Antigravity yet. Antigravity is thread-only. Use agent_spawn only for authorized separate visible work, not as a fallback. ${modelRoutes}`);
    if (requestedModel.startsWith(MUSE_PREFIX)) {
      const named = requestedModel.replace(THINKING_SUFFIX, "");
      museSetup(named, process.env);
      return { engine: "muse", model: { provider: "meta", id: named.slice("muse:meta/".length) }, thinkingLevel: THINKING_SUFFIX.exec(requestedModel)?.[1] };
    }
    if (requestedModel.startsWith(CODEX_PREFIX)) {
      const named = requestedModel.replace(THINKING_SUFFIX, "");
      codexSetup(named, process.env);
      return { engine: "codex", model: { provider: "openai", id: named.slice("codex:openai/".length) }, thinkingLevel: THINKING_SUFFIX.exec(requestedModel)?.[1] };
    }
    // A Kestrel model runs the helper on Kestrel, which checks it can (KestrelLaunch.model) as it starts.
    if (requestedModel.startsWith(KESTREL_PREFIX)) {
      const named = requestedModel.slice(KESTREL_PREFIX.length).replace(THINKING_SUFFIX, "");
      try { kestrelModel(named); }
      catch (error) {
        const origin = explicit ? "The model argument" : profile.model ? `Agent profile ${profile.name}` : "Shepherd's native-subagent model default";
        throw Error(`${origin} names ${requestedModel}, but ${error.message}`);
      }
      const slash = named.indexOf("/");
      return { engine: "kestrel", model: { provider: named.slice(0, slash), id: named.slice(slash + 1) }, thinkingLevel: THINKING_SUFFIX.exec(requestedModel)?.[1] };
    }
    // As in AgentEngine.parse, both pi:provider/id and legacy provider/id name Pi. Its CLI wants the latter.
    const piModel = requestedModel.replace(/^pi:/, "");
    if (!requestedModel.startsWith("pi:") && /^[^/:]+:/.test(piModel.replace(THINKING_SUFFIX, ""))) throw Error(`Unknown helper harness: ${piModel.split(":")[0]}. ${modelRoutes}`);
    const resolved = requestedModel === "inherit" ? { model: ctx.model } : resolveCliModel({ cliModel: piModel,
      modelRuntime: { getModels: () => ctx.modelRegistry.getAll(), hasConfiguredAuth: (provider) => ctx.modelRegistry.getAll().some((m) => m.provider === provider && ctx.modelRegistry.hasConfiguredAuth?.(m)) } });
    if (requestedModel === "inherit" && !resolved.model) throw Error(`No model is selected in this thread, so the helper has none to inherit. ${modelRoutes}`);
    // Pi takes an id a known provider doesn't list as a custom model (and says so in `warning`), but a
    // helper's catalog never holds it, so it would fail after launching: refuse it here, once, saying who
    // named the model and what is loaded instead.
    const listed = resolved.model && ctx.modelRegistry.getAll().some((m) => m.provider === resolved.model.provider && m.id === resolved.model.id);
    if (requestedModel !== "inherit" && (resolved.error || !resolved.model || !listed)) {
      const origin = explicit ? "The model argument" : profile.model ? `Agent profile ${profile.name}` : "Shepherd's native-subagent model default";
      throw Error(`Model ${requestedModel.replace(THINKING_SUFFIX, "")} isn't loaded. ${modelNotFound(requestedModel, ctx.modelRegistry.getAll(), { origin })} ${modelRoutes}`);
    }
    return resolved;
  }
  async function start(params, signal, ctx, workflowId, toolCallID, stepIndex, queueInput, cli) {
      const projectScope = workflowId ? workflows.get(workflowId)?.projectScope : projectWorker ? await authorizeScope() : undefined;
      checkScope(projectScope);
      const stray = Object.keys(params ?? {}).filter((key) => !(key in startSchema.properties));
      if (stray.length) throw Error(`Unknown parameter${stray.length > 1 ? "s" : ""} ${stray.map((key) => `"${key}"`).join(", ")} for shepherd_child_start. Its parameters are ${Object.keys(startFields).join(", ")}; name labels the helper and agent picks its profile.`);
      if (Object.hasOwn(params, "speed") && !["standard", "fast"].includes(params.speed)) throw Error("speed must be standard or fast.");
      params = checked(startSchema, params);
      const speed = Object.hasOwn(params, "speed") ? params.speed : undefined;
      if (!active) throw new Error("No active parent session");
      if (!supported) throw new Error("Shepherd native children require Pi 0.85.1 or newer");
      signal?.throwIfAborted();
      const asked = path.resolve(ctx.cwd, params.cwd ?? ".");
      let cwd;
      try { cwd = fs.realpathSync(asked); } catch { throw new Error(`cwd ${asked} doesn't exist. Pass cwd as an existing directory, or omit it to use this thread's.`); }
      if (!fs.statSync(cwd).isDirectory()) throw new Error(`cwd ${asked} is a file, not a directory. Pass its folder as cwd, or omit cwd.`);
      const startingOwner = owner;
      signal?.throwIfAborted();
      if (!active || owner !== startingOwner) throw Error("Parent session ended or dispatch cancelled");
      const targetContext = childTargetContext(ctx, cwd);
      const catalog = discoverChildAgents(targetContext, defaults.scope);
      const find = (wanted) => {
        const exact = catalog.agents.filter((a) => a.name === wanted);
        return exact.length ? exact : catalog.agents.filter((a) => a.aliases?.includes(wanted));
      };
      // agent picks the profile and name labels it; role is an old alias of agent. A call that passes
      // both with one a profile and the other not is a profile and its label, so it runs as that.
      let wanted = params.agent ?? params.role ?? "worker", label = params.name?.trim() || undefined, startNote;
      if (params.agent && params.role && params.agent !== params.role) {
        const [byAgent, byRole] = [find(params.agent), find(params.role)];
        if (label || byAgent.length + byRole.length !== 1) {
          throw Error(`agent "${params.agent}" and role "${params.role}" disagree. Pass only agent, set to the profile to run (role is an alias of agent), and put a label in name.`);
        }
        [wanted, label] = byAgent.length ? [params.agent, params.role] : [params.role, params.agent];
      }
      let matches = find(wanted);
      // A profile that doesn't exist and isn't a near miss of one is a label: run a worker under it, and say so.
      // A near miss is refused below: a typo of "reviewer" must not run as a worker, which can write.
      const fallback = find("worker");
      if (!cli && !matches.length && !label && !closeAgents(wanted, catalog.agents).length && fallback.length === 1) {
        label = wanted; wanted = "worker"; matches = fallback;
        startNote = `No agent profile "${label}"; started a worker named ${label}. agent picks a profile (shepherd_child_agents lists them); name is the label.`;
      }
      if (!cli && matches.length !== 1) throw Error(unknownAgentMessage(wanted, catalog.agents, matches));
      const profile = cli ? cli.profile : matches[0], role = profile.name;
      if (profile.error) throw Error(`Agent profile ${role} can't run. Its file is invalid: ${profile.error}. Fix ${profile.filePath ?? "it"}, or pass another agent.`);
      if (profile.disabled) throw Error(`Agent profile ${role} is disabled. Remove disabled: true from ${profile.filePath ?? "its file"}, or pass another agent.`);
      if (profile.tools === "inherit") throw Error(`Agent profile ${role} has tools: inherit, which native helpers can't use. Remove that line from ${profile.filePath ?? "its file"}, or list tools and explicit extension files.`);
      const requestedTools = profile.tools ?? defaultChildTools(cwd);
      // A design agent's helpers get its design tools through their parent (see serveRelay); a profile's
      // `extensions` can't supply them (shepherd-design.ts is inert without the design agent's environment).
      const designNames = requestedTools.filter((name) => DESIGN_TOOLS.includes(name));
      const designProblem = designNames.length ? designToolsProblem(designNames, designRelay()) : undefined;
      if (designProblem) throw Error(`Agent profile ${role} lists design tools it can't use here. ${designProblem}`);
      if (requestedTools.some((name) => /^(shepherd_child_|shepherd_workflow|subagent$)/.test(name))) throw Error(`Agent profile ${role} lists delegation tools, and helpers can't delegate. Remove shepherd_child_*, shepherd_workflow and subagent from tools: in ${profile.filePath ?? "its file"}.`);
      const unknownTools = requestedTools.filter((name) => !ROLES.worker.tools.includes(name) && name !== "shepherd_parent_message" && !DESIGN_TOOLS.includes(name));
      if (unknownTools.length && !cli && !profile.extensions?.length) throw Error(`Agent profile ${role} lists tools no helper can load: ${unknownTools.join(", ")}. Remove them from tools: in ${profile.filePath ?? "its file"}, or add extensions: files that provide them.`);
      // CLI subprocesses are explicitly Pi, not new helper routing decisions.
      const resolved = cli ? resolveModel(profile, ctx, params.model) : await resolveStart(profile, ctx, params, signal);
      checkScope(projectScope); signal?.throwIfAborted();
      const engine = resolved.engine ?? "pi";
      const model = `${engine === "pi" ? "" : engine + ":"}${resolved.model.provider}/${resolved.model.id}`;
      if (engine === "kestrel" && profile.extensions?.length) throw Error(`Agent profile ${role} loads pi extensions (${profile.extensions.join(", ")}), which a helper on Kestrel can't run. Pass a Pi model, or remove extensions: from ${profile.filePath ?? "its file"}.`);
      if (!bridge) throw new Error("Shepherd child extension path is missing");
      if (engine === "claude" && profile.extensions?.length) throw Error("Claude Code helpers cannot load Pi extensions. Choose a Pi model or a different profile.");
      const skills = await childSkills(profile, targetContext);
      if (speed === "fast") await authorizeFast(engine, model, cwd, queueInput?.text ?? params.task, signal);
      signal?.throwIfAborted();
      if (!active || owner !== startingOwner) throw Error("Parent session ended or dispatch cancelled");
      makeRoom();
      const id = `native-${randomUUID()}`, dir = path.join(root, id);
      fs.mkdirSync(path.join(dir, "control", "steer-requests"), { recursive: true, mode: 0o700 });
      const thinking = params.thinking ?? resolved.thinkingLevel ?? profile.thinking ?? defaults.thinking ?? ctx.thinkingLevel ?? "off";
      // Claude has no minimal effort: verification targets what the launch actually passes (--thinking), like run.thinking.
      const wantThinking = engine === "claude" ? claudeThinking(requestedThinking(params)) : requestedThinking(params);
      const run = { id, dir, owner, projectScope, role, name: label, model, engine, cwd, requestedThinking: cli ? undefined : wantThinking, speed, thinking: engine === "claude" ? claudeThinking(thinking) : thinking, task: params.task,
        context: params.context ?? profile.context ?? defaults.context, delivery: params.delivery ?? "continue",
        profileSource: profile.source, systemPromptMode: profile.systemPromptMode, inheritProjectContext: profile.inheritProjectContext,
        extensions: profile.extensions ?? [], skills, workflowId,
        tools: requestedTools.filter((name) => cli ? ctx.tools.some(tool => tool.name === name) : parentAllows(name, parentReach())),
        ...(cli ? { cliCommand: params.task, localToolExtensions: requestedTools.filter(name => ["codemode", "tool_search"].includes(name)).map(name => name === "tool_search" ? "tool-search" : name) } : {}), state: "queued", startedAt: Date.now(), sessionFile: childSessionFile(dir, engine), output: "",
        queueRequestID: queueInput?.requestID,
        toolCallID: typeof toolCallID === "string" ? toolCallID : undefined, stepIndex, turns: 0, toolCalls: 0, tokens: 0, added: 0, removed: 0, files: new Map(),
        launchSteers: new Map(), launchUntaggedEvidenceCandidates: [] };
      runs.set(id, run);
      if (cli) { cliRuns.set(id, cli); cli.run = run; }
      try {
        if (run.context === "fork" && engine !== "pi") {
          // Each adapter starts from the parent's messages in its own handoff format.
          const { messages, omittedInFlight } = forkMessages(ctx.sessionManager);
          const jsonSeed = usesAdapter(engine) || engine === "claude";
          run.seed = path.join(dir, jsonSeed ? "fork.json" : "fork.jsonl"); run.omittedInFlight = omittedInFlight;
          fs.writeFileSync(run.seed, jsonSeed ? JSON.stringify({ messages }) : messages.map((m) => JSON.stringify(m)).join("\n") + (messages.length ? "\n" : ""), { mode: 0o600 });
        } else if (run.context === "fork") Object.assign(run, forkSession(ctx.sessionManager, cwd, run.sessionFile));
        else if (engine === "pi") {
          const sm = SessionManager.inMemory(cwd);
          fs.writeFileSync(run.sessionFile, JSON.stringify(sm.getHeader()) + "\n", { mode: 0o600 });
        }
        fs.writeFileSync(path.join(dir, "prompt.md"), `You are a Shepherd child, not the parent. ${profile.prompt}\nWork only on the delegated task. No nested helpers, workflows, schedules, or worktree management. Routine progress stays in your child record; do not send a separate completion message, your final answer is delivered automatically.\n${CHILD_PACE_RULE}${!usesAdapter(engine) && engine !== "claude" && run.tools.includes("bash") && !run.cliCommand ? ` ${CHILD_WAIT_RULE}` : ""}\n${usesAdapter(engine) ? "Never ask the user. If blocked, explain what you need in your final answer to your parent." : CHILD_ASK_RULE}\n`, { mode: 0o600 });
        const { dir: _dir, output: _output, files: _files, ...descriptor } = run;
        pi.appendEntry("shepherd-child", descriptor);
        run.starting = launch(run, cli?.prompt ?? queueInput?.text ?? params.task, signal, {
          images: queueInput?.images, parentTool: !cli && !queueInput && !workflowId && !!signal, workflow: workflows.get(workflowId),
        });
        const receipt = await run.starting;
        return startNote ? { ...receipt, note: startNote } : receipt;
      } catch (error) { recordLaunchError(run, error, signal); throw error; }
  }
  const describeOptionalBuiltins = registerDescribedBuiltins(pi);
  cancelCli = registerCliBash(pi, { bridge, bashOperations: () => bash,
    async dispatch(request, ctx, signal, budget, emit, toolCallID) {
      const prompt = await expandCliPrompt(request.prompt, ctx);
      const model = request.provider ? `${request.provider}/${request.model ?? ctx.model.id}` : request.model;
      const resolved = resolveModel({}, ctx, model ?? "inherit");
      if (resolved.model.provider !== ctx.model.provider && !await ctx.ui.confirm("Allow Pi subprocess provider change?", `This step will send project data to ${resolved.model.provider} using ${resolved.model.id}.`, { signal })) throw Error("Pi subprocess provider change declined");
      const requested = request.tools?.split(",").map(name => name.trim());
      const names = ctx.tools.map(tool => tool.name).filter(name => cliRelayAllowed(name) || ["codemode", "tool_search"].includes(name));
      if (requested?.some(name => !names.includes(name))) throw Error("Pi subprocess requested tools outside the parent allowlist");
      const allowed = requested ? names.filter(name => requested.includes(name)) : names;
      const relayed = allowed.filter(name => cliRelayAllowed(name));
      const metadata = new Map(pi.getAllTools().map(tool => [tool.name, tool]));
      const tools = new Map(relayed.map(name => [name, { parameters: metadata.get(name)?.parameters,
        async execute(_id, args, callSignal) {
          if (name === "bash") args = { ...args, command: `unset SHEPHERD_SOCKET SHEPHERD_AGENT_ID SHEPHERD_DESIGN_ID\n${args.command}` };
          const result = await withoutCliDispatch(() => ctx.executeTool(name, args, { signal: AbortSignal.any([signal, callSignal]) }));
          return { ...result.result, isError: result.isError };
        } }]));
      const toolExtensions = new Set(relayed.map(name => metadata.get(name)?.sourceInfo?.path)
        .filter(file => file && fs.existsSync(file)).map(file => fs.realpathSync(file)));
      const cli = { prompt, budget, emit, output: "", toolExtensions, relay: { cli: true, tools },
        specs: relayed.map(name => ({ ...metadata.get(name), name })),
        profile: { name: "Pi subprocess", prompt: "Execute the delegated command. Stop and ask your parent when approval or clarification is required.",
          tools: allowed, context: "fresh", inheritSkills: true, inheritProjectContext: true } };
      const abort = () => { if (cli.run) void stop(cli.run, String(signal.reason?.message ?? "Pi subprocess cancelled")); };
      signal.addEventListener("abort", abort, { once: true });
      try {
        await start({ task: request.prompt, model: `${resolved.model.provider}/${resolved.model.id}`, thinking: request.thinking,
          delivery: "report" }, signal, ctx, undefined, toolCallID, undefined, undefined, cli);
        const run = cli.run;
        await run.closed;
        signal.throwIfAborted();
        if (run.state !== "complete") throw Error(run.error || "Pi subprocess child failed");
        if (run.needsReply) throw Error(`Pi subprocess needs your answer before continuing: ${run.questionText}`);
        return cli.output;
      } finally {
        signal.removeEventListener("abort", abort);
        if (cli.run) {
          if (!cli.run.exited) await stop(cli.run, "Pi subprocess dispatch ended");
          cliRuns.delete(cli.run.id);
        }
      }
    },
  });
  if (!nativeChildren) return;
  // Deferred tools (docs/context-budget.md): the profile list, cancel and the scripted workflow are rare follow-ups to
  // shepherd_child_start, so with SHEPHERD_DEFER_TOOLS=1 pi sends none of them until the model loads one with tool_search.
  // start, result, message and resume (how a child's question is answered) stay direct.
  const DEFER = process.env.SHEPHERD_DEFER_TOOLS === "1";
  const MORE_CHILDREN = {
    name: "shepherd_children",
    description: "more native helper tools: the agent profiles, cancelling a helper, a scripted workflow of helpers",
    instructions: "Native helper (subagent) extras in Shepherd: list the agent profiles (shepherd_child_agents), cancel a running helper " +
      "(shepherd_child_cancel), or run a scripted workflow of several helpers (shepherd_workflow).",
  };
  const later = DEFER ? { exposure: "deferred" as const, namespace: MORE_CHILDREN } : {};
  pi.registerTool({ name: "shepherd_child_agents", label: "child agents", ...later, description: "List effective agent profiles, sources and unsupported-field diagnostics. Reads only Shepherd's pi/agents folder. Invalid files stay visible as diagnostics and cannot run.",
    parameters: Type.Object({}), async execute(_id, _p, _s, _u, ctx) { return result({ defaults, ...discoverChildAgents(ctx, defaults.scope) }); } });
  pi.registerTool({ name: "shepherd_child_start", label: "start child", parameters: startParameters,
    description: "Start an owned background helper on Pi, Codex, Claude Code, Kestrel or Muse Code in this thread, not a separate visible agent_spawn thread. Never substitute another harness or model. Explicit call overrides profile, then Shepherd defaults, then parent model/thinking. Fresh or fork context; tools intersect the parent allowlist. Cwd is not a sandbox. Progress stays in the child record. A child never reaches the user: when it is blocked it asks you (needsReply, in a notice and result with a questionID): answer it yourself if you can with shepherd_child_resume and that questionID, else ask the user in your own reply and pass their answer down. Result reads consume pending notices. For dependent work use delivery:continue and end your turn; completion resumes you. Do not poll child_result. No nested delegation or automatic worktrees.",
    async execute(id, p, signal, _update, ctx) { return result(await start(p, signal, ctx, undefined, id)); } });
  // The parent's answer to a child's question, from either tool with the questionID. A child that asked is told to finish
  // its turn, and its process ends when that turn settles, so an answer sent into the turn is lost with it. The answer
  // therefore waits for the child to finish (a prompt parent answers while the child still writes "I asked my parent")
  // and resumes it. A steer acknowledgement isn't proof the child consumed the answer.
  const ANSWER_WAIT_MS = timers.answerWaitMs ?? 20_000;
  async function answerChild(run, message, signal, ctx) {
    const question = run.questionID;
    const validate = () => {
      signal?.throwIfAborted();
      if (!current(run) || run.cancelled || !run.needsReply || !question || run.questionID !== question) throw Error("Child question changed; read its current result before answering");
    };
    validate();
    if (run.answering === question) throw Error("Child question already being answered");
    run.answering = question;
    try {
      // Settlement is not exit: a failed exit or a stop while draining invalidates
      // the question just as surely as a replacement question or another answer.
      if (run.proc && !run.exited) {
        await new Promise((resolve) => {
          const done = () => { clearTimeout(timer); signal?.removeEventListener("abort", done); resolve(); };
          const timer = setTimeout(done, ANSWER_WAIT_MS); timer.unref?.();
          run.closed.then(done); signal?.addEventListener("abort", done, { once: true });
        });
        validate();
      }
      if (run.proc && !run.exited) throw Error("Child has not settled yet. No answer was sent; retry with the same questionID after it settles.");
      const stopped = (!run.engine || run.engine === "pi") && run.tools.includes("bash");
      return await resume(run, stopped ? `${message}\n\n${ASKED_JOBS_NOTE}` : message, signal, ctx, validate);
    } finally { if (run.answering === question) run.answering = undefined; }
  }
  pi.registerTool({ name: "shepherd_child_message", label: "message child", description: "Message a child. Acceptance is not completion. A running child takes it as steer (after current tools) or followUp (after its turn); a finished one is resumed with it. To answer a child's question (needsReply), pass its questionID: it waits for the child to finish the turn it asked in, then resumes it with the answer.",
    parameters: Type.Object({ id: idSchema, message: textSchema, mode: Type.Optional(StringEnum(["steer", "followUp"])),
      questionID: Type.Optional(Type.String({ description: "Question identity returned by child_result or its notice. Rejects an answer to an obsolete question or attempt." })) }),
    async execute(_id, p, signal, _update, ctx) {
      const run = get(p.id);
      if (p.questionID && (!run.needsReply || p.questionID !== run.questionID)) throw Error("Child question changed; read its current result before answering");
      if (p.questionID) return result(await answerChild(run, p.message, signal, ctx));
      // A child whose turn has ended takes no messages. Parents kept steering children that had just finished and failed on
      // it, so the message continues the session, as shepherd_child_resume would.
      if (!run.proc || run.exited || run.cancelled || run.settled) return result({ ...await resume(run, p.message, signal, ctx), delivery: "resumed" });
      return result(await send(run, p.message, p.mode));
    } });
  pi.registerTool({ name: "shepherd_child_result", label: "child results", description: "Read one child result or list this parent's retained children. Output is capped at 16 KiB per result and may be truncated; full conversation is in sessionFile. No live work survives parent shutdown.",
    parameters: Type.Object({ id: Type.Optional(idSchema) }),
    async execute(_id, p) {
      if (p.id && runs.has(p.id) && forgetNotice(p.id)) publish(true);
      if (p.id && dropped.has(p.id) && !runs.has(p.id)) return result({ id: p.id, dropped: true, sessionFile: dropped.get(p.id), note: droppedNote(p.id) });
      // The list names the children that wait on an answer, so a question is never lost with its notice.
      return result(p.id ? forParent(get(p.id)) : [...runs.values()].map((r) => ({ id: r.id, name: r.name, role: r.role, state: r.state, task: clip(r.task, 160),
        ...(r.needsReply ? { needsReply: true, questionID: r.questionID, question: r.questionText } : {}) })));
    } });
  pi.registerTool({ name: "shepherd_child_cancel", label: "cancel child", ...later, description: "Clear queued work, abort, and terminate an owned child. Returns only after its process exits. Session history remains available for explicit continuation.",
    parameters: Type.Object({ id: idSchema }), async execute(_id, p) { const run = get(p.id); await cancel(run); dismissQuestion(run); forgetNotice(run.id); publish(true); return result(brief(run)); } });
  pi.registerTool({ name: "shepherd_child_resume", label: "continue child", description: "Continue a completed, failed, or stopped child session with a new task or answer. This is how you answer a child's question (needsReply): pass its questionID. Keeps its role, model, cwd, and history. Rejects concurrent writers and missing transcripts. Does not replay interrupted work automatically.",
    parameters: Type.Object({ id: idSchema, message: textSchema, questionID: Type.Optional(Type.String({ description: "Question identity returned by child_result or its notice; refuses stale answers." })) }), async execute(_id, p, signal, _update, ctx) {
      const run = get(p.id);
      if (p.questionID && (!run.needsReply || p.questionID !== run.questionID)) throw Error("Child question changed; read its current result before answering");
      return result(p.questionID ? await answerChild(run, p.message, signal, ctx) : await resume(run, p.message, signal, ctx));
    } });
  // What the parent can call: its active tools and, with codemode active, the deferred ones its scripts call without loading
  // (where tool_search loaded them before, so a helper could be handed them then too).
  const parentReach = () => {
    const active = pi.getActiveTools();
    return active.includes("codemode") ? [...active, ...pi.getAllTools().filter((tool) => tool.exposure === "deferred").map((tool) => tool.name)] : active;
  };
  async function resume(run, message, signal, ctx, validateAnswer) {
    if (run.cliCommand) throw Error("Pi subprocess authority ended with its calling Bash command. Run the command again after answering the question.");
    const projectScope = projectWorker ? await authorizeScope() : undefined;
    if (!active) throw Error("No active parent session");
    if (run.workflowId && workflows.has(run.workflowId) && !workflows.get(run.workflowId).cleaned) throw Error("Child is still owned by an active workflow");
    if (run.settled && run.proc) await run.closed;
    if (run.speed === "fast") await authorizeFast(run.engine, run.model, run.cwd, message, signal);
    validateAnswer?.();
    if (run.proc || ["running", "queued"].includes(run.state)) throw new Error("Child already active");
    signal?.throwIfAborted();
    if (!fs.existsSync(run.sessionFile)) throw new Error("Child transcript is missing");
    if (run.engine === "muse") {
      if (!fs.existsSync(path.join(run.dir, "sessions/session.msp.json"))) throw Error("The Muse Code helper's session binding is missing. Start a new helper.");
      delete run.seed; // Fork history was imported on the first launch.
    }
    if (run.engine === "codex") {
      if (!fs.existsSync(path.join(run.dir, "sessions/session.codex.json"))) throw Error("The Codex helper's session binding is missing. Start a new helper.");
      delete run.seed;
    }
    checkScope(projectScope);
    run.projectScope = projectScope;
    run.workflowId = undefined;
    run.tools = run.tools.filter((name) => parentAllows(name, parentReach()));
    run.state = "queued";
    // The last launch's counts must not stop this one while it is still being prepared.
    run.launchCounts = { toolCalls: run.toolCalls ?? 0, turns: run.turns ?? 0 }; run.launchTokens = 0;
    try { run.starting = launch(run, message, signal, { parentTool: !!signal }); return await run.starting; }
    catch (error) { recordLaunchError(run, error, signal); throw error; }
  }
  // Every caller is the user (the app's cards and inspector),
  // never the parent's tools. Recorded beside the session before it is sent, so Shepherd's
  // inspector captions only the parent's messages "from parent".
  async function messageChild(run, message, mode, ctx) {
    try { fs.appendFileSync(path.join(run.dir, "user-messages.jsonl"), JSON.stringify({ text: message, at: Date.now() }) + "\n", { mode: 0o600 }); }
    catch { /* Without the record the message reads as the parent's. */ }
    if (run.settled || !run.proc || run.exited) {
      await resume(run, message, undefined, ctx);
      return { id: run.id, delivery: "accepted or queued", mode: "reply" };
    }
    return send(run, message, mode);
  }
  const workflowSchema = Type.Object({ delivery: Type.Optional(StringEnum(["report", "continue"])), action: Type.Optional(StringEnum(["start", "status", "cancel", "wait"])), id: Type.Optional(idSchema),
    workflowScript: Type.Optional(Type.String({ minLength: 1, maxLength: 32768 })), task: Type.Optional(textSchema),
    async: Type.Optional(Type.Boolean()), timeoutSeconds: Type.Optional(Type.Number({ minimum: 0.1, maximum: 1800 })) }, { additionalProperties: false });
  // The children of a workflow that ended their turn on a question to its parent, which answers them after the workflow.
  const workflowAsks = (w) => [...w.keys.values()].filter((run) => run.workflowId === w.id && run.needsReply && run.questionID);
  const workflowSummary = (w) => {
    const asking = workflowAsks(w);
    return { id: w.id, state: w.state, output: w.output, error: w.error,
      children: [...w.keys].map(([key, run]) => ({ key, id: run.id, state: run.state,
        ...(asking.includes(run) ? { needsReply: true, questionID: run.questionID, question: run.questionText } : {}) })),
      ...(asking.length ? { parentAction: `${asking.length === 1 ? "A child" : `${asking.length} children`} of this workflow asked you a question and wait on you, never on the user. Answer each yourself if you can with shepherd_child_resume {id, message, questionID}; ask the USER yourself, in one message, only what you cannot answer, and pass their answer down the same way.` } : {}) };
  };
  pi.registerTool({ name: "shepherd_workflow", label: "workflow", parameters: workflowSchema, ...later,
    description: "Start a background JavaScript statement body with runs.run(key,{agent,name,task,speed,...}), runs.all([{key,agent,name,task,speed,...}]), runs.steer(key,message,{mode}), runs.status(key), runs.cancel(key). Await or return calls. Use ordinary sequencing/branching; no imports, process or filesystem API. This is restricted execution, NOT an OS sandbox. Children retain their normal tools. Default 30-minute deadline" + ". delivery:report records completion without waking the parent; continue resumes dependent work. A child that is blocked asks you instead of finishing: its runs.run result then has needsReply:true, questionID and question (its output is not a result); once the workflow ends, answer it yourself with shepherd_child_resume {id, message, questionID} or ask the user and pass their answer down. A question wakes you in either delivery. async:false waits; new user input interrupts action:wait without stopping children. status/wait/cancel target this parent's workflow id. No automatic retries, worktrees or scheduling.",
    async execute(id, params, signal, _update, ctx) { return runWorkflow(params, signal, ctx, undefined, id); } });
  function cancelWorkflow(w) {
    if (w.state !== "running" || w.controller.signal.aborted) return;
    w.explicitCancel = true;
    w.controller.abort();
  }
  async function runWorkflow(params, signal, ctx, onSlashComplete, toolCallID) {
      const p = checked(workflowSchema, params), action = p.action ?? "start";
      if (!active) throw Error("No active parent session");
      signal?.throwIfAborted();
      if (action !== "start") {
        const w = workflows.get(p.id); if (!w) throw Error("Unknown workflow in this parent session");
        if (action === "cancel") { cancelWorkflow(w); await w.done; }
        if (action === "wait") {
          const deadline = Date.now() + Math.min(p.timeoutSeconds ?? 30, 60) * 1000;
          const inputVersion = parentInputVersion;
          while (w.state === "running" && Date.now() < deadline) {
            signal?.throwIfAborted();
            if (userInputWaiting || directInputWaiting || parentInputVersion !== inputVersion) {
              return { ...result({ ...workflowSummary(w), waitInterrupted: "user_input" }), terminate: true };
            }
            await new Promise((r) => setTimeout(r, 50));
          }
        }
        if (forgetNotice(w.id)) publish(true);
        return result(workflowSummary(w));
      }
      const projectScope = projectWorker ? await authorizeScope() : undefined;
      checkScope(projectScope); signal?.throwIfAborted();
      if (!p.workflowScript) throw Error("workflowScript is required");
      // 32 kept: the oldest finished workflow whose result was taken makes room. Running and unread ones always stay.
      if (workflows.size >= 32) {
        const done = [...workflows.values()].find((w) => w.state !== "running" && w.cleaned && !pendingNotices.has(w.id)); // Map order is start order
        if (done) workflows.delete(done.id);
      }
      const w = { id: `workflow-${randomUUID()}`, owner, projectScope, state: "running", async: p.async !== false, keys: new Map(), claims: new Set(), starts: new Set(), controller: new AbortController() };
      workflows.set(w.id, w);
      const guard = () => { checkScope(w.projectScope); w.controller.signal.throwIfAborted(); if (!active || w.state !== "running") throw Error("Workflow is no longer accepting calls"); };
      const keySchema = Type.String({ minLength: 1, maxLength: 128, pattern: "^[a-zA-Z0-9][a-zA-Z0-9._-]*$" });
      async function runChild(key, params) {
        checked(Type.Object({ key: keySchema, params: startSchema }, { additionalProperties: false }), { key, params });
        guard();
        if (w.claims.has(key)) throw Error(`Duplicate workflow key: ${key}`);
        w.claims.add(key);
        let receipt;
        const promise = start({ ...params }, w.controller.signal, ctx, w.id, toolCallID, w.claims.size);
        w.starts.add(promise);
        try { receipt = await promise; } finally { w.starts.delete(promise); }
        const run = get(receipt.id); w.keys.set(key, run); admission.notify();
        const note = receipt.note;
        guard();
        await run.closed;
        guard();
        // A child that asked ended its turn on a question for the parent: `output` is not its result, `question` is.
        const value = { key, id: run.id, runId: run.id, agent: run.role, name: run.name, ...(note ? { note } : {}), ok: run.state === "complete", state: run.state, output: run.output, error: run.error,
          ...(run.needsReply ? { needsReply: true, questionID: run.questionID, question: run.questionText } : {}) };
        if (run.state !== "complete") throw Error(`Child ${key} ${run.state}: ${run.error || run.output}`);
        return value;
      }
      async function call(method, args) {
        guard();
        if (method === "run") {
          checked(Type.Object({ key: keySchema, params: startSchema }, { additionalProperties: false }), args);
          return runChild(args.key, args.params);
        }
        if (method === "all") {
          const itemSchema = Type.Object({ key: keySchema, ...startSchema.properties }, { additionalProperties: false, required: ["key", "task"] });
          checked(Type.Object({ items: Type.Array(itemSchema, { minItems: 1 }) }, { additionalProperties: false }), args);
          return Promise.all(args.items.map(({ key, ...params }) => runChild(key, params).catch((error) => ({ key, ok: false, state: "failed", error: clip(error.message) }))));
        }
        if (!["steer", "status", "cancel"].includes(method)) throw Error("Unsupported workflow operation");
        checked(Type.Object({ key: keySchema, ...(method === "steer" ? { message: textSchema, options: Type.Object({ mode: Type.Optional(StringEnum(["steer", "follow_up", "followUp", "auto"])) }, { additionalProperties: false }) } : {}) }, { additionalProperties: false }), args);
        // Keys are claimed before asynchronous Pi startup, so steering may wait for acceptance.
        while (w.claims.has(args.key) && !w.keys.has(args.key) && [...runs.values()].some((r) => r.workflowId === w.id && ["running", "queued"].includes(r.state))) {
          await admission.wait(w.controller.signal); guard();
        }
        const run = w.keys.get(args.key); if (!run) throw Error("Unknown workflow child key");
        guard();
        // send() would point at shepherd_child_resume, which a workflow's own child can't take while the workflow runs.
        if (method === "steer" && (!run.proc || run.exited || run.cancelled || run.settled)) throw Error(`Child ${args.key} has finished (${run.state}) and takes no more messages. Its result is what runs.run returned; for more work, start another key with the follow-up task.`);
        if (method === "steer") return send(run, args.message, ["follow_up", "followUp"].includes(args.options.mode) ? "followUp" : "steer");
        if (method === "cancel") await cancel(run);
        return { key: args.key, id: run.id, state: run.state, output: run.output, error: run.error };
      }
      w.done = (async () => {
        try {
          w.output = await executeWorkflow(p.workflowScript, call, { signal: w.controller.signal, timeoutMs: (p.timeoutSeconds ?? 1800) * 1000 });
          guard();
          if (w.starts.size || [...runs.values()].some((r) => r.workflowId === w.id && ["running", "queued"].includes(r.state))) throw Error("Workflow returned with unfinished children");
          w.state = "complete";
        } catch (error) { w.state = w.controller.signal.aborted ? "stopped" : "failed"; w.error = clip(error.message); }
        finally {
          w.controller.abort();
          await Promise.allSettled([...w.starts]);
          await Promise.all([...runs.values()].filter((r) => r.workflowId === w.id).map((r) => stop(r, "Workflow ended", { sweep: w.explicitCancel })));
          w.cleaned = true;
          if (active && owner === w.owner && onSlashComplete) { if (w.async) onSlashComplete(workflowSummary(w)); }
          else if (active && owner === w.owner && w.async && !closedScopes.has(scopeKey(w.projectScope))) {
            const asking = workflowAsks(w);
            enqueueNotice(w.id,
              `Workflow ${w.id}: ${w.state}\n${w.error || clipMarked(JSON.stringify(w.output), `shepherd_workflow {action: "status", id: "${w.id}"} returns the whole output.`)}${asking.map((run) => `\n${askLine(run)}`).join("")}\nUse this result to continue the task; do not acknowledge receipt.`,
              p.delivery !== "report" || asking.length > 0, asking.length > 0);
          }
          if (active && owner === w.owner) publish();
        }
      })();
      if (p.async === false) {
        const abort = () => w.controller.abort(); signal?.addEventListener("abort", abort, { once: true });
        try {
          if (signal?.aborted) abort();
          const inputVersion = parentInputVersion;
          while (!w.cleaned) {
            if (userInputWaiting || directInputWaiting || parentInputVersion !== inputVersion) {
              w.async = true;
              return { ...result({ ...workflowSummary(w), waitInterrupted: "user_input" }), terminate: true };
            }
            await Promise.race([w.done, new Promise((resolve) => setTimeout(resolve, 50))]);
          }
        } finally { signal?.removeEventListener("abort", abort); }
      }
      return result(workflowSummary(w));
  }

  // session_start runs after every extension factory, so load order cannot
  // produce command collisions with other extension factories.
  const registerCommands = () => registerNativeCommands(pi, {
    defaults, catalog: (ctx) => discoverChildAgents(ctx, defaults.scope), resolveModel,
    workflow: (params, ctx, onComplete) => runWorkflow(params, undefined, ctx, onComplete).then((r) => r.details),
    workflows: (id) => {
      if (!id) return [...workflows.values()].map(workflowSummary);
      const workflow = workflows.get(id); if (!workflow) throw Error("Unknown workflow in this parent session");
      return workflowSummary(workflow);
    },
    doctor: (ctx) => [`Pi >= 0.85.1 · ${supported ? "supported" : "unsupported"}`,
      `child bridge · ${bridge && fs.existsSync(bridge) ? "available" : "missing"}`,
      `scope · ${defaults.scope} · context · ${defaults.context}`,
      `${runs.size} retained children · ${[...runs.values()].filter((r) => ["running", "queued"].includes(r.state)).length} active · ${workflows.size} workflows`,
      `delivery · ${pendingNotices.size} unread · ${sendFailures} send failures · ${checkpointFailures} checkpoint failures`,
      "no provider probes · no configuration changes · children stop with this parent"],
  });
}
