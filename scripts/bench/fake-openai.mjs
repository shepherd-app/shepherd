// The benchmark's offline provider: an OpenAI chat-completions endpoint that answers every scenario with a fixed
// stream, as fast as the socket takes it, so a run measures the harness and not a model or a network.
// Prints {"port":N} once listening and exits when stdin closes. With BENCH_PROVIDER_LOG set, appends one JSON line
// per request: when it arrived, when the first and last bytes of the answer were written (epoch ms, sub-ms precision),
// how big the request was, and what it answered. No request bodies are kept.
//
// The scenario is the marker in the last user message:
//   [bench:trivial]   "ok"
//   [bench:long]      1,500 one-token chunks (about 1,500 tokens)
//   [bench:tools]     three reads, one shell command, one edit, then "done": four model requests
//   [bench:setup]     "ok" (the large message that builds a long history)
//   [bench:question]  forty one-token chunks
// A harness's namer (a `propose_title` tool) and a compaction request are answered too.
import * as http from "node:http";
import { appendFileSync } from "node:fs";

const log = process.env.BENCH_PROVIDER_LOG;
const now = () => performance.timeOrigin + performance.now();
const textOf = (m) => (typeof m?.content === "string" ? m.content : (m?.content ?? []).map((p) => p.text ?? "").join("\n"));

const words = "the quick brown fox jumps over a lazy dog while seven bright stars watch from far above".split(" ");
const longChunks = Array.from({ length: 1500 }, (_, i) => (i % 60 === 59 ? "\n" : " ") + words[i % words.length]);
const questionChunks = Array.from({ length: 40 }, (_, i) => " " + words[i % words.length]);

const server = http.createServer(async (req, res) => {
  const received = now();
  let raw = "";
  for await (const chunk of req) raw += chunk;
  const body = JSON.parse(raw);
  const messages = body.messages ?? [];
  const users = messages.filter((m) => m.role === "user");
  const lastUser = textOf(users.at(-1));
  // A harness may add its own user messages (instructions, reminders): the scenario is the last one that names one.
  const lastUserIndex = messages.findLastIndex((m) => m.role === "user" && /\[bench:[a-z]+\]/.test(textOf(m)));
  const scenario = lastUserIndex < 0 ? "other" : /\[bench:([a-z]+)\]/.exec(textOf(messages[lastUserIndex]))[1];
  const offered = (body.tools ?? []).map((t) => t.function?.name);
  // Model requests since the message that asked for tools: which step of the tool scenario this is.
  const step = messages.slice(lastUserIndex + 1).filter((m) => m.role === "assistant").length;

  let first = null;
  let chunks = 0;
  const write = (delta, finish, usage) => {
    const line = `data: ${JSON.stringify({ id: "bench", object: "chat.completion.chunk", created: 1, model: body.model,
      choices: [{ index: 0, delta, finish_reason: finish ?? null }], ...(usage ? { usage } : {}) })}\n\n`;
    res.write(line);
    if (first === null) first = now();
    chunks += 1;
  };
  const usage = { prompt_tokens: Math.round(raw.length / 4), completion_tokens: 0, total_tokens: 0 };
  res.writeHead(200, { "content-type": "text/event-stream" });
  const finish = (reason, kind) => {
    write({}, reason, usage);
    res.end("data: [DONE]\n\n");
    const last = now();
    if (log) appendFileSync(log, JSON.stringify({ received, first, last, bytesIn: raw.length, messages: messages.length,
      scenario, step, kind, chunks, tools: offered.length }) + "\n");
  };
  const say = (pieces, kind) => {
    for (const piece of pieces) write({ content: piece });
    usage.completion_tokens = pieces.length;
    finish("stop", kind);
  };
  const call = (calls, kind) => {
    write({ tool_calls: calls.map((c, index) => ({ index, id: `call_${step}_${index}`, type: "function",
      function: { name: c.name, arguments: JSON.stringify(c.args) } })) });
    finish("tool_calls", kind);
  };

  if (offered.includes("propose_title")) return call([{ name: "propose_title", args: { title: "Benchmark thread" } }], "title");
  if (/<conversation>/.test(lastUser)) return say(["Summary of the benchmark conversation."], "compaction");
  if (scenario === "trivial" || scenario === "setup") return say(["ok"], scenario);
  if (scenario === "long") return say(longChunks, scenario);
  if (scenario === "question") return say(questionChunks, scenario);
  if (scenario === "tools" && !offered.includes("read") && offered.includes("codemode")) {
    // Kestrel's file tools live inside its codemode tool (a JavaScript body calling tools.read and tools.edit): the same
    // reads and edit, as Kestrel's model is asked to make them.
    if (step === 0) return call([{ name: "codemode", args: { script: "return (await Promise.all([tools.read({path: 'src/alpha.py'}), "
      + "tools.read({path: 'src/beta.py'}), tools.read({path: 'notes.md'})])).join('\\n')" } }], "tools-read");
    if (step === 1) return call([{ name: "shell", args: { command: "ls -la src && wc -l src/*.py" } }], "tools-shell");
    if (step === 2) return call([{ name: "codemode", args: { script: "return await tools.edit({path: 'notes.md', "
      + "old_string: 'status: TODO', new_string: 'status: DONE'})" } }], "tools-edit");
    return say([" done"], "tools-final");
  }
  if (scenario === "tools") {
    const shell = offered.includes("bash") ? "bash" : "shell";
    const edit = offered.includes("edit") && !offered.includes("shell")
      ? { path: "notes.md", edits: [{ oldText: "status: TODO", newText: "status: DONE" }] }
      : { path: "notes.md", old_string: "status: TODO", new_string: "status: DONE" };
    // Kestrel edits only a file it has read, so the note is read too.
    if (step === 0) return call([{ name: "read", args: { path: "src/alpha.py" } }, { name: "read", args: { path: "src/beta.py" } },
      { name: "read", args: { path: "notes.md" } }], "tools-read");
    if (step === 1) return call([{ name: shell, args: { command: "ls -la src && wc -l src/*.py" } }], "tools-shell");
    if (step === 2) return call([{ name: "edit", args: edit }], "tools-edit");
    return say([" done"], "tools-final");
  }
  return say(["ok"], "other");
});

server.listen(0, "127.0.0.1", () => process.stdout.write(JSON.stringify({ port: server.address().port }) + "\n"));
process.stdin.on("end", () => process.exit(0));
process.stdin.resume();
