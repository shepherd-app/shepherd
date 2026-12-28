import "./hermetic-env.mjs";
import { projectConfigHost } from "./fixtures/project-config-host.mjs";
// Native helper launch isolation and actionable errors for missing profiles and providers.
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import * as net from "node:net";
import { createInterface } from "node:readline";
import { children, fixtureParentEnv, harness, providerServer, put, scratchHome, tempDir, until, withEnv } from "./fixtures/children-harness.mjs";

async function withParent(dir, home, fn) {
  const host = await projectConfigHost(path.join(dir, "shepherd.sock"));
  try { return await withEnv(fixtureParentEnv(dir, home), fn); }
  finally { await host.close(); }
}
const run = (dir, extra = {}) => ({ id: "native-x", dir, sessionFile: path.join(dir, "session.jsonl"), model: "custom/m", thinking: "off",
  tools: ["read", "grep"], systemPromptMode: "append", inheritProjectContext: true, skills: [], extensions: [], ...extra });

test("helper speed is authorized per assignment for Codex direct starts and workflows", { timeout: 15000 }, async () => {
  const dir = tempDir("speed-codex"), env = fixtureParentEnv(dir, scratchHome(dir)), requests = [];
  const file = path.join(dir, "codex-args.jsonl"), model = "codex:openai/gpt-fixture";
  // An engine that lists Fast but silently starts Standard must never receive the Fast task.
  const script = `
    const fs = require("fs");
    const path = require("path");
    fs.appendFileSync("codex-args.jsonl", JSON.stringify({ argv: process.argv, tier: process.env.SHEPHERD_CODEX_SERVICE_TIER,
      requireFast: process.env.SHEPHERD_CODEX_REQUIRE_FAST, model: process.env.SHEPHERD_CODEX_MODEL,
      thinking: process.env.SHEPHERD_CODEX_THINKING })+"\\n");
    const model = { provider: "openai", id: "gpt-fixture", serviceTiers: ["standard", "fast"] };
    const sessionFile = path.join(process.env.SHEPHERD_CODEX_CHILD_DIR, "sessions/session.harness-transcript");
    console.log(JSON.stringify({ type: "extension_ui_request", method: "notify", message: JSON.stringify({ shepherdChildTools: ["read", "grep"] }) }));
    require("readline").createInterface({ input: process.stdin }).on("line", line => {
      const { id, type, message } = JSON.parse(line);
      if (type === "prompt") { fs.appendFileSync("prompts", message + "\\n"); process.exit(0); }
      const data = type === "get_state" ? { model, serviceTier: "standard", sessionFile, thinkingLevel: process.env.SHEPHERD_CODEX_THINKING }
        : type === "get_available_thinking_levels" ? { levels: ["low", "high"] } : { models: [model] };
      console.log(JSON.stringify({ type: "response", id, success: true, data }));
    });`;
  const fake = path.join(dir, "codex-fake.js");
  fs.writeFileSync(fake, script);
  const wrapper = path.join(dir, "codex-fake");
  // Wrapper runs node with the fake script: codexChildLaunch only allows a single command path.
  fs.writeFileSync(wrapper, `#!/bin/sh\nexec ${JSON.stringify(process.execPath)} ${JSON.stringify(fake)} "$@"\n`, { mode: 0o755 });
  env.SHEPHERD_CODEX_CHILD = JSON.stringify({ command: wrapper, binary: "/fixture/bin/codex", home: dir });
  const sockets = new Set();
  const host = net.createServer(socket => {
    sockets.add(socket);
    createInterface({ input: socket }).on("line", line => {
      const frame = JSON.parse(line);
      if (frame.type !== "childFast") return;
      requests.push(frame);
      const answer = requests.length === 1 ? { type: "ok" } : { type: "error", code: "speed_refused", message: "Denied by host" };
      socket.write(JSON.stringify({ ...answer, id: frame.id }) + "\n");
    });
  });
  await new Promise(resolve => host.listen(env.SHEPHERD_SOCKET, resolve));
  try {
    await withEnv(env, async () => {
      const h = await harness(dir);
      try {
        for (const speed of [null, "priority", true]) await assert.rejects(h.call("start", { task: "x", speed }), /speed/);
        await assert.rejects(h.call("start", { task: "x", speed: "fast" }), /Fast requires/);
        await assert.rejects(h.call("start", { task: "one", model, thinking: "low", speed: "fast" }), /requested speed/);
        const workflowScript = 'return runs.run("two", ' + JSON.stringify({ task: "approved by user", model, speed: "fast" }) + ')';
        const workflow = await h.tools.get("shepherd_workflow").execute("call", { workflowScript, async: false }, undefined, undefined, h.ctx);
        assert.match(workflow.details.error, /Denied by host/);
        for (const params of [{ speed: "standard" }, {}]) await assert.rejects(h.call("start", { task: "ordinary", model, ...params }), /exited/i);
        assert.deepEqual(requests.map(r => [r.sessionID, r.model, r.prompt]), [
          ["parent-fixture", model, "one"], ["parent-fixture", model, "approved by user"]]);
        assert.equal(fs.readFileSync(path.join(dir, "prompts"), "utf8"), "ordinary\nordinary\n");
        const launches = fs.readFileSync(file, "utf8").trim().split("\n").map(line => JSON.parse(line));
        assert.deepEqual(launches.map(entry => entry.tier), ["fast", "standard", undefined]);
        assert.deepEqual(launches.map(entry => entry.requireFast), ["1", undefined, undefined]);
        assert.equal(launches[0].model, "gpt-fixture");
        assert.equal(launches[0].thinking, "low");
      } finally { await h.shutdown(); }
    });
  } finally {
    for (const socket of sockets) socket.destroy();
    await new Promise(resolve => host.close(resolve));
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("helper speed excludes Kestrel Fast fail-closed without contacting the host", { timeout: 15000 }, async () => {
  const dir = tempDir("speed-kestrel"), env = fixtureParentEnv(dir, scratchHome(dir)), requests = [];
  const file = path.join(dir, "args.jsonl"), model = "kestrel:openai-codex/gpt-fixture";
  const script = `
    const fs = require("fs");
    fs.appendFileSync("args.jsonl", JSON.stringify(process.argv)+"\\n");
    const model = { provider: "openai-codex", id: "gpt-fixture", serviceTiers: ["standard", "fast"] };
    const tools = process.argv[process.argv.indexOf("--tools") + 1].split(",");
    console.log(JSON.stringify({ type: "extension_ui_request", method: "notify", message: JSON.stringify({ shepherdChildTools: tools }) }));
    require("readline").createInterface({ input: process.stdin }).on("line", line => {
      const { id, type, message } = JSON.parse(line);
      if (type === "prompt") { fs.appendFileSync("prompts", message + "\\n"); process.exit(0); }
      const thinking = process.argv[process.argv.indexOf("--thinking") + 1];
      const data = type === "get_state" ? { model, serviceTier: "standard", thinkingLevel: thinking }
        : type === "get_available_thinking_levels" ? { levels: ["low", "high"] } : { models: [model] };
      console.log(JSON.stringify({ type: "response", id, success: true, data }));
    });`;
  env.SHEPHERD_KESTREL_CHILD = JSON.stringify({ providers: { "openai-codex": "openai" },
    command: [process.execPath, "-e", script, "--"] });
  const sockets = new Set();
  const host = net.createServer(socket => {
    sockets.add(socket);
    createInterface({ input: socket }).on("line", line => {
      const frame = JSON.parse(line);
      if (frame.type !== "childFast") return;
      requests.push(frame);
      socket.write(JSON.stringify({ type: "ok", id: frame.id }) + "\n");
    });
  });
  await new Promise(resolve => host.listen(env.SHEPHERD_SOCKET, resolve));
  try {
    await withEnv(env, async () => {
      const h = await harness(dir);
      try {
        // No binding the host can verify: refused before any approval, however offered.
        for (const fastModel of [model, "kestrel:openai-codex/plain"]) {
          await assert.rejects(h.call("start", { task: "one", model: fastModel, speed: "fast" }), /Fast requires.*Codex/);
        }
        const workflowScript = 'return runs.run("two", ' + JSON.stringify({ task: "approved by user", model, speed: "fast" }) + ')';
        const workflow = await h.tools.get("shepherd_workflow").execute("call", { workflowScript, async: false }, undefined, undefined, h.ctx);
        assert.match(workflow.details.error, /Fast requires.*Codex/);
        for (const params of [{ speed: "standard" }, {}]) await assert.rejects(h.call("start", { task: "ordinary", model, thinking: "low", ...params }), /exited/i);
        assert.deepEqual(requests, []);
        assert.equal(fs.readFileSync(path.join(dir, "prompts"), "utf8"), "ordinary\nordinary\n");
        const launches = fs.readFileSync(file, "utf8").trim().split("\n").map(line => JSON.parse(line));
        assert.deepEqual(launches.map(args => args.includes("--speed")), [false, false]);
        assert.equal(launches[0][launches[0].indexOf("--thinking") + 1], "low");
      } finally { await h.shutdown(); }
    });
  } finally {
    for (const socket of sockets) socket.destroy();
    await new Promise(resolve => host.close(resolve));
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ---- A: what a helper is launched with ----

test("a Claude helper gets only its profile's tools and isolated launch paths", () => {
  const dir = tempDir("claude");
  try {
    put(path.join(dir, "prompt.md"), "Inspect only.");
    const tools = { read: "Read", grep: "Grep", find: "Glob", ls: "Glob", bash: "Bash", write: "Write", edit: "Edit" };
    const setup = { command: "/fixture/adapter", binary: "/fixture/claude", home: dir, tools };
    const parentEnv = { SHEPHERD_CLAUDE_CHILD: JSON.stringify(setup), SHEPHERD_SOCKET: "parent.sock", ANTHROPIC_API_KEY: "parent-key",
      GH_CONFIG_DIR: "/fixture/gh", GIT_CONFIG_GLOBAL: "", PATH: "/usr/bin:/fixture/bin" };
    const launch = extra => children.childLaunch({ parentEnv, run: run(dir, { engine: "claude", model: "claude:anthropic/claude-opus-5-6",
      cwd: dir, sessionFile: path.join(dir, "messages.jsonl"), tools: ["read", "grep", "find", "ls"], inheritProjectContext: false, ...extra }) });
    const { command, args, env } = launch({ thinking: "minimal", seed: path.join(dir, "fork.json") });
    assert.equal(command, setup.command);
    assert.equal(args[0], "--claude-rpc");
    const value = key => args[args.indexOf(key) + 1];
    assert.equal(value("--model"), "claude-opus-5-6");
    assert.equal(value("--thinking"), "low");
    assert.equal(value("--tools"), "Glob,Grep,Read");
    assert.equal(value("--helper"), "read,grep,find,ls");
    assert.equal(value("--seed-history"), path.join(dir, "fork.json"));
    assert.equal(env.HOME, dir);
    assert.equal(env.ANTHROPIC_API_KEY, undefined);
    assert.equal(env.SHEPHERD_SOCKET, undefined);
    assert.equal(env.GH_CONFIG_DIR, "/fixture/gh");
    assert.equal(env.PATH, "/usr/bin:/fixture/bin", "a helper finds the programs its thread does");
    assert.equal(env.GIT_CONFIG_GLOBAL, undefined);
    const off = launch({ thinking: "off" }).args;
    assert.deepEqual(off.slice(off.indexOf("--thinking"), off.indexOf("--thinking") + 2), ["--thinking", "off"]);
    assert.ok(!launch({ thinking: undefined }).args.includes("--thinking"));
    assert.throws(() => launch({ extensions: ["extra.ts"] }), /cannot load Pi extensions/);
    assert.throws(() => launch({ model: "claude:fixture/model" }), /claude:anthropic/);
    assert.throws(() => launch({ engine: "unknown" }), /Unknown helper harness/);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a Claude profile needs the enabled harness and unknown helper harnesses never fall back to Pi", async () => {
  const dir = tempDir("claude-profile");
  try {
    const home = scratchHome(dir);
    put(path.join(home, "agents", "inspect.md"), "---\nname: inspect\ndescription: inspect files\nmodel: claude:anthropic/claude-opus-5-6:max\ntools: [read]\n---\nRead only.\n");
    await withParent(dir, home, () => withEnv({ SHEPHERD_CLAUDE_CHILD: undefined }, async () => {
      const h = await harness(dir);
      try {
        await assert.rejects(h.call("start", { task: "x", agent: "inspect" }), /Install and enable Claude Code/);
        await assert.rejects(h.call("start", { task: "x", model: "unknown:fixture/fixture" }), /Unknown helper harness: unknown/);
        assert.deepEqual(await h.call("result", {}), []);
      } finally { await h.shutdown(); }
    }));
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a helper loads enabled extensions once and only the SHEPHERD_* it needs", () => {
  const dir = tempDir("launch");
  try {
    const home = path.join(dir, "home");
    fs.mkdirSync(home);
    const bridge = path.join(dir, "bridge.ts"), userExtension = path.join(dir, "user.ts");
    put(bridge, ""); put(userExtension, "");
    const parentEnv = {
      PATH: "/usr/bin", HOME: dir, PI_CODING_AGENT_DIR: home, PI_PACKAGE_DIR: "/engine/package", PI_OFFLINE: "0", PI_SKIP_VERSION_CHECK: "1",
      PI_TELEMETRY: "0", PI_MODEL: "parent/model", PI_SESSION_ID: "parent-session",
      NODE_EXTRA_CA_CERTS: "/certs/keychain-certificates.pem", _SHEPHERD_STASH_NAMES: "NODE_OPTIONS", _SHEPHERD_STASH_NODE_OPTIONS: "--require /user/hook.js",
      SHEPHERD_AGENT_ID: "parent-agent", SHEPHERD_SOCKET: "/run/shepherd.sock", SHEPHERD_DESIGN_ID: "d1", SHEPHERD_EXT_PANES: "/ext/panes.ts",
      SHEPHERD_EXT_CHILDREN: bridge, SHEPHERD_NATIVE_CHILDREN: "1", SHEPHERD_MODEL: "parent/model",
      SHEPHERD_CLIPROXYAPI_CONFIG: path.join(home, "shepherd-cliproxyapi.json"),
    };
    const launch = children.childLaunch({ run: run(dir), bridge, inherited: [userExtension, userExtension], parentEnv });

    const loaded = launch.args.flatMap((arg, index) => arg === "-e" ? [launch.args[index + 1]] : []);
    assert.deepEqual(loaded, [bridge, userExtension], "the bridge and enabled extensions, each once");
    assert(launch.args.includes("--no-extensions"), "everything else stays opt-in");
    const shepherd = Object.keys(launch.env).filter((key) => key.startsWith("SHEPHERD_")).sort();
    assert.deepEqual(shepherd, ["SHEPHERD_CHILD", "SHEPHERD_CHILD_TOOLS"],
      "no agent id, socket, design, extension path, model or default reaches a helper");
    assert.equal(launch.env.SHEPHERD_CLIPROXYAPI_CONFIG, undefined, "legacy provider configuration is not inherited");
    assert.equal(launch.env.SHEPHERD_CHILD, "1");
    assert.deepEqual(JSON.parse(launch.env.SHEPHERD_CHILD_TOOLS), ["read", "grep", "shepherd_parent_message"]);

    // What the launcher pinned that a helper still needs.
    assert.equal(launch.env.PI_CODING_AGENT_DIR, home, "its home: settings, auth, models");
    assert.equal(launch.env.PI_PACKAGE_DIR, "/engine/package");
    assert.equal(launch.env.PI_OFFLINE, "1", "offline, whatever the parent had");
    assert.equal(launch.env.PI_SKIP_VERSION_CHECK, "1");
    assert.equal(launch.env.PI_TELEMETRY, "0");
    assert.equal(launch.env.NODE_EXTRA_CA_CERTS, "/certs/keychain-certificates.pem", "a private CA reaches the helper's requests");
    assert.equal(launch.env._SHEPHERD_STASH_NODE_OPTIONS, "--require /user/hook.js", "the user's environment is still there for a helper's shell commands (restore-env.sh)");
    // What the filter removes on purpose.
    for (const key of ["PI_MODEL", "PI_SESSION_ID"]) assert.equal(launch.env[key], undefined, key);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a helper exits when its custom provider isn't loaded, and the message carries why", { timeout: 120000 }, async () => {
  const dir = tempDir("unmanaged");
  const fixture = providerServer(() => ({ text: "never asked" }));
  const port = await fixture.listen();
  try {
    const home = scratchHome(dir, { port });
    // The parent lists a custom model, but the helper has only the fixture provider.
    await withParent(dir, home, async () => {
      const h = await harness(dir, { models: [{ provider: "fixture", id: "fixture" }, { provider: "custom", id: "fixture-model" }] });
      try {
        await assert.rejects(h.call("start", { task: "x", role: "scout", model: "pi:custom/fixture-model" }), (error) => {
          assert.match(error.message, /^Child exited before clean settlement \(1\)$/);
          assert.doesNotMatch(error.message, /Model "custom\/fixture-model" not found/);
          assert.doesNotMatch(error.message, /custom\/fixture-model resolves in this Pi/);
          return true;
        });
        const [failed] = await h.call("result", {});
        assert.equal(failed.state, "failed");
        assert.doesNotMatch(JSON.stringify(failed), /Model "custom\/fixture-model" not found/);
        assert.equal(fixture.requests.length, 0, "no model request was made");
      } finally { await h.shutdown(); }
    });
  } finally { await fixture.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a model the helper's own catalog lacks names the providers the helper has", { timeout: 120000 }, async () => {
  const dir = tempDir("catalog");
  const fixture = providerServer(() => ({ text: "never asked" }));
  const port = await fixture.listen();
  try {
    const home = scratchHome(dir, { port });
    await withParent(dir, home, async () => {
      const h = await harness(dir, { models: [{ provider: "fixture", id: "fixture" }, { provider: "fixture", id: "parent-only-model" }] });
      try {
        // Pi takes the id as a custom model and starts; its catalog never lists it.
        await assert.rejects(h.call("start", { task: "x", role: "scout", model: "pi:fixture/parent-only-model" }),
          /unavailable in isolated Pi\. Provider "fixture" has no model "parent-only-model" in the helper's Pi\..*Providers the helper's Pi has: fixture\./);
        const [failed] = await h.call("result", {});
        assert.equal(failed.state, "failed");
        const states = h.projections.flatMap(p => p.children.filter(c => c.runID === failed.id).map(c => c.state));
        assert.equal(states.at(-1), "failed");
        assert.ok(!states.includes("stopped"), "startup failure never publishes a Stop");
        assert.equal(fixture.requests.length, 0);
      } finally { await h.shutdown(); }
    });
  } finally { await fixture.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});

// ---- D: errors that say what to do ----

test("agent and role that disagree are refused, naming what to pass", async () => {
  const dir = tempDir("both");
  try {
    const home = scratchHome(dir);
    await withParent(dir, home, async () => {
      const h = await harness(dir);
      try {
        await assert.rejects(h.call("start", { task: "x", agent: "scout", role: "worker" }),
          /agent "scout" and role "worker" disagree\. Pass only agent.*role is an alias of agent.*label in name/);
        await assert.rejects(h.call("start", { task: "x", agent: "scout", role: "lane", name: "named" }), /agent "scout" and role "lane" disagree\./);
        assert.deepEqual(await h.call("result", {}), [], "nothing was started");
      } finally { await h.shutdown(); }
    });
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a profile that is a near miss of a real one lists the roles and profiles and suggests the nearest", async () => {
  const dir = tempDir("unknown");
  try {
    const home = scratchHome(dir);
    put(path.join(home, "agents", "design-composer-editor.md"), "---\nname: design-composer-editor\ndescription: edits boards\ntools: [read]\n---\nEdit boards.\n");
    put(path.join(home, "agents", "notes.md"), "---\nname: notes\ndescription: takes notes\ntools: [read]\n---\nTake notes.\n");
    await withParent(dir, home, async () => {
      const h = await harness(dir);
      try {
        await assert.rejects(h.call("start", { task: "x", role: "design-editor" }), (error) => {
          assert.match(error.message, /^Unknown agent "design-editor"\. Did you mean design-composer-editor\? Pass agent: "design-composer-editor", and name: "design-editor" if it is only a label\. Roles: scout, reviewer, planner, worker\. Profiles: design-composer-editor, notes\./);
          return true;
        });
        // With a label given, a name that is no profile is the model's mistake to fix, not a label to guess.
        await assert.rejects(h.call("start", { task: "x", agent: "zzz", name: "lane" }), (error) => !/Did you mean/.test(error.message) && /^Unknown agent "zzz"\. agent picks a profile; a label goes in name\./.test(error.message));
      } finally { await h.shutdown(); }
    });
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a model whose provider isn't loaded fails at the start, says which providers are, and suggests custom for a missing model", async () => {
  const dir = tempDir("model");
  try {
    const home = scratchHome(dir);
    put(path.join(home, "agents", "design-composer-editor.md"), "---\nname: design-composer-editor\ndescription: edits boards\nmodel: missing/gpt-6-astra\ntools: [read]\n---\nEdit boards.\n");
    const models = [{ provider: "fixture", id: "fixture" }, { provider: "custom", id: "gpt-6-astra" }, { provider: "custom", id: "claude-sonnet-5" }];
    await withParent(dir, home, async () => {
      const h = await harness(dir, { models });
      try {
        // A profile names it: the message names the profile, once, before anything launches.
        await assert.rejects(h.call("start", { task: "x", agent: "design-composer-editor" }), (error) => {
          assert.match(error.message, /^Model missing\/gpt-6-astra isn't loaded\. Agent profile design-composer-editor names missing\/gpt-6-astra, but provider "missing" isn't loaded in this Pi\./);
          assert.match(error.message, /Did you mean custom\/gpt-6-astra\?/);
          assert.match(error.message, /Providers this Pi has: custom, fixture\. Use harness:provider\/id on a ready harness: pi:provider\/id, codex:openai\/id,/);
          return true;
        });
        // A call names it.
        await assert.rejects(h.call("start", { task: "x", role: "scout", model: "pi:missing/gpt-6-astra:high" }), /Model pi:missing\/gpt-6-astra isn't loaded\. The model argument names pi:missing\/gpt-6-astra:high, but provider "missing" isn't loaded.*Did you mean custom\/gpt-6-astra\?.*Use harness:provider\/id on a ready harness: pi:provider\/id, codex:openai\/id,/);
        // A loaded provider without that id (Pi would take it as a custom model, which a helper never lists).
        await assert.rejects(h.call("start", { task: "x", role: "scout", model: "pi:custom/claude-sonnet-5-5" }), (error) => {
          assert.match(error.message, /provider "custom" has no model "claude-sonnet-5-5" in this Pi\./);
          assert.match(error.message, /Its models that look like it: claude-sonnet-5\./);
          return true;
        });
        // No provider at all.
        await assert.rejects(h.call("start", { task: "x", role: "scout", model: "pi:nonsense" }), /no provider of this Pi lists "pi:nonsense"; name a model as provider\/id/);
        assert.deepEqual(await h.call("result", {}), [], "no run was made for any of them");
      } finally { await h.shutdown(); }
    });
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("an older host never guesses Pi for a new bare call, even with the model loaded", async () => {
  const dir = tempDir("legacy-route");
  try {
    await withParent(dir, scratchHome(dir), async () => {
      const h = await harness(dir);
      try {
        await assert.rejects(h.call("start", { task: "x", model: "fixture/fixture" }), /cannot resolve unqualified.*No helper started.*pi:provider/);
        assert.deepEqual(await h.call("result", {}), []);
      } finally { await h.shutdown(); }
    });
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a Pi lookup abort and timeout cancel only their own request, never the fresh retry", { timeout: 10000 }, async () => {
  const dir = tempDir("cancel-route");
  const frames = [], started = Promise.withResolvers();
  const server = net.createServer(socket => {
    socket.on("error", () => {});
    socket.on("data", children.jsonLines(frame => {
      if (!["resolveChildModel", "cancelChildModel"].includes(frame.type)) return;
      frames.push(frame);
      if (frame.type === "cancelChildModel") {
        // Even a stale completion already in transit cannot satisfy a later attempt.
        socket.write(JSON.stringify({ type: "error", id: frame.id, message: "stale" }) + "\n");
      } else if (frame.model === "fixture/fresh") {
        socket.write(JSON.stringify({ type: "error", id: frame.id, message: "fresh answer" }) + "\n");
      } else started.resolve();
    }, error => socket.destroy(error)));
  });
  try {
    const env = fixtureParentEnv(dir, scratchHome(dir));
    await new Promise(resolve => server.listen(env.SHEPHERD_SOCKET, resolve));
    await withEnv({ ...env, SHEPHERD_CHILD_MODEL_ROUTE: "1", SHEPHERD_CHILD_MODEL_CANCEL: "1" }, async () => {
      const h = await harness(dir, { timers: { setInterval, clearInterval, modelBound: 500 } });
      try {
        const controller = new AbortController();
        const aborted = assert.rejects(h.call("start", { task: "x", model: "fixture/held" }, controller.signal), /stop lookup/);
        await started.promise;
        controller.abort(Error("stop lookup"));
        await aborted;
        await assert.rejects(h.call("start", { task: "x", model: "fixture/held" }), /model check timed out/);
        await assert.rejects(h.call("start", { task: "x", model: "fixture/fresh" }), /fresh answer/);
        assert.deepEqual(frames.map(f => f.type), ["resolveChildModel", "cancelChildModel", "resolveChildModel", "cancelChildModel", "resolveChildModel"]);
        assert.ok(frames.every(f => f.agentID === "fixture"));
        assert.equal(frames[0].id, frames[1].id);
        assert.equal(frames[2].id, frames[3].id);
        assert.equal(new Set(frames.map(f => f.id)).size, 3);
        assert.deepEqual(await h.call("result", {}), []);
      } finally { await h.shutdown(); }
    });
  } finally { server.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a Pi parent checks the host route and explicit effort before starting a helper", async () => {
  const dir = tempDir("route");
  const requests = [];
  const server = net.createServer(socket => {
    socket.on("error", () => {});
    socket.on("data", children.jsonLines(frame => {
      if (frame.type !== "resolveChildModel") return;
      requests.push([frame.agentID, frame.model, frame.thinking]);
      const answer = frame.model === "fixture/ambiguous" ? { type: "error", message: "Several harnesses offer this model." }
        : { type: "childModel", model: "kestrel:fixture/fixture" };
      socket.write(JSON.stringify({ id: frame.id, ...answer }) + "\n");
    }, error => socket.destroy(error)));
  });
  try {
    const home = scratchHome(dir);
    put(path.join(home, "agents", "pinned.md"), "---\nname: pinned\ndescription: saved Pi model\nmodel: fixture/fixture\n---\nRead only.\n");
    const env = fixtureParentEnv(dir, home);
    await new Promise(resolve => server.listen(env.SHEPHERD_SOCKET, resolve));
    const script = path.join(dir, "fake-kestrel.mjs");
    put(script, `
      import { createInterface } from "node:readline";
      import { appendFileSync } from "node:fs";
      const arg = key => process.argv[process.argv.indexOf(key) + 1];
      const model = { provider: arg("--provider-label"), id: arg("--model") };
      const send = frame => console.log(JSON.stringify(frame));
      send({ type: "extension_ui_request", method: "notify", message: JSON.stringify({ shepherdChildTools: arg("--tools").split(",") }) });
      for await (const line of createInterface({ input: process.stdin })) {
        const { id, type, message } = JSON.parse(line);
        if (type === "prompt" && message === "mute") { send({ type: "agent_start", operationID: "stale" }); continue; }
        if (type === "prompt" && ["working", "late-negative", "unrelated"].includes(message)) {
          appendFileSync(arg("--session-dir") + "/prompts", message);
          send({ type: message === "working" ? "turn_start" : "agent_start", operationID: message === "unrelated" ? "other" : id });
          if (message !== "working") send({ type: "response", id, success: false, error: "negative acknowledgement" });
          continue;
        }
        if (type === "prompt" && message === "noack") {
          send({ type: "message_end", message: { role: "assistant", stopReason: "stop", content: [{type: "text", text: "done"}] } });
          send({ type: "agent_settled" });
          continue;
        }
        if (type === "prompt" && message === "weak-negative") {
          appendFileSync(arg("--session-dir") + "/prompts", message);
          send({ type: "message_end", message: { role: "assistant", stopReason: "stop", content: [{type: "text", text: "weak"}] } });
          send({ type: "response", id, success: false, error: "negative acknowledgement" });
          continue;
        }
        send({ id, type: "response", success: true, data: { model, models: [model], levels: ["high"], thinkingLevel: arg("--thinking") } });
      }`);
    const setup = { command: [process.execPath, script], endpointProviders: ["fixture"] };
    await withEnv({ ...env, SHEPHERD_CHILD_MODEL_ROUTE: "1", SHEPHERD_KESTREL_CHILD: JSON.stringify(setup),
      SHEPHERD_CHILD_THINKING: "medium", SHEPHERD_CHILD_MODEL: "fixture/fixture:low" }, async () => {
      const timers = { setInterval, clearInterval, promptBound: 300 };
      const h = await harness(dir, { models: [], timers });
      try {
        await assert.rejects(h.call("start", { task: "x", model: "fixture/ambiguous" }), /Several harnesses.*No helper started/);
        await assert.rejects(h.call("start", { task: "x", model: "pi:fixture/fixture" }), /did not verify/);
        assert.deepEqual(await h.call("result", {}), []);
        const child = await h.call("start", { task: "x", model: "fixture/fixture:low", thinking: "high" });
        assert.equal(child.model, "kestrel:fixture/fixture");
        assert.equal(child.thinking, "high");
        assert.deepEqual(requests, [["fixture", "fixture/ambiguous", undefined], ["fixture", "pi:fixture/fixture", undefined], ["fixture", "fixture/fixture", "high"]]);
        assert.equal((await h.call("cancel", { id: child.id })).state, "stopped");
        await assert.rejects(h.call("start", { task: "unsupported", model: "fixture/fixture:low" }), /did not confirm support.*task was not sent/);
        // A matching start must settle independently of the command timer. The safety
        // deadline aborts the fixture long before the missing-ack timeout could rescue it.
        timers.promptBound = 60_000;
        for (const task of ["working", "late-negative", "weak-negative"]) {
          const working = await h.call("start", { task, model: "fixture/fixture:high" }, AbortSignal.timeout(5000));
          assert.equal(working.state, "running");
          assert.equal((await h.call("result", { id: working.id })).state, "running");
          assert.equal((await h.call("cancel", { id: working.id })).state, "stopped");
          assert.equal(fs.readFileSync(path.join(path.dirname(working.sessionFile), "prompts"), "utf8"), task, "no replay");
        }
        timers.promptBound = 300;
        await assert.rejects(h.call("start", { task: "unrelated", model: "fixture/fixture:high" }), /negative acknowledgement/);
        // A completed turn proves receipt even without a prompt acknowledgement. The start returns on
        // the turn's first signal; completion itself follows on its own.
        const done = await h.call("start", { task: "noack", model: "fixture/fixture:high" });
        assert.deepEqual(requests.at(-1), ["fixture", "fixture/fixture", "high"], "the call's suffix is explicit");
        assert.equal(done.output, "done");
        await until(async () => (await h.call("result", { id: done.id })).state === "complete");
        await assert.rejects(h.call("start", { task: "mute", model: "fixture/fixture:high" }),
          /The helper's start is uncertain: whether it began the task is unknown.*working folder before deciding what to do next/);
        const { id } = (await h.call("result", {})).find(run => run.task === "mute");
        const mute = await h.call("result", { id });
        assert.equal(mute.state, "failed");
        assert.ok(mute.error.startsWith("The helper's start is uncertain: whether it began the task is unknown."));
        assert.ok(Buffer.byteLength(mute.error) <= 2048);
        assert.ok(mute.error.includes(mute.sessionFile));
        assert.doesNotMatch(mute.error, /failed before doing any work|retry|starting it again/i);
        // Settings pin Pi but neither the default suffix nor default thinking is a request from this call.
        await assert.rejects(h.call("start", { task: "x" }), /did not verify/);
        assert.deepEqual(requests.at(-1), ["fixture", "pi:fixture/fixture", undefined]);
        // A saved Pi row and an inherited parent with explicit effort are both pinned, even when the host suggests another harness.
        await assert.rejects(h.call("start", { task: "x", agent: "pinned" }), /did not verify/);
        h.ctx.model = { provider: "fixture", id: "fixture" };
        await assert.rejects(h.call("start", { task: "x", model: "inherit", thinking: "low" }), /did not verify/);
        assert.deepEqual(requests.slice(-2), [["fixture", "pi:fixture/fixture", undefined], ["fixture", "pi:fixture/fixture", "low"]]);
      } finally { await h.shutdown(); }
    });
  } finally { server.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});

test("Pi reconciles refused launches, uncertain errors and resumed answers from scratch RPC events", { timeout: 45000 }, async () => {
  const dir = tempDir("launch-reconcile");
  const server = net.createServer(socket => {
    socket.on("error", () => {});
    socket.on("data", children.jsonLines(frame => {
      if (frame.type === "resolveChildModel") socket.write(JSON.stringify({ id: frame.id, type: "childModel", model: "kestrel:fixture/fixture" }) + "\n");
    }, error => socket.destroy(error)));
  });
  try {
    const env = fixtureParentEnv(dir, scratchHome(dir));
    await new Promise(resolve => server.listen(env.SHEPHERD_SOCKET, resolve));
    const script = path.join(dir, "fake-kestrel.mjs");
    put(script, `
      import { createInterface } from "node:readline";
      import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
      const root = ${JSON.stringify(dir)};
      const arg = key => process.argv[process.argv.indexOf(key) + 1];
      writeFileSync(arg("--session-dir") + "/session.harness-transcript", "fixture");
      const send = frame => console.log(JSON.stringify(frame));
      send({ type: "extension_ui_request", method: "notify", message: JSON.stringify({ shepherdChildTools: arg("--tools").split(",") }) });
      for await (const line of createInterface({ input: process.stdin })) {
        const { id, type, message } = JSON.parse(line);
        const marker = arg("--session-dir") + "/first-prompt";
        if (type === "prompt" && message === "opening-refusal") {
          appendFileSync(root + "/opening-refusal", "1");
          send({ type: "response", id, success: false, error: "opening prompt refused" });
          continue;
        }
        if (type === "prompt" && message === "accepted-steer") {
          send({ type: "agent_start" }); send({ type: "response", id, success: true }); continue;
        }
        if (type === "prompt" && message === "steer-before-refusal") {
          writeFileSync(root + "/steer-before-refusal-launch", id); continue;
        }
        if (type === "prompt" && message === "accept-before-refusal") {
          send({ type: "response", id, success: true });
          send({ type: "response", id: readFileSync(root + "/steer-before-refusal-launch", "utf8"), success: false, error: "opening prompt refused" });
          send({ type: "agent_start" }); continue;
        }
        if (type === "prompt" && message === "multiple-steer-launch") {
          writeFileSync(root + "/multiple-steer-launch", id);
          send({ type: "response", id, success: false, error: "opening prompt refused" }); continue;
        }
        if (type === "prompt" && message === "multiple-first-steer") {
          send({ type: "response", id, success: true }); continue;
        }
        if (type === "prompt" && message === "multiple-second-steer") {
          send({ type: "agent_start" });
          send({ type: "response", id, success: false, error: "second steer refused" }); continue;
        }
        if (type === "prompt" && message === "rejected-steer-launch") {
          writeFileSync(root + "/rejected-steer-launch", id);
          send({ type: "response", id, success: false, error: "opening prompt refused" }); continue;
        }
        if (type === "prompt" && message === "rejected-only-steer") {
          send({ type: "agent_start" });
          send({ type: "response", id, success: false, error: "only steer refused" }); continue;
        }
        if (type === "prompt" && message === "error-no-tools") {
          send({ type: "response", id, success: true });
          send({ type: "message_end", message: { role: "assistant", content: [], stopReason: "error", errorMessage: "fixture provider failure" } });
          send({ type: "agent_settled" }); continue;
        }
        if (type === "prompt" && message === "mute") continue;
        if (type === "prompt" && (["resume-consumed", "resume-rejected"].includes(message) || existsSync(marker))) {
          if (!existsSync(marker)) {
            appendFileSync(marker, message);
            send({ type: "response", id, success: true });
            send({ type: "tool_execution_end", toolName: "shepherd_parent_message", toolCallId: "ask-1",
              result: { details: { shepherdParentMessage: "Choose one", needsReply: true } } });
            send({ type: "message_end", message: { role: "assistant", content: [{ type: "text", text: "I need an answer." }], stopReason: "stop" } });
            send({ type: "agent_settled" }); continue;
          }
          const task = readFileSync(marker, "utf8");
          send({ type: "response", id, success: false, error: "resume prompt refused" });
          if (task === "resume-consumed") {
            send({ type: "agent_start", operationID: id });
            send({ type: "message_end", message: { role: "assistant", content: [{ type: "text", text: "resumed" }], stopReason: "stop" } });
            send({ type: "agent_settled" });
          }
          continue;
        }
        if (type === "prompt") { send({ type: "response", id, success: true }); continue; }
        send({ type: "response", id, success: true, data: { model: { provider: "fixture", id: "fixture" }, models: [{ provider: "fixture", id: "fixture" }], levels: ["high"] } });
      }`);
    const setup = { command: [process.execPath, script], endpointProviders: ["fixture"] };
    await withEnv({ ...env, SHEPHERD_CHILD_MODEL_ROUTE: "1", SHEPHERD_KESTREL_CHILD: JSON.stringify(setup) }, async () => {
      const h = await harness(dir, { models: [], timers: { setInterval, clearInterval, promptBound: 600 } });
      try {
        const failures = [];
        const refusedLaunch = h.call("start", { task: "opening-refusal", model: "fixture/fixture" }, AbortSignal.timeout(5000));
        let opening;
        await until(async () => {
          opening = (await h.call("result", {})).find(run => run.task === "opening-refusal");
          return opening && fs.existsSync(path.join(dir, "opening-refusal"));
        });
        await h.call("message", { id: opening.id, message: "accepted-steer", mode: "steer" }, AbortSignal.timeout(5000));
        try { await assert.rejects(refusedLaunch, /opening prompt refused/); }
        catch (error) { failures.push(`F1: ${error.message}`); }

        const acceptedFirst = h.call("start", { task: "steer-before-refusal", model: "fixture/fixture" }, AbortSignal.timeout(5000));
        let acceptedFirstRun;
        await until(async () => {
          acceptedFirstRun = (await h.call("result", {})).find(run => run.task === "steer-before-refusal");
          return acceptedFirstRun && fs.existsSync(path.join(dir, "steer-before-refusal-launch"));
        });
        await h.call("message", { id: acceptedFirstRun.id, message: "accept-before-refusal", mode: "steer" }, AbortSignal.timeout(5000));
        try { await assert.rejects(acceptedFirst, /opening prompt refused/); }
        catch (error) { failures.push(`W472 ordering: ${error.message}`); }

        const competing = h.call("start", { task: "multiple-steer-launch", model: "fixture/fixture" }, AbortSignal.timeout(5000));
        let competingRun;
        await until(async () => {
          competingRun = (await h.call("result", {})).find(run => run.task === "multiple-steer-launch");
          return competingRun && fs.existsSync(path.join(dir, "multiple-steer-launch"));
        });
        await h.call("message", { id: competingRun.id, message: "multiple-first-steer", mode: "steer" }, AbortSignal.timeout(5000));
        await assert.rejects(h.call("message", { id: competingRun.id, message: "multiple-second-steer", mode: "steer" }, AbortSignal.timeout(5000)), /second steer refused/);
        try { await assert.rejects(competing, /opening prompt refused/); }
        catch (error) { failures.push(`W472 competing steers: ${error.message}`); }

        const rejectedSteerStart = h.call("start", { task: "rejected-steer-launch", model: "fixture/fixture" }, AbortSignal.timeout(5000));
        let rejectedSteerRun;
        await until(async () => {
          rejectedSteerRun = (await h.call("result", {})).find(run => run.task === "rejected-steer-launch");
          return rejectedSteerRun && fs.existsSync(path.join(dir, "rejected-steer-launch"));
        });
        await assert.rejects(h.call("message", { id: rejectedSteerRun.id, message: "rejected-only-steer", mode: "steer" }, AbortSignal.timeout(5000)), /only steer refused/);
        try {
          const started = await rejectedSteerStart;
          if (started.id !== rejectedSteerRun.id) failures.push("W472 attribution: rejected steer evidence resolved a different launch");
        } catch (error) { failures.push(`W472 attribution: legitimate launch evidence was lost: ${error.message}`); }

        const errored = await h.call("start", { task: "error-no-tools", model: "fixture/fixture" });
        const errorResult = await h.call("result", { id: errored.id });
        if (/failed before doing any work|starting it again|retry/i.test(errorResult.error ?? "")) failures.push("F2: an error exit with no tools claims no work or recommends retrying");

        try { await assert.rejects(h.call("start", { task: "mute", model: "fixture/fixture" }, AbortSignal.timeout(5000)), /whether it began the task is unknown/); }
        catch (error) { failures.push(`F2 timeout: ${error.message}`); }
        const uncertainSummary = (await h.call("result", {})).find(run => run.task === "mute");
        const uncertain = await h.call("result", { id: uncertainSummary.id });
        if (uncertain?.uncertainty !== "launch" || /failed before doing any work|starting it again|retry/i.test(uncertain?.error ?? "")) failures.push(`F2: the timeout lacks structured uncertainty or contains contradictory advice: ${JSON.stringify(uncertain)}`);

        const consumedQuestion = await h.call("start", { task: "resume-consumed", model: "fixture/fixture" });
        await until(async () => (await h.call("result", { id: consumedQuestion.id })).needsReply === true);
        const question = await h.call("result", { id: consumedQuestion.id });
        try {
          const resumed = await h.call("message", { id: question.id, message: "the answer", questionID: question.questionID }, AbortSignal.timeout(5000));
          if (resumed.needsReply) failures.push("F3: matching agent_start left the consumed question open");
          await until(async () => (await h.call("result", { id: question.id })).state === "complete");
        } catch (error) { failures.push(`F3: ${error.message}`); }

        const rejectedQuestion = await h.call("start", { task: "resume-rejected", model: "fixture/fixture" });
        await until(async () => (await h.call("result", { id: rejectedQuestion.id })).needsReply === true);
        const rejectedRecord = await h.call("result", { id: rejectedQuestion.id });
        await assert.rejects(h.call("message", { id: rejectedRecord.id, message: "the answer", questionID: rejectedRecord.questionID }, AbortSignal.timeout(5000)), /resume prompt refused/);
        assert.deepEqual(failures, []);
      } finally { await h.shutdown(); }
    });
  } finally { server.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a host-verified route still needs its harness installed before a helper starts", async () => {
  const dir = tempDir("route-gates");
  const server = net.createServer(socket => {
    socket.on("error", () => {});
    socket.on("data", children.jsonLines(frame => {
      if (frame.type !== "resolveChildModel") return;
      socket.write(JSON.stringify({ id: frame.id, type: "childModel", model: frame.model }) + "\n");
    }, error => socket.destroy(error)));
  });
  try {
    const env = fixtureParentEnv(dir, scratchHome(dir));
    await new Promise(resolve => server.listen(env.SHEPHERD_SOCKET, resolve));
    await withEnv({ ...env, SHEPHERD_CHILD_MODEL_ROUTE: "1" }, async () => {
      const h = await harness(dir, { models: [] });
      try {
        for (const [model, reason] of [
          ["claude:anthropic/opus", /Install and enable Claude Code/],
          ["muse:meta/maverick", /Enable and install Muse Code/],
          ["codex:openai/gpt-5", /Enable and install Codex/],
          ["kestrel:fixture/fixture", /Kestrel is off/],
        ]) {
          await assert.rejects(h.call("start", { task: "x", model }), reason);
        }
        assert.deepEqual(await h.call("result", {}), [], "no run was made for any of them");
      } finally { await h.shutdown(); }
    });
  } finally { server.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});

test("cancelling an unacknowledged prompt reports the stop, not uncertainty", async () => {
  const dir = tempDir("route-stop");
  const server = net.createServer(socket => {
    socket.on("error", () => {});
    socket.on("data", children.jsonLines(frame => {
      if (frame.type !== "resolveChildModel") return;
      socket.write(JSON.stringify({ id: frame.id, type: "childModel", model: "kestrel:fixture/fixture" }) + "\n");
    }, error => socket.destroy(error)));
  });
  try {
    const env = fixtureParentEnv(dir, scratchHome(dir));
    await new Promise(resolve => server.listen(env.SHEPHERD_SOCKET, resolve));
    const script = path.join(dir, "fake-kestrel.mjs");
    put(script, `
      import { createInterface } from "node:readline";
      import { appendFileSync } from "node:fs";
      process.on("SIGTERM", () => {});
      const arg = key => process.argv[process.argv.indexOf(key) + 1];
      const model = { provider: arg("--provider-label"), id: arg("--model") };
      const send = frame => console.log(JSON.stringify(frame));
      send({ type: "extension_ui_request", method: "notify", message: JSON.stringify({ shepherdChildTools: arg("--tools").split(",") }) });
      for await (const line of createInterface({ input: process.stdin })) {
        const { id, type, message } = JSON.parse(line);
        if (type === "prompt") { appendFileSync(arg("--session-dir") + "/prompts", message); send({ type: "agent_start", operationID: "stale" }); continue; }
        send({ id, type: "response", success: true, data: { model, models: [model], levels: ["high"], thinkingLevel: arg("--thinking") } });
      }`);
    const setup = { command: [process.execPath, script], endpointProviders: ["fixture"] };
    await withEnv({ ...env, SHEPHERD_CHILD_MODEL_ROUTE: "1", SHEPHERD_KESTREL_CHILD: JSON.stringify(setup) }, async () => {
      const h = await harness(dir, { models: [], timers: { setInterval, clearInterval, promptBound: 300 } });
      try {
        const controller = new AbortController();
        const started = h.call("start", { task: "mute", model: "fixture/fixture:high" }, controller.signal);
        // The prompt reached the helper when it recorded the task; abort then, while the
        // bound still has far to run and the stop still has to escalate past SIGTERM.
        await until(() => {
          try {
            return fs.readdirSync(path.join(dir, "children")).some(id => fs.existsSync(path.join(dir, "children", id, "prompts")));
          } catch { return false; }
        });
        controller.abort();
        await assert.rejects(started, (error) => {
          assert.match(error.message, /Cancelled/);
          assert.doesNotMatch(error.message, /unknown/);
          return true;
        });
        const [row] = await h.call("result", {});
        const stopped = await h.call("result", { id: row.id });
        assert.equal(stopped.state, "stopped");
        assert.equal(stopped.error, "Cancelled");
      } finally { await h.shutdown(); }
    });
  } finally { server.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});

test("an acknowledgement that lands during a stop still reports the stop", async () => {
  const dir = tempDir("route-late-ack");
  const server = net.createServer(socket => {
    socket.on("error", () => {});
    socket.on("data", children.jsonLines(frame => {
      if (frame.type !== "resolveChildModel") return;
      socket.write(JSON.stringify({ id: frame.id, type: "childModel", model: "kestrel:fixture/fixture" }) + "\n");
    }, error => socket.destroy(error)));
  });
  try {
    const env = fixtureParentEnv(dir, scratchHome(dir));
    await new Promise(resolve => server.listen(env.SHEPHERD_SOCKET, resolve));
    const script = path.join(dir, "fake-kestrel.mjs");
    put(script, `
      import { createInterface } from "node:readline";
      import { appendFileSync } from "node:fs";
      process.on("SIGTERM", () => {});
      const arg = key => process.argv[process.argv.indexOf(key) + 1];
      const model = { provider: arg("--provider-label"), id: arg("--model") };
      const send = frame => console.log(JSON.stringify(frame));
      send({ type: "extension_ui_request", method: "notify", message: JSON.stringify({ shepherdChildTools: arg("--tools").split(",") }) });
      for await (const line of createInterface({ input: process.stdin })) {
        const { id, type, message } = JSON.parse(line);
        if (type === "prompt") {
          appendFileSync(arg("--session-dir") + "/prompts", message);
          setTimeout(() => send({ type: "response", id, success: true }), 300);
          continue;
        }
        send({ id, type: "response", success: true, data: { model, models: [model], levels: ["high"], thinkingLevel: arg("--thinking") } });
      }`);
    const setup = { command: [process.execPath, script], endpointProviders: ["fixture"] };
    await withEnv({ ...env, SHEPHERD_CHILD_MODEL_ROUTE: "1", SHEPHERD_KESTREL_CHILD: JSON.stringify(setup) }, async () => {
      const h = await harness(dir, { models: [], timers: { setInterval, clearInterval, promptBound: 30_000 } });
      try {
        const controller = new AbortController();
        const started = h.call("start", { task: "late-ack", model: "fixture/fixture:high" }, controller.signal);
        // Abort as soon as the prompt is recorded: the acknowledgement then lands mid-stop,
        // long before either the bound or the stop's SIGTERM escalation runs out.
        await until(() => {
          try {
            return fs.readdirSync(path.join(dir, "children")).some(id => fs.existsSync(path.join(dir, "children", id, "prompts")));
          } catch { return false; }
        });
        controller.abort();
        await assert.rejects(started, /Cancelled/);
        const [row] = await h.call("result", {});
        const stopped = await h.call("result", { id: row.id });
        assert.equal(stopped.state, "stopped");
        assert.equal(stopped.error, "Cancelled");
      } finally { await h.shutdown(); }
    });
  } finally { server.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});

test("a negative acknowledgement that lands during a stop reports the stop", async () => {
  const dir = tempDir("route-nack-stop");
  const server = net.createServer(socket => {
    socket.on("error", () => {});
    socket.on("data", children.jsonLines(frame => {
      if (frame.type !== "resolveChildModel") return;
      socket.write(JSON.stringify({ id: frame.id, type: "childModel", model: "kestrel:fixture/fixture" }) + "\n");
    }, error => socket.destroy(error)));
  });
  try {
    const env = fixtureParentEnv(dir, scratchHome(dir));
    await new Promise(resolve => server.listen(env.SHEPHERD_SOCKET, resolve));
    const script = path.join(dir, "fake-kestrel.mjs");
    put(script, `
      import { createInterface } from "node:readline";
      import { appendFileSync } from "node:fs";
      const arg = key => process.argv[process.argv.indexOf(key) + 1];
      const model = { provider: arg("--provider-label"), id: arg("--model") };
      const send = frame => console.log(JSON.stringify(frame));
      send({ type: "extension_ui_request", method: "notify", message: JSON.stringify({ shepherdChildTools: arg("--tools").split(",") }) });
      let promptId;
      for await (const line of createInterface({ input: process.stdin })) {
        const { id, type, message } = JSON.parse(line);
        if (type === "prompt") { appendFileSync(arg("--session-dir") + "/prompts", message); promptId = id; continue; }
        // The stop's first command races the prompt it interrupts: refuse the prompt now that a stop is under way.
        if (type === "clear_queue" && promptId) send({ type: "response", id: promptId, success: false, error: "negative acknowledgement" });
        send({ id, type: "response", success: true, data: { model, models: [model], levels: ["high"], thinkingLevel: arg("--thinking") } });
      }`);
    const setup = { command: [process.execPath, script], endpointProviders: ["fixture"] };
    await withEnv({ ...env, SHEPHERD_CHILD_MODEL_ROUTE: "1", SHEPHERD_KESTREL_CHILD: JSON.stringify(setup) }, async () => {
      const h = await harness(dir, { models: [], timers: { setInterval, clearInterval, promptBound: 30_000 } });
      try {
        const controller = new AbortController();
        const started = h.call("start", { task: "nack", model: "fixture/fixture:high" }, controller.signal);
        await until(() => {
          try {
            return fs.readdirSync(path.join(dir, "children")).some(id => fs.existsSync(path.join(dir, "children", id, "prompts")));
          } catch { return false; }
        });
        controller.abort();
        await assert.rejects(started, (error) => {
          assert.match(error.message, /Cancelled/);
          assert.doesNotMatch(error.message, /negative acknowledgement/);
          return true;
        });
        const [row] = await h.call("result", {});
        const stopped = await h.call("result", { id: row.id });
        assert.equal(stopped.state, "stopped");
        assert.equal(stopped.error, "Cancelled");
      } finally { await h.shutdown(); }
    });
  } finally { server.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});

test("an empty Pi registry does not rule out other helper routes or authorize a thread", async () => {
  const dir = tempDir("empty-pi");
  try {
    await withParent(dir, scratchHome(dir), async () => {
      const h = await harness(dir, { models: [] });
      try {
        const tool = h.tools.get("shepherd_child_start");
        const routes = tool.parameters.properties.model.description;
        for (const route of ["pi:provider/id", "codex:openai/id", "claude:anthropic/id", "kestrel:provider/id", "muse:meta/id"]) {
          assert.ok(routes.includes(route));
        }
        assert.match(tool.description, /not a separate visible agent_spawn thread/);
        for (const [model, reason] of [
          ["inherit", /none to inherit/],
          ["pi:fixture/m:high", /provider "fixture" isn't loaded in this Pi.*Other harnesses have separate catalogs/],
          ["antigravity:google/m", /thread-only.*only for authorized separate visible work, not as a fallback/],
          ["unknown:fixture/m", /Unknown helper harness: unknown/],
        ]) {
          await assert.rejects(h.call("start", { task: "x", model }), (error) => {
            assert.match(error.message, reason);
            assert.ok(error.message.includes(routes));
            return true;
          });
        }
        assert.deepEqual(await h.call("result", {}), []);
      } finally { await h.shutdown(); }
    });
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test("the message helpers are pure, and cap a long provider list", () => {
  const many = Array.from({ length: 30 }, (_, i) => ({ provider: `p${String(i).padStart(2, "0")}`, id: "m" }));
  assert.match(children.modelNotFound("x/y", many), /Providers this Pi has: p00, .*, p23 and 6 more\.$/);
  assert.equal(children.modelNotFound("missing/m", [{ provider: "custom", id: "m" }, { provider: "other", id: "m" }], { origin: "Profile a" }).includes("custom/m or other/m"), true);
  assert.match(children.unknownAgentMessage("a", [{ name: "a", source: "user", filePath: "/x/a.md" }, { name: "a", source: "project", filePath: "/p/a.md" }], [{ name: "a", source: "user", filePath: "/x/a.md" }, { name: "a", source: "project", filePath: "/p/a.md" }]),
    /^Ambiguous agent "a"\. It names a \(user, \/x\/a\.md\) and a \(project, \/p\/a\.md\)\. Pass agent as one profile's full name\./);
  assert.match(children.unknownAgentMessage("quokka", [{ name: "scout", source: "bundled" }]), /Profiles: none discovered/);
  assert.match(children.unknownAgentMessage("quokka", []), /none \(the default files were removed\)/);
});

test("a name is close to a profile when it is a longer form of it or a couple of letters off", () => {
  const agents = ["scout", "reviewer", "planner", "worker", "design-composer-editor"].map((name) => ({ name }));
  for (const near of ["reviewr", "planer", "trust-scout", "project-foundation-reviewer", "design-editor", "Scout", "wroker"]) assert(children.closeAgents(near, agents).length, near);
  for (const far of ["card-network-rules", "researcher", "general", "CI monitor", "migration-audit", "performance-profiler", "ci-watcher"]) assert.deepEqual(children.closeAgents(far, agents), [], far);
});
