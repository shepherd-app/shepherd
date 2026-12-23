// A scripted OpenAI chat-completions (and Anthropic messages) provider for the opt-in real-engine thread tests
// (Tests/ShepherdSessionsIntegrationTests/EngineThreadTests.swift): no network, no model.
// Prints {"port":N} once listening and exits when stdin closes. What it answers depends on the
// last user message, so one pi can be driven through every turn shape:
//
//   "tool …"    one bash call (`echo hi`); the turn ends with "tool done" once the result is back
//   "call <tool> <json>"  that tool once, then what it answered ("… [N images]" when pictures came with it)
//   "recall …"  each earlier user message it was sent, as "read: a | b"
//   "system a | b"  whether the system prompt holds each of a and b, as "yes,no"
//   "long N"    an answer N characters long
//   a notice with a cut answer in it: "read: " and the notice's end
//   "slow …"    sixty words, fifty milliseconds apart, so a Stop or a queued message lands mid-turn
//   "think …"   a reasoning block (`reasoning_content`) before "thought about it"
//   "limit …"   Anthropic's usage limit: a 429 `rate_limit_error` asking for a retry hours away
//   "work N …"  N bash calls (`sleep 1`), one a turn, then "worked": a long first run
//   "work N as <tool> …"  the same, each call by that name (offered or not, as a model copying a name from its history
//               would) running `sleep 1; echo ran-<i>`
//   propose_title  the namer's request: "Worked fixture title" once it lists the agent's
//               tool calls (<work>), else "Quick fixture title"
//   goal continuation  a goal's hidden "Continue work on the entire current goal…" calls goal_finish (met, "all done")
//               when it is offered
//   compaction  pi's summarization request (its prompt wraps the conversation in <conversation>)
//               is answered with a fixed summary
//   otherwise   "ok"
import * as http from "node:http";
import { existsSync } from "node:fs";

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const textOf = (message) => (typeof message?.content === "string" ? message.content : (message?.content ?? []).map((part) => part.text ?? "").join("\n"));
const usage = { prompt_tokens: 100, completion_tokens: 10, total_tokens: 110 };

