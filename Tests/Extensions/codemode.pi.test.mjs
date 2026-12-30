// Native Pi codemode under Shepherd's global/project settings, using only a loopback fake provider.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { createRequire } from "node:module";
import { withPi, script, until } from "./fixtures/pi-rpc-harness.mjs";
import { fakeShepherd } from "./fixtures/fake-shepherd.mjs";

const status = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../Extensions/shepherd-status.ts");
const setting = (on) => ({
  extensions: ["-builtin:mcp", "-builtin:tool-search", "-builtin:codemode"],
  codemode: { enabled: on },
});
const hosted = {
  args: ["-e", status],
  env: { SHEPHERD_AGENT_ID: "codemode-test", SHEPHERD_SOCKET: "/tmp/shepherd-codemode-test-missing.sock" },
};
const tool = (code) => ({ tool: { name: "codemode", arguments: { code } } });
const require = createRequire(path.join(process.env.PI_PACKAGE_DIR, "package.json"));
const { createJiti } = require("jiti");
const sdk = ["dist/index.js", "dist/bundle/index.js"].map((p) => path.join(process.env.PI_PACKAGE_DIR, p)).find(fs.existsSync);
const CONFIG_DIR_NAME = ".shepherd";
const jiti = createJiti(import.meta.url, { alias: { "@earendil-works/pi-coding-agent": sdk } });
const { boundedCodemodeSource } = await jiti.import(status);

