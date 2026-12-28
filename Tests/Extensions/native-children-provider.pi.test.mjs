import "./hermetic-env.mjs";
import { projectConfigHost } from "./fixtures/project-config-host.mjs";
// Native helper launch isolation and actionable errors for missing profiles and providers.
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import * as net from "node:net";
import { createInterface } from "node:readline";
import { children, fixtureParentEnv, harness, providerServer, put, scratchHome, tempDir, withEnv } from "./fixtures/children-harness.mjs";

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
      const data = type === "get_state" ? { model, serviceTier: "standard", sessionFile } : { models: [model] };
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
      const data = type === "get_state" ? { model, serviceTier: "standard" } : { models: [model] };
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
        await assert.rejects(h.call("start", { task: "x", role: "scout", model: "custom/fixture-model" }), (error) => {
          assert.match(error.message, /^Child exited before clean settlement \(1\): Error: Model "custom\/fixture-model" not found\./);
          assert.match(error.message, /custom\/fixture-model resolves in this Pi, so its provider is one the helper doesn't load/);
          return true;
        });
        const [failed] = await h.call("result", {});
        assert.equal(failed.state, "failed");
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
        await assert.rejects(h.call("start", { task: "x", role: "scout", model: "fixture/parent-only-model" }),
          /unavailable in isolated Pi\. Provider "fixture" has no model "parent-only-model" in the helper's Pi\..*Providers the helper's Pi has: fixture\./);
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
          assert.match(error.message, /Providers this Pi has: custom, fixture\. Fix model: in the profile, or pass model as one of those\.$/);
          return true;
        });
        // A call names it.
        await assert.rejects(h.call("start", { task: "x", role: "scout", model: "missing/gpt-6-astra:high" }), /Model missing\/gpt-6-astra isn't loaded\. The model argument names missing\/gpt-6-astra:high, but provider "missing" isn't loaded.*Did you mean custom\/gpt-6-astra\?.*Pass model as one of those, or omit model to use the thread's\.$/);
        // A loaded provider without that id (Pi would take it as a custom model, which a helper never lists).
        await assert.rejects(h.call("start", { task: "x", role: "scout", model: "custom/claude-sonnet-5-5" }), (error) => {
          assert.match(error.message, /provider "custom" has no model "claude-sonnet-5-5" in this Pi\./);
          assert.match(error.message, /Its models that look like it: claude-sonnet-5\./);
          return true;
        });
        // No provider at all.
        await assert.rejects(h.call("start", { task: "x", role: "scout", model: "nonsense" }), /no provider of this Pi lists "nonsense"; name a model as provider\/id/);
        assert.deepEqual(await h.call("result", {}), [], "no run was made for any of them");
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
