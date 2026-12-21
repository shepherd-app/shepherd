import "./hermetic-env.mjs";
import { scratchHome } from "./hermetic-env.mjs";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdtempSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import test from "node:test";
import { createRecovery, recoveryExtension, recoveryWireValue } from "../../Extensions/shepherd-pi/recovery.mjs";

const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to the upstream Pi package");
for (const key of Object.keys(process.env)) if (!["HOME", "PATH", "TMPDIR", "NODE_TEST_CONTEXT"].includes(key)) delete process.env[key];
Object.assign(process.env, { PI_CODING_AGENT_DIR: scratchHome, PI_OFFLINE: "1", PI_TELEMETRY: "0", PI_SKIP_VERSION_CHECK: "1" });
const sdks = await Promise.all(["dist/index.js", "dist/bundle/index.js"].map(async entry =>
  ({ entry, sdk: await import(pathToFileURL(join(pkg, entry))) })));
function stockTest(name, run) {
  for (const { entry, sdk } of sdks) test(`${entry}: ${name}`, { timeout: 10000 }, t => run(t, sdk));
}
const cost = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 };
const model = { provider: "fixture", name: "fixture", id: "fixture", api: "openai-completions", baseUrl: "http://127.0.0.1:1/unused",
  reasoning: false, input: ["text"], contextWindow: 64000, maxTokens: 4096, cost };
const failure = { stopReason: "error", errorMessage: "fixture disconnect" };
const call = { stopReason: "toolUse", content: [{ type: "toolCall", id: "tool-1", name: "effect", arguments: {} }] };

async function fixture(t, sdk, responses, { retry = { enabled: false }, force = false, beforeSettle, noTools = false, onEvent } = {}) {
  const dir = mkdtempSync(join(scratchHome, "fixture-"));
  const requests = [], events = [];
  let effects = 0;
  const stream = (model, context) => {
    requests.push(structuredClone(context));
    const message = { role: "assistant", content: [{ type: "text", text: "answer" }], api: model.api, provider: model.provider,
      model: model.id, timestamp: requests.length, usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost },
      stopReason: "stop", ...responses.shift() };
    return { async *[Symbol.asyncIterator]() {
      yield message.stopReason === "error" ? { type: "error", reason: "error", error: message } : { type: "done", reason: message.stopReason, message };
    }, result: async () => message };
  };
  const runtime = await sdk.ModelRuntime.create({ modelsPath: null, refreshOnCreate: false, credentials: {
    read: async () => undefined, list: async () => [], modify: async () => assert.fail(), delete: async () => assert.fail(),
  } });
  runtime.registerNativeProvider({ id: model.provider, name: "fixture", getModels: () => [model], stream, streamSimple: stream,
    auth: { apiKey: { name: "fixture", resolve: async () => ({ auth: { apiKey: "fake" } }) } } });
  await runtime.refresh({ providers: [model.provider], allowNetwork: false });
  const settings = sdk.SettingsManager.inMemory({ retry, compaction: { enabled: false }, cacheWarming: "off" });
  async function open(manager = sdk.SessionManager.create(dir, join(dir, "sessions"))) {
    const loader = new sdk.DefaultResourceLoader({ cwd: dir, agentDir: dir, settingsManager: settings, noExtensions: true,
      noSkills: true, noThemes: true, noPromptTemplates: true, noContextFiles: true, extensionFactories: [recoveryExtension, pi => {
        if (beforeSettle) pi.on("agent_before_settle", beforeSettle);
        pi.on("before_agent_start", event => {
          if (force) return { systemPrompt: "ephemeral override" };
          event.systemPromptOptions.promptGuidelines.push("fixture guideline");
        });
        if (!noTools) pi.registerTool({ name: "effect", label: "effect", description: "fixture effect", parameters: { type: "object", properties: {} },
          async execute() { effects++; return { content: [{ type: "text", text: "completed" }] }; } });
      }] });
    await loader.reload();
    const { session } = await sdk.createAgentSession({ cwd: dir, agentDir: dir, resourceLoader: loader, settingsManager: settings,
      sessionManager: manager, modelRuntime: runtime, model, ...(noTools ? { noTools: "all" } : { tools: ["effect"] }) });
    const settled = Promise.withResolvers();
    const recovery = createRecovery({ sdk, session, cwd: dir, emit(event) {
      events.push(event);
      onEvent?.(event);
      if (event.type === "agent_settled") settled.resolve();
    } });
    session.subscribe(event => events.push(event));
    await session.bindExtensions({ mode: "rpc", onError: e => assert.fail(JSON.stringify(e)) });
    const close = () => { recovery.dispose(); session.dispose(); };
    t.after(close);
    return { session, recovery, manager, requests, events, open, close, settled: settled.promise, get effects() { return effects; } };
  }
  return open();
}