const server = http.createServer(async (req, res) => {
  let raw = "";
  try {
    for await (const chunk of req) raw += chunk;
  } catch (error) {
    // Stopping a thread can cancel an in-flight title request before its body arrives.
    // Keep serving the next thread in the same benchmark or handoff test.
    if (!req.complete && error.code === "ECONNRESET") return;
    throw error;
  }
  const body = JSON.parse(raw);
  // A harness's note on a moved thread (HarnessHistory.noteType, shepherd-status.ts withHarnessNote) is context, not the
  // person asking or a turn of the conversation: what is asked is the latest other user message.
  const isNote = (message) => message.role === "user" && textOf(message).startsWith("[Shepherd] This thread moved here");
  const conversation = body.messages.filter((message) => !isNote(message));
  const last = conversation.at(-1);
  const users = body.messages.filter((message) => message.role === "user");
  const asked = users.filter((message) => !isNote(message)).at(-1);
  const text = textOf(asked);
  const sinceAsked = body.messages.slice(body.messages.lastIndexOf(asked) + 1);
  const chunk = (delta, finish, extra) => `data: ${JSON.stringify({ id: "engine", object: "chat.completion.chunk", created: 1, model: body.model,
    choices: [{ index: 0, delta, finish_reason: finish ?? null }], ...(extra ? { usage: extra } : {}) })}\n\n`;
  let closed = false;
  res.on("close", () => { closed = true; });
  if (/^limit/.test(text)) {
    res.writeHead(429, { "content-type": "application/json", "retry-after": "18000" });
    return res.end(JSON.stringify({ type: "error", error: { type: "rate_limit_error", message: "This request would exceed your account's rate limit. Please try again later." } }));
  }
  res.writeHead(200, { "content-type": "text/event-stream" });
  const finish = (reason) => { if (!closed) res.end(chunk({}, reason, usage) + "data: [DONE]\n\n"); };

  if (body.tools?.some((tool) => tool.function?.name === "propose_title")) {
    const title = text.includes("<task>\nVerify sidebar totals\n</task>") ? "Verify sidebar totals on CI"
      : text.includes("<work>") ? "Worked fixture title" : "Quick fixture title";
    res.write(chunk({ tool_calls: [{ index: 0, id: "call_title", type: "function",
      function: { name: "propose_title", arguments: JSON.stringify({ title }) } }] }));
    return finish("tool_calls");
  }
  if (text.startsWith("Continue work on the entire current goal") && last.role === "user"
    && body.tools?.some((tool) => tool.function?.name === "goal_finish")) {
    res.write(chunk({ tool_calls: [{ index: 0, id: "call_goal_finish", type: "function",
      function: { name: "goal_finish", arguments: JSON.stringify({ outcome: "met",
        summary: users.filter((m) => textOf(m) === "goal handoff marker").length === 1 ? "saw one handoff" : "all done" }) } }] }));
    return finish("tool_calls");
  }
  if (text.startsWith("Context for this image:\nvision probe")) {
    const seen = last.content.some(part => part.type === "image_url" && part.image_url.url.startsWith("data:image/png;base64,"));
    res.write(chunk({ content: `${body.model} saw ${seen ? "a picture" : "no picture"}` }));
    return finish("stop");
  }
  if (text.startsWith("vision probe")) {
    res.write(chunk({ content: `reader: ${text}` }));
    return finish("stop");
  }
  if (text.startsWith("composer probe")) {
    const images = Array.isArray(last.content) ? last.content.filter(part => part.type === "image_url" && part.image_url.url.startsWith("data:image/png;base64,")) : [];
    res.write(chunk({ content: `received ${images.length} images on ${body.model}` }));
    return finish("stop");
  }
  const long = /^long (\d+)$/.exec(text);
  if (long) {
    res.write(chunk({ content: "x".repeat(Number(long[1])) }));
    return finish("stop");
  }
  if (text.includes("[Cut at ")) {
    res.write(chunk({ content: `read: ${text.slice(-900)}` }));
    return finish("stop");
  }
  // "recall …" says each earlier user message it was sent, so a test sees what the model read (context a harness added
  // reads as a user message).
  if (/^recall/.test(text)) {
    const earlier = users.filter(message => message !== asked).map(textOf);
    res.write(chunk({ content: `read: ${earlier.join(" | ")}` }));
    return finish("stop");
  }
  // "system a | b" says whether the system prompt holds each of a and b ("yes,no"), so a test sees what the harness told the
  // model before the run.
  const systemQuery = /^system (.+)$/s.exec(text);
  if (systemQuery && last.role === "user") {
    const prompt = body.messages.filter(message => message.role === "system" || message.role === "developer").map(textOf).join("\n");
    res.write(chunk({ content: systemQuery[1].split(" | ").map(words => prompt.includes(words) ? "yes" : "no").join(",") }));
    return finish("stop");
  }
  // A tool's pictures, which a chat-completions harness sends as a user message after the tool results: say what the
  // tool answered and how many pictures came with it.
  const previous = conversation.at(-2);
  if (last.role === "user" && Array.isArray(last.content) && previous?.role === "tool") {
    const pictures = last.content.filter(part => part.type === "image_url" && /^data:image\/png;base64,./.test(part.image_url?.url ?? "")).length;
    if (pictures > 0) {
      res.write(chunk({ content: `${textOf(previous)} [${pictures} image${pictures === 1 ? "" : "s"}]` }));
      return finish("stop");
    }
  }
  // "call <tool> <json>" calls that tool once and says what it answered, or the tools offered when it is not among them.
  const named = /^call ([a-z_]+) (\{.*\})$/s.exec(text);
  if (named) {
    const offered = (body.tools ?? []).map(t => t.function.name);
    const answer = content => { res.write(chunk({ content })); return finish("stop"); };
    if (last.role === "tool") return answer(textOf(last));
    if (!offered.includes(named[1])) return answer(`Not offered: ${offered.join(",")}`);
    res.write(chunk({ tool_calls: [{ index: 0, id: `call_${named[1]}`, type: "function", function: { name: named[1], arguments: named[2] } }] }));
    return finish("tool_calls");
  }
  // Run the real extension and wire, without relying on a model to decide which tool to call.
  const delegate = /^delegate replay ([\da-f-]+)$/.exec(text);
  const worker = text.includes("Assignment from your lead: run the replay check");
  const review = /^Team results for review\.[\s\S]*?([\da-f-]{36}) attempt ([\da-f-]{36}):/.exec(text);
  if (delegate || worker || review) {
    const say = content => { res.write(chunk({ content })); return finish("stop"); };
    const available = (body.tools ?? []).map(t => t.function.name);
    const name = delegate ? "orchestrator_assign" : worker ? "orchestrator_evidence" : "orchestrator_review";
    if (!available.includes(name) || available.includes("bash") !== worker) return say(`Wrong tools: ${available.join(",")}`);
    if (last.role === "tool") return say(textOf(last));
    const args = delegate ? { engineer: "Rowan", expertise: "Delivery", title: "Replay", spaceID: delegate[1], prompt: "run the replay check" }
      : worker ? { text: "Observed one alert.", outcome: "passed" } : { assignmentID: review[1], attemptID: review[2], evidence: "Verified one alert.", outcome: "passed" };
    res.write(chunk({ tool_calls: [{ index: 0, id: `call_${name}`, type: "function", function: { name, arguments: JSON.stringify(args) } }] }));
    return finish("tool_calls");
  }
  const work = /^work (\d+)(?: as ([a-z_]+))?/.exec(text);
  if (work) {
    const done = sinceAsked.filter((message) => message.role === "tool").length;
    if (done >= Number(work[1])) {
      res.write(chunk({ content: "worked" }));
      return finish("stop");
    }
    const command = work[2] ? `sleep 1; echo ran-${done}` : "sleep 1";
    res.write(chunk({ tool_calls: [{ index: 0, id: `work_${done}`, type: "function",
      function: { name: work[2] ?? "bash", arguments: JSON.stringify({ command }) } }] }));
    return finish("tool_calls");
  }
  const lastTool = body.messages.filter(message => message.role === "assistant").at(-1)?.tool_calls?.at(-1)?.function?.name;
  if (text === "mcp probe" && lastTool !== "codemode") {
    const name = lastTool === "tool_search" ? "codemode" : "tool_search";
    const args = name === "tool_search" ? { query: "Echo the text back", limit: 5 } : {
      code: 'const names = ALL_TOOLS.filter(t => t.name.startsWith("mcp__probe__")); text({mcpNames:names.map(t => t.name)}); if (names.some(t => t.name === "mcp__probe__echo")) text(await tools.mcp__probe__echo({text:"approved scratch project"}));'
    };
    res.write(chunk({ tool_calls: [{ index: 0, id: "call_" + name, type: "function", function: { name, arguments: JSON.stringify(args) } }] }));
    return finish("tool_calls");
  }
  const recoveryTools = body.messages.slice(body.messages.findLastIndex(message => message.role === "user") + 1)
    .filter(message => message.role === "tool").length;
  if (text === "slow after tool failure" && recoveryTools < 2) {
    res.write(chunk({ tool_calls: [{ index: 0, id: `recovery_${recoveryTools}`, type: "function",
      function: { name: "bash", arguments: JSON.stringify({ command: recoveryTools ? "echo recovered" : "exit 1" }) } }] }));
    return finish("tool_calls");
  }
  const orphan = /^(?:(launch|workflow) )?orphan job ([a-z]+)( finish| gated| question| failure| deadline| sibling| cancel)?$/.exec(text);
  if (orphan) {
    const [, dispatch, name, settle = ""] = orphan;
    const call = (tool, args) => {
      res.write(chunk({ tool_calls: [{ index: 0, id: `call_${tool}`, type: "function",
        function: { name: tool, arguments: JSON.stringify(args) } }] }));
      return finish("tool_calls");
    };
    if (last.role === "tool" && dispatch === "workflow" && settle === " cancel" && lastTool === "shepherd_workflow") {
      const workflow = JSON.parse(textOf(last));
      if (workflow.state === "running") {
        const deadline = Date.now() + 30000;
        while (!closed && !existsSync(`${name}.finish`) && Date.now() < deadline) await sleep(30);
        if (!closed) return call("shepherd_workflow", { action: "cancel", id: workflow.id });
      }
    } else if (last.role === "tool" && !dispatch) {
      if (!settle) return; // Keep the helper active until it is stopped.
      if (settle !== " finish") {
        const deadline = Date.now() + 30000;
        while (!closed && !existsSync(`${name}.finish`) && Date.now() < deadline) await sleep(30);
      }
      if (settle === " question" && lastTool === "bash") {
        return call("shepherd_parent_message", { message: "Which test answer?", needsReply: true });
      }
      if (settle === " failure") return finish("length");
    } else if (last.role !== "tool") {
      const task = { task: `orphan job ${name}${settle}`, name, agent: "worker", delivery: "report" };
      if (dispatch === "launch") return call("shepherd_child_start", task);
      if (dispatch === "workflow") {
        const run = `runs.run(${JSON.stringify(name)}, ${JSON.stringify({ ...task, task: `orphan job ${name}` })})`;
        const failure = 'runs.run("robin", { name: "robin", task: "orphan job robin failure", delivery: "report" })';
        return call("shepherd_workflow", {
          async: settle === " cancel", delivery: "report",
          workflowScript: `return await ${settle === " sibling" ? `Promise.all([${run}, ${failure}])` : run}`,
          ...(settle === " deadline" ? { timeoutSeconds: 8 } : {}),
        });
      }
      const quote = (s) => `'${s.replaceAll("'", "'\\''")}'`;
      // The fixture leaves its group and ancestry. Removing the scratch directory
      // also releases it, so fixture cleanup never signals a raw PID.
      const job = `const fs = require('node:fs'), cwd = process.cwd();
        const timer = setInterval(() => { if (!fs.existsSync(cwd)) clearInterval(timer); }, 50);
        setTimeout(() => clearInterval(timer), 45000).unref();
        fs.writeFileSync('${name}.pid', String(process.pid));`;
      const detach = `require('node:child_process').spawn(process.execPath, ['-e', ${JSON.stringify(job)}], {detached: true, stdio: 'ignore'}).unref()`;
      return call("bash", { command: `${quote(process.execPath)} -e ${quote(detach)}` });
    }
  }
  if (last.role === "tool" && text !== "slow after tool failure") {
    res.write(chunk({ content: "tool done" }));
    return finish("stop");
  }
  if (/^tool/.test(text)) {
    res.write(chunk({ tool_calls: [{ index: 0, id: "call_1", type: "function", function: { name: "bash", arguments: "" } }] }));
    res.write(chunk({ tool_calls: [{ index: 0, function: { arguments: JSON.stringify({ command: "echo hi" }) } }] }));
    return finish("tool_calls");
  }
  if (/^slow/.test(text)) {
    for (let i = 0; i < 60 && !closed; i++) {
      res.write(chunk({ content: `word${i} ` }));
      await sleep(50);
    }
    return finish("stop");
  }
  if (/^think/.test(text)) {
    res.write(chunk({ reasoning_content: "weighing it" }));
    res.write(chunk({ content: "thought about it" }));
    return finish("stop");
  }
  if (text.includes("<conversation>")) {
    res.write(chunk({ content: "## Summary\nthe conversation so far" }));
    return finish("stop");
  }
  res.write(chunk({ content: "ok" }));
  finish("stop");
});

server.listen(0, "127.0.0.1", () => process.stdout.write(JSON.stringify({ port: server.address().port }) + "\n"));
process.stdin.on("end", () => process.exit(0));
process.stdin.resume();
