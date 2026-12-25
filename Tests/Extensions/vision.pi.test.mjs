// The vision extension with in-memory model completions, then a real pi on the fake provider:
// a text-only thread model is sent words, the session keeps the image. No network.
import "./hermetic-env.mjs";
import { piCLI } from "./fixtures/pi-cli.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { spawn } from "node:child_process";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";
import { startProvider } from "./fake-provider.mjs";
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR");
const { createJiti } = createRequire(path.join(pkg, "package.json"))("jiti");
const jiti = createJiti(import.meta.url, { alias: { typebox: path.join(pkg, "node_modules/typebox/build/index.mjs") } });
const { default: install, modelLacksImages, visionCandidates, describeImages, MAX_PARALLEL } =
  await jiti.import(path.join(root, "Extensions/shepherd-vision.ts"));

const blind = { provider: "muse", id: "blind", input: ["text"], cost: { input: 1, output: 1 } };
const cheap = { provider: "cheap", id: "sees", input: ["text", "image"], cost: { input: 0.1, output: 0.4 } };
const pricey = { provider: "pricey", id: "sees", input: ["text", "image"], cost: { input: 3, output: 15 } };
const unauthed = { provider: "locked", id: "sees", input: ["text", "image"], cost: { input: 0, output: 0 } };
const image = { type: "image", data: "aGVsbG8=", mimeType: "image/png" };

test("only known input kinds without image count as blind", () => {
  assert.equal(modelLacksImages(blind), true);
  assert.equal(modelLacksImages(cheap), false);
  assert.equal(modelLacksImages({ provider: "x", id: "y" }), false);
  assert.equal(modelLacksImages(undefined), false);
});

test("automatic candidates are the cheapest signed-in models that take images", () => {
  const hasAuth = (m) => m !== unauthed;
  assert.deepEqual(visionCandidates([pricey, blind, unauthed, cheap], [], hasAuth), [cheap, pricey]);
  // A pick is the whole list, and only where it takes images.
  assert.deepEqual(visionCandidates([blind, cheap], ["muse/blind"], hasAuth), []);
  assert.deepEqual(visionCandidates([blind, cheap], ["cheap/sees"], hasAuth), [cheap]);
  assert.deepEqual(visionCandidates([blind, cheap], ["sees"], hasAuth), [cheap]);
  assert.deepEqual(visionCandidates([blind, cheap], ["pi:cheap/sees"], hasAuth), [cheap]);
  assert.deepEqual(visionCandidates([blind, cheap], ["kestrel:cheap/sees"], hasAuth), []);
});

test("describeImages swaps each image for words and hands over the nearby text", async () => {
  const hints = [];
  const messages = [
    { role: "user", content: [{ type: "text", text: "What does the button say?" }, image] },
    { role: "assistant", content: [{ type: "text", text: "Looking." }] },
    { role: "toolResult", toolName: "board_render", content: [{ type: "text", text: "Rendered." }, image] },
  ];
  const converted = await describeImages(messages, async (_image, hint) => { hints.push(hint); return "WORDS"; });
  assert.equal(converted[0].content[1].text, "WORDS");
  assert.equal(converted[1], messages[1]);
  assert.equal(converted[2].content[1].text, "WORDS");
  assert.match(hints[0], /What does the button say\?/);
  assert.match(hints[1], /board_render/);
  const plain = [{ role: "user", content: "hello" }];
  assert.equal(await describeImages(plain, async () => "WORDS"), plain);
});

function rigged(complete, options) {
  const handlers = new Map(), entries = [], completions = [];
  const saved = process.env.SHEPHERD_EXT_VISION;
  process.env.SHEPHERD_EXT_VISION = "1";
  try {
    install({
      on: (event, handler) => handlers.set(event, handler),
      appendEntry: (customType, data) => entries.push({ type: "custom", customType, data }),
    }, options);
  } finally {
    saved === undefined ? delete process.env.SHEPHERD_EXT_VISION : process.env.SHEPHERD_EXT_VISION = saved;
  }
  const ctx = (model, signal) => ({
    model,
    signal,
    sessionManager: { getBranch: () => entries },
    modelRegistry: {
      getAvailable: () => [blind, pricey, unauthed, cheap],
      hasConfiguredAuth: (m) => m !== unauthed,
      complete: async (model, context, options) => { completions.push(model); return complete(model, context, options); },
    },
  });
  return { context: handlers.get("context"), newMessage: handlers.get("before_agent_start"), entries, completions, ctx };
}

