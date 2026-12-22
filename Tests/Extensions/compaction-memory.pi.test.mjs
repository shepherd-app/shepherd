// Compaction-aware payload release (Shepherd's Pi adapter): once a compaction summarizes
// entries, the manager keeps only their skeletons in memory and reads full payloads back from
// the untouched session file on demand. Covers the flows that read summarized entries back:
// history (whole, paged, get_image), get_entries/get_tree, fork, branch navigation, branch
// summaries, and shepherd-children's forkSession snapshot.
// Run: PI_PACKAGE_DIR=.build/pi-engine/Resources/pi-engine node --test Tests/Extensions/compaction-memory.pi.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { createRequire } from "node:module";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { withPi } from "./fixtures/pi-rpc-harness.mjs";
import { queryObjects } from "node:v8";
import { historyManager } from "../../Extensions/shepherd-pi/history.mjs";

const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to the stock Pi SDK");
const root = fs.mkdtempSync(path.join(os.tmpdir(), "pi-compaction-memory-"));
for (const key of Object.keys(process.env)) if (!["PATH", "TMPDIR", "NODE_TEST_CONTEXT", "PI_PACKAGE_DIR"].includes(key)) delete process.env[key];
Object.assign(process.env, { HOME: root, PI_CODING_AGENT_DIR: path.join(root, "home"), PI_OFFLINE: "1", PI_TELEMETRY: "0", PI_SKIP_VERSION_CHECK: "1" });

const NEEDLE = "PRECOMPACT-NEEDLE-";
const bigText = NEEDLE + "x".repeat(120000);
const imageBytes = Buffer.concat([Buffer.from("89504e470d0a1a0a0000000d49484452", "hex"), Buffer.alloc(90000, 7)]);
const imageData = imageBytes.toString("base64");
const signature = "S".repeat(60000);
const zeroUsage = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");

// Retained payload bytes: what the manager still holds for entry bodies, counted in bytes (not RSS).
const retainedBytes = manager => manager.getEntries().reduce(
  (sum, entry) => sum + Buffer.byteLength(JSON.stringify(entry.message?.content ?? entry.content ?? entry.summary ?? "")), 0);
const textOf = message => typeof message?.content === "string" ? message.content : (message?.content ?? []).filter(b => b.type === "text").map(b => b.text).join("");

// A file-backed session: one heavy turn, a compaction keeping only the small second user turn, one small reply.
function buildSession(sdk, dir) {
  const manager = historyManager(sdk, sdk.SessionManager.create(dir, path.join(dir, "sessions")));
  const ids = {};
  ids.u1 = manager.appendMessage({ role: "user", content: [{ type: "text", text: bigText }, { type: "image", mimeType: "image/png", data: imageData }], timestamp: 1 });
  ids.a1 = manager.appendMessage({ role: "assistant", content: [{ type: "thinking", thinking: "reasoning", thinkingSignature: signature }, { type: "toolCall", id: "c1", name: "bash", arguments: { command: bigText } }], api: "openai-completions", provider: "p", model: "mod", usage: zeroUsage, stopReason: "toolUse", timestamp: 2 });
  ids.t1 = manager.appendMessage({ role: "toolResult", toolCallId: "c1", toolName: "bash", content: [{ type: "text", text: bigText }, { type: "image", mimeType: "image/png", data: imageData }], isError: false, timestamp: 3 });
  ids.u2 = manager.appendMessage({ role: "user", content: "after compaction", timestamp: 4 });
  ids.compact = manager.appendCompaction("summary of the first turn", ids.u2, 999, { readFiles: [], modifiedFiles: [] });
  ids.a2 = manager.appendMessage({ role: "assistant", content: [{ type: "text", text: "kept reply" }], api: "openai-completions", provider: "p", model: "mod", usage: zeroUsage, stopReason: "stop", timestamp: 5 });
  return { manager, ids, file: manager.getSessionFile() };
}