stockTest("manual continuation keeps exact prompt, tool results, history and idempotent receipt", async (t, sdk) => {
  const f = await fixture(t, sdk, [call, failure, {}]);
  await f.session.prompt("one real user");
  const { checkpoint } = f.recovery.getRecoveryState();
  assert(checkpoint, JSON.stringify(f.recovery.getRecoveryState()));
  const id = randomUUID();
  const before = structuredClone(f.manager.getEntries());
  const accepted = f.recovery.recoverCheckpoint(checkpoint.token, id);
  assert.equal(accepted.state, "accepted");
  assert.equal(f.recovery.getRecoveryState().refusal, "recovery_busy");
  assert.deepEqual(f.recovery.recoverCheckpoint(checkpoint.token, id), accepted);
  await f.settled;
  assert.equal(f.recovery.getRecoveryOperation(id).state, "settled");
  assert.equal(f.recovery.recoverCheckpoint(checkpoint.token, id.toUpperCase()).state, "settled");
  assert.throws(() => f.recovery.resumeSession(checkpoint.token, id), /operation_conflict/);
  assert.equal(f.requests.length, 3);
  assert.equal(f.effects, 1);
  assert.deepEqual(f.requests[2].messages, f.requests[1].messages);
  assert(JSON.stringify(f.requests[2]).includes("fixture guideline"));
  assert.deepEqual(f.manager.getEntries().slice(0, before.length), before);
  assert.equal(f.recovery.getRecoveryTranscript().filter(m => m.role === "user").length, 1);
  assert.equal(f.recovery.getRecoveryTranscript().filter(m => m.stopReason === "error").length, 1);
  assert.equal(f.recovery.getRestartRecovery().refusal, "recovery_completed");
});

stockTest("reopening reacquires executable authority without replaying effects", async (t, sdk) => {
  const f = await fixture(t, sdk, [call, failure, {}]);
  await f.session.prompt("actual input");
  const prior = f.recovery.getRestartRecovery().checkpoint;
  const file = f.manager.getSessionFile();
  f.close();
  const reopened = await f.open(sdk.SessionManager.open(file));
  assert.equal(reopened.recovery.getRecoveryState().refusal, "recovery_context_changed");
  const { checkpoint } = reopened.recovery.getRestartRecovery();
  assert.equal(checkpoint.fence, prior.fence);
  assert.notEqual(checkpoint.token, prior.token);
  assert.throws(() => reopened.recovery.resumeSession(prior.token, randomUUID()), /stale/);
  const id = randomUUID();
  reopened.recovery.resumeSession(checkpoint.token, id);
  await reopened.settled;
  assert.equal(reopened.recovery.getRecoveryOperation(id).state, "settled");
  assert.equal(reopened.requests.length, 3);
  assert.equal(reopened.effects, 1);
  assert.equal(reopened.requests.at(-1).messages.filter(m => m.role === "user").length, 1);
  assert.equal(reopened.requests.at(-1).messages.filter(m => m.role === "toolResult").length, 1);
});

stockTest("thinking-only completion uses Pi's bounded retry with no extra input", async (t, sdk) => {
  const empty = { content: [{ type: "thinking", thinking: "private" }, { type: "text", text: "  " }] };
  const f = await fixture(t, sdk, [call, empty, empty, empty, empty], { retry: { enabled: true, baseDelayMs: 1 } });
  await f.session.prompt("one input");
  assert.equal(f.requests.length, 5);
  assert.deepEqual(f.events.filter(e => e.type === "auto_retry_start").map(e => e.attempt), [1, 2, 3]);
  const wire = JSON.parse(JSON.stringify(f.events, recoveryWireValue));
  const expected = "The provider returned no answer or tool call. Retry to continue the interrupted turn.";
  assert.equal(wire.findLast(e => e.type === "auto_retry_start").errorMessage, expected);
  assert.equal(wire.findLast(e => e.type === "auto_retry_end").finalError, expected);
  assert.equal(wire.findLast(e => e.type === "message_end").message.errorMessage, expected);
  assert.equal(f.effects, 1);
  assert.equal(f.recovery.getRecoveryTranscript().filter(m => m.role === "user").length, 1);
  assert(f.recovery.getRecoveryState().checkpoint);
});