test("an explicit Kestrel pick sends the picture over RPC, never to Pi's same-named provider", async () => {
  const saved = { ...process.env };
  try {
    process.env.SHEPHERD_VISION_MODELS = "kestrel:cheap/sees";
    const script = `require('readline').createInterface({ input: process.stdin }).once('line', line => {
      const request = JSON.parse(line);
      if (request.images[0].data !== '${image.data}' || !request.message.includes('See this?')) process.exit(1);
      console.log(JSON.stringify({ type: 'agent_end', messages: [{ role: 'assistant', content: [{ type: 'text', text: 'Kestrel saw red.' }] }] }));
    });`;
    process.env.SHEPHERD_VISION_COMMAND = JSON.stringify([process.execPath, "-e", script, "--"]);
    const event = { messages: [{ role: "user", content: [{ type: "text", text: "See this?" }, image] }] };
    const run = async (options) => {
      const { context, completions, ctx } = rigged(() => {}, options);
      const result = await context(event, ctx(blind));
      assert.deepEqual(completions, []);
      return result.messages[0].content[1].text;
    };
    assert.match(await run(), /Kestrel saw red/);
    process.env.SHEPHERD_VISION_COMMAND = JSON.stringify([process.execPath, "-e", "process.stdin.resume()", "--"]);
    assert.match(await run({ describeTimeoutMs: 100 }), /omitted/);
    process.env.SHEPHERD_VISION_COMMAND = JSON.stringify(["/nonexistent/shepherd-kestrel-engine"]);
    assert.match(await run(), /omitted/);
    delete process.env.SHEPHERD_VISION_COMMAND;
    assert.match(await run(), /omitted/);
  } finally {
    for (const key of ["SHEPHERD_VISION_MODELS", "SHEPHERD_VISION_COMMAND"]) {
      if (saved[key] === undefined) delete process.env[key]; else process.env[key] = saved[key];
    }
  }
});

test("a blind model is sent a description once per image, remembered in the session", async () => {
  const { context, entries, completions, ctx } = rigged(async () => ({ content: [{ type: "text", text: "A red Delete button." }] }));
  const event = () => ({ messages: [{ role: "user", content: [{ type: "text", text: "See this?" }, image] }] });
  const first = await context(event(), ctx(blind));
  assert.match(first.messages[0].content[1].text, /Image description by cheap\/sees/);
  assert.match(first.messages[0].content[1].text, /A red Delete button\./);
  assert.deepEqual(completions, [cheap], "the cheapest candidate describes, not the catalog's first");
  assert.equal(entries.length, 1);
  const second = await context(event(), ctx(blind));
  assert.equal(second.messages[0].content[1].text, first.messages[0].content[1].text);
  assert.equal(completions.length, 1, "the same image is described once");
  // A model that takes images is sent the conversation untouched.
  assert.equal(await context(event(), ctx(cheap)), undefined);
  assert.equal(completions.length, 1);
});

// A 16x16 red PNG (pi resizes attachments on the way in, and a 1x1 fails that).
const PNG = "iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAF0lEQVR4nGP4z8BAEiJN9aiGUQ1DSgMAkPn/Afnh+ngAAAAASUVORK5CYII=";