for (const entry of ["dist/index.js", "dist/bundle/index.js"]) {
  test(`${entry}: compaction releases summarized payloads in memory and on load; disk and hydration keep them`, { timeout: 60000 }, async t => {
    const sdk = await import(pathToFileURL(path.join(pkg, entry)));
    const dir = path.join(root, entry.includes("bundle") ? "bundle" : "modular", "release");
    fs.mkdirSync(dir, { recursive: true });
    const { ids, file } = buildSession(sdk, dir);
    let manager = historyManager(sdk, sdk.SessionManager.open(file, path.join(dir, "sessions")));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

    assert.ok(retainedBytes(manager) < 50000, `retained ${retainedBytes(manager)} bytes after load`);
    const skeleton = manager.getEntry(ids.u1);
    assert.equal(skeleton.message.content[0].text, "");
    assert.equal(skeleton.message.content[1].data, undefined, "image bytes are gone from memory");
    const assistant = manager.getEntry(ids.a1);
    assert.equal(assistant.message.content.some(b => b.thinkingSignature), false, "thinking signature is gone");
    assert.deepEqual(assistant.message.content.find(b => b.type === "toolCall"), { type: "toolCall", id: "c1", name: "bash" },
      "the tool call identity survives for stats and checkpoint scans");

    const onDisk = fs.readFileSync(file, "utf8");
    assert.ok(onDisk.includes(NEEDLE) && onDisk.includes(signature) && onDisk.includes(imageData.slice(0, 200)), "the session file is untouched");

    const hydrated = manager.getHydratedEntries(manager.getEntries());
    const diskEntries = onDisk.trimEnd().split("\n").map(line => JSON.parse(line)).filter(e => e.type !== "session");
    assert.equal(JSON.stringify(hydrated), JSON.stringify(diskEntries),
      "hydrated entries serialize exactly as the file holds them, in every pi life (the restart-recovery fence hashes this)");
    assert.equal(textOf(hydrated.find(e => e.id === ids.u1).message), bigText);
    assert.equal(hydrated.find(e => e.id === ids.u1).message.content[1].data, imageData);
    assert.equal(hydrated.find(e => e.id === ids.a1).message.content[0].thinkingSignature, signature);
    assert.ok(retainedBytes(manager) < 50000, "hydrated copies are not retained by the manager");

    const context = manager.buildSessionContext().messages;
    assert.equal(context[0].role, "compactionSummary");
    assert.ok(context.some(m => textOf(m) === "after compaction") && context.some(m => textOf(m) === "kept reply"));
    assert.ok(!context.some(m => textOf(m).includes(NEEDLE)), "summarized payloads never re-enter model context");

    const tree = [];
    const walk = nodes => nodes.forEach(node => { tree.push(node.entry); walk(node.children); });
    walk(manager.getTree());
    assert.equal(textOf(tree.find(e => e.id === ids.u1).message), bigText, "tree navigation sees full entries");

    // Forking from a pre-compaction entry reloads its payload into the forked file.
    const forkPath = manager.createBranchedSession(ids.t1);
    const forkEntries = fs.readFileSync(forkPath, "utf8").trimEnd().split("\n").map(line => JSON.parse(line));
    assert.equal(textOf(forkEntries.find(e => e.id === ids.u1).message), bigText);
    assert.equal(forkEntries.find(e => e.id === ids.a1).message.content[0].thinkingSignature, signature);
    const forkManager = sdk.SessionManager.open(forkPath);
    assert.equal(textOf(forkManager.buildSessionContext().messages.find(m => m.role === "user")), bigText,
      "the fork's own context is the pre-compaction branch, whole");

    // Branching to a pre-compaction entry reinstalls its payload as live context; branching back re-releases it.
    manager = historyManager(sdk, sdk.SessionManager.open(file, path.join(dir, "sessions")));
    manager.branch(ids.u1);
    assert.equal(textOf(manager.buildSessionContext().messages[0]), bigText);
    manager.branch(ids.a2);
    assert.ok(retainedBytes(manager) < 50000, `retained ${retainedBytes(manager)} after navigating back`);
    assert.ok(!manager.buildSessionContext().messages.some(m => textOf(m).includes(NEEDLE)));
  });

  test(`${entry}: retained payload bytes stay bounded after repeated compactions (guard)`, { timeout: 60000 }, async t => {
    const sdk = await import(pathToFileURL(path.join(pkg, entry)));
    const dir = path.join(root, entry.includes("bundle") ? "bundle-guard" : "modular-guard");
    fs.mkdirSync(dir, { recursive: true });
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    let manager = historyManager(sdk, sdk.SessionManager.create(dir, path.join(dir, "sessions")));
    let appended = 0;
    for (let round = 0; round < 3; round++) {
      const user = manager.appendMessage({ role: "user", content: [{ type: "text", text: bigText }, { type: "image", mimeType: "image/png", data: imageData }], timestamp: round * 10 + 1 });
      manager.appendMessage({ role: "assistant", content: [{ type: "thinking", thinking: "r", thinkingSignature: signature }, { type: "text", text: bigText }], api: "openai-completions", provider: "p", model: "mod", usage: zeroUsage, stopReason: "stop", timestamp: round * 10 + 2 });
      manager.appendMessage({ role: "toolResult", toolCallId: "c", toolName: "bash", content: [{ type: "text", text: bigText }], isError: false, timestamp: round * 10 + 3 });
      appended += Buffer.byteLength(bigText) * 3 + imageData.length + signature.length;
      manager.appendCompaction(`summary ${round}`, round === 2 ? user : user, 100, {});
    }
    const tail = manager.appendMessage({ role: "user", content: "tail", timestamp: 99 });
    manager.appendCompaction("final summary", tail, 100, {});
    const retained = retainedBytes(manager);
    assert.ok(appended > 1000000, `appended ${appended} heavy bytes`);
    assert.ok(retained < 50000, `retained ${retained} of ${appended} appended payload bytes after 4 compactions`);
    manager = historyManager(sdk, sdk.SessionManager.open(manager.getSessionFile(), path.join(dir, "sessions")));
    assert.ok(retainedBytes(manager) < 50000, `retained ${retainedBytes(manager)} after reopen`);
  });
}

