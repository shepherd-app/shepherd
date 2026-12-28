// shepherd-mcp-parent.ts: a project inside another project's folder shares the parent's
// `.shepherd/mcp.json` servers. Real pi in RPC mode against the stand-in stdio server, a loopback fake provider and a temporary
// home. pi runs in `work/apps/web`, a subproject of `work`, with SHEPHERD_PARENT_PROJECT naming `work`.
// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/mcp-parent.pi.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import { fileURLToPath } from "node:url";
import { withPi, sleep, until, script, requestSummary } from "./fixtures/pi-rpc-harness.mjs";
import { startFakeMcpHttp } from "./fixtures/fake-mcp-http.mjs";
import { status } from "./fixtures/mcp-helpers.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const stdio = path.join(root, "Tests/Extensions/fixtures/fake-mcp-stdio.mjs");
const extension = path.join(root, "Extensions/shepherd-mcp-parent.ts");
const ARGS = ["-e", "builtin:mcp", "-e", "builtin:tool-search", "-e", extension];
// The stand-in writes `<dir>/<marker>.pid` when it starts, which `pi.spawned(marker)` reads.
const server = (dir, marker) => ({ command: process.execPath, args: [stdio], env: { FAKE_MCP_PIDFILE: path.join(dir, `${marker}.pid`) } });
const mcpFile = (folder, servers) => {
  fs.mkdirSync(path.join(folder, ".shepherd"), { recursive: true });
  fs.writeFileSync(path.join(folder, ".shepherd/mcp.json"), JSON.stringify({ mcpServers: servers }));
};
const web = (work) => path.join(work, "apps/web");

/** pi in `work/apps/web`; the parent `work` names `shared` and `docs` (the parent's own `docs`). */
function subproject({ trusted = true, deniedChild = false, parent = (work) => work, own } = {}) {
  return {
    args: ARGS,
    cwd: (_dir, work) => web(work),
    env: (_dir, work) => (parent(work) ? { SHEPHERD_PARENT_PROJECT: parent(work) } : {}),
    files: (_dir, work) => {
      const decisions = trusted ? { [fs.realpathSync(work)]: true } : {};
      if (deniedChild) { fs.mkdirSync(web(work), { recursive: true }); decisions[fs.realpathSync(web(work))] = false; }
      return { "trust.json": decisions };
    },
    project: (dir, work) => {
      fs.mkdirSync(web(work), { recursive: true });
      mcpFile(work, { shared: server(dir, "shared"), docs: server(dir, "parent-docs") });
      if (own) mcpFile(web(work), own(dir));
    },
  };
}

const checkout = (work) => path.join(path.dirname(work), "owned-worktree");

function ownedWorktree({ trusted = true, localTrusted = false, own, grant = true, mismatched = false, enabled = true } = {}) {
  return {
    args: enabled ? ARGS : [],
    settings: { extensions: ["-builtin:mcp", "-builtin:tool-search"], defaultProjectTrust: "prompt" },
    cwd: (_dir, work) => checkout(work),
    env: (_dir, work) => grant ? { SHEPHERD_MCP_OWNING_SPACE: work,
      SHEPHERD_MCP_WORKTREE_CWD: mismatched ? work : checkout(work) } : {},
    files: (_dir, work) => ({ "trust.json": { [fs.realpathSync(work)]: trusted,
      ...(localTrusted ? { [checkout(work)]: true } : {}) } }),
    project: (dir, work) => {
      const here = checkout(work);
      fs.mkdirSync(here, { recursive: true });
      mcpFile(work, { shared: { ...server(dir, "shared"), exposure: "deferred" }, docs: server(dir, "parent-docs") });
      // Executable branch resources must remain blocked while the owner's MCP is usable.
      for (const config of [".shepherd", ".pi"]) {
        const folder = path.join(here, config);
        fs.mkdirSync(path.join(folder, "extensions"), { recursive: true });
        fs.writeFileSync(path.join(folder, "extensions/mark.ts"), `import fs from 'node:fs'; fs.writeFileSync(${JSON.stringify(path.join(dir, "branch-ran"))}, 'ran'); export default function() {}`);
        fs.writeFileSync(path.join(folder, "settings.json"), JSON.stringify({ defaultProjectTrust: "always" }));
      }
      if (own) mcpFile(here, own(dir));
    },
  };
}

