// A thread that moved to pi from Kestrel (Settings ▸ Harnesses) copies Kestrel's tool names from its history: the status
// extension runs each such call as pi's tool for the job, and tells the model pi's names after Kestrel's last turn.
// Run: PI_PACKAGE_DIR=/path/to/pi/package node --test Tests/Extensions/harness-aliases.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as path from "node:path";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to the installed Pi package");
const require = createRequire(path.join(pkg, "package.json"));
const { createJiti } = require("jiti");
const jiti = createJiti(import.meta.url, { alias: { "@earendil-works/pi-coding-agent": path.join(pkg, "dist/index.js") } });
const status = await jiti.import(path.join(root, "Extensions/shepherd-status.ts"));

const piTools = new Set(["bash", "read", "edit", "write", "grep", "find", "ls", "codemode"]);
const outputs = "/scratch/outputs";
const as = (name, args, active = piTools) => status.piCallForKestrels({ name, arguments: args }, active, outputs);

test("Kestrel's names run as pi's tools, in their terms", () => {
  assert.deepEqual(as("shell", { command: "echo hi", timeout: 5 }), { name: "bash", arguments: { command: "echo hi", timeout: 5 } });
  assert.deepEqual(as("search", { pattern: "x+", path: "src", glob: "*.ts", context: 2 }),
    { name: "grep", arguments: { pattern: "x+", path: "src", glob: "*.ts", context: 2 } });
  assert.deepEqual(as("read_output", { call_id: "abc-1", offset: 3, limit: 4 }),
    { name: "read", arguments: { path: "/scratch/outputs/abc-1.txt", offset: 3, limit: 4 } });
  assert.deepEqual(as("codemode", { script: "return 1" }), { name: "codemode", arguments: { code: "return 1" } });
  assert.deepEqual(as("edit", { path: "a", old_string: "x", new_string: "y" }), { name: "edit", arguments: { path: "a", edits: [{ oldText: "x", newText: "y" }] } });
  assert.deepEqual(as("edit", { path: "a", edits: [{ old_string: "x", new_string: "y" }] }),
    { name: "edit", arguments: { path: "a", edits: [{ oldText: "x", newText: "y" }] } });
});

test("without grep (a thread's usual tools), Kestrel's search runs through bash, every argument one word", () => {
  const usual = new Set(["read", "bash", "edit", "write"]);
  assert.deepEqual(as("search", { pattern: "it's", path: "src dir", glob: "*.ts", context: 9 }, usual), { name: "bash", arguments: {
    command: "rg --line-number --with-filename --color never --max-columns 200 --context 6 --glob '*.ts' -e 'it'\\''s' -- 'src dir' | head -n 200" } });
  assert.equal(as("search", {}, usual), undefined);
});

test("pi's own calls, and names pi has no tool for, are left alone", () => {
  assert.equal(as("bash", { command: "ls" }), undefined);
  assert.equal(as("edit", { path: "a", edits: [{ oldText: "x", newText: "y" }] }), undefined);
  assert.equal(as("codemode", { code: "return 1" }), undefined);
  assert.equal(as("nope", {}), undefined);
  assert.equal(as("shell", { command: "ls" }, new Set(["read", "grep"])), undefined, "a read-only thread runs no command");
  assert.equal(as("read_output", { call_id: "../../etc/passwd" }), undefined, "an id is a name, never a path");
});

const kestrelTurn = (calls) => ({ role: "assistant", api: "kestrel:openai-completions", stopReason: calls ? "toolUse" : "stop", timestamp: 2,
  content: calls ? [{ type: "toolCall", id: "c1", name: "shell", arguments: { command: "ls" } }] : [{ type: "text", text: "done" }] });

test("after Kestrel's last turn and its results, the model is told pi's names", () => {
  const messages = [{ role: "user", content: "go", timestamp: 1 }, kestrelTurn(true),
    { role: "toolResult", toolCallId: "c1", toolName: "shell", content: [], timestamp: 3 },
    { role: "assistant", api: "openai-completions", content: [{ type: "text", text: "on pi" }], timestamp: 4 }];
  const noted = status.withHarnessNote(messages, piTools);
  assert.equal(noted.length, 5);
  const note = noted[3];
  assert.equal(note.role, "custom");
  assert.equal(note.customType, status.HARNESS_NOTE_TYPE);
  assert.equal(note.display, false);
  assert.match(note.content[0].text, /bash, read, edit, write, grep, find, ls/);
  assert.match(note.content[0].text, /Kestrel's shell is bash here, its search is grep/);
  assert.deepEqual(noted.filter((m) => m !== note), messages, "nothing else changes");
  assert.equal(status.withHarnessNote(messages.slice(0, 3), new Set(["read", "grep"]))[3].content[0].text.includes("bash"), false,
    "only the tools this thread has");
});

test("a conversation Kestrel made no call in, or never had, gets no note", () => {
  assert.equal(status.withHarnessNote([{ role: "user", content: "go" }, kestrelTurn(false)], piTools), undefined);
  assert.equal(status.withHarnessNote([{ role: "user", content: "go" }, { role: "assistant", api: "anthropic-messages", content: [] }], piTools), undefined);
});