test("the Kestrel host helper reads a Pi-only image model, never a text-only one", async () => {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "sh-pi-reader-"));
  const requests = [];
  const fake = await startProvider({ onRequest: ({ body }) => {
    requests.push(body);
    return { outputText: "A red button." };
  } });
  try {
    const model = (id, input) => ({ id, name: id, input, contextWindow: 64000, maxTokens: 2048 });
    fs.writeFileSync(path.join(home, "models.json"), JSON.stringify({ providers: { fixture: {
      baseUrl: `http://127.0.0.1:${fake.port}/v1`, apiKey: "fixture", api: "openai-completions",
      models: [model("blind", ["text"]), model("reader", ["text", "image"])] } } }));
    const describe = async model => {
      const child = spawn(process.execPath, [path.join(root, "Extensions/shepherd-pi-vision.mjs"), pkg, home], {
        cwd: home, env: { HOME: home, PI_CODING_AGENT_DIR: home, PI_OFFLINE: "1" },
      });
      child.stdin.end(JSON.stringify({ model, system: "Describe only", prompt: "Button?", data: PNG, mimeType: "image/png" }));
      let output = "";
      child.stdout.on("data", chunk => output += chunk);
      return await new Promise(resolve => child.on("close", code => resolve({ code, output })));
    };
    assert.deepEqual(await describe("fixture/reader"), { code: 0, output: JSON.stringify("A red button.") });
    assert.deepEqual(await describe("fixture/blind"), { code: 1, output: "" });
    assert.equal(requests.length, 1);
    assert.equal(requests[0].model, "reader");
    assert.match(JSON.stringify(requests[0].messages), /data:image\/png;base64,/);
  } finally {
    await fake.stop();
    fs.rmSync(home, { recursive: true, force: true });
  }
});