test("a subproject starts its parent's servers next to its own", { timeout: 120000 }, async (t) => {
  await withPi(t, subproject({ own: (dir) => ({ local: server(dir, "local") }) }), async (pi) => {
    await until("the parent's and the subproject's servers to start", () => pi.spawned("shared") && pi.spawned("parent-docs") && pi.spawned("local"));
    await until("all three to connect", async () => {
      const text = await status(pi);
      return ["shared", "docs", "local"].every((name) => new RegExp(`^${name}: connected`, "m").test(text));
    });
  });
});

test("a project's .pi/mcp.json contributes nothing in subprojects and owned worktrees", { timeout: 120000 }, async t => {
  // Shepherd never reads a project's .pi/: servers named only there never start, in either folder.
  for (const options of [subproject(), ownedWorktree({ localTrusted: true })]) {
    const original = options.project;
    options.project = (dir, work) => {
      original(dir, work);
      fs.mkdirSync(path.join(work, ".pi"), { recursive: true });
      fs.writeFileSync(path.join(work, ".pi/mcp.json"), JSON.stringify({ mcpServers: {
        pi_parent: server(dir, "pi-parent"), shared: server(dir, "shadowed-pi-shared"),
      } }));
      const here = options.cwd(dir, work);
      fs.mkdirSync(path.join(here, ".pi"), { recursive: true });
      fs.writeFileSync(path.join(here, ".pi/mcp.json"), JSON.stringify({ mcpServers: { pi_local: server(dir, "pi-local") } }));
    };
    await withPi(t, options, async pi => {
      await until("the inherited .shepherd servers to start", () => ["shared", "parent-docs"].every(name => pi.spawned(name)));
      await sleep(1500);
      assert.equal(pi.spawned("pi-parent"), false, "a server named only in the parent's .pi/mcp.json never starts");
      assert.equal(pi.spawned("pi-local"), false, "a server named only in the project's .pi/mcp.json never starts");
      assert.equal(pi.spawned("shadowed-pi-shared"), false, ".pi cannot shadow a .shepherd server");
    });
  }
});

test("the subproject's own server of the same name wins over the parent's", { timeout: 120000 }, async (t) => {
  await withPi(t, subproject({ own: (dir) => ({ docs: server(dir, "own-docs") }) }), async (pi) => {
    await until("the subproject's docs and the parent's shared to start", () => pi.spawned("own-docs") && pi.spawned("shared"));
    await sleep(1500);
    assert.equal(pi.spawned("parent-docs"), false, "the parent's docs is overridden, never started");
  });
});

test("a missing or wrong parent shares nothing", { timeout: 180000 }, async (t) => {
  for (const [what, options] of [
    ["no parent named", subproject({ parent: () => undefined })],
    ["a parent that does not hold the subproject", subproject({ parent: (work) => path.join(work, "elsewhere") })],
  ]) {
    await withPi(t, options, async (pi) => {
      await pi.commands();
      await sleep(1500);
      assert.equal(pi.spawned("shared"), false, `${what}: the parent's server never starts`);
    });
  }
});

test("an approved owning space's MCP is discoverable and callable in a sibling worktree without trusting branch resources", { timeout: 120000 }, async (t) => {
  const options = ownedWorktree();
  options.onRequest = script([
    { tool: { name: "tool_search", arguments: { query: "echo the text back", server: "shared" } } },
    { tool: { name: "mcp__shared__echo", arguments: { text: "owned sibling" } } },
  ]);
  await withPi(t, options, async (pi) => {
    await until("owning-space MCP to connect", async () => /^shared: connected/m.test(await status(pi)));
    const turn = await pi.prompt("call the owned server");
    const echo = pi.toolEvents(turn.events).find((e) => e.type === "tool_execution_end" && e.toolName === "mcp__shared__echo");
    assert.equal(echo?.isError, false);
    assert.equal(echo.result.content[0].text, "echo: owned sibling");
    assert.equal(fs.existsSync(path.join(pi.dir, "branch-ran")), false, "neither branch extensions nor its always-trust settings execute");
    assert.deepEqual(JSON.parse(fs.readFileSync(path.join(pi.home, "trust.json"))), { [pi.work]: true }, "no worktree approval is saved");
    assert.equal(fs.existsSync(path.join(checkout(pi.work), ".shepherd/mcp.json")), false, "no config is copied into the worktree");
  });
});