test("native codemode in global defaults does not change implicit child capabilities", async () => {
  const config = await jiti.import(path.join(path.dirname(status), "shepherd-children-config.ts"));
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-child-codemode-"));
  const previous = process.env.PI_CODING_AGENT_DIR;
  process.env.PI_CODING_AGENT_DIR = path.join(dir, "pi");
  fs.mkdirSync(process.env.PI_CODING_AGENT_DIR);
  try {
    const file = path.join(process.env.PI_CODING_AGENT_DIR, "settings.json");
    fs.writeFileSync(file, JSON.stringify(setting(true)));
    assert.deepEqual(config.defaultChildTools(dir), ["read", "bash", "edit", "write"]);
    fs.writeFileSync(file, JSON.stringify({ ...setting(true), defaultTools: ["read"] }));
    assert.deepEqual(config.defaultChildTools(dir), ["read"]);
  } finally {
    if (previous === undefined) delete process.env.PI_CODING_AGENT_DIR; else process.env.PI_CODING_AGENT_DIR = previous;
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

for (const defaultTools of [["read"], ["codemode", "+grep"], []]) {
  test(`codemode preserves a restricted tool selection ${JSON.stringify(defaultTools)}`, async (t) => {
    await withPi(t, {
      ...hosted, settings: { ...setting(true), defaultTools },
      onRequest: script([tool('return {read:"read" in tools,bash:"bash" in tools,grep:"grep" in tools}')]),
    }, async (pi) => {
      const turn = await pi.prompt();
      const end = pi.toolEvents(turn.events).find((e) => e.type === "tool_execution_end" && e.toolName === "codemode");
      const expected = { read: defaultTools.includes("read"), bash: false, grep: defaultTools.includes("+grep") };
      assert.equal(end?.isError, false, JSON.stringify(end));
      assert.deepEqual(JSON.parse(end.result.content.at(-1).text), expected);
      assert.deepEqual(JSON.parse(fs.readFileSync(path.join(pi.home, "settings.json"))).defaultTools, defaultTools);
    });
  });
}

test("every script has a deadline and a model cannot raise or remove it", () => {
  assert.equal(boundedCodemodeSource("return 1"), '// @options: {"timeout_ms":300000}\nreturn 1');
  assert.equal(boundedCodemodeSource('// @options: {"timeout_ms":900000,"max_output_tokens":100}\nreturn 1'), '// @options: {"timeout_ms":300000,"max_output_tokens":100}\nreturn 1');
  assert.equal(boundedCodemodeSource('// @options: {"timeout_ms":10}\nreturn 1'), '// @options: {"timeout_ms":10}\nreturn 1');
  for (const timeout of [0, -1, "100", 1.5]) assert.throws(() => boundedCodemodeSource(`// @options: ${JSON.stringify({timeout_ms: timeout})}\nreturn 1`));
});

for (const [code, expected] of [
  ['// @options: {"timeout_ms":20}\nwhile (true) {}', /timed out/],
  ['return models.generateImages({provider:"another-provider",id:"image"}, {input: []})', /models.*not defined/],
]) {
  test(`native sandbox rejects ${code.split("\n").at(-1)}`, { timeout: 60000 }, async (t) => {
    await withPi(t, { ...hosted, settings: setting(true), onRequest: script([tool(code)]) }, async (pi) => {
      const turn = await pi.prompt();
      const end = pi.toolEvents(turn.events).find((e) => e.type === "tool_execution_end" && e.toolName === "codemode");
      assert.equal(end?.isError, true);
      assert.match(JSON.stringify(end?.result?.content), expected);
    });
  });
}

test("the native script stops at 128 tool calls and still honors blocking hooks", { timeout: 60000 }, async (t) => {
  const extension = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "fixtures/codemode-tools.ts");
  await withPi(t, {
    ...hosted, args: [...hosted.args, "-e", extension], settings: setting(true),
    onRequest: script([tool('for (let i=0;i<129;i++) await tools.ping({});'), tool('await tools.blocked({});')]),
  }, async (pi) => {
    const turn = await pi.prompt();
    const calls = pi.toolEvents(turn.events).filter((e) => e.type === "tool_execution_start" && e.toolName === "ping");
    assert.equal(calls.length, 128);
    const ends = pi.toolEvents(turn.events).filter((e) => e.type === "tool_execution_end" && e.toolName === "codemode");
    assert.equal(ends.length, 2);
    assert.match(JSON.stringify(ends[0].result), /128 tool calls/);
    assert.match(JSON.stringify(ends[1].result), /approval denied/);
    assert.doesNotMatch(JSON.stringify(ends[1].result.content), /EXECUTED BLOCKED TOOL/);
  });
});

for (const [global, project, trusted, expected] of [
  [true, undefined, true, true], [false, undefined, true, false],
  [true, false, true, false], [false, true, true, true],
  [true, false, false, true], [false, true, false, false],
]) {
  test(`codemode global=${global}, project=${project}, trusted=${trusted} exposes ${expected}`, { timeout: 60000 }, async (t) => {
    await withPi(t, {
      ...hosted,
      settings: setting(global), args: [...hosted.args, trusted ? "--approve" : "--no-approve"],
      project: (_, work) => {
        if (project === undefined) return;
        fs.mkdirSync(path.join(work, CONFIG_DIR_NAME));
        fs.writeFileSync(path.join(work, CONFIG_DIR_NAME, "settings.json"), JSON.stringify(setting(project)));
      },
    }, async (pi) => {
      const sent = await pi.promptSent();
      assert.equal(sent.tools.includes("codemode"), expected);
      for (const name of ["read", "bash", "edit", "write"]) assert.ok(sent.tools.includes(name), `${name} stays directly callable`);
    });
  });
}

for (const enabled of [false, true]) {
  test(`a manually enabled bare built-in cannot bypass the hosted setting or model restrictions: ${enabled}`, { timeout: 60000 }, async (t) => {
    await withPi(t, {
      ...hosted, args: [...hosted.args, "--approve"], settings: setting(enabled),
      files: (_, work) => ({[path.join(work, CONFIG_DIR_NAME, "settings.json")]: JSON.stringify({extensions: ["+builtin:codemode"], defaultTools: ["+codemode"]})}),
      onRequest: script([tool('return await models.list({})')]),
    }, async (pi) => {
      const turn = await pi.prompt();
      assert.equal(turn.requests[0].tools.includes("codemode"), enabled);
      const end = turn.events.find((e) => e.type === "tool_execution_end" && e.toolName === "codemode");
      assert.ok(end.isError);
      assert.match(JSON.stringify(end.result), enabled ? /models.*(not defined|undefined)/ : /Tool codemode not found/);
    });
  });
}

test("native scripts call tools, preserve bounded nested metadata, and return only selected output", { timeout: 60000 }, async (t) => {
  await withPi(t, {
    ...hosted,
    settings: setting(true),
    files: (_, work) => ({ [path.join(work, "example.txt")]: "first\nintermediate-result-not-returned\n" }),
    onRequest: script([tool('const text = await tools.read({path: "example.txt"}); return text.split("\\n")[0];')]),
  }, async (pi) => {
    const turn = await pi.prompt();
    const end = pi.toolEvents(turn.events).find((e) => e.type === "tool_execution_end" && e.toolName === "codemode");
    assert.equal(end?.isError, false, JSON.stringify(end));
    assert.ok(pi.toolEvents(turn.events).some((e) => e.toolName === "read" && e.parentToolCallId));
    const reply = await pi.request({ type: "get_messages" });
    const result = reply.data.messages.find((m) => m.role === "toolResult" && m.toolName === "codemode");
    assert.deepEqual(result.nestedCalls.calls.map(({id,name,status,arguments:args}) => ({id,name,status,args})),
      [{id: "call_1/1", name: "read", status: "ok", args: {path: "example.txt"}}]);
    const excerpt = result.details.calls[0];
    assert.equal(excerpt.output, "first\nintermediate-result-not-returned\n");
    assert.equal(excerpt.outputTruncated, false);
    assert.ok(excerpt.timestamp >= excerpt.startedAt);
    assert.doesNotMatch(JSON.stringify(turn.requests.at(-1).messages), /intermediate-result-not-returned/);
    assert.match(JSON.stringify(result.content), /first/);
    assert.doesNotMatch(JSON.stringify(result.content), /intermediate-result-not-returned/);
  });
});

test("nested output is persisted as display-only bounded excerpts", { timeout: 60000 }, async (t) => {
  await withPi(t, {
    ...hosted, settings: setting(true),
    files: (_, work) => ({ [path.join(work, "large.txt")]: "🐑".repeat(3000) }),
    onRequest: script([tool('for(let i=0;i<6;i++) await tools.read({path:"large.txt"}); return "done";')]),
  }, async (pi) => {
    const turn = await pi.prompt();
    const reply = await pi.request({ type: "get_messages" });
    const result = reply.data.messages.find((m) => m.role === "toolResult" && m.toolName === "codemode");
    assert.equal(result.nestedCalls.calls.length, 6);
    const excerpts = result.details.calls;
    assert.ok(excerpts.every((c) => Buffer.byteLength(c.output) <= 8192 && c.outputTruncated),
      JSON.stringify(excerpts.map((c) => ({ id: c.id, bytes: Buffer.byteLength(c.output), truncated: c.outputTruncated }))));
    assert.ok(excerpts.reduce((n,c) => n + Buffer.byteLength(c.output),0) <= 32768);
    assert.ok(excerpts.every((c) => !c.output.includes("\uFFFD")));
    assert.doesNotMatch(JSON.stringify(turn.requests.at(-1).messages), /🐑/);
    const sessions = fs.readdirSync(path.join(pi.dir, "sessions")).filter((p) => p.endsWith(".jsonl"));
    assert.ok(sessions.length > 0);
    const saved = sessions.flatMap((p) => fs.readFileSync(path.join(pi.dir,"sessions",p),"utf8").trim().split("\n").map(JSON.parse));
    const persisted = saved.find((entry) => entry.message?.toolCallId === result.toolCallId)?.message;
    assert.deepEqual(persisted?.details?.calls?.map((call) => call.output), excerpts.map((call) => call.output));
  });
});

test("Stop aborts an active native script and its nested tool without continuing it", { timeout: 60000 }, async (t) => {
  await withPi(t, {
    ...hosted,
    settings: setting(true),
    onRequest: script([tool('await tools.bash({command: "sleep 60"}); return "should not finish";')]),
  }, async (pi) => {
    await pi.request({ type: "prompt", message: "run" });
    await until("nested bash starts", () => pi.events.some((e) => e.type === "tool_execution_start" && e.toolName === "bash" && e.parentToolCallId));
    await pi.request({ type: "abort" });
    await until("script settles", () => pi.events.some((e) => e.type === "agent_settled"));
    const end = pi.events.find((e) => e.type === "tool_execution_end" && e.toolName === "codemode");
    assert.equal(end?.isError, true);
    assert.doesNotMatch(JSON.stringify(end?.result?.content), /should not finish/);
  });
});

test("images from a script's nested calls reach the model with its result, at most eight", { timeout: 60000 }, async (t) => {
  const extension = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "fixtures/codemode-tools.ts");
  await withPi(t, {
    ...hosted, args: [...hosted.args, "-e", extension], settings: setting(true), input: ["text", "image"],
    onRequest: script([tool('const a = await tools.snap({ n: 1 }); const b = await tools.snap({ n: 2 }); return a + " / " + b;'),
      tool('for (let i = 0; i < 10; i++) await tools.snap({ n: i }); return "ten";')]),
  }, async (pi) => {
    const turn = await pi.prompt();
    const ends = pi.toolEvents(turn.events).filter((e) => e.type === "tool_execution_end" && e.toolName === "codemode");
    assert.equal(ends.length, 2);
    const [two, ten] = ends.map((end) => end.result.content);
    // The script sees text only (what a nested call resolves to); the images come after its output, as a direct call's would.
    assert.match(two.filter((block) => block.type === "text").map((block) => block.text).join("\n"), /snap 1 \/ snap 2/);
    assert.equal(two.filter((block) => block.type === "image").length, 2);
    assert.equal(ten.filter((block) => block.type === "image").length, 8);
    assert.ok(ten.some((block) => block.type === "text" && block.text === "2 more images from nested calls left out (at most 8 per script)."));
    // And the model is sent them.
    const sent = JSON.stringify(pi.provider.requests.at(-1));
    assert.ok(sent.split("iVBORw0KGgo").length - 1 >= 10, "the next request carries the images");
  });
});

test("a wait called from a script ends before the script's deadline, and a blocking workflow runs in the background", { timeout: 60000 }, async (t) => {
  const { nestedArguments, scriptTimeoutMs } = await jiti.import(status);
  assert.equal(scriptTimeoutMs(boundedCodemodeSource("return 1")), 300_000);
  assert.equal(scriptTimeoutMs(boundedCodemodeSource('// @options: {"timeout_ms": 60000}\nreturn 1')), 60_000);
  assert.deepEqual(nestedArguments("fleet_wait", { id: "j", timeoutSeconds: 600 }, 120_000), { id: "j", timeoutSeconds: 110 });
  assert.deepEqual(nestedArguments("agent_wait", { agentID: "a", timeoutSeconds: 30 }, 120_000), { agentID: "a", timeoutSeconds: 30 }, "a wait that fits is left alone");
  assert.deepEqual(nestedArguments("fleet_wait", { timeoutSeconds: 600 }, 4_000), { timeoutSeconds: 1 });
  assert.deepEqual(nestedArguments("shepherd_workflow", { workflowScript: "x", async: false, timeoutSeconds: 1800 }, 120_000),
    { workflowScript: "x", async: true, timeoutSeconds: 1800 }, "a workflow's timeoutSeconds is its run time, not a wait");
  assert.deepEqual(nestedArguments("browser_open", { url: "u" }, 1_000), { url: "u" });
  const extension = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "fixtures/codemode-tools.ts");
  await withPi(t, {
    ...hosted, args: [...hosted.args, "-e", extension], settings: setting(true),
    onRequest: script([tool('// @options: {"timeout_ms": 60000}\nreturn await tools.hold({ timeoutSeconds: 600 });')]),
  }, async (pi) => {
    const turn = await pi.prompt();
    const end = pi.toolEvents(turn.events).find((e) => e.type === "tool_execution_end" && e.toolName === "codemode");
    const seconds = Number(/timeoutSeconds=(\d+)/.exec(JSON.stringify(end.result))?.[1]);
    assert.ok(seconds >= 45 && seconds <= 50, `the wait was cut to the script's minute: ${seconds}`);
  });
});