test("a real pi: the blind model is sent the description, the session keeps the image", { timeout: 90000 }, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "sh-vision-"));
  const config = path.join(dir, "pi"), project = path.join(dir, "project");
  fs.mkdirSync(config, { recursive: true });
  fs.mkdirSync(project, { recursive: true });
  const fake = await startProvider({ onRequest: (entry) => entry.body?.model === "sees" ? { outputText: "A red Delete button." } : {} });
  const model = (id, input, price) => ({ id, name: id, reasoning: false, input, contextWindow: 128000, maxTokens: 4096,
    cost: { input: price, output: price, cacheRead: 0, cacheWrite: 0 } });
  fs.writeFileSync(path.join(config, "models.json"), JSON.stringify({ providers: { fake: {
    baseUrl: `http://127.0.0.1:${fake.port}/v1`, apiKey: "fixture-not-secret", api: "openai-completions",
    models: [model("blind", ["text"], 5), model("sees", ["text", "image"], 1)] } } }));
  fs.writeFileSync(path.join(config, "settings.json"), JSON.stringify({ retry: { enabled: false }, compaction: { enabled: false } }));
  const vision = path.join(root, "Extensions/shepherd-vision.ts");
  const child = spawn(process.execPath,
    [...piCLI(pkg), "--mode", "rpc", "--session-dir", path.join(dir, "sessions"),
     "--session-id", "7f1d2c3a-0000-4000-8000-000000000001", "--model", "fake/blind", "-e", vision],
    { cwd: project, stdio: ["pipe", "pipe", "pipe"],
      env: { PATH: process.env.PATH, HOME: dir, PI_CODING_AGENT_DIR: config, PI_OFFLINE: "1", PI_SKIP_VERSION_CHECK: "1", SHEPHERD_EXT_VISION: vision } });
  const events = [];
  let out = "", err = "";
  child.stdout.on("data", (chunk) => { out += chunk; for (let nl; (nl = out.indexOf("\n")) >= 0; out = out.slice(nl + 1)) { try { events.push(JSON.parse(out.slice(0, nl))); } catch {} } });
  child.stderr.on("data", (chunk) => { err += chunk; });
  child.stdin.on("error", () => {});
  const until = async (what, fn) => { const end = Date.now() + 60000; while (!fn()) { if (Date.now() > end) throw Error(`Timed out waiting for ${what}: ${err.slice(0, 400)}`); await new Promise((r) => setTimeout(r, 15)); } };
  let next = 0;
  const turn = async (command) => {
    const settled = events.filter((e) => e.type === "agent_settled").length;
    const id = `r${++next}`;
    child.stdin.write(JSON.stringify({ id, type: "prompt", ...command }) + "\n");
    await until("the prompt's answer", () => events.some((e) => e.type === "response" && e.id === id));
    const reply = events.find((e) => e.type === "response" && e.id === id);
    assert.ok(reply.success, JSON.stringify(reply));
    await until("the turn to settle", () => events.filter((e) => e.type === "agent_settled").length === settled + 1);
  };
  try {
    await turn({ message: "What is in the picture?", images: [{ type: "image", data: PNG, mimeType: "image/png" }] });
    await turn({ message: "And now?" });
    const byModel = (id) => fake.requests.filter((r) => r.body?.model === id);
    assert.equal(byModel("sees").length, 1, "described once, on the cheapest image-capable model");
    assert.match(JSON.stringify(byModel("sees")[0].body), /image_url/, "the describer got the picture");
    assert.equal(byModel("blind").length, 2);
    for (const request of byModel("blind")) {
      const body = JSON.stringify(request.body);
      assert.match(body, /A red Delete button\./, "the thread's model is sent the words, on the next turn too");
      assert.doesNotMatch(body, /image_url/, "and never the picture");
    }
    const folder = path.join(dir, "sessions");
    const walk = (d) => fs.readdirSync(d, { withFileTypes: true }).flatMap((e) => e.isDirectory() ? walk(path.join(d, e.name)) : [path.join(d, e.name)]);
    const session = fs.readFileSync(walk(folder).find((f) => f.endsWith(".jsonl")), "utf8");
    assert.match(session, /"type":"image"/, "the session keeps the real image");
    assert.match(session, /shepherd\.vision/, "and remembers the description");
  } finally {
    child.kill();
    await fake.stop();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("when no candidate can describe, the image is omitted once and not retried per request", async () => {
  const { context, completions, ctx } = rigged(async () => { throw Error("quota"); });
  const event = () => ({ messages: [{ role: "user", content: [image] }] });
  const first = await context(event(), ctx(blind));
  assert.match(first.messages[0].content[0].text, /omitted/);
  const tried = completions.length;
  assert.ok(tried >= 1 && tried <= 3);
  await context(event(), ctx(blind));
  assert.equal(completions.length, tried);
});

// Describer calls that stay open until the test answers them, or Stop aborts them.
function heldCalls() {
  const calls = [];
  return { calls, complete: (_model, context, options) => new Promise((resolve, reject) => {
    const data = context.messages[0].content[1].data;
    calls.push({ data, answer: () => resolve({ content: [{ type: "text", text: `Picture ${data}.` }] }) });
    options.signal.addEventListener("abort", () => reject(Error("aborted")), { once: true });
  }) };
}
const pictures = (...data) => ({ messages: [{ role: "user", content: data.map((d) => ({ ...image, data: d })) }] });
const turn = () => new Promise((resolve) => setImmediate(resolve));

test("several images are described at once, never more than the cap, each in its own place", async () => {
  const { calls, complete } = heldCalls();
  const { context, entries, ctx } = rigged(complete);
  const names = ["a", "b", "c", "d", "e", "a"];
  const pending = context(pictures(...names), ctx(blind, new AbortController().signal));
  await turn();
  assert.deepEqual(calls.map((c) => c.data), ["a", "b", "c"], "the cap's worth started");
  assert.equal(calls.length, MAX_PARALLEL);
  calls[2].answer();
  await turn();
  assert.deepEqual(calls.map((c) => c.data), ["a", "b", "c", "d"], "one that ends lets the next start");
  for (let i = 0; i < 5; i++) { calls[i]?.answer(); await turn(); }
  const { messages } = await pending;
  names.forEach((name, i) => assert.match(messages[0].content[i].text, new RegExp(`Picture ${name}\\.`)));
  assert.equal(calls.length, 5, "the repeated image is described once");
  assert.equal(entries.length, 5);
});

test("Stop ends the describing: calls not started never start, what was described is kept, the rest wait for the next request", async () => {
  const { calls, complete } = heldCalls();
  const { context, completions, ctx } = rigged(complete);
  const stop = new AbortController();
  const pending = context(pictures("a", "b", "c", "d", "e", "f"), ctx(blind, stop.signal));
  await turn();
  calls[0].answer();
  await turn();
  assert.equal(calls.length, MAX_PARALLEL + 1);
  stop.abort();
  const stopped = (await pending).messages[0].content;
  assert.equal(completions.length, MAX_PARALLEL + 1, "no image after the abort is sent to a describer, nor to another candidate");
  assert.match(stopped[0].text, /Picture a\./);
  assert.ok(stopped.slice(1).every((part) => /omitted/.test(part.text)));

  const next = context(pictures("a", "b", "c", "d", "e", "f"), ctx(blind, new AbortController().signal));
  for (let i = MAX_PARALLEL + 1; i < MAX_PARALLEL + 6; i++) { await turn(); calls[i].answer(); }
  assert.ok((await next).messages[0].content.every((part) => /Picture/.test(part.text)), "an aborted image is not marked undescribable");
  assert.equal(completions.length, MAX_PARALLEL + 6, "the one already described is not paid for again");
});

test("an image that is there twice shares the call under way", async () => {
  const { calls, complete } = heldCalls();
  const { context, ctx } = rigged(complete);
  const pending = context(pictures("a", "a"), ctx(blind, new AbortController().signal));
  await turn();
  assert.equal(calls.length, 1);
  calls[0].answer();
  assert.ok((await pending).messages[0].content.every((part) => /Picture a\./.test(part.text)));
});

test("a Stop before the describing starts makes no call", async () => {
  const { context, completions, ctx } = rigged(async () => ({ content: [{ type: "text", text: "A chart." }] }));
  const converted = await context(pictures("a", "b", "c", "d"), ctx(blind, AbortSignal.abort()));
  assert.equal(completions.length, 0);
  assert.ok(converted.messages[0].content.every((part) => /omitted/.test(part.text)));
});

test("a describer that never answers times out: the image is omitted and the turn goes on", { timeout: 5000 }, async () => {
  // A hung provider: the call ends only when its signal aborts.
  const { context, completions, ctx } = rigged((_model, _context, options) => new Promise((_, reject) =>
    options.signal.addEventListener("abort", () => reject(options.signal.reason), { once: true })), { describeTimeoutMs: 50 });
  const converted = await context({ messages: [{ role: "user", content: [image] }] }, ctx(blind, new AbortController().signal));
  assert.match(converted.messages[0].content[0].text, /omitted/);
  assert.ok(completions.length >= 1, "each candidate was tried and timed out");
});

test("a failed image gets one more try with each new message, and says why it was left out", async () => {
  let broken = true;
  const { context, newMessage, completions, ctx } = rigged(async () => {
    if (broken) throw Error("quota for account alex@example.com");
    return { content: [{ type: "text", text: "A chart." }] };
  });
  const sent = async () => (await context({ messages: [{ role: "user", content: [image] }] }, ctx(blind))).messages[0].content[0].text;
  const first = await sent();
  assert.match(first, /omitted.*the image reading model failed/);
  assert.doesNotMatch(first, /quota|alex/, "a provider's own words are not passed on");
  const tried = completions.length;
  broken = false;
  assert.match(await sent(), /omitted/, "not within the same message");
  assert.equal(completions.length, tried);
  newMessage({}, ctx(blind));
  assert.match(await sent(), /A chart\./);
});

test("with no model to read it, an image is described as soon as one signs in", async () => {
  const { context, completions, ctx } = rigged(async () => ({ content: [{ type: "text", text: "A chart." }] }));
  const event = () => ({ messages: [{ role: "user", content: [image] }] });
  const signedOut = ctx(blind);
  signedOut.modelRegistry.getAvailable = () => [blind];
  assert.match((await context(event(), signedOut)).messages[0].content[0].text, /omitted.*no signed-in model can read images/);
  assert.equal(completions.length, 0);
  assert.match((await context(event(), ctx(blind))).messages[0].content[0].text, /A chart\./);
});

test("retrying after a new message stops at the first timeout", { timeout: 5000 }, async () => {
  const { context, newMessage, completions, ctx } = rigged((_model, _context, options) => new Promise((_, reject) =>
    options.signal.addEventListener("abort", () => reject(options.signal.reason), { once: true })), { describeTimeoutMs: 20 });
  const event = () => ({ messages: [{ role: "user", content: [image, { ...image, data: "b" }, { ...image, data: "c" }] }] });
  const run = () => context(event(), ctx(blind, new AbortController().signal));
  const first = await run();
  assert.ok(first.messages[0].content.every((part) => /omitted.*timed out/.test(part.text)));
  const each = completions.length / 3;
  newMessage({}, ctx(blind));
  const again = await run();
  assert.equal(completions.length, each * 4, "one failed image is retried, not all three");
  assert.ok(again.messages[0].content.every((part) => /timed out/.test(part.text)));
});