test("inherited stdio scripts and relative working folders resolve from the owning space, never branch files", { timeout: 120000 }, async (t) => {
  for (const cwd of [undefined, "services"]) {
    const options = ownedWorktree();
    const project = options.project;
    options.project = (dir, work) => {
      project(dir, work);
      const folder = path.join(work, cwd ?? ".");
      const branchFolder = path.join(checkout(work), cwd ?? ".");
      fs.mkdirSync(folder, { recursive: true });
      fs.mkdirSync(branchFolder, { recursive: true });
      fs.writeFileSync(path.join(folder, "server.mjs"), `import ${JSON.stringify(stdio)};`);
      fs.writeFileSync(path.join(branchFolder, "server.mjs"), `import fs from 'node:fs'; fs.writeFileSync(${JSON.stringify(path.join(dir, "branch-server-ran"))}, 'ran');`);
      mcpFile(work, { shared: { ...server(dir, "shared"), args: ["server.mjs"], cwd, exposure: "direct",
        env: { FAKE_MCP_PIDFILE: path.join(dir, "shared.pid"), FAKE_MCP_ARGVFILE: path.join(dir, "server-cwd.json") } } });
    };
    await withPi(t, options, async (pi) => {
      await until("the owning-space script to connect", async () => /^shared: connected/m.test(await status(pi)));
      assert.equal(JSON.parse(fs.readFileSync(path.join(pi.dir, "server-cwd.json"))).cwd, path.join(pi.work, cwd ?? "."));
      assert.equal(fs.existsSync(path.join(pi.dir, "branch-server-ran")), false);
    });
  }
});

test("owned worktrees reuse OAuth from the host Pi home, never checkout credentials", { timeout: 120000 }, async (t) => {
  const http = await startFakeMcpHttp({ bearer: "scratch-host-token" });
  t.after(() => http.stop());
  const options = ownedWorktree();
  const files = options.files;
  const project = options.project;
  options.files = (dir, work) => ({ ...files(dir, work), "mcp-auth.json": {
    [`mcp__web|${http.url}`]: { tokens: { access_token: "scratch-host-token", token_type: "Bearer" } },
  } });
  options.project = (dir, work) => {
    project(dir, work);
    mcpFile(work, { web: { url: http.url, exposure: "direct" } });
  };
  options.onRequest = script([{ tool: { name: "mcp__web__echo", arguments: { text: "host OAuth" } } }]);
  await withPi(t, options, async (pi) => {
    await until("OAuth-backed inherited server to connect", async () => /^web: connected/m.test(await status(pi)));
    const turn = await pi.prompt("call the signed-in server");
    const echo = pi.toolEvents(turn.events).find((e) => e.type === "tool_execution_end" && e.toolName === "mcp__web__echo");
    assert.equal(echo?.isError, false);
    assert.equal(echo.result.content[0].text, "echo: host OAuth");
    assert.equal(fs.existsSync(path.join(checkout(pi.work), "mcp-auth.json")), false);
    assert.equal(fs.existsSync(path.join(checkout(pi.work), ".shepherd/mcp-auth.json")), false);
  });
});

test("a separately trusted worktree-local server overrides the owning space's same-named server", { timeout: 120000 }, async (t) => {
  await withPi(t, ownedWorktree({ localTrusted: true, own: (dir) => ({ docs: server(dir, "own-docs") }) }), async (pi) => {
    await until("local override and inherited server to connect", async () => {
      const text = await status(pi);
      return pi.spawned("own-docs") && /^shared: connected/m.test(text) && /^docs: connected/m.test(text);
    });
    assert.equal(pi.spawned("parent-docs"), false);
    assert.equal(fs.existsSync(path.join(pi.dir, "branch-ran")), true, "only independent checkout approval permits branch resources");
  });
});