test("the adapter actually releases the stock manager's original payloads, not just its public view", async t => {
  const sdk = await import(pathToFileURL(path.join(pkg, "dist/index.js")));
  const dir = path.join(root, "payload-liveness");
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const manager = historyManager(sdk, sdk.SessionManager.create(dir, path.join(dir, "sessions")));
  // Only Pi retains these blocks. V8 counts live instances after a full GC; an
  // adapter that merely filters getEntries() would keep all eight alive.
  class Payload { type = "text"; text = bigText; }
  const view = manager.forSession();
  function append() {
    for (let i = 0; i < 8; i++) view.appendMessage({ role: "user", content: [new Payload()], timestamp: i });
  }
  append();
  assert.equal(queryObjects(Payload, { format: "count" }), 8);
  const tail = view.appendMessage({ role: "user", content: "live", timestamp: 9 });
  view.appendCompaction("summary", tail, 100, {});
  assert.equal(queryObjects(Payload, { format: "count" }), 0);
  assert.equal(view.getEntries()[0].message.content[0].text, bigText);
  assert.ok(retainedBytes(manager) < 50000);
});

test("tree navigation to a summarized entry returns its text, and a branch summary is generated from its payload", { timeout: 60000 }, async t => {
  const sdk = await import(pathToFileURL(path.join(pkg, "dist/index.js")));
  const { createAssistantMessageEventStream } = await import(pathToFileURL(path.join(pkg, "node_modules/@earendil-works/pi-ai/dist/utils/event-stream.js")));
  const dir = path.join(root, "navigate");
  fs.mkdirSync(dir, { recursive: true });
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const model = { id: "nav", name: "FAKE nav", provider: "nav-fixture", api: "openai-completions", baseUrl: "http://127.0.0.1:1/unused", reasoning: false, input: ["text", "image"], contextWindow: 64000, maxTokens: 4096, cost: zeroUsage.cost };
  const summarizationRequests = [];
  const stream = (_model, context) => {
    summarizationRequests.push(JSON.stringify(context.messages ?? []));
    const events = createAssistantMessageEventStream();
    const message = { role: "assistant", content: [{ type: "text", text: "FAKE branch summary" }], api: model.api, provider: model.provider, model: model.id, timestamp: Date.now(), usage: zeroUsage, stopReason: "stop" };
    events.push({ type: "done", reason: "stop", message });
    events.end();
    return events;
  };
  const runtime = await sdk.ModelRuntime.create({ modelsPath: null, refreshOnCreate: false, credentials: {
    read: async () => undefined, list: async () => [], modify: async () => assert.fail(), delete: async () => assert.fail(),
  } });
  runtime.registerNativeProvider({ id: model.provider, name: "FAKE", getModels: () => [model], stream, streamSimple: stream,
    auth: { apiKey: { name: "FAKE", resolve: async () => ({ auth: { apiKey: "not-a-credential" } }) } } });
  await runtime.refresh({ providers: [model.provider], allowNetwork: false });
  const settings = sdk.SettingsManager.inMemory({ retry: { enabled: false }, compaction: { enabled: false }, cacheWarming: "off" });
  const loader = new sdk.DefaultResourceLoader({ cwd: dir, agentDir: dir, settingsManager: settings,
    noExtensions: true, noSkills: true, noThemes: true, noPromptTemplates: true, noContextFiles: true });
  await loader.reload();
  const { manager, ids } = buildSession(sdk, dir);
  const { session } = await sdk.createAgentSession({ cwd: dir, agentDir: dir, resourceLoader: loader, settingsManager: settings,
    sessionManager: manager.forSession(), modelRuntime: runtime, model, noTools: "all" });
  t.after(() => session.dispose());
  await session.bindExtensions({ mode: "rpc", onError: e => assert.fail(JSON.stringify(e)) });

  const toUser = await session.navigateTree(ids.u1);
  assert.equal(toUser.editorText, bigText, "the editor gets the summarized user message whole");
  const back = await session.navigateTree(ids.a2);
  assert.equal(back.cancelled, false);
  const stats = session.getSessionStats();
  assert.deepEqual([stats.userMessages, stats.assistantMessages, stats.toolResults, stats.toolCalls, stats.totalMessages], [2, 2, 1, 1, 5],
    "session stats still count summarized entries from their skeletons");
  assert.ok(!session.messages.some(m => textOf(m).includes(NEEDLE)), "back on the compacted branch, context excludes the summarized payload");

  summarizationRequests.length = 0;
  const summarized = await session.navigateTree(ids.u1, { summarize: true });
  assert.ok(summarized.summaryEntry?.summary.includes("FAKE branch summary"), JSON.stringify(summarized));
  assert.ok(summarizationRequests.some(body => body.includes(NEEDLE)), "the summarizer was given the summarized payload, not a skeleton");
  assert.ok(retainedBytes(manager) >= Buffer.byteLength(bigText), "the navigated-to branch is live context again");
});

