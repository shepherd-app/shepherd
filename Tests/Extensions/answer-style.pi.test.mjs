// Settings ▸ Pi ▸ Answer style against pi's real runtime: `text.verbosity` on a ChatGPT-plan model's requests,
// and pi's own body everywhere else.
// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/answer-style.pi.test.mjs
// Everything runs in a temporary HOME against a local fake provider (fake-provider.mjs).
import "./hermetic-env.mjs";
import { piCLI } from "./fixtures/pi-cli.mjs";
import { pkg, until } from "./fixtures/pi-rpc-harness.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { spawn } from "node:child_process";
import { startProvider } from "./fake-provider.mjs";

const source = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../Extensions/shepherd-answer-style.ts");
const b64 = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
const token = `${b64({ alg: "none" })}.${b64({ "https://api.openai.com/auth": { chatgpt_account_id: "acct_fixture" } })}.sig`;
const model = { id: "gpt-6-luna", name: "gpt-6-luna", reasoning: false, input: ["text"], contextWindow: 64000, maxTokens: 1024,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 } };

async function startPi(t, { providers, name, inert = false }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "sh-style-"));
  const config = path.join(dir, "config");
  fs.mkdirSync(config);
  fs.writeFileSync(path.join(config, "settings.json"), JSON.stringify({ retry: { enabled: false }, compaction: { enabled: false }, transport: "sse" }));
  fs.writeFileSync(path.join(config, "models.json"), JSON.stringify({ providers }));
  const style = path.join(dir, "answer-style.json");
  const child = spawn(process.execPath, [...piCLI(pkg), "--mode", "rpc", "--session-dir", path.join(dir, "sessions"), "-ne", "-ns", "-np",
    "--model", name, "-e", source], { cwd: dir, stdio: ["pipe", "pipe", "pipe"],
    env: { PATH: process.env.PATH, HOME: dir, PI_CODING_AGENT_DIR: config, PI_OFFLINE: "1", PI_SKIP_VERSION_CHECK: "1", PI_TELEMETRY: "0",
      ...(inert ? {} : { SHEPHERD_EXT_ANSWER_STYLE: style }) } });
  const events = [];
  let out = "", next = 0;
  child.stdout.on("data", (chunk) => {
    out += chunk;
    for (let nl; (nl = out.indexOf("\n")) >= 0; out = out.slice(nl + 1)) { try { events.push(JSON.parse(out.slice(0, nl))); } catch {} }
  });
  child.stderr.resume();
  child.stdin.on("error", () => {});
  const exited = new Promise((resolve) => child.once("exit", resolve));
  t.after(async () => { child.kill(); await exited; fs.rmSync(dir, { recursive: true, force: true }); });
  const settled = () => events.filter((e) => e.type === "agent_settled").length;
  return {
    events,
    set: (text) => fs.writeFileSync(style, text),
    async turn() {
      const before = settled(), id = `r${++next}`;
      child.stdin.write(JSON.stringify({ id, type: "prompt", message: "hi" }) + "\n");
      await until("the turn to settle", () => settled() === before + 1);
    },
  };
}

test("a ChatGPT-plan model takes the chosen verbosity from the next request, and Default is pi's own body", { timeout: 120000 }, async (t) => {
  const fake = await startProvider();
  t.after(() => fake.stop());
  const pi = await startPi(t, { providers: { "openai-codex": { baseUrl: `http://127.0.0.1:${fake.port}/backend-api`, apiKey: token } },
    name: "openai-codex/gpt-6-luna" });
  await pi.turn();
  pi.set('{"verbosity":"high"}');
  await pi.turn();
  pi.set('{"verbosity":"medium"}');
  await pi.turn();
  pi.set("not json");
  await pi.turn();
  const sent = fake.requests.map((request) => request.body.text?.verbosity);
  assert.deepEqual(sent, [sent[0], "high", "medium", sent[0]]);
  assert.equal(sent[0], "low", "pi's own default for this API");
  assert.ok(!pi.events.some((e) => e.type === "extension_error"));
});

test("another provider's request is left alone, and without its variable the extension does nothing", { timeout: 120000 }, async (t) => {
  const fake = await startProvider();
  t.after(() => fake.stop());
  const other = await startPi(t, { providers: { openai: { baseUrl: `http://127.0.0.1:${fake.port}/v1`, apiKey: "fixture-not-secret",
    api: "openai-responses", models: [model] } }, name: "openai/gpt-6-luna" });
  other.set('{"verbosity":"high"}');
  await other.turn();
  assert.equal(fake.requests[0].body.text?.verbosity, undefined);
  const inert = await startPi(t, { providers: { "openai-codex": { baseUrl: `http://127.0.0.1:${fake.port}/backend-api`, apiKey: token } },
    name: "openai-codex/gpt-6-luna", inert: true });
  inert.set('{"verbosity":"high"}');
  await inert.turn();
  assert.equal(fake.requests[1].body.text?.verbosity, "low");
});