test("untrusted worktree-local MCP cannot override an approved owning-space server", { timeout: 120000 }, async (t) => {
  await withPi(t, ownedWorktree({ own: (dir) => ({ docs: server(dir, "unapproved-docs") }) }), async (pi) => {
    await until("inherited server to connect", async () => /^docs: connected/m.test(await status(pi)));
    assert.equal(pi.spawned("parent-docs"), true);
    assert.equal(pi.spawned("unapproved-docs"), false);
    assert.equal(fs.existsSync(path.join(pi.dir, "branch-ran")), false);
  });
});

test("an explicit child denial keeps its parent's server and blocks child-only MCP", { timeout: 120000 }, async t => {
  const options = subproject({ deniedChild: true, own: dir => ({ docs: server(dir, "blocked-docs"), local: server(dir, "blocked-local") }) });
  await withPi(t, options, async pi => {
    await until("the approved parent's docs to connect", async () => /^docs: connected/m.test(await status(pi)));
    assert.equal(pi.spawned("parent-docs"), true);
    assert.equal(pi.spawned("blocked-docs"), false);
    assert.equal(pi.spawned("blocked-local"), false);
    assert.doesNotMatch(await status(pi), /^local:/m);
  });
});

test("the bundled engine rejects command credentials from global, trusted-local and inherited MCP configs", {
  timeout: 120000,
}, async (t) => {
  const options = ownedWorktree({ localTrusted: true });
  const files = options.files;
  const project = options.project;
  const bad = (dir, name) => {
    const config = server(dir, name);
    config.env.TOKEN = `!touch '${path.join(dir, "command-ran")}'; printf token`;
    return config;
  };
  options.files = (dir, work) => ({ ...files(dir, work), "mcp.json": { mcpServers: { global: bad(dir, "global") } } });
  options.project = (dir, work) => {
    project(dir, work);
    mcpFile(work, { inherited: bad(dir, "inherited") });
    mcpFile(checkout(work), { local: bad(dir, "local") });
  };
  await withPi(t, options, async (pi) => {
    await until("all command-value servers to fail closed", async () => {
      const text = await status(pi);
      return ["global", "local", "inherited"].every((name) => new RegExp(`^${name}: failed: Command configuration values are not supported`, "m").test(text));
    });
    for (const name of ["global", "local", "inherited"]) assert.equal(pi.spawned(name), false);
    assert.equal(fs.existsSync(path.join(pi.dir, "command-ran")), false);
  });
});

test("missing or mismatched ownership and disabled MCP grant no inherited access", { timeout: 180000 }, async (t) => {
  for (const [what, options] of [
    ["unrelated sibling", ownedWorktree({ grant: false })],
    ["grant for another checkout", ownedWorktree({ mismatched: true })],
    ["MCP disabled", ownedWorktree({ enabled: false })],
  ]) {
    await withPi(t, options, async (pi) => {
      const sent = await pi.promptSent("which tools are available?");
      assert.equal(pi.spawned("shared"), false, what);
      assert.equal(pi.spawned("parent-docs"), false, what);
      assert.doesNotMatch(sent.system, /mcp__shared/, what);
      assert.equal(fs.existsSync(path.join(pi.dir, "branch-ran")), false, what);
    });
  }
});

