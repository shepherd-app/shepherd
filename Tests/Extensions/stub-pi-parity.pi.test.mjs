// The stub pi the Swift integration suites use (Tests/ShepherdTestSupport/Resources/stub-pi.py) against real pi, on what the
// host reads from a prompt: the turn's frame (the prompt's response, agent_start, turn_start, the user message, turn_end,
// agent_end, agent_settled, in that order) and whether pi keeps the user message as it was sent, which is how the host binds
// a consumed message to its send (RPCThreadState+Queue `boundDispatch`). Two Project bugs passed the stub and failed on real pi:
// #1045 ($skill in a dispatched prompt) and #1056 (the status extension rewrote "$b-mode …", the message bound to no send and
// the task never settled). When the stub and pi disagree here, the stub's tests prove nothing about pi; fix the stub.
// Real pi runs as Shepherd's agents do: with the status extension, whose input handler rewrites a "$skill" it knows.
// Run: PI_PACKAGE_DIR=/path/to/pi/package node --test Tests/Extensions/stub-pi-parity.pi.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";
import { withPi, until } from "./fixtures/pi-rpc-harness.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const status = path.join(root, "Extensions/shepherd-status.ts");
const stub = path.join(root, "Tests/ShepherdTestSupport/Resources/stub-pi.py");

// The stub rewrites only "$b-mode", so that is the skill real pi has too.
const prompts = ["plain hello", "$b-mode fix the login bug", "Ship small.\n\nThen $b-mode fix the login bug"];

/** The events the host keys a turn on, in order; everything else (model output, tools, the stub's own markers) is left out. */
function frame(events) {
  return events.flatMap((e) => {
    if (e.type === "response") return e.command === "prompt" ? [`response:${e.success ? "ok" : "failed"}`] : [];
    if (e.type === "message_start" || e.type === "message_end") return e.message?.role === "user" ? [`${e.type}:user`] : [];
    return ["agent_start", "turn_start", "turn_end", "agent_end", "agent_settled"].includes(e.type) ? [e.type] : [];
  });
}

const userText = (events) => {
  const content = events.find((e) => e.type === "message_end" && e.message?.role === "user")?.message.content;
  return typeof content === "string" ? content : (content ?? []).map((part) => part.text ?? "").join("");
};

/** The host's first binding rule: pi kept the prompt as sent (or appended image notes after it). */
const keptAsSent = (sent, kept) => kept === sent || kept.startsWith(`${sent}\n\n`);

/** Each prompt through the stub, one settled turn at a time, as the host drives it. */
async function throughStub(t) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "stub-pi-parity-"));
  const child = spawn("python3", [stub, "--mode", "rpc"], { cwd: dir, stdio: ["pipe", "pipe", "inherit"] });
  t.after(() => { child.kill("SIGKILL"); fs.rmSync(dir, { recursive: true, force: true }); });
  const events = [];
  let out = "";
  child.stdout.setEncoding("utf8").on("data", (chunk) => {
    out += chunk;
    for (let nl; (nl = out.indexOf("\n")) >= 0; out = out.slice(nl + 1)) { try { events.push(JSON.parse(out.slice(0, nl))); } catch {} }
  });
  const turns = [];
  for (const [index, message] of prompts.entries()) {
    const mark = events.length;
    child.stdin.write(JSON.stringify({ id: `p${index}`, type: "prompt", message }) + "\n");
    await until("the stub's turn to settle", () => events.slice(mark).some((e) => e.type === "agent_settled"));
    turns.push(events.slice(mark));
  }
  return turns;
}

async function throughPi(t) {
  const turns = [];
  await withPi(t, {
    args: ["-e", status],
    settings: { extensions: ["-builtin:mcp", "-builtin:tool-search"] },
    env: (dir) => ({ SHEPHERD_AGENT_ID: "parity-test", SHEPHERD_SOCKET: path.join(dir, "absent.sock") }),
    files: () => ({ "skills/b-mode/SKILL.md": "---\nname: b-mode\ndescription: Working style\n---\nB_MODE_BODY\n" }),
  }, async (pi) => {
    for (const message of prompts) turns.push((await pi.prompt(message)).events);
  });
  return turns;
}

test("the stub pi frames a turn and keeps or rewrites the user message as real pi does", { timeout: 120000 }, async (t) => {
  const [real, stubbed] = [await throughPi(t), await throughStub(t)];
  for (const [index, sent] of prompts.entries()) {
    assert.deepEqual(frame(stubbed[index]), frame(real[index]), `the turn's frame for ${JSON.stringify(sent)}`);
    const [kept, stubKept] = [userText(real[index]), userText(stubbed[index])];
    assert.equal(keptAsSent(sent, stubKept), keptAsSent(sent, kept),
      `whether the user message is kept as sent, for ${JSON.stringify(sent)}: pi kept ${JSON.stringify(kept.slice(0, 120))}, the stub ${JSON.stringify(stubKept)}`);
    assert.match(stubKept, /fix the login bug|plain hello/, "the stub keeps the words around a rewritten skill");
  }
  // Real pi really did load the skill: a rewrite the host has to bind, not a skill it ignored.
  assert.match(userText(real[1]), /B_MODE_BODY/);
});