test("shepherd-children forkSession snapshots a compacted parent whole and leaves it released", { timeout: 60000 }, async t => {
  const sdk = await import(pathToFileURL(path.join(pkg, "dist/index.js")));
  const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
  const require = createRequire(path.join(pkg, "package.json"));
  const { createJiti } = require("jiti");
  const jiti = createJiti(import.meta.url, { alias: {
    "@earendil-works/pi-coding-agent": path.join(pkg, "dist/index.js"),
    "@earendil-works/pi-tui": path.join(pkg, "node_modules/@earendil-works/pi-tui/dist/index.js"),
    "@earendil-works/pi-ai": path.join(pkg, "node_modules/@earendil-works/pi-ai/dist/index.js"),
    typebox: path.join(pkg, "node_modules/typebox/build/index.mjs"),
  } });
  const children = await jiti.import(path.join(repoRoot, "Extensions/shepherd-children.ts"));
  const dir = path.join(root, "children-fork");
  fs.mkdirSync(dir, { recursive: true });
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const { manager, ids, file } = buildSession(sdk, dir);
  const before = fs.readFileSync(file);
  const output = path.join(dir, "child.jsonl");
  children.forkSession(manager, dir, output);
  const snapshot = fs.readFileSync(output, "utf8");
  assert.ok(snapshot.includes(NEEDLE) && snapshot.includes(signature) && snapshot.includes(imageData.slice(0, 200)),
    "the child's session file holds the summarized entries whole");
  assert.deepEqual(fs.readFileSync(file), before, "the parent file is untouched");
  assert.ok(retainedBytes(manager) < 50000, "the parent still holds only skeletons after the snapshot");
  assert.ok(ids.u1 && manager.getEntry(ids.u1).message.content[0].text === "");
});