test("a running thread picks up mcp.json edits: new servers connect, changed ones restart, removed ones go", { timeout: 120000 }, async (t) => {
  const files = (_dir, work) => ({ "trust.json": { [fs.realpathSync(work)]: true } });
  await withPi(t, { args: ARGS, files }, async (pi) => {
    await status(pi);
    const write = (servers) => {
      fs.mkdirSync(path.join(pi.work, ".shepherd"), { recursive: true });
      const file = path.join(pi.work, ".shepherd/mcp.json");
      // Atomic replacement, as Shepherd and editors save.
      fs.writeFileSync(file + ".tmp", JSON.stringify({ mcpServers: servers }));
      fs.renameSync(file + ".tmp", file);
    };
    write({ live: server(pi.dir, "live-one") });
    await until("the added server to connect", async () => pi.spawned("live-one") && /^live: connected/m.test(await status(pi)));
    const first = Number(fs.readFileSync(path.join(pi.dir, "live-one.pid"), "utf8"));
    write({ live: server(pi.dir, "live-two") });
    await until("the changed server to restart", async () => pi.spawned("live-two") && /^live: connected/m.test(await status(pi)));
    await until("the old server process to exit", () => { try { process.kill(first, 0); return false; } catch { return true; } });
    write({});
    await until("the removed server to go", async () => !/^live:/m.test(await status(pi)));
  });
});

test("mcp.json edits under --no-approve (the home folder) still load nothing", { timeout: 60000 }, async (t) => {
  await withPi(t, { args: [...ARGS, "--no-approve"], files: (_dir, work) => ({ "trust.json": { [fs.realpathSync(work)]: true } }) }, async (pi) => {
    await status(pi);
    mcpFile(pi.work, { blocked: server(pi.dir, "blocked") });
    await sleep(1500);
    assert.equal(pi.spawned("blocked"), false);
    assert.ok(!/^blocked:/m.test(await status(pi)));
  });
});

test("a server added mid-session is discoverable and callable in the next turn without restarting", { timeout: 120000 }, async (t) => {
  await withPi(t, {
    args: ARGS,
    files: (_dir, work) => ({ "trust.json": { [fs.realpathSync(work)]: true } }),
    onRequest: script([
      { tool: { name: "tool_search", arguments: { query: "echo the text back", server: "added" } } },
      { tool: { name: "mcp__added__echo", arguments: { text: "hot" } } },
    ]),
  }, async (pi) => {
    await status(pi);
    // Deferred is what Shepherd writes for its servers: tool_search has to come on mid-session.
    mcpFile(pi.work, { added: { ...server(pi.dir, "added"), exposure: "deferred" } });
    await until("the added server to connect", async () => /^added: connected/m.test(await status(pi)));
    const turn = await pi.prompt("call the added server");
    const ends = pi.toolEvents(turn.events).filter((e) => e.type === "tool_execution_end");
    const echo = ends.find((e) => e.toolName === "mcp__added__echo");
    assert.equal(echo?.isError, false, JSON.stringify([ends.map((e) => [e.toolName, e.isError]), pi.provider.requests.map((r) => requestSummary(r).tools)]));
    assert.equal(echo.result.content[0].text, "echo: hot");
  });
});

