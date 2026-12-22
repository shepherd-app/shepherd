import "./hermetic-env.mjs";
import assert from "node:assert/strict";
import { test } from "node:test";
import { withPi, until } from "./fixtures/pi-rpc-harness.mjs";

test("startup UI answers bypass initialization while state and prompts wait", { timeout: 30000 }, async (t) => {
  await withPi(t, {
    settings: { extensions: ["-builtin:mcp", "-builtin:codemode", "-builtin:tool-search", "./startup.ts"] },
    files: () => ({ "startup.ts": `export default function(pi) {
      let answered = false;
      pi.on("session_start", async (_, ctx) => {
        answered = await ctx.ui.confirm("Startup permission", "Continue?", { timeout: 10000 });
        process.stderr.write("startup-answer:" + answered + "\\n");
      });
      pi.on("before_agent_start", () => {
        if (!answered) throw new Error("Prompt ran before startup permission");
      });
    }` }),
  }, async (pi) => {
    const state = pi.request({ type: "get_state" });
    const prompt = pi.request({ type: "prompt", message: "hello" });
    const question = await until("the startup confirmation", () => pi.events.find((e) => e.type === "extension_ui_request" && e.method === "confirm"));
    assert.equal(pi.provider.requests.length, 0, "no inference before permission");
    assert.equal(pi.events.some((e) => e.type === "response"), false, "startup is not advertised as ready");
    pi.child.stdin.write(JSON.stringify({ type: "extension_ui_response", id: question.id, confirmed: true }) + "\n");
    const [ready, sent] = await Promise.all([state, prompt]);
    assert.equal(ready.success, true);
    assert.equal(sent.success, true);
    assert.match(pi.stderr, /startup-answer:true/);
    await until("the first turn to settle", () => pi.events.some((e) => e.type === "agent_settled"), 10000);
    assert.equal(pi.provider.requests.length, 1, "the queued first prompt executes once");
  });
});
