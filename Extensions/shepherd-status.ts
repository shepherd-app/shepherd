// Shepherd status extension: reports pi lifecycle status for one agent to the
// Shepherd extension socket as newline-delimited JSON setAgentStatus messages.
// Inert unless SHEPHERD_AGENT_ID and SHEPHERD_SOCKET are set. Status reporting
// is best-effort; native codemode failures remain visible as normal tool errors.
import * as net from "node:net";
import { textLines } from "./shepherd-lines.mjs";
import * as fs from "node:fs";
import * as path from "node:path";
import * as os from "node:os";
import { execFileSync } from "node:child_process";
import { createCodemodeExtension, getAgentDir, type ExtensionAPI } from "@earendil-works/pi-coding-agent";

type Status = "working" | "blocked" | "idle" | "done";

// Retired synthetic retry command. Old hosts get a visible refusal, never invented input.
export const RETRY_COMMAND = "shepherd-retry";

// Whether the engine's restart recovery (`restartRecoveryState`) would continue a session whose branch ends here, so a host
// draining for an update may hold pi at this point (`parkForUpdate`). It mirrors the engine's own checks: the turn is unfinished,
// every tool call has its result, the latest batch has no failure (a failure there reads like an interrupted call), and no
// summary or extension message ends the branch (a hook's own row, `shepherd.hook`, doesn't count). Anything else is not offered,
// and the agent carries on to its next boundary.
export function resumableAfterRestart(branch: readonly any[]): boolean {
  const messages: any[] = [];
  for (const entry of branch ?? []) {
    if (entry?.type === "message") { if (entry.message?.role !== "system") messages.push(entry.message); }
    else if (entry?.type === "custom_message" && entry.customType === "shepherd.hook") continue;
    else if (["custom_message", "compaction", "branch_summary"].includes(entry?.type)) messages.push({ role: entry.type });
  }
  const last = messages.at(-1);
  if (!last || !["user", "toolResult", "assistant"].includes(last.role)) return false;
  if (last.role === "assistant" && !["error", "aborted"].includes(last.stopReason)) return false;
  const turn = messages.slice(messages.findLastIndex((m) => m.role === "assistant" && m.stopReason === "stop") + 1);
  const lastDecision = turn.findLastIndex((m) => m.role === "assistant" && m.stopReason === "toolUse");
  const pending = new Map<string, string>();
  for (const [index, message] of turn.entries()) {
    if (message.role === "assistant") {
      for (const call of (message.content ?? []).filter((part: any) => part?.type === "toolCall")) {
        if (pending.has(call.id)) return false;
        pending.set(call.id, call.name);
      }
    } else if (message.role === "toolResult") {
      if (pending.get(message.toolCallId) !== message.toolName || message.isError && index > lastDecision
        || message.nestedCalls && (!message.nestedCalls.complete || message.nestedCalls.calls?.some((c: any) => c.status !== "ok"))) return false;
      pending.delete(message.toolCallId);
    }
  }
  return pending.size === 0;
}

// pi expands only a leading "/skill:name"; the rest of the message is that skill's arguments. Shepherd's composer lets a
// message carry several skills, so every later "/skill:name" (at the start of a word, up to whitespace, like the composer's
// chips) becomes the block pi builds for the leading one. An unknown skill or an unreadable file stays text, as in pi, and a
// skill already expanded (the leading one, or an earlier repeat) is dropped rather than sent twice. `skills` maps a skill's
// name to { path, baseDir } (pi.getCommands() sourceInfo); `read` returns a file's text.
export function expandExtraSkills(text: string, skills: Map<string, { path: string; baseDir?: string }>, read: (file: string) => string): string {
  const prefix = "/skill:";
  const block = (name: string): string | undefined => {
    const skill = skills.get(name);
    if (!skill?.path) return undefined;
    try {
      const content = read(skill.path).replace(/^\uFEFF/, "").replace(/\r\n?/g, "\n");
      const end = content.startsWith("---") ? content.indexOf("\n---", 3) : -1;
      const body = (end === -1 ? content : content.slice(end + 4)).trim();
      return `<skill name="${name}" location="${skill.path}">\nReferences are relative to ${skill.baseDir}.\n\n${body}\n</skill>`;
    } catch {
      return undefined;
    }
  };
  const done = new Set<string>();
  let out = "";
  let from = 0;
  // An expanded skill is followed by a blank line, once something else follows it.
  let gap = false;
  const take = (to: number) => {
    let chunk = text.slice(from, to);
    if (gap) {
      chunk = chunk.replace(/^[ \t]+/, "");
      if (!chunk.trim()) chunk = "";
      else {
        if (!chunk.startsWith("\n")) chunk = "\n\n" + chunk;
        gap = false;
      }
    }
    out += chunk;
  };
  let at = text.indexOf(prefix);
  while (at !== -1) {
    const stop = text.slice(at).search(/\s/);
    const end = stop === -1 ? text.length : at + stop;
    const name = text.slice(at + prefix.length, end);
    if (name && (at === 0 || /\s/.test(text[at - 1]))) {
      if (at === 0) {
        if (skills.has(name)) {
          done.add(name);
          // pi reads the leading name up to the first space, so one written on its own line ("$name\n\nRead …", as a
          // coordinator writes a worker's brief) would reach it as "name\n\nRead", no skill. A space ahead of the break ends it.
          if (end < text.length && text[end] !== " ") {
            take(end);
            out += " ";
            from = end;
          }
        }
      } else if (done.has(name)) {
        take(at);
        out = out.replace(/[ \t]+$/, "");
        from = end;
      } else {
        const expanded = block(name);
        if (expanded) {
          take(at);
          done.add(name);
          // pi reads the leading skill's name up to the first space, so a bare leading token keeps one.
          const bare = out.startsWith(prefix) && /^\S+$/.test(out.trim());
          out = out.replace(/\s+$/, "") + (bare ? " " : "\n\n") + expanded;
          gap = true;
          from = end;
        }
      }
    }
    at = text.indexOf(prefix, Math.max(end, at + prefix.length));
  }
  take(text.length);
  return out;
}

