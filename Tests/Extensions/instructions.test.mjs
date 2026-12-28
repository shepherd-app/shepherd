// Shepherd's root instructions reach pi's system prompt where Settings ▸ Instructions says they
// do, rendered by pi's own prompt builder; suggest_instruction drafts a line over a stand-in
// Shepherd socket. No model provider, only temporary files.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as net from "node:net";
import * as os from "node:os";
import * as path from "node:path";
import { jiti, pkg, root } from "./fixtures/jiti-loader.mjs";
const { default: install } = await jiti.import(path.join(root, "Extensions/shepherd-instructions.ts"));
const { buildSystemPrompt, normalizeBuildSystemPromptOptions } = await import(path.join(pkg, "dist/core/system-prompt.js"));

/** A pi stand-in that records handlers, and the environment one agent launch sets. */
function launch(files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-instructions-"));
  const instructions = path.join(dir, "instructions");
  const agentDir = path.join(dir, "pi");
  fs.mkdirSync(instructions);
  fs.mkdirSync(agentDir);
  for (const [name, text] of Object.entries(files)) fs.writeFileSync(path.join(instructions, name), text);
  const saved = { dir: process.env.SHEPHERD_INSTRUCTIONS_DIR, agent: process.env.PI_CODING_AGENT_DIR };
  process.env.SHEPHERD_INSTRUCTIONS_DIR = instructions;
  process.env.PI_CODING_AGENT_DIR = agentDir;
  const handlers = {};
  install({ on: (name, handler) => { (handlers[name] ??= []).push(handler); } });
  const emit = (name, event) => { for (const handler of handlers[name] ?? []) handler(event); };
  return {
    instructions, agentDir, handlers,
    start: () => emit("session_start", { type: "session_start", reason: "startup" }),
    /** One run's prompt options, as pi hands a fresh copy to every run's handlers. */
    run: (options) => {
      const current = normalizeBuildSystemPromptOptions(options);
      emit("before_agent_start", { type: "before_agent_start", prompt: "hi", systemPromptOptions: current });
      return current;
    },
    restore: () => {
      for (const [key, value] of [["SHEPHERD_INSTRUCTIONS_DIR", saved.dir], ["PI_CODING_AGENT_DIR", saved.agent]]) {
        if (value === undefined) delete process.env[key]; else process.env[key] = value;
      }
      fs.rmSync(dir, { recursive: true, force: true });
    },
  };
}

test("without SHEPHERD_INSTRUCTIONS_DIR the extension registers nothing", () => {
  const saved = process.env.SHEPHERD_INSTRUCTIONS_DIR;
  delete process.env.SHEPHERD_INSTRUCTIONS_DIR;
  const handlers = [];
  install({ on: (name) => handlers.push(name) });
  if (saved !== undefined) process.env.SHEPHERD_INSTRUCTIONS_DIR = saved;
  assert.deepEqual(handlers, []);
});