test("a hook that stops the agent on a call inside a script ends the turn, as it does on a direct call", { timeout: 60000 }, async (t) => {
  const extension = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "fixtures/codemode-tools.ts");
  await withPi(t, {
    ...hosted, args: [...hosted.args, "-e", extension], settings: setting(true),
    onRequest: script([tool('await tools.halt({}); return "kept going";'), { text: "should not be asked" }]),
  }, async (pi) => {
    const turn = await pi.prompt();
    const end = pi.toolEvents(turn.events).find((e) => e.type === "tool_execution_end" && e.toolName === "codemode");
    assert.match(JSON.stringify(end.result), /A hook stopped the agent/);
    assert.equal(end.result.terminate, true);
    assert.equal(turn.requests.length, 1, "no model request after the stop");
  });
});

test("a script cannot ask the person: its deadline would drop the question", { timeout: 60000 }, async (t) => {
  const ask = path.join(path.dirname(status), "shepherd-ask.ts");
  await withPi(t, {
    ...hosted, args: [...hosted.args, "-e", ask], env: { ...hosted.env, SHEPHERD_EXT_ASK: "1" }, settings: setting(true),
    onRequest: script([tool('return await tools.ask_user({ question: "Keep the data?" });')]),
  }, async (pi) => {
    const turn = await pi.prompt();
    const end = pi.toolEvents(turn.events).find((e) => e.type === "tool_execution_end" && e.toolName === "codemode");
    assert.equal(end?.isError, true);
    assert.match(JSON.stringify(end.result.content), /Call ask_user directly, outside codemode/);
    assert.ok(!turn.events.some((e) => e.type === "extension_ui_request" && e.method === "input"), "no question was opened");
  });
});

test("nested design_show retains its card outside the model's output without a sent reference", { timeout: 60000 }, async (t) => {
  const board = "0D3B2C1A-0000-4000-8000-000000000003";
  const host = await fakeShepherd("sh-show-", (frame) => frame.type === "designShow"
    ? { type: "designReference", answer: { text: "Shown", lookedAt: { payload: board } } } : undefined);
  try {
    await withPi(t, {
      args: [...hosted.args, "-e", path.join(path.dirname(status), "shepherd-design-refs.ts")],
      env: { ...hosted.env, SHEPHERD_SOCKET: host.socketPath, SHEPHERD_DESIGN_TOOLS: "1" },
      settings: setting(true),
      onRequest: script([tool('return await tools.design_show({designID:"d1",path:"A.dc.html"})')]),
    }, async (pi) => {
      const turn = await pi.prompt();
      const reply = await pi.request({ type: "get_messages" });
      const result = reply.data.messages.find((m) => m.role === "toolResult" && m.toolName === "codemode");
      assert.equal(result?.details?.calls?.[0]?.board, board, JSON.stringify(result));
      assert.ok(!JSON.stringify(turn.requests.at(-1).messages).includes(board));
    });
  } finally {
    await host.close();
  }
});
