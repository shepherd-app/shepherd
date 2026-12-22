import "./hermetic-env.mjs";
import { scratchHome } from "./hermetic-env.mjs";
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { test } from "node:test";
import { pathToFileURL } from "node:url";
import { historyManager, historyCommand, historySettings, historyExtension } from "../../Extensions/shepherd-pi/history.mjs";

const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to the stock SDK");
const sdk = await import(pathToFileURL(path.join(pkg, "dist/index.js")));
const ai = await import(pathToFileURL(path.join(pkg, "node_modules/@earendil-works/pi-ai/dist/index.js")));
const user = content => ({ role: "user", content, timestamp: 1 });
const usage = { input: 10, output: 1, totalTokens: 11, cacheRead: 0, cacheWrite: 0,
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };

function persisted() {
    const dir = fs.mkdtempSync(path.join(scratchHome, "history-"));
    return historyManager(sdk, sdk.SessionManager.create(dir, dir));
}

test("Pi history pages hydrate split UTF-8, images and appended entries without changing the model projection", () => {
    const manager = persisted();
    const session = { sessionManager: manager.forSession() };
    const rpc = command => historyCommand(sdk, session, command);
    const content = "🙂".repeat(310000);
    const image = { type: "image", data: Buffer.from("example").toString("base64"), mimeType: "image/png" };
    const id = manager.appendMessage(user([{ type: "text", text: content }, image]));
    const kept = manager.appendMessage(user("kept"));
    manager.appendCompaction("checkpoint", kept, 1000);
    const tail = manager.appendCustomEntry("fixture", { flag: true });
    manager.appendLabelChange(kept, "bookmark");
    const query = { type: "get_messages", history: true, images: "refs" };
    const first = rpc({ ...query, maxBytes: 200 });
    assert.equal(first.next, id);
    assert.equal(first.messages[0].content[0].text, content);
    const ref = first.messages[0].content[1];
    assert.equal(ref.data, undefined);
    assert.deepEqual(rpc({ type: "get_image", sha256: ref.sha256 }), { mimeType: image.mimeType, data: image.data });
    assert.throws(() => rpc({ type: "get_image", sha256: "missing" }), /image_not_found/);
    assert.deepEqual(first.messages.concat(rpc({ ...query, maxBytes: 5000, after: id }).messages), rpc(query).messages);
    assert.throws(() => rpc({ ...query, maxBytes: 1, after: "moved" }), /history_changed/);
    assert.deepEqual(rpc({ type: "get_entries", since: tail }).entries.map(e => e.type), ["label"]);
    const stock = sdk.SessionManager.open(manager.getSessionFile());
    assert.equal(stock.getLabel(kept), "bookmark");
    assert.deepEqual(manager.buildSessionContext(), stock.buildSessionContext());
    assert.equal(manager.getEntry(id).message.content[0].text, "");
    assert.equal(JSON.stringify(manager.getHydratedBranch()), JSON.stringify(stock.getBranch()));
});

test("a missing backing file cannot produce a partial fork or a new file containing only the tail", () => {
    const manager = persisted();
    const id = manager.appendMessage(user("original"));
    const kept = manager.appendMessage(user("kept"));
    const leaf = manager.appendCompaction("checkpoint", kept, 1000);
    const file = manager.getSessionFile();
    fs.renameSync(file, file + ".saved");
    assert.throws(() => manager.createBranchedSession(id), /unavailable/);
    assert.throws(() => manager.branch(id), /unavailable/);
    assert.throws(() => manager.appendMessage(user("unwritten")), /ENOENT/);
    assert.equal(manager.getLeafId(), leaf);
    assert.equal(fs.existsSync(file), false);
    fs.renameSync(file + ".saved", file);
    manager.branch(id);
    assert.equal(manager.buildSessionContext().messages[0].content, "original");
});

test("stock session compaction persists one rolling summary through the supported extension hook", async t => {
    const manager = persisted();
    const dir = manager.getCwd();
    const model = { api: "openai-completions", id: "fixture", provider: "history-fixture", name: "Fixture",
        input: ["text"], contextWindow: 64000, maxTokens: 4096, reasoning: false, cost: usage.cost,
        baseUrl: "http://127.0.0.1:1/unused" };
    const runtime = await sdk.ModelRuntime.create({ modelsPath: null, refreshOnCreate: false, credentials: {
        read: async () => undefined, list: async () => [], modify: async () => assert.fail(), delete: async () => assert.fail(),
    } });
    const prompts = [];
    const stream = (_, context) => {
        prompts.push(context.messages.find(m => m.role === "user").content[0].text);
        const events = ai.createAssistantMessageEventStream();
        const message = { role: "assistant", model: model.id, api: model.api, provider: model.provider,
            timestamp: 2, stopReason: "stop", usage, content: [{ type: "text", text: `progress-${prompts.length}` }] };
        events.push({ type: "done", reason: "stop", message });
        events.end();
        return events;
    };
    runtime.registerNativeProvider({ id: model.provider, name: "Fixture", getModels: () => [model], stream, streamSimple: stream,
        auth: { apiKey: { name: "Fixture", resolve: async () => ({ auth: { apiKey: "fixture-only" } }) } } });
    await runtime.refresh({ providers: [model.provider], allowNetwork: false });
    manager.appendMessage(user("<conversation>\n" + "🙂".repeat(100000) + "\n</conversation>"));
    const latest = manager.appendMessage(user("Latest decision"));
    const compaction = { enabled: false, keepRecentTokens: 16000 };
    const settingsManager = sdk.SettingsManager.inMemory({ retry: { enabled: false }, compaction, cacheWarming: "off" });
    const loader = new sdk.DefaultResourceLoader({ cwd: dir, agentDir: dir, settingsManager, noExtensions: true,
        noSkills: true, noThemes: true, noPromptTemplates: true, noContextFiles: true,
        extensionFactories: [historyExtension(sdk, ai, () => session)] });
    await loader.reload();
    const { session } = await sdk.createAgentSession({ cwd: dir, agentDir: dir, resourceLoader: loader,
        sessionManager: manager.forSession(), settingsManager: historySettings(sdk, () => manager, settingsManager),
        model, modelRuntime: runtime, noTools: "all" });
    t.after(() => session.dispose());
    await session.bindExtensions({ mode: "rpc", onError: e => assert.fail(JSON.stringify(e)) });
    await session.compact("keep decisions");
    assert.equal(settingsManager.getCompactionSettings(model).keepRecentTokens, 16000, "the original settings are unchanged");
    assert.ok(prompts.length > 1);
    assert.ok(prompts.every(p => p.includes("keep decisions") && p.isWellFormed() && Buffer.byteLength(p) < 128000));
    assert.ok(prompts[1].includes("progress-1"));
    const checkpoints = sdk.SessionManager.open(manager.getSessionFile()).getEntries().filter(e => e.type === "compaction");
    assert.equal(checkpoints.length, 1);
    assert.equal(checkpoints[0].firstKeptEntryId, latest);
    assert.equal(checkpoints[0].fromHook, false, "Pi still carries its native file operations into the next checkpoint");
    assert.equal(checkpoints[0].usage.totalTokens, usage.totalTokens * prompts.length);
    assert.ok(checkpoints[0].summary.includes(`progress-${prompts.length}`));
    const output = manager.exportToJsonl(session, path.join(dir, "export.jsonl"));
    assert.ok(fs.readFileSync(output, "utf8").includes("🙂".repeat(100000)));
    assert.equal(session.sessionManager.getBranch()[0].message.content, "", "export does not retain full payloads");
});