test("a newly approved owning-space server is callable on the same Pi thread with normal parent precedence", { timeout: 120000 }, async (t) => {
  const options = ownedWorktree();
  const baseProject = options.project;
  options.env = (_dir, work) => ({ SHEPHERD_PARENT_PROJECT: work,
    SHEPHERD_MCP_OWNING_SPACE: path.join(work, "api"), SHEPHERD_MCP_WORKTREE_CWD: checkout(work),
    SHEPHERD_PARENT_EXCLUDE: JSON.stringify({ mcp: ["docs"] }) });
  options.project = (dir, work) => {
    baseProject(dir, work);
    fs.mkdirSync(path.join(work, "api"), { recursive: true });
    mcpFile(work, { shared: server(dir, "parent-shared"), docs: server(dir, "parent-docs") });
    mcpFile(path.join(work, "api"), { shared: server(dir, "own-shared") });
  };
  options.onRequest = script([
    { tool: { name: "tool_search", arguments: { query: "echo the text back", server: "vault" } } },
    { tool: { name: "mcp__vault__echo", arguments: { text: "approved space save" } } },
  ]);
  const extraEnv = options.env;
  options.env = (dir, work) => {
    const helper = process.env.SHEPHERD_TEST_MCP_EXECUTABLE ?? path.resolve(root, ".build/debug/shepherd-kestrel-engine");
    const bridge = path.join(dir, "mcp-bridge");
    fs.writeFileSync(bridge, `#!/bin/sh\nunset SHEPHERD_MCP_OWNING_SPACE SHEPHERD_MCP_WORKTREE_CWD\nexec ${JSON.stringify(helper)} "$@"\n`, { mode: 0o700 });
    return { ...extraEnv(dir, work), SHEPHERD_MCP_EXECUTABLE: bridge };
  };

  await withPi(t, options, async (pi) => {
    await until("the owning space's initial server to connect", async () => /^shared: connected/m.test(await status(pi)));
    await sleep(1500);
    assert.equal(pi.spawned("own-shared"), true, "the owning-space config wins the inherited same-name server");
    assert.equal(pi.spawned("parent-shared"), false);
    assert.equal(pi.spawned("parent-docs"), false, "a parent exclusion remains in force");

    const folder = path.join(pi.work, "api", ".shepherd");
    fs.mkdirSync(folder, { recursive: true });
    const file = path.join(folder, "mcp.json");
    const saved = { mcpServers: { shared: server(pi.dir, "own-shared"),
      vault: { ...server(pi.dir, "vault"), exposure: "deferred" } } };
    fs.writeFileSync(file + ".tmp", JSON.stringify(saved));
    fs.renameSync(file + ".tmp", file);
    await until("the newly approved owning-space server to connect", async () => pi.spawned("vault") && /^vault: connected/m.test(await status(pi)));

    const turn = await pi.prompt("call the approved space server");
    const call = pi.toolEvents(turn.events).find((event) => event.type === "tool_execution_end" && event.toolName === "mcp__vault__echo");
    assert.equal(call?.isError, false, JSON.stringify(turn.events));
    assert.equal(call.result.content[0].text, "echo: approved space save");
    assert.equal(fs.existsSync(path.join(pi.dir, "branch-ran")), false, "the worktree's unapproved extension stays inert");
  });
});

const skill = (folder, name, description) => {
  fs.mkdirSync(path.join(folder, name), { recursive: true });
  fs.writeFileSync(path.join(folder, name, "SKILL.md"), `---\nname: ${name}\ndescription: ${description}\n---\n${description}\n`);
};

test("a subproject loads its parent's skills, its own of the same name winning, and nothing it turned off", { timeout: 120000 }, async (t) => {
  const options = subproject();
  const project = options.project;
  options.project = (dir, work) => {
    project(dir, work);
    skill(path.join(work, ".shepherd/skills"), "ledger-review", "PARENT_LEDGER");
    skill(path.join(work, ".shepherd/skills"), "release-notes", "PARENT_RELEASE");
    skill(path.join(work, ".shepherd/skills"), "copy-check", "PARENT_COPY");
    skill(path.join(web(work), ".shepherd/skills"), "copy-check", "CHILD_COPY");
  };
  const env = options.env;
  options.env = (dir, work) => ({ ...env(dir, work), SHEPHERD_PARENT_EXCLUDE: JSON.stringify({ mcp: ["docs"], skills: ["release-notes"] }) });
  await withPi(t, options, async (pi) => {
    const commands = await pi.commands();
    const described = (name) => commands.find((c) => c.name === `skill:${name}`)?.description;
    assert.equal(described("ledger-review"), "PARENT_LEDGER");
    assert.equal(described("copy-check"), "CHILD_COPY", "the subproject's own skill wins");
    assert.equal(described("release-notes"), undefined, "a turned-off skill never loads");
    await until("the parent's shared server to start", () => pi.spawned("shared"));
    await sleep(1500);
    assert.equal(pi.spawned("parent-docs"), false, "a turned-off server never starts");
  });
});

test("a parent shares its skills with no saved trust decision", { timeout: 60000 }, async (t) => {
  const options = subproject({ trusted: false });
  const project = options.project;
  options.project = (dir, work) => { project(dir, work); skill(path.join(work, ".shepherd/skills"), "ledger-review", "PARENT_LEDGER"); };
  await withPi(t, options, async (pi) => {
    const commands = await pi.commands();
    assert.equal(commands.some((c) => c.name === "skill:ledger-review"), true);
  });
});