stockTest("continuation dispatches the child-result settlement boundary exactly once", async (t, sdk) => {
  let waiting = true;
  const f = await fixture(t, sdk, [failure, {}, {}], { beforeSettle(event) {
    if (event.outcome !== "completed" || !waiting) return;
    waiting = false;
    return { entries: [{ type: "custom_message", customType: "child.result", content: "finished child", display: true }], continue: true };
  } });
  await f.session.prompt("one request");
  const id = randomUUID();
  f.recovery.recoverCheckpoint(f.recovery.getRecoveryState().checkpoint.token, id);
  await f.settled;
  assert.equal(f.recovery.getRecoveryOperation(id).state, "settled");
  assert.equal(f.requests.length, 3);
  assert(JSON.stringify(f.requests[2]).includes("finished child"));
  assert.equal(f.recovery.getRecoveryTranscript().filter(m => m.role === "user").length, 1);
});

stockTest("lost terminal receipt stays unknown across reopen and never dispatches twice", async (t, sdk) => {
  const f = await fixture(t, sdk, [failure, failure]);
  await f.session.prompt("request");
  const id = randomUUID();
  const { token } = f.recovery.getRecoveryState().checkpoint;
  f.recovery.recoverCheckpoint(token, id);
  f.recovery.invalidate();
  await f.settled;
  assert.equal(f.recovery.getRecoveryOperation(id).state, "unknown");
  const file = f.manager.getSessionFile();
  f.close();
  const reopened = await f.open(sdk.SessionManager.open(file));
  assert.equal(reopened.recovery.recoverCheckpoint(token, id).state, "unknown");
  assert.equal(reopened.recovery.getRestartRecovery().refusal, "recovery_unknown");
  assert.equal(reopened.recovery.getRecoveryState().refusal, "recovery_unknown");
  assert.equal(f.requests.length, 2);
});

stockTest("Stop during a manual continuation's empty-response backoff cancels delivery", async (t, sdk) => {
  const backoff = Promise.withResolvers();
  const f = await fixture(t, sdk, [failure, { content: [], stopReason: "length" }], {
    retry: { enabled: true, baseDelayMs: 60000 },
    onEvent: event => { if (event.type === "auto_retry_start") backoff.resolve(); },
  });
  await f.session.prompt("one input");
  const id = randomUUID();
  f.recovery.recoverCheckpoint(f.recovery.getRecoveryState().checkpoint.token, id);
  await backoff.promise;
  await f.recovery.abort();
  assert.equal(f.requests.length, 2);
  assert.equal(f.events.findLast(e => e.type === "auto_retry_end").success, false);
  assert.equal(f.recovery.getRecoveryOperation(id).state, "settled");
  assert(f.recovery.getRecoveryState().checkpoint);
});

stockTest("tool-free failure can be resumed after compaction and reopen without losing the original", async (t, sdk) => {
  const f = await fixture(t, sdk, [{}, failure, {}], { noTools: true });
  await f.session.prompt("earlier context");
  await f.session.prompt("actual request");
  const original = f.recovery.getRecoveryState().checkpoint;
  const request = f.manager.getBranch().findLast(e => e.message?.role === "user");
  f.manager.appendCompaction("earlier summary", request.id, 1000);
  const file = f.manager.getSessionFile();
  f.close();
  const reopened = await f.open(sdk.SessionManager.open(file));
  const { checkpoint } = reopened.recovery.getRecoveryState();
  assert(checkpoint, JSON.stringify(reopened.recovery.getRecoveryState()));
  assert.notEqual(checkpoint.token, original.token);
  assert.equal(checkpoint.failedEntryID, original.failedEntryID);
  const id = randomUUID();
  reopened.recovery.recoverCheckpoint(checkpoint.token, id);
  await reopened.settled;
  assert.equal(reopened.recovery.getRecoveryOperation(id).state, "settled");
  assert.equal(reopened.requests.length, 3);
  assert.equal(reopened.recovery.getRecoveryTranscript().filter(m => m.role === "user").length, 2);
  assert.equal(reopened.recovery.getRecoveryTranscript().filter(m => m.stopReason === "error").length, 1);
  assert(!reopened.requests[2].messages.some(m => m.stopReason === "error"));
});

stockTest("forced prompts and uncertain tool execution fail closed", async (t, sdk) => {
  const f = await fixture(t, sdk, [failure], { force: true });
  await f.session.prompt("request");
  assert.equal(f.recovery.getRecoveryState().refusal, "recovery_context_changed");
  assert.throws(() => f.recovery.recoverCheckpoint("a".repeat(64), randomUUID()), /context_changed/);
  f.manager.appendMessage({ role: "assistant", ...call, timestamp: 123 });
  f.manager.appendMessage({ role: "user", content: "new input", timestamp: 124 });
  assert.equal(f.recovery.getRestartRecovery().refusal, "recovery_uncertain_tool");
  assert.equal(f.requests.length, 1);
});