test("RPC history, images, entries, tree and fork across a compaction boundary", { timeout: 90000 }, async t => {
  await withPi(t, {}, async pi => {
    const timestamp = new Date().toISOString(), sessionPath = path.join(pi.dir, "sessions", "compacted.jsonl");
    const usage = zeroUsage;
    const rows = [
      { type: "session", version: 3, id: "compacted", timestamp, cwd: pi.work },
      { type: "message", id: "u1", parentId: null, timestamp, message: { role: "user", content: [{ type: "text", text: bigText }, { type: "image", mimeType: "image/png", data: imageData }], timestamp: 1 } },
      { type: "message", id: "a1", parentId: "u1", timestamp, message: { role: "assistant", content: [{ type: "thinking", thinking: "r", thinkingSignature: signature }, { type: "toolCall", id: "c1", name: "bash", arguments: { command: bigText } }], api: "openai-completions", provider: "p", model: "mod", usage, stopReason: "toolUse", timestamp: 2 } },
      { type: "message", id: "t1", parentId: "a1", timestamp, message: { role: "toolResult", toolCallId: "c1", toolName: "bash", content: [{ type: "text", text: bigText }, { type: "image", mimeType: "image/png", data: imageData }], isError: false, timestamp: 3 } },
      { type: "compaction", id: "cmp", parentId: "t1", timestamp, summary: "summary of the first turn", firstKeptEntryId: "u2", tokensBefore: 999 },
      { type: "message", id: "u2", parentId: "cmp", timestamp, message: { role: "user", content: "after compaction", timestamp: 4 } },
      { type: "message", id: "a2", parentId: "u2", timestamp, message: { role: "assistant", content: [{ type: "text", text: "kept reply" }], api: "openai-completions", provider: "p", model: "mod", usage, stopReason: "stop", timestamp: 5 } },
    ];
    fs.mkdirSync(path.dirname(sessionPath), { recursive: true });
    fs.writeFileSync(sessionPath, rows.map(r => JSON.stringify(r)).join("\n") + "\n");
    assert.equal((await pi.request({ type: "switch_session", sessionPath })).success, true);

    const whole = (await pi.request({ type: "get_messages", history: true, images: "refs" })).data.messages;
    assert.equal(textOf(whole[0]), bigText, "whole history carries the summarized user text");
    assert.equal(whole[0].content.find(b => b.type === "image")?.sha256, sha256(imageBytes));
    assert.equal(whole.find(m => m.role === "assistant").content.find(b => b.type === "thinking").thinkingSignature, signature,
      "whole history carries the summarized thinking signature");
    assert.ok(whole.some(m => m.role === "compactionSummary" && m.summary === "summary of the first turn"));

    const image = await pi.request({ type: "get_image", sha256: sha256(imageBytes) });
    assert.equal(image.data?.data, imageData, "get_image returns a summarized image's bytes");

    const pages = [];
    let after;
    do {
      const reply = await pi.request({ type: "get_messages", history: true, images: "refs", maxBytes: 60000, after });
      assert.equal(reply.success, true, JSON.stringify(reply));
      pages.push(reply.data.messages);
      after = reply.data.next;
    } while (after);
    assert.ok(pages.length >= 2, `${pages.length} pages`);
    assert.deepEqual(pages.flat(), whole, "paged history joins up to the whole history across the compaction");

    const entries = (await pi.request({ type: "get_entries" })).data.entries;
    assert.equal(textOf(entries.find(e => e.id === "u1").message), bigText, "get_entries returns full entries");
    const treeIds = [];
    const walk = nodes => nodes.forEach(node => { treeIds.push([node.entry.id, node.entry.parentId]); walk(node.children); });
    walk((await pi.request({ type: "get_tree" })).data.tree);
    assert.deepEqual(treeIds[0], ["u1", null]);
    assert.ok(treeIds.some(([id, parent]) => id === "cmp" && parent === "t1"), "tree links across the compaction survive");

    const forked = await pi.request({ type: "fork", entryId: "u2" });
    assert.equal(forked.success, true, JSON.stringify(forked));
    const forkHistory = (await pi.request({ type: "get_messages", history: true, images: "refs" })).data.messages;
    assert.equal(textOf(forkHistory[0]), bigText, "the forked session starts from the summarized entries, whole");
    // Forking before u2 lands on its parent, the compaction entry: the fork holds the whole pre-compaction branch.
    assert.equal(forkHistory.length, 4);
    assert.equal(textOf(forkHistory[2]), bigText);
    assert.equal(forkHistory.at(-1).role, "compactionSummary");
  });
});