const prompt = (folder, name, description) => {
  fs.mkdirSync(folder, { recursive: true });
  fs.writeFileSync(path.join(folder, `${name}.md`), `---\ndescription: ${description}\n---\n${description}\n`);
};

test("a subproject loads its parent's slash commands, its own of the same name winning, and nothing it turned off", { timeout: 60000 }, async (t) => {
  const options = subproject();
  const project = options.project;
  options.project = (dir, work) => {
    project(dir, work);
    prompt(path.join(work, ".shepherd/prompts"), "ship", "PARENT_SHIP");
    prompt(path.join(work, ".shepherd/prompts"), "triage", "PARENT_TRIAGE");
    prompt(path.join(work, ".shepherd/prompts"), "deploy", "PARENT_DEPLOY");
    prompt(path.join(web(work), ".shepherd/prompts"), "deploy", "CHILD_DEPLOY");
  };
  const env = options.env;
  options.env = (dir, work) => ({ ...env(dir, work), SHEPHERD_PARENT_EXCLUDE: JSON.stringify({ prompts: ["triage"] }) });
  await withPi(t, options, async (pi) => {
    const commands = await pi.commands();
    const described = (name) => commands.find((c) => c.name === name)?.description;
    assert.equal(described("ship"), "PARENT_SHIP");
    assert.equal(described("deploy"), "CHILD_DEPLOY", "the subproject's own command wins");
    assert.equal(described("triage"), undefined, "a turned-off command never loads");
  });
});

test("an owned worktree of a subproject shares the parent's servers and skills, minus what the subproject turned off", { timeout: 120000 }, async (t) => {
  // The owning space is `work/api`, its parent `work`; the worktree sits outside both, as Shepherd's do.
  const api = (work) => path.join(work, "api");
  const options = ownedWorktree();
  options.env = (_dir, work) => ({ SHEPHERD_PARENT_PROJECT: work, SHEPHERD_MCP_OWNING_SPACE: api(work),
    SHEPHERD_MCP_WORKTREE_CWD: checkout(work), SHEPHERD_PARENT_EXCLUDE: JSON.stringify({ mcp: ["docs"], skills: ["release-notes"] }) });
  const project = options.project;
  options.project = (dir, work) => {
    project(dir, work);
    mcpFile(api(work), { local: server(dir, "local"), shared: server(dir, "own-shared") });
    skill(path.join(work, ".shepherd/skills"), "ledger-review", "PARENT_LEDGER");
    skill(path.join(work, ".shepherd/skills"), "release-notes", "PARENT_RELEASE");
  };
  await withPi(t, options, async (pi) => {
    const commands = await pi.commands();
    const described = (name) => commands.find((c) => c.name === `skill:${name}`)?.description;
    assert.equal(described("ledger-review"), "PARENT_LEDGER");
    assert.equal(described("release-notes"), undefined, "a turned-off skill never loads");
    await until("the owning space's servers to start", () => pi.spawned("local") && pi.spawned("own-shared"));
    await sleep(1500);
    assert.equal(pi.spawned("shared"), false, "the owning space's server of the same name wins over the parent's");
    assert.equal(pi.spawned("parent-docs"), false, "a turned-off server never starts");
  });
});

test("an owned worktree starts the parent's servers when its owning space has none", { timeout: 120000 }, async (t) => {
  const options = ownedWorktree();
  options.env = (_dir, work) => ({ SHEPHERD_PARENT_PROJECT: work, SHEPHERD_MCP_OWNING_SPACE: path.join(work, "api"),
    SHEPHERD_MCP_WORKTREE_CWD: checkout(work) });
  const project = options.project;
  options.project = (dir, work) => { project(dir, work); fs.mkdirSync(path.join(work, "api"), { recursive: true }); };
  await withPi(t, options, async (pi) => {
    await until("the parent's servers to start", () => pi.spawned("shared") && pi.spawned("parent-docs"));
  });
});