// "$name" is how a person writes a skill in Shepherd's composer: "$" opens its skills menu and a pick becomes "/skill:name".
// Text that reaches pi without that menu (a Project coordinator's project_assign or project_follow_up prompt, a draft sent
// before picking) spells a skill the same way, so a "$name" at the start of a word, up to whitespace, that names one of
// `skills` becomes "/skill:name" for pi and expandExtraSkills. Anything else stays text, as does code (`…` spans and ```
// fences), where "$name" is a shell variable.
export function skillSigils(text: string, skills: { has(name: string): boolean }): string {
  return text.split(/(```[\s\S]*?(?:```|$)|`[^`\n]*`)/).map((part, index) => index % 2 === 1 ? part
    : part.replace(/(^|\s)\$(\S+)/g, (whole, before: string, name: string) => skills.has(name) ? `${before}/skill:${name}` : whole)).join("");
}

// Tools that wait on the user (e.g. ask_user from the human extension,
// question-style tools). While one is executing the agent is blocked.
const USER_WAIT_TOOL = /(?:^|[^a-z0-9])(?:ask|question)(?:[^a-z0-9]|$)/i;
// A server's `ask_question` asks its server, not the person.
const waitsOnUser = (name: string) => !name.startsWith("mcp__") && USER_WAIT_TOOL.test(name);

// Shepherd's sidebar says in a word or two why an agent waits ("retention?").
// The asking tools belong to other extensions, so each gets an optional
// `short` parameter, described so a model fills it. Shepherd reads it from
// the call's arguments; the tool itself never receives it.
const SHORT_REASON = {
  type: "string",
  description:
    "Optional: what you need from the user in 1-3 words, shown beside this thread in Shepherd's sidebar while it waits (e.g. \"retention?\", \"approve plan\").",
};

// Shepherd's rarely used tools (the panes, review and browser extensions') are deferred while SHEPHERD_DEFER_TOOLS=1: each is
// registered `deferred` under a `shepherd_*` namespace, and pi sends none of them until the model loads it with tool_search
// (docs/context-budget.md). What keeps them reachable is here, since this extension is in every agent's launch.
const SHEPHERD_NAMESPACE = /^shepherd_/;

// Agents often made one independent read or search per turn where one turn could carry them all (about one Opus turn in
// eight, in an audit of 50 threads). Pi's prompt does not say to batch, so this rule does.
export const BATCH_RULE = "Make independent tool calls in the same response (several reads, searches or fetches at once) instead of one per turn.";

/** Whether an enabled server in pi's mcp.json leaves its tools, or some of them, to codemode scripts. Unreadable: no. */
export function mcpConfigLeavesToolsToScripts(file: string): boolean {
  try {
    const servers = JSON.parse(fs.readFileSync(file, "utf8"))?.mcpServers ?? {};
    return Object.values(servers).some((server: any) => server?.enabled !== false
      && (server?.exposure === "codemode" || Object.values(server?.toolExposure ?? {}).includes("codemode")));
  } catch {
    return false;
  }
}

// Images from a script's nested calls that reach the model with its result. A loop of screenshots stays bounded.
export const MAX_SCRIPT_IMAGES = 8;

/** The deadline boundedCodemodeSource wrote into the script's options line. */
export function scriptTimeoutMs(boundedCode: string): number {
  const newline = boundedCode.indexOf("\n");
  const first = newline < 0 ? boundedCode : boundedCode.slice(0, newline);
  return JSON.parse(first.slice("// @options:".length)).timeout_ms;
}

/**
 * A nested call's arguments, fitted to the script that makes it. A script stops at its deadline and takes its calls with it,
 * so a wait is shortened to end first (it reports its target unfinished, as any timed-out wait does), and a workflow asked
 * to block runs in the background instead, reporting back when it ends rather than being stopped half way.
 */
export function nestedArguments(name: unknown, args: unknown, leftMs: number): unknown {
  if (!args || typeof args !== "object" || Array.isArray(args)) return args;
  const given = args as Record<string, unknown>;
  if (name === "shepherd_workflow") return given.async === false ? { ...given, async: true } : args;
  if (typeof given.timeoutSeconds !== "number") return args;
  const fits = Math.max(1, Math.floor(leftMs / 1000) - 10);
  return given.timeoutSeconds > fits ? { ...given, timeoutSeconds: fits } : args;
}

export function boundedCodemodeSource(code: string): string {
  const newline = code.indexOf("\n");
  const first = (newline < 0 ? code : code.slice(0, newline)).trimStart();
  const hasOptions = first.startsWith("// @options:");
  const options = hasOptions ? JSON.parse(first.slice("// @options:".length)) : {};
  if (!options || typeof options !== "object" || Array.isArray(options)) throw Error("Codemode options must be an object");
  const timeout = options.timeout_ms ?? 300_000;
  if (!Number.isSafeInteger(timeout) || timeout <= 0) throw Error("Codemode timeout_ms must be a positive integer");
  options.timeout_ms = Math.min(timeout, 300_000);
  const source = hasOptions ? (newline < 0 ? "" : code.slice(newline + 1)) : code;
  return `// @options: ${JSON.stringify(options)}\n${source}`;
}

// Loops never merge. A loop step's thread (SHEPHERD_LOOP_STEP) can open a pull request, but not merge one or push to a branch
// people ship from: nightly, master, main and the repo's default. The Build prompt says so; this refuses it in code, for bash
// (and codemode's nested bash) and for merge tools. A person merging the loop's PR is outside the thread, so unaffected.
const PROTECTED_BRANCHES = ["nightly", "master", "main"];

function git(cwd: string, args: string[]): string {
  try {
    return execFileSync("git", args, { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], timeout: 5000 }).trim();
  } catch {
    return "";
  }
}

/** Shell words of each simple command in `command`: split at `; & | newline`, quotes and backslashes honoured. */
function shellCommands(command: string): string[][] {
  const commands: string[][] = [];
  let words: string[] = [];
  let word = "";
  let inWord = false;
  let quote = "";
  const endWord = () => { if (inWord) words.push(word); word = ""; inWord = false; };
  const endCommand = () => { endWord(); if (words.length) commands.push(words); words = []; };
  for (let i = 0; i < command.length; i++) {
    const c = command[i];
    if (quote) {
      if (c === quote) quote = "";
      else if (c === "\\" && quote === '"' && i + 1 < command.length) word += command[++i];
      else word += c;
    } else if (c === "'" || c === '"') { quote = c; inWord = true; }
    else if (c === "\\" && i + 1 < command.length) { word += command[++i]; inWord = true; }
    else if (/\s/.test(c) && c !== "\n") endWord();
    else if (";&|\n()".includes(c)) endCommand();
    else { word += c; inWord = true; }
  }
  endCommand();
  return commands;
}

/**
 * Why a loop step's tool call is refused, or undefined when it is allowed. `cwd` is the thread's folder, where a `git push`
 * with no branch named pushes the checked-out one.
 */