test("mcp_setup sends only the bounded draft to Shepherd and reports the user's saved outcome", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-mcp-setup-"));
  const socketPath = path.join(dir, "s.sock");
  const saved = Object.fromEntries(["SHEPHERD_AGENT_ID", "SHEPHERD_SOCKET", "SHEPHERD_AUTOMATION", "SHEPHERD_CHILD",
    "SHEPHERD_PROJECT_COORDINATOR", "SHEPHERD_DESIGN_ID", "SHEPHERD_ORCHESTRATOR"].map((key) => [key, process.env[key]]));
  let received;
  let outcome = "saved";
  const server = net.createServer((socket) => {
    let buffered = "";
    socket.setEncoding("utf8");
    socket.on("data", (chunk) => {
      buffered += chunk;
      const newline = buffered.indexOf("\n");
      if (newline < 0) return;
      received = JSON.parse(buffered.slice(0, newline));
      socket.end(JSON.stringify({ type: "mcpSetup", id: received.id, scope: { kind: "space", name: "Example" }, outcome }) + "\n");
    });
  });
  try {
    await new Promise((resolve, reject) => {
      server.once("error", reject);
      server.listen(socketPath, resolve);
    });
    process.env.SHEPHERD_AGENT_ID = "agent-scratch";
    process.env.SHEPHERD_SOCKET = socketPath;
    delete process.env.SHEPHERD_AUTOMATION;
    delete process.env.SHEPHERD_CHILD;
    delete process.env.SHEPHERD_PROJECT_COORDINATOR;
    delete process.env.SHEPHERD_DESIGN_ID;
    delete process.env.SHEPHERD_ORCHESTRATOR;
    let tool;
    install({ on: () => {}, registerTool: (definition) => { if (definition.name === "mcp_setup") tool = definition; } });
    assert.ok(tool, "interactive thread gets mcp_setup");
    assert.deepEqual(Object.keys(tool.parameters.properties).sort(), ["args", "command", "destination", "name", "url"]);
    assert.deepEqual(tool.parameters.required, ["name", "destination"]);
    assert.equal(tool.parameters.properties.name.maxLength, 64);
    assert.equal(tool.parameters.properties.url.maxLength, 2048);
    assert.equal(tool.parameters.properties.command.maxLength, 1024);
    assert.equal(tool.parameters.properties.args.maxItems, 64);
    assert.equal(tool.parameters.properties.args.items.maxLength, 8192);
    const result = await tool.execute("call-1", { name: "fixture-server", destination: "owning_space", command: "fixture-mcp", args: ["--mode", "scratch"] });
    assert.deepEqual(received, { type: "mcpSetup", agentID: "agent-scratch", id: 1, request: {
      name: "fixture-server", destination: "owning_space", command: "fixture-mcp", args: ["--mode", "scratch"],
    } });
    assert.match(result.content[0].text, /Saved in space Example on This Mac/);
    assert.match(result.content[0].text, /did not confirm a live refresh; discovery and a first call are not verified/);

    outcome = "needsSignIn";
    const signIn = await tool.execute("call-2", { name: "fixture-server", destination: "owning_space", command: "fixture-mcp" });
    assert.match(signIn.content[0].text, /Sign-in is needed/);
    assert.match(signIn.content[0].text, /not verified/);
    outcome = "refreshPending";
    const refreshing = await tool.execute("call-3", { name: "fixture-server", destination: "owning_space", command: "fixture-mcp" });
    assert.match(refreshing.content[0].text, /Live refresh is pending/);
    assert.match(refreshing.content[0].text, /not verified/);
    outcome = "ready";
    const ready = await tool.execute("call-4", { name: "fixture-server", destination: "owning_space", command: "fixture-mcp" });
    assert.match(ready.content[0].text, /Verified ready in space Example on This Mac/);
  } finally {
    server.close();
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key]; else process.env[key] = value;
    }
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("cancelling mcp_setup tells Shepherd to dismiss its pending review", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-mcp-cancel-"));
  const socketPath = path.join(dir, "s.sock");
  const saved = Object.fromEntries(["SHEPHERD_AGENT_ID", "SHEPHERD_SOCKET", "SHEPHERD_AUTOMATION", "SHEPHERD_CHILD",
    "SHEPHERD_PROJECT_COORDINATOR", "SHEPHERD_DESIGN_ID", "SHEPHERD_ORCHESTRATOR"].map((key) => [key, process.env[key]]));
  const frames = [];
  let seeRequest;
  let seeCancellation;
  const requestReceived = new Promise((resolve) => { seeRequest = resolve; });
  const cancellationReceived = new Promise((resolve) => { seeCancellation = resolve; });
  const server = net.createServer((socket) => {
    let buffered = "";
    socket.setEncoding("utf8");
    socket.on("data", (chunk) => {
      buffered += chunk;
      for (;;) {
        const newline = buffered.indexOf("\n");
        if (newline < 0) return;
        const frame = JSON.parse(buffered.slice(0, newline));
        buffered = buffered.slice(newline + 1);
        frames.push(frame);
        if (frame.type === "mcpSetup") seeRequest(frame);
        if (frame.type === "cancelAgentRequest") seeCancellation(frame);
      }
    });
  });
  try {
    await new Promise((resolve, reject) => {
      server.once("error", reject);
      server.listen(socketPath, resolve);
    });
    process.env.SHEPHERD_AGENT_ID = "agent-scratch";
    process.env.SHEPHERD_SOCKET = socketPath;
    delete process.env.SHEPHERD_AUTOMATION;
    delete process.env.SHEPHERD_CHILD;
    delete process.env.SHEPHERD_PROJECT_COORDINATOR;
    delete process.env.SHEPHERD_DESIGN_ID;
    delete process.env.SHEPHERD_ORCHESTRATOR;
    let tool;
    install({ on: () => {}, registerTool: (definition) => { if (definition.name === "mcp_setup") tool = definition; } });
    assert.ok(tool);
    const controller = new AbortController();
    const running = tool.execute("call-2", { name: "fixture-server", destination: "global", command: "fixture-mcp" }, controller.signal);
    const rejected = assert.rejects(running, /cancelled/);
    const request = await requestReceived;
    assert.equal(request.type, "mcpSetup");
    controller.abort();
    const cancellation = await cancellationReceived;
    await rejected;
    assert.deepEqual(cancellation, { type: "cancelAgentRequest", id: request.id, agentID: request.agentID });
    assert.equal(frames.length, 2);
  } finally {
    server.close();
    for (const [key, value] of Object.entries(saved)) {
      if (value === undefined) delete process.env[key]; else process.env[key] = value;
    }
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("AGENTS.md sits after pi's root file and before the repo's; APPEND_SYSTEM.md follows pi's own", () => {
  const agent = launch({ "AGENTS.md": "- Prefer small commits.\n", "APPEND_SYSTEM.md": "Never force-push.\n" });
  try {
    agent.start();
    const options = agent.run({
      cwd: "/work/repo",
      contextFiles: [
        { path: path.join(agent.agentDir, "AGENTS.md"), content: "pi root rules" },
        { path: "/work/AGENTS.md", content: "parent folder rules" },
        { path: "/work/repo/AGENTS.md", content: "repo rules" },
      ],
      appendSystemPrompt: "pi's own addendum",
    });
    assert.deepEqual(options.contextFiles.map((file) => file.path), [
      path.join(agent.agentDir, "AGENTS.md"),
      path.join(agent.instructions, "AGENTS.md"),
      "/work/AGENTS.md",
      "/work/repo/AGENTS.md",
    ]);
    assert.equal(options.appendSystemPrompt, "pi's own addendum\n\nNever force-push.");
    const prompt = buildSystemPrompt(options);
    const order = ["pi root rules", "- Prefer small commits.", "parent folder rules", "repo rules"].map((text) => prompt.indexOf(text));
    assert.ok(order.every((at) => at >= 0), "every file is in the prompt");
    assert.deepEqual([...order].sort((a, b) => a - b), order, "in pi's reading order");
    assert.ok(prompt.includes("Never force-push."));
  } finally {
    agent.restore();
  }
});

test("reimported copies of Settings instructions reach the prompt only once", () => {
  const rules = "- Keep user work intact.";
  const append = "Return the result.\n\nReport what was verified.";
  const agent = launch({ "AGENTS.md": rules, "APPEND_SYSTEM.md": append });
  try {
    for (const name of ["AGENTS.md", "AGENTS.override.md"]) {
      // Import and Re-import can put the same instructions back in pi's home.
      fs.writeFileSync(path.join(agent.agentDir, name), `\n${rules}\n`);
      fs.writeFileSync(path.join(agent.agentDir, "APPEND_SYSTEM.md"), `${append}\n`);
      agent.start();
      const options = agent.run({
        cwd: "/work/repo",
        contextFiles: [
          { path: path.join(agent.agentDir, name), content: fs.readFileSync(path.join(agent.agentDir, name), "utf8") },
          { path: "/work/repo/AGENTS.md", content: "Repo-specific rules." },
        ],
        appendSystemPrompt: fs.readFileSync(path.join(agent.agentDir, "APPEND_SYSTEM.md"), "utf8"),
      });
      assert.deepEqual(options.contextFiles.map((file) => file.path), [
        path.join(agent.agentDir, name), "/work/repo/AGENTS.md",
      ]);
      const prompt = buildSystemPrompt(options);
      assert.equal(prompt.split(rules).length - 1, 1);
      assert.equal(prompt.split(append).length - 1, 1);
      assert.equal(fs.readFileSync(path.join(agent.agentDir, name), "utf8"), `\n${rules}\n`, "imports are not rewritten");
    }
  } finally {
    agent.restore();
  }
});

test("partially overlapping instructions are not discarded", () => {
  const shared = "Keep user work intact.";
  const imported = `Imported rule.\n\n${shared}`;
  const agent = launch({ "AGENTS.md": shared, "APPEND_SYSTEM.md": shared });
  try {
    agent.start();
    const options = agent.run({
      cwd: "/work/repo",
      contextFiles: [{ path: path.join(agent.agentDir, "AGENTS.md"), content: imported }],
      appendSystemPrompt: imported,
    });
    assert.deepEqual(options.contextFiles.map((file) => file.content), [imported, shared]);
    assert.equal(options.appendSystemPrompt, `${imported}\n\n${shared}`);
  } finally {
    agent.restore();
  }
});

test("identical repo instructions do not suppress the global instruction file", () => {
  const agent = launch({ "AGENTS.md": "Shared rules." });
  try {
    agent.start();
    const options = agent.run({
      cwd: "/work/repo", contextFiles: [{ path: "/work/repo/AGENTS.md", content: "Shared rules." }],
    });
    assert.deepEqual(options.contextFiles.map((file) => file.path), [
      path.join(agent.instructions, "AGENTS.md"), "/work/repo/AGENTS.md",
    ]);
  } finally {
    agent.restore();
  }
});

test("without pi's own root file, Shepherd's comes first", () => {
  const agent = launch({ "AGENTS.md": "shepherd rules" });
  try {
    agent.start();
    const options = agent.run({ cwd: "/work/repo", contextFiles: [{ path: "/work/repo/AGENTS.md", content: "repo rules" }] });
    assert.deepEqual(options.contextFiles.map((file) => file.content), ["shepherd rules", "repo rules"]);
    assert.equal(options.appendSystemPrompt, "", "no APPEND_SYSTEM.md adds nothing");
  } finally {
    agent.restore();
  }
});

test("a running session keeps the version it started with, and every run gets it once", () => {
  const agent = launch({ "AGENTS.md": "first version", "APPEND_SYSTEM.md": "first rule" });
  try {
    agent.start();
    fs.writeFileSync(path.join(agent.instructions, "AGENTS.md"), "second version");
    fs.writeFileSync(path.join(agent.instructions, "APPEND_SYSTEM.md"), "second rule");
    for (let run = 0; run < 2; run++) {
      const options = agent.run({ cwd: "/work", contextFiles: [] });
      assert.deepEqual(options.contextFiles.map((file) => file.content), ["first version"]);
      assert.equal(options.appendSystemPrompt, "first rule");
    }
    agent.start();
    const next = agent.run({ cwd: "/work", contextFiles: [] });
    assert.deepEqual(next.contextFiles.map((file) => file.content), ["second version"]);
    assert.equal(next.appendSystemPrompt, "second rule");
  } finally {
    agent.restore();
  }
});

test("empty or missing files add nothing", () => {
  const agent = launch({ "AGENTS.md": "  \n\n" });
  try {
    agent.start();
    const options = agent.run({ cwd: "/work", contextFiles: [], appendSystemPrompt: "pi's own addendum" });
    assert.deepEqual(options.contextFiles, []);
    assert.equal(options.appendSystemPrompt, "pi's own addendum");
  } finally {
    agent.restore();
  }
});

/**
 * Runs `body` with Settings ▸ Experiments ▸ Suggested instructions on for `files`, against a
 * stand-in Shepherd socket that answers each request with `answer(frame)`.
 */
async function withSuggestions(files, answer, body) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "sh-suggest-"));
  const socketPath = path.join(dir, "s");
  const frames = [];
  const server = net.createServer((socket) => {
    let buffer = "";
    socket.setEncoding("utf8");
    socket.on("data", (chunk) => {
      buffer += chunk;
      const index = buffer.indexOf("\n");
      if (index < 0) return;
      const frame = JSON.parse(buffer.slice(0, index));
      frames.push(frame);
      const reply = answer(frame);
      const text = typeof reply === "string" ? reply : JSON.stringify(reply) + "\n";
      socket.write(text.slice(0, 7));
      setImmediate(() => socket.end(text.slice(7)));
    });
  });
  await new Promise((resolve) => server.listen(socketPath, resolve));
  const keys = ["SHEPHERD_SUGGEST_FILES", "SHEPHERD_AGENT_ID", "SHEPHERD_SOCKET"];
  const saved = keys.map((key) => process.env[key]);
  for (const [key, value] of [["SHEPHERD_SUGGEST_FILES", files], ["SHEPHERD_AGENT_ID", "a1"], ["SHEPHERD_SOCKET", socketPath]]) {
    if (value === undefined) delete process.env[key]; else process.env[key] = value;
  }
  const tools = new Map();
  try {
    install({ on: () => {}, registerTool: (tool) => tools.set(tool.name, tool) });
    await body(tools, frames);
  } finally {
    keys.forEach((key, index) => {
      if (saved[index] === undefined) delete process.env[key]; else process.env[key] = saved[index];
    });
    await new Promise((resolve) => server.close(resolve));
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

const suggestion = (outcome) => (frame) => ({ type: "suggestion", id: frame.id, outcome });

test("suggest_instruction is offered only while the experiment is on for this agent", async () => {
  await withSuggestions(undefined, suggestion("waiting"), async (tools) => assert.equal(tools.has("suggest_instruction"), false));
  await withSuggestions("", suggestion("waiting"), async (tools) => assert.equal(tools.has("suggest_instruction"), false));
  await withSuggestions("AGENTS.md", suggestion("waiting"), async (tools) => {
    const tool = tools.get("suggest_instruction");
    assert.ok(tool, "the tool is registered");
    assert.deepEqual(Object.keys(tool.parameters.properties).sort(), ["line", "reason"], "one file needs no choice");
  });
  await withSuggestions("AGENTS.md,APPEND_SYSTEM.md,notes.md", suggestion("waiting"), async (tools) => {
    assert.deepEqual(Object.keys(tools.get("suggest_instruction").parameters.properties).sort(), ["file", "line", "reason"]);
  });
});

test("a suggestion goes to Shepherd, and the reply says what became of it", async () => {
  const outcomes = ["waiting", "alreadyWaiting", "dismissed", "inFile"];
  let next = 0;
  await withSuggestions("AGENTS.md,APPEND_SYSTEM.md", (frame) => suggestion(outcomes[next++])(frame), async (tools, frames) => {
    const tool = tools.get("suggest_instruction");
    const texts = [];
    for (const params of [
      { line: "- Ask for join keys first.", reason: "Two services re-ran." },
      { line: "- Ask for join keys first.", reason: "Again.", file: "APPEND_SYSTEM.md" },
      { line: "- Retry flaky tests.", reason: "It passed on retry.", file: "notes.md" },
      { line: "- Prefer the standard library.", reason: "A dependency broke." },
    ]) {
      const result = await tool.execute("call", params);
      texts.push(result.content[0].text);
    }
    assert.deepEqual(texts, [
      "Suggested for AGENTS.md. The user decides whether to add it; nothing is written until they do.",
      "That line is already waiting for the user.",
      "The user dismissed that line before, so it is not suggested again.",
      "AGENTS.md already has that line.",
    ]);
    assert.deepEqual(frames[0], {
      type: "suggestInstruction", agentID: "a1", line: "- Ask for join keys first.", reason: "Two services re-ran.",
      file: "AGENTS.md", id: 1,
    });
    // A file it may suggest for is kept; anything else falls back to the first.
    assert.deepEqual(frames.map((frame) => frame.file), ["AGENTS.md", "APPEND_SYSTEM.md", "AGENTS.md", "AGENTS.md"]);
  });
});

test("suggestion replies keep first-line, empty/malformed, CRLF and unknown-reply behavior", async () => {
  for (const line of ["\n", "not-json\n"]) {
    await withSuggestions("AGENTS.md", () => line + '{"type":"suggestion","outcome":"waiting"}\n', async tools => {
      await assert.rejects(tools.get("suggest_instruction").execute("call", { line: "- Test", reason: "" }), /could not read.*protocol/);
    });
  }
  // The tool validates reply type, but historically does not correlate its id.
  await withSuggestions("AGENTS.md", () => '{"type":"unknown","id":999,"outcome":"waiting"}\r\nnot-json\n', async tools => {
    await assert.rejects(tools.get("suggest_instruction").execute("call", { line: "- Test", reason: "" }), /Shepherd did not take the suggestion/);
  });
  await withSuggestions("AGENTS.md", () => '{"type":"suggestion","id":999,"outcome":"waiting"}\r\nnot-json\n', async tools => {
    const result = await tools.get("suggest_instruction").execute("call", { line: "- Test", reason: "" });
    assert.match(result.content[0].text, /Suggested for AGENTS.md/);
  });
});

test("a refusal fails the tool call with Shepherd's reason", async () => {
  const refuse = (frame) => ({ type: "error", id: frame.id, code: "invalid", message: "Suggest one line at a time." });
  await withSuggestions("AGENTS.md", refuse, async (tools) => {
    await assert.rejects(tools.get("suggest_instruction").execute("call", { line: "- a\n- b", reason: "" }),
                         /Suggest one line at a time\. \(invalid\)/);
  });
});