export function loopRefusal(toolName: string, input: any, cwd: string): string | undefined {
  const rule = "Loops never merge: a loop opens a pull request and leaves merging it to a person. ";
  if (/merge[_-]?pull|pull[_-]?request[_-]?merge|merge[_-]?pr\b|auto[_-]?merge/i.test(toolName)) {
    return `${rule}${toolName} would merge a pull request. Leave this PR open for the user's review.`;
  }
  const command = toolName === "bash" && typeof input?.command === "string" ? input.command : "";
  if (!command) return undefined;
  if (/\bgh\b[^\n;&|]*\bpr\s+merge\b|\/pulls\/\d+\/merge\b|\brepos\/[^\s"']+\/merges\b|mergePullRequest|enablePullRequestAutoMerge/.test(command)) {
    return `${rule}Don't merge a pull request or enable auto-merge; leave this PR open for the user's review.`;
  }
  let at = cwd;
  const protectedNames = (dir: string) => {
    const fallback = git(dir, ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"]).replace(/^[^/]+\//, "");
    return new Set([...PROTECTED_BRANCHES, ...(fallback ? [fallback] : [])]);
  };
  const refuse = (names: Set<string>, what: string) => `${rule}${what} Push your own branch and open a pull request instead (protected: ${[...names].join(", ")}).`;
  const check = (words: string[]): string | undefined => {
    let i = 0;
    while (i < words.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(words[i])) i++; // FOO=1 git push
    const [program, ...rest] = words.slice(i);
    if (program === "cd" && rest[0]) at = path.resolve(at, rest[0].replace(/^~(?=$|\/)/, os.homedir()));
    // bash -c '…': the script is one word
    if (/^(?:ba|z)?sh$/.test(program ?? "") && rest.includes("-c")) {
      const script = rest[rest.indexOf("-c") + 1];
      if (script) for (const inner of shellCommands(script)) { const why = check(inner); if (why) return why; }
    }
    if (program !== "git") return undefined;
    let dir = at;
    let j = 0;
    for (; j < rest.length && rest[j].startsWith("-"); j++) { // git -C dir -c k=v push
      if (rest[j] === "-C" && rest[j + 1]) dir = path.resolve(dir, rest[++j]);
      else if (rest[j] === "-c" || rest[j] === "--git-dir" || rest[j] === "--work-tree") j++;
    }
    if (rest[j] !== "push") return undefined;
    const names = protectedNames(dir);
    const current = git(dir, ["symbolic-ref", "--short", "HEAD"]);
    const flags = rest.slice(j + 1).filter((w) => w.startsWith("-"));
    if (flags.some((w) => ["--all", "--mirror", "--branches"].includes(w))) return refuse(names, "`git push` with --all, --mirror or --branches would update protected branches.");
    const args: string[] = [];
    for (let k = j + 1; k < rest.length; k++) {
      if (rest[k] === "-o" || rest[k] === "--push-option" || rest[k] === "--repo" || rest[k] === "--receive-pack" || rest[k] === "--exec") k++;
      else if (!rest[k].startsWith("-")) args.push(rest[k]);
    }
    // args[0] is the remote; the rest are refspecs. None: the checked-out branch.
    const refspecs = args.slice(1);
    const targets = refspecs.length ? refspecs.map((spec) => {
      const target = spec.replace(/^\+/, "");
      const destination = target.includes(":") ? target.slice(target.indexOf(":") + 1) : target;
      return destination === "HEAD" ? current : destination.replace(/^refs\/heads\//, "");
    }) : [current];
    const hit = targets.find((name) => names.has(name) || name.includes("*"));
    return hit === undefined ? undefined : refuse(names, `\`git push\` to ${hit.includes("*") ? "every branch" : hit} is refused.`);
  };
  for (const words of shellCommands(command)) {
    const why = check(words);
    if (why) return why;
  }
  return undefined;
}

// A thread that moved here from Kestrel (Settings ▸ Harnesses) has Kestrel's tool calls in its history, and the model copies
// their names. Each call by a Kestrel name runs as pi's tool for the job, in that tool's terms, before pi looks the tool up
// (`message_end`): `shell` as bash, `search` as grep, `read_output` as a read of the output Kestrel kept, a `codemode`
// script as pi's, and `edit` with Kestrel's field names as pi's. The names are never offered. `active` is pi's active tools;
// `outputs` the folder Kestrel keeps long output in. Undefined when the call is pi's own.
export function piCallForKestrels(call: { name: string; arguments: any }, active: ReadonlySet<string>, outputs: string): { name: string; arguments: any } | undefined {
  const args = call.arguments && typeof call.arguments === "object" && !Array.isArray(call.arguments) ? call.arguments : {};
  const pick = (keys: string[]) => Object.fromEntries(keys.filter((key) => args[key] !== undefined).map((key) => [key, args[key]]));
  if (active.has(call.name)) {
    if (call.name === "codemode" && typeof args.script === "string" && args.code === undefined) return { name: "codemode", arguments: { code: args.script } };
    if (call.name !== "edit") return undefined;
    const kestrels = (edit: any) => edit && typeof edit === "object" && ("old_string" in edit || "new_string" in edit);
    const pair = (edit: any) => ({ oldText: edit.old_string ?? edit.oldText, newText: edit.new_string ?? edit.newText });
    if (Array.isArray(args.edits) && args.edits.some(kestrels)) return { name: "edit", arguments: { path: args.path, edits: args.edits.map(pair) } };
    if (kestrels(args) && args.edits === undefined) return { name: "edit", arguments: { path: args.path, edits: [pair(args)] } };
    return undefined;
  }
  switch (call.name) {
    case "shell": return active.has("bash") ? { name: "bash", arguments: pick(["command", "timeout"]) } : undefined;
    case "search": {
      if (active.has("grep")) return { name: "grep", arguments: pick(["pattern", "path", "glob", "context"]) };
      // Without grep (a thread's usual tools), the same search through bash, as Kestrel runs it: rg, a short preview.
      if (!active.has("bash") || typeof args.pattern !== "string" || !args.pattern) return undefined;
      const q = (value: string) => `'${value.replaceAll("'", `'\\''`)}'`;
      const context = Math.min(Math.max(Number.isInteger(args.context) ? args.context : 2, 0), 6);
      const glob = typeof args.glob === "string" && args.glob ? ` --glob ${q(args.glob)}` : "";
      const where = typeof args.path === "string" && args.path ? args.path : ".";
      return { name: "bash", arguments: { command: `rg --line-number --with-filename --color never --max-columns 200 --context ${context}${glob} -e ${q(args.pattern)} -- ${q(where)} | head -n 200` } };
    }
    case "read_output": {
      const id = args.call_id;
      if (!active.has("read") || typeof id !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(id)) return undefined;
      return { name: "read", arguments: { path: path.join(outputs, `${id}.txt`), ...pick(["offset", "limit"]) } };
    }
    default: return undefined;
  }
}

// Where Kestrel keeps long tool output (`ToolOutputStore.standard`): its Application Support, as Foundation finds it.
export const kestrelOutputs = () => path.join(process.env.CFFIXED_USER_HOME || os.userInfo().homedir, "Library/Application Support/harness/outputs");

// The note a thread that moved here from Kestrel gives the model, after the last of Kestrel's turns (`api` "kestrel:…",
// HarnessHistory.appendToPi), so it uses pi's names from there on. Only while those turns called tools; the note stays in
// one place, so the request's prefix does too. Undefined when there is nothing to say.
export const HARNESS_NOTE_TYPE = "shepherd.harness";
export function withHarnessNote(messages: any[], active: ReadonlySet<string>): any[] | undefined {
  const last = messages.findLastIndex((m) => m?.role === "assistant" && String(m.api ?? "").startsWith("kestrel:"));
  if (last < 0 || !messages.some((m) => m?.role === "assistant" && String(m.api ?? "").startsWith("kestrel:")
    && (m.content ?? []).some((part: any) => part?.type === "toolCall"))) return undefined;
  let at = last + 1;
  while (messages[at]?.role === "toolResult") at++;
  const names = ["bash", "read", "edit", "write", "grep", "find", "ls"].filter((name) => active.has(name));
  if (!names.length) return undefined;
  const text = `[Shepherd] This thread moved here from Kestrel, whose tools have other names. Call this harness's tools by their own names: ${names.join(", ")}`
    + `${active.has("bash") ? (active.has("grep") ? " (Kestrel's shell is bash here, its search is grep)" : " (Kestrel's shell and search are bash here)") : ""}. Then go on where the conversation left off.`;
  const note = { role: "custom", customType: HARNESS_NOTE_TYPE, display: false, content: [{ type: "text", text }], timestamp: messages[at - 1]?.timestamp ?? 0 };
  return [...messages.slice(0, at), note, ...messages.slice(at)];
}

export default function shepherdStatus(pi: ExtensionAPI) {
  const agentID = process.env.SHEPHERD_AGENT_ID ?? "";
  const socketPath = process.env.SHEPHERD_SOCKET ?? "";
  if (!agentID || !socketPath) return;
  // The owning Space's skills and prompts, read from the space itself rather than the branch's copy.
  pi.on("resources_discover", (_event, ctx) => {
    const owner = process.env.SHEPHERD_RESOURCE_OWNING_SPACE;
    const checkout = process.env.SHEPHERD_RESOURCE_WORKTREE_CWD;
    if (!owner || !checkout || !path.isAbsolute(owner) || !path.isAbsolute(checkout)
        || process.env.SHEPHERD_CHILD === "1" || process.env.SHEPHERD_PROJECT_COORDINATOR === "1") return;
    try {
      const root = fs.realpathSync(owner), here = fs.realpathSync(ctx.cwd), home = fs.realpathSync(os.homedir());
      if (here !== fs.realpathSync(checkout) || here === root || here === home || root === home || root === path.parse(root).root) return;
      const directories = [".shepherd"].map(base => path.join(root, base));
      return { skillPaths: directories.map(base => path.join(base, "skills")),
        promptPaths: directories.map(base => path.join(base, "prompts")) };
    } catch {
      // A missing/revoked Space contributes no resources and never prevents a thread starting.
    }
  });
  // The slash commands Shepherd ships, such as /issue (`ShippedPrompts`): prompt templates in every thread.
  // After the Space's own, so a template of the same name there wins, as one in the pi home or the project does.
  const shippedPrompts = process.env.SHEPHERD_PROMPTS_DIR ?? "";
  pi.on("resources_discover", () => {
    try {
      if (path.isAbsolute(shippedPrompts) && fs.existsSync(shippedPrompts)) return { promptPaths: [shippedPrompts] };
    } catch {
      // No shipped command is better than a failed start.
    }
    return undefined;
  });
  // A "$name" skill read as "/skill:name" (skillSigils), and every skill after the leading one expanded the way pi
  // expands the first (expandExtraSkills).
  pi.on("input", (event) => {
    try {
      if (event?.source === "extension" || typeof event?.text !== "string" || !/(^|\s)\$\S|\s\/skill:|^\/skill:\S+[^\S ]/.test(event.text)) return undefined;
      // Only the host's RPC adapter supplies this source. A pasted prompt is ordinary input.
      if ((event.source as string) === "shepherd-worker") return undefined;
      const skills = new Map<string, { path: string; baseDir?: string }>();
      for (const command of pi.getCommands()) {
        if (command?.source === "skill" && command.name.startsWith("skill:") && command.sourceInfo?.path) {
          skills.set(command.name.slice("skill:".length), { path: command.sourceInfo.path, baseDir: command.sourceInfo.baseDir });
        }
      }
      const text = expandExtraSkills(skillSigils(event.text, skills), skills, (file) => fs.readFileSync(file, "utf-8"));
      return text === event.text ? undefined : { action: "transform", text };
    } catch {
      return undefined;
    }
  });
  const deferTools = process.env.SHEPHERD_DEFER_TOOLS === "1";
  let codemodeEnabled = false;
  // Whether pi's mcp.json leaves some server's tools to scripts (Shepherd writes a server on Search as `codemode`).
  let mcpServersForScripts = false;
  // The Shepherd families whose rules a script was given (unbriefedRules), for this pi.
  const briefed = new Set<string>();
  // Direct, not deferred (docs/context-budget.md). Deferred, it cost ~1,080 fewer tokens a request, but agents stopped
  // reaching for it: sessions that used it fell from 300 of 397 to 17 of 857 the month after it was deferred.

  // Use Pi's executor, loadout and discovery unchanged. Its standalone defaults have no
  // deadline and allow calls to other providers, which are not part of Shepherd's tool toggle.
  pi.on("session_start", () => {
    const settings = pi.getSettings().codemode as { enabled?: unknown } | undefined;
    codemodeEnabled = settings?.enabled === true;
    briefed.clear();
    mcpServersForScripts = mcpConfigLeavesToolsToScripts(path.join(getAgentDir(), "mcp.json"));
    if (!codemodeEnabled) {
      // A hand-edited project may still load the bare built-in. Off wins for this host.
      const active = pi.getActiveTools();
      if (active.includes("codemode")) pi.setActiveTools(active.filter((name) => name !== "codemode"));
      return;
    }
    createCodemodeExtension({ models: false, mode: "on" })({
      ...pi,
      registerTool(tool) {
        pi.registerTool({
          ...tool,
          promptGuidelines: [...(tool.promptGuidelines ?? []), "Shepherd limits each script to 5 minutes and 128 tool calls. Direct classifier and image-model APIs are disabled."],
          async execute(id, input, signal, update, ctx) {
            let calls = 0, remaining = 32 * 1024;
            const outputs = new Map<string, { output: string; outputTruncated: boolean; board?: string; startedAt: number; timestamp: number }>();
            const code = boundedCodemodeSource(input.code);
            const deadline = Date.now() + scriptTimeoutMs(code);
            const images: { type: "image"; data: string; mimeType: string }[] = [];
            const inspectionImages: number[] = [];
            let imagesLeftOut = 0, stop = false;
            // The context's tools are non-enumerable getters; spreading it loses them.
            const boundedContext = Object.create(ctx, { executeTool: { async value(...args: Parameters<typeof ctx.executeTool>) {
              if (++calls > 128) throw Error("Shepherd codemode limit reached: 128 tool calls per script");
              const rules = unbriefedRules(args[0]);
              if (rules) throw Error(rules);
              // The script's deadline runs while a person reads: it would abort the question, which pi tells nobody, so it
              // would stay on screen and its answer be dropped. The exact name: USER_WAIT_TOOL also matches other tools.
              if (args[0] === "ask_user") throw Error("Not run: a script stops after 5 minutes and would drop the question. Call ask_user directly, outside codemode.");
              args[1] = nestedArguments(args[0], args[1], deadline - Date.now());
              const startedAt = Date.now();
              const outcome = await ctx.executeTool(...args);
              // Pi retains call metadata but not output. Save bounded text in display-only details,
              // never model content. A script receives only a nested call's text, so its images are kept
              // here and handed to the model with the script's result, as a direct call would have.
              let output = "", outputTruncated = false;
              let budget = Math.min(8 * 1024, remaining);
              for (const block of outcome.result.content ?? []) {
                if (block.type === "image" && typeof block.data === "string") {
                  if (images.length < MAX_SCRIPT_IMAGES) {
                    if (args[0] === "board_render" || args[0] === "board_interact") inspectionImages.push(images.length);
                    images.push({ type: "image", data: block.data, mimeType: block.mimeType });
                  } else imagesLeftOut++;
                }
                if (block.type !== "text") { outputTruncated = true; continue; }
                const text = (output ? "\n" : "") + block.text;
                const bytes = Buffer.from(text.slice(0, budget + 1));
                const head = new TextDecoder().decode(bytes.subarray(0, budget), { stream: true });
                output += head;
                const used = Buffer.byteLength(head);
                budget -= used; remaining -= used;
                outputTruncated ||= head.length < text.length;
              }
              const board = args[0] === "design_show" ? outcome.result.details?.board : undefined;
              outputs.set(outcome.toolCall.id, { output, outputTruncated, startedAt, timestamp: Date.now(),
                ...(typeof board === "string" && board.length === 36 ? { board } : {}) });
              // Pi drops a nested result's terminate (a hook's stop, a wait the person interrupted); called directly it ends the turn.
              stop ||= outcome.result?.terminate === true;
              return outcome;
            } } });
            const result = await tool.execute(id, { ...input, code }, signal, update, boundedContext);
            const leftOut = imagesLeftOut ? [{ type: "text" as const, text: `${imagesLeftOut} more image${imagesLeftOut === 1 ? "" : "s"} from nested calls left out (at most ${MAX_SCRIPT_IMAGES} per script).` }] : [];
            return { ...result, ...(stop ? { terminate: true } : {}), content: [...(result.content ?? []), ...leftOut, ...images], details: { ...result.details,
              ...(inspectionImages.length ? { inspectionImages } : {}),
              calls: result.details.calls.map((call) => ({ ...call, ...outputs.get(call.id) })),
            } };
          },
        });
      },
    });
    pi.setActiveTools([...new Set([...pi.getActiveTools(), "codemode"])]);
  });

  let socket: net.Socket | undefined;
  let connected = false;
  let stopped = true;
  let retryDelay = 500;
  let retryTimer: ReturnType<typeof setTimeout> | undefined;
  let status: Status | undefined;
  let reportedSession: string | undefined;
  let sentSession: string | undefined;
  const pendingWaits = new Set<string>();
  const pendingBoundaries = new Map<number, () => void>();
  // Parks outlive a dropped connection: a host that drains for an update stops pi where it holds, and a reconnect asks again.
  const pendingParks = new Map<number, { piSessionID: string; finish: () => void }>();
  // The host said it drains for an update (`drainingForUpdate`): only then is a boundary offered. It stays said; a pi talks to one host.
  let drainingForUpdate = false;
  let boundaryID = 0;

  // Pi awaits turn_end before it dequeues steering. The host acknowledges only after the
  // selected native batch is queued; a shorter host deadline fences any late delivery.
  async function queueBoundary(piSessionID: string, signal?: AbortSignal): Promise<void> {
    if (!connected || !socket || signal?.aborted) return;
    const s = socket, id = ++boundaryID;
    await new Promise<void>((resolve) => {
      const finish = () => {
        clearTimeout(timer);
        pendingBoundaries.delete(id);
        signal?.removeEventListener("abort", finish);
        resolve();
      };
      const timer = setTimeout(finish, 12_000);
      timer.unref?.();
      pendingBoundaries.set(id, finish);
      signal?.addEventListener("abort", finish, { once: true });
      try {
        s.write(JSON.stringify({ type: "nativeQueueBoundary", id, agentID, piSessionID,
          expiresAt: Date.now() + 10_000 }) + "\n");
      } catch { finish(); }
    });
  }
  // Before a model request, at a point restart recovery continues from: a host draining for an update (HostDrain) holds pi
  // here by never answering, then stops it, and the next build resumes the turn from the session as it stands. Nothing is said
  // to the model. A host that won't hold this agent answers at once; Stop (the abort signal) releases a held one.
  async function parkForUpdate(piSessionID: string, signal?: AbortSignal): Promise<void> {
    if (!connected || !socket || signal?.aborted) return;
    const id = ++boundaryID;
    await new Promise<void>((resolve) => {
      const finish = () => {
        pendingParks.delete(id);
        signal?.removeEventListener("abort", finish);
        resolve();
      };
      pendingParks.set(id, { piSessionID, finish });
      signal?.addEventListener("abort", finish, { once: true });
      if (!askPark(id, piSessionID)) finish();
    });
  }
  function askPark(id: number, piSessionID: string): boolean {
    try {
      socket!.write(JSON.stringify({ type: "parkForUpdate", id, agentID, piSessionID }) + "\n");
      return true;
    } catch { return false; }
  }

  // Asking tools whose schema carries the `short` added here (a tool with its
  // own `short` keeps it, and receives it).
  const shortTools = new Set<string>();
  const shortSchemas = new WeakSet<object>();

  // Idempotent; rerun before each prompt so a tool registered or reloaded
  // since is covered too.
  function offerShortReason() {
    try {
      shortTools.clear();
      for (const tool of pi.getAllTools()) {
        if (!waitsOnUser(tool.name)) continue;
        const schema = tool.parameters as unknown as { properties?: Record<string, unknown> } | undefined;
        const properties = schema?.properties;
        if (!schema || !properties || typeof properties !== "object") continue;
        if (!shortSchemas.has(schema)) {
          if ("short" in properties) continue;
          properties.short = { ...SHORT_REASON };
          shortSchemas.add(schema);
        }
        shortTools.add(tool.name);
      }
    } catch {
      // Swallow; the sidebar falls back to the question itself.
    }
  }

  // A family loaded with tool_search brought its rules into the prompt before its first call (agent_send only when the user
  // asks, computer use's background-first rules). A script reaches it unloaded, so its first call in a thread is refused with
  // those rules instead, nothing run, and the next one goes ahead: the same one extra step a search was.
  function unbriefedRules(name: unknown): string | undefined {
    const tool = pi.getAllTools().find((candidate) => candidate.name === name);
    const family = tool?.namespace?.name;
    if (tool?.exposure !== "deferred" || !family || !SHEPHERD_NAMESPACE.test(family) || briefed.has(family)) return undefined;
    briefed.add(family);
    // Declared already (a search loaded it before codemode was on): its rules are in the prompt.
    if (pi.getActiveTools().includes(tool.name)) return undefined;
    const members = deferredTools().filter((candidate) => candidate.namespace.name === family);
    const rules = [...new Set([tool.namespace.instructions, ...members.flatMap((candidate) => candidate.promptGuidelines ?? [])]
      .map((rule) => typeof rule === "string" ? rule.trim() : "").filter(Boolean))];
    if (rules.length === 0) return undefined;
    return `Not run: this is the first call to ${family} in this thread, and its rules come first (a direct load would have put them in your prompt). `
      + `Follow them, then call ${tool.name} again.\n${rules.map((rule) => `- ${rule}`).join("\n")}`;
  }

  const deferredTools = () =>
    pi.getAllTools().filter((tool) => tool.exposure === "deferred" && SHEPHERD_NAMESPACE.test(tool.namespace?.name ?? ""));

  // pi's MCP activates tool_search only for a server on Search, so without this a thread with none could not load a tool. A launch
  // without tool_search at all declares the deferred tools like any other rather than leave them unreachable. And the tools a search
  // loaded stay loaded across a restart: pi 1.0 restores them in some modes and not in the RPC one Shepherd runs (measured), where a
  // thread that opened the browser would lose it at every relaunch. The transcript says what was loaded: the tools that system
  // messages after the first one added (the first is the launch's own set, so a thread from before deferral starts deferred).
  //
  // With codemode on there is no tool_search: a script calls every deferred tool, and the tools of MCP servers on Search, without
  // loading them, so agents batch those calls instead of loading tools one search at a time. A server whose own config asks for
  // `deferred` still has pi's MCP turn tool_search on, and keeps it.
  function keepDeferredToolsReachable(ctx?: { sessionManager?: { getBranch?: () => any[] } }) {
    try {
      let active = pi.getActiveTools();
      if (codemodeEnabled) {
        if (active.includes("tool_search")) pi.setActiveTools(active.filter((name) => name !== "tool_search"));
        return;
      }
      const deferred = deferTools ? deferredTools() : [];
      // Codemode off: tool_search also loads the MCP tools Shepherd's mcp.json leaves to scripts (pi searches `codemode` tools too).
      if (deferred.length === 0) {
        if (mcpServersForScripts && pi.getAllTools().some((tool) => tool.name === "tool_search") && !active.includes("tool_search")) {
          pi.setActiveTools([...active, "tool_search"]);
        }
        return;
      }
      if (pi.getAllTools().some((tool) => tool.name === "tool_search")) {
        if (!active.includes("tool_search")) pi.setActiveTools((active = [...active, "tool_search"]));
      } else {
        pi.setActiveTools([...new Set([...active, ...deferred.map((tool) => tool.name)])]);
        return;
      }
      const loaded = new Set<string>();
      let later = false;
      for (const entry of ctx?.sessionManager?.getBranch?.() ?? []) {
        const message = entry?.type === "message" ? entry.message : undefined;
        if (message?.role !== "system") continue;
        if (!later) { later = true; continue; }
        for (const tool of message.toolsRemoved ?? []) loaded.delete(tool?.name);
        for (const tool of message.toolsAdded ?? []) loaded.add(tool?.name);
      }
      const back = deferred.map((tool) => tool.name).filter((name) => loaded.has(name) && !active.includes(name));
      if (back.length > 0) pi.setActiveTools([...active, ...back]);
    } catch {
      // The tools stay deferred; the model can still work without them.
    }
  }

  // One rule line says which of them exist: a deferred tool is in no request, so the model could not otherwise know to look.
  // Without tool_search there is nothing to load them with, and keepDeferredToolsReachable declared them instead.
  // With codemode on the line says to call them from scripts instead: pi's codemode lists no deferred tool, and a family's
  // rules, which joined the prompt when tool_search loaded it, come from describeNamespace and describeTool.
  function deferredToolsLine(): string | undefined {
    if (!codemodeEnabled && !pi.getAllTools().some((tool) => tool.name === "tool_search")) return undefined;
    const families = new Map<string, { names: string[]; description: string; namespace: string }>();
    for (const tool of deferredTools()) {
      const family = families.get(tool.namespace.name) ?? { names: [], description: tool.namespace.description ?? "", namespace: tool.namespace.name };
      family.names.push(tool.name);
      families.set(tool.namespace.name, family);
    }
    if (families.size === 0) return undefined;
    const label = (names: string[]) => {
      const prefix = names[0].split("_")[0];
      return names.length > 1 && names.every((name) => name.startsWith(`${prefix}_`)) ? `${prefix}_*` : names.join(", ");
    };
    if (codemodeEnabled) {
      const parts = [...families.values()].map((family) => `${label(family.names)} [${family.namespace}] (${family.description})`);
      return `Shepherd tools you call from codemode scripts, with no loading: ${parts.join("; ")}. Before a family's first call, read its rules with describeNamespace("<name in brackets>") and a tool's arguments with describeTool(name).`;
    }
    const parts = [...families.values()].map((family) => `${label(family.names)} (${family.description})`);
    return `Shepherd tools you load with tool_search when you need them: ${parts.join("; ")}.`;
  }

  // Codemode off, pi's MCP still lists the servers on Search as `codemode` (Shepherd's mcp.json marks them so); tool_search is the way.
  function mcpFallbackLine(): string | undefined {
    if (codemodeEnabled || !mcpServersForScripts || !pi.getActiveTools().includes("tool_search")) return undefined;
    return "Codemode is off in this thread: load the tools of MCP servers listed as `codemode` with tool_search instead.";
  }

  function flush() {
    if (!connected || !socket) return;
    try {
      // Session first: it decides which conversation a relaunch reopens, and
      // connect() may land after session_start already reported it. Sent once
      // per value, then re-sent only after a reconnect.
      if (reportedSession !== undefined && reportedSession !== sentSession) {
        socket.write(
          JSON.stringify({ type: "setAgentSession", agentID, piSessionID: reportedSession }) + "\n",
        );
        sentSession = reportedSession;
      }
      if (status !== undefined) {
        socket.write(
          JSON.stringify({ type: "setAgentStatus", agentID, status }) + "\n",
        );
      }
    } catch {
      // Swallow; reconnect is driven by socket error/close events.
    }
  }

  // Response timing (Shepherd's thread: "Waiting for response", and a reply's Response timing):
  // when each model request left, when its headers came back, and its first stream event, by
  // this process's clock. Only the moment is sent: never the payload, a header or a credential.
  // Dropped while disconnected; the thread then says what it did not measure.
  function sendTiming(seq: number, mark: "sent" | "headers" | "firstEvent" | "message", at = Date.now()) {
    if (!connected || !socket) return;
    try {
      socket.write(JSON.stringify({ type: "responseTiming", agentID, seq, mark, at }) + "\n");
    } catch {
      // Swallow; timing is never worth a failed request.
    }
  }

  function send(next: Status) {
    if (next === status) return;
    status = next;
    flush();
  }

  // `/new` and `/resume` move pi to a different session. Report it so Shepherd
  // reopens what the user was last working in instead of the session the
  // agent originally started in.
  function sendSession(piSessionID: string | undefined) {
    if (!piSessionID || piSessionID === reportedSession) return;
    reportedSession = piSessionID;
    flush();
  }

  function scheduleReconnect() {
    if (stopped || retryTimer) return;
    retryTimer = setTimeout(() => {
      retryTimer = undefined;
      connect();
    }, retryDelay);
    retryDelay = Math.min(retryDelay * 2, 10_000);
    retryTimer.unref?.();
  }

  function connect() {
    if (stopped || socket) return;
    try {
      const s = net.createConnection(socketPath);
      socket = s;
      s.on("connect", () => {
        connected = true;
        retryDelay = 500;
        flush();
        for (const [id, park] of pendingParks) if (!askPark(id, park.piSessionID)) park.finish();
      });
      const read = textLines(line => {
        try {
          const reply = JSON.parse(line);
          if (reply.type === "drainingForUpdate") drainingForUpdate = true;
          else if (reply.type === "ok" || reply.type === "error") {
            pendingBoundaries.get(reply.id)?.();
            pendingParks.get(reply.id)?.finish();
          }
        } catch {}
      }, { limit: 1024 * 1024, measure: Buffer.byteLength, onOverflow: () => s.destroy() });
      s.on("data", chunk => read(chunk.toString()));
      s.on("error", () => {});
      s.on("close", () => {
        for (const finish of pendingBoundaries.values()) finish();
        connected = false;
        socket = undefined;
        sentSession = undefined;
        scheduleReconnect();
      });
      s.unref();
    } catch {
      scheduleReconnect();
    }
  }

  function disconnect() {
    for (const finish of pendingBoundaries.values()) finish();
    for (const park of pendingParks.values()) park.finish();
    if (retryTimer) {
      clearTimeout(retryTimer);
      retryTimer = undefined;
    }
    try {
      socket?.end();
    } catch {}
    connected = false;
    socket = undefined;
  }

  // Normalize before RPC listeners and persistence see the finalized message. Thinking is
  // not an answer; leave tool calls and other output types (such as images) alone.
  pi.on("message_end", ({ message }) => {
    if (message.role !== "assistant" || !["stop", "length"].includes(message.stopReason)) return;
    if (message.content.some((part) => part.type === "text" ? part.text.trim().length > 0 : part.type !== "thinking")) return;
    return { message: { ...message, stopReason: "error", errorMessage: "The provider returned no answer or tool call. Retry to continue the interrupted turn." } };
  });

  // A call by Kestrel's name for one of pi's tools runs as pi's (piCallForKestrels), before pi looks the tool up.
  pi.on("message_end", ({ message }) => {
    if (message.role !== "assistant" || !Array.isArray(message.content) || !message.content.some((part: any) => part?.type === "toolCall")) return;
    try {
      const active = new Set(pi.getActiveTools()), outputs = kestrelOutputs();
      let changed = false;
      const content = message.content.map((part: any) => {
        if (part?.type !== "toolCall") return part;
        const mapped = piCallForKestrels(part, active, outputs);
        if (!mapped) return part;
        changed = true;
        return { ...part, name: mapped.name, arguments: mapped.arguments };
      });
      return changed ? { message: { ...message, content } } : undefined;
    } catch {
      // Unmapped, the call fails as any unknown tool does.
    }
  });

  pi.on("context", (event) => {
    try {
      const messages = withHarnessNote(event.messages, new Set(pi.getActiveTools()));
      if (messages) return { messages };
    } catch {
      // The note is never worth a failed request.
    }
  });

  pi.registerCommand(RETRY_COMMAND, {
    description: "Checkpoint recovery requires an updated Shepherd host",
    handler: async (_args, ctx) => {
      try {
        ctx.ui.notify("Use the thread\'s Continue control with a host and engine that support message-free checkpoint recovery. This retired command never resends a user message.", "warning");
      } catch {}
    },
  });

  pi.on("session_start", (_event, ctx) => {
    stopped = false;
    retryDelay = 500;
    pendingWaits.clear();
    connect();
    send("idle");
    offerShortReason();
    keepDeferredToolsReachable(ctx);
    // Fires for startup, /new, /resume, and /reload, so this covers every way
    // the current session can change.
    try {
      sendSession(ctx.sessionManager.getSessionId());
    } catch {
      // Swallow; session tracking must never break the session.
    }
  });

  pi.on("turn_end", async (event, ctx) => {
    if (event.outcome !== "completed") return;
    try {
      const sessionID = ctx.sessionManager.getSessionId();
      if (sessionID) await queueBoundary(sessionID, ctx.signal);
    } catch {
      // A missing host never fails a completed tool batch or throws into pi.
    }
  });

  pi.on("context", async (_event, ctx) => {
    try {
      const sessionID = ctx.sessionManager.getSessionId();
      if (drainingForUpdate && sessionID && resumableAfterRestart(ctx.sessionManager.getBranch())) await parkForUpdate(sessionID, ctx.signal);
    } catch {
      // A missing host never holds a request or throws into pi.
    }
  });

  pi.on("before_agent_start", (event) => {
    offerShortReason();
    try {
      const rules = event?.systemPromptOptions?.promptGuidelines;
      if (!Array.isArray(rules)) return;
      for (const line of [BATCH_RULE, deferTools ? deferredToolsLine() : undefined, mcpFallbackLine()]) {
        if (line && !rules.includes(line)) rules.push(line);
      }
    } catch {
      // The line is never worth a failed turn.
    }
  });

  // A search whose best match is a tool of one of these families loads the whole family: the browser's thirteen tools are used
  // together and tool_search loads eight at most, and each load is a change to the request that the provider's prompt cache can
  // notice, so one is better than two. Only the best match counts (the loaded list is in rank order): a search for an MCP tool also
  // loads the weaker matches, such as automation_create for "create an issue", and those do not bring their families.
  if (deferTools) pi.on("tool_result", (event) => {
    if (event.toolName !== "tool_search") return undefined;
    try {
      const loaded: string[] = Array.isArray(event.details?.loaded) ? event.details.loaded : [];
      const all = pi.getAllTools();
      const family = all.find((tool) => tool.name === loaded[0])?.namespace?.name ?? "";
      if (!SHEPHERD_NAMESPACE.test(family)) return undefined;
      const active = new Set(pi.getActiveTools());
      const more = all.filter((tool) => tool.exposure === "deferred" && tool.namespace?.name === family && !active.has(tool.name)).map((tool) => tool.name);
      if (more.length === 0) return undefined;
      pi.setActiveTools([...active, ...more]);
      // The answer says so too, and keeps its first line, "Loaded N tools.", true: Shepherd's thread reads the count from it.
      const first = event.content?.[0];
      if (first?.type !== "text" || typeof first.text !== "string") return undefined;
      const count = /^Loaded (\d+) tools?\./.exec(first.text);
      if (!count) return undefined;
      const total = Number(count[1]) + more.length;
      const text = first.text.replace(count[0], `Loaded ${total} tools.`) + `\nLoaded with them, from the same set: ${more.join(", ")}.`;
      return { content: [{ ...first, text }, ...event.content.slice(1)], details: { ...event.details, loaded: [...loaded, ...more] } };
    } catch {
      return undefined;
    }
  });

  pi.on("tool_call", (event, ctx) => {
    if (event.toolName === "codemode" && !codemodeEnabled) return { block: true, reason: "Codemode is disabled for this project." };
    if (process.env.SHEPHERD_LOOP_STEP) {
      const reason = loopRefusal(event.toolName, event.input, ctx?.cwd ?? process.cwd());
      if (reason) return { block: true, reason };
    }
    try {
      // pi's bash tool has no timeout of its own: a watcher, a dev server or a deadlocked test would hold the call open for hours.
      // A timeout the model passes stays; pi kills the process group at the limit and says "Command timed out after N seconds".
      if (event.toolName === "bash" && event.input && typeof event.input === "object" && (event.input as { timeout?: unknown }).timeout == null) {
        (event.input as { timeout?: number }).timeout = Number(process.env.SHEPHERD_COMMAND_LIMIT_SECONDS) > 0 ? Number(process.env.SHEPHERD_COMMAND_LIMIT_SECONDS) : 20 * 60;
      }
      if (shortTools.has(event.toolName) && event.input && typeof event.input === "object") {
        delete (event.input as Record<string, unknown>).short;
      }
    } catch {}
  });

  // One listener for the first stream event of each request, removed as soon as it fires, so
  // the rest of the stream runs with no handler of ours on it (pi awaits each in stream order).
  let requestSeq = 0;
  let stopWatchingStream: (() => void) | undefined;
  pi.on("before_provider_request", (_event, ctx) => {
    try {
      // An idle prompt-cache refresh is no request the user is waiting on.
      if (ctx?.isIdle?.()) return undefined;
      const seq = ++requestSeq;
      sendTiming(seq, "sent");
      stopWatchingStream?.();
      const stop = pi.on("provider_stream_event", () => {
        stop();
        if (stopWatchingStream === stop) stopWatchingStream = undefined;
        sendTiming(seq, "firstEvent");
      });
      stopWatchingStream = stop;
    } catch {
      // Swallow; the request goes as it was.
    }
    return undefined;
  });

  // The socket and RPC stdout can be read in either order. Link the marks to pi's stable
  // assistant timestamp so late marks cannot be mistaken for the next request or retry.
  pi.on("message_start", (event) => {
    if (event.message.role === "assistant" && requestSeq > 0 && Number.isFinite(event.message.timestamp)) {
      sendTiming(requestSeq, "message", event.message.timestamp);
    }
  });

  pi.on("after_provider_response", () => {
    if (requestSeq > 0 && stopWatchingStream) sendTiming(requestSeq, "headers");
  });

  pi.on("agent_start", () => {
    pendingWaits.clear();
    send("working");
  });

  pi.on("agent_settled", () => {
    stopWatchingStream?.();
    stopWatchingStream = undefined;
    pendingWaits.clear();
    send("done");
  });

  pi.on("tool_execution_start", (event) => {
    if (!waitsOnUser(event.toolName)) return;
    pendingWaits.add(event.toolCallId);
    send("blocked");
  });

  pi.on("tool_execution_end", (event) => {
    if (!pendingWaits.delete(event.toolCallId)) return;
    if (pendingWaits.size === 0 && status === "blocked") send("working");
  });

  pi.on("session_shutdown", () => {
    pendingWaits.clear();
    send("idle");
    stopped = true;
    disconnect();
  });
}
