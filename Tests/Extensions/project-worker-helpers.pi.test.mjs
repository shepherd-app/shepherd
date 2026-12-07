// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/project-worker-helpers.pi.test.mjs
// A real pi launched as a Project worker (the Project context and children extensions, the Project's environment)
// runs a skill that starts a reviewer helper, the way b-check does, and the helper's findings reach the worker's
// next model call in the same activation. A local fake provider plays both models; a socket plays the host.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { root, startThread } from "./context-harness.mjs";

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(what, fn, timeout = 60000) {
  const end = Date.now() + timeout;
  while (!fn()) { if (Date.now() > end) throw Error(`Timed out waiting for ${what}`); await sleep(20); }
}

test("a Project worker runs a skill that starts a reviewer helper and reads its findings in the same activation", { timeout: 120000 }, async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "sh-pwh-"));
  const skill = path.join(dir, "pi", "skills", "fresh-review");
  fs.mkdirSync(skill, { recursive: true });
  fs.writeFileSync(path.join(skill, "SKILL.md"), "---\nname: fresh-review\ndescription: Review a diff with a fresh helper.\n---\n\n"
    + "SKILL_BODY: start one reviewer helper with shepherd_child_start (agent reviewer, delivery continue), then end your turn.\n");
  const scope = { key: { ownerID: "owner", projectID: "project", operationID: "op-1" }, workerAgentID: "agent-fixture", sessionID: "", generation: 1 };
  const said = (body) => JSON.stringify(body ?? {});
  const thread = await startThread({
    dir, extensions: ["status", "children"], extra: [path.join(root, "Extensions", "shepherd-project-context.ts")], mcp: false, defer: false,
    env: { SHEPHERD_PROJECT_CONTEXT: JSON.stringify({ projectID: "project" }), SHEPHERD_PROJECT_COORDINATOR: "0" },
    onFrame(frame, reply) {
      if (frame.type === "childScope") reply({ type: "childScope", id: frame.id, scope: { ...scope, sessionID: frame.sessionID } });
      else if (frame.type === "projectRuntime") reply({ type: "projectRuntime", id: frame.id, project: { id: "project", settings: { instructions: "" }, memory: [], tasks: [] } });
      else if (frame.type === "prepareProjectConfiguration") reply({ type: "ok", id: frame.id });
    },
    onRequest({ body }) {
      const text = said(body);
      // The helper: a fresh pi whose only way out is its parent.
      if (text.includes("shepherd_parent_message")) return { outputText: "FINDINGS_OK: no blockers" };
      if (text.includes("FINDINGS_OK")) return { outputText: "REVIEW_MERGED" };
      if (!text.includes("REVIEW_THE_DIFF")) {
        assert.ok(text.includes("SKILL_BODY"), "the skill's instructions reach the worker's model");
        return { tool: { name: "shepherd_child_start", arguments: { agent: "reviewer", task: "REVIEW_THE_DIFF", delivery: "continue" } } };
      }
      return { outputText: "waiting for the reviewer" };
    },
  });
  try {
    const active = thread.tools().active ?? [];
    await thread.turn("/skill:fresh-review");
    assert.ok(thread.tools().active.includes("shepherd_child_start") || active.includes("shepherd_child_start"), "a Project worker has the helper tools");
    assert.ok(thread.frames.some((f) => f.type === "childScope"), "the start asked the host for the activation's scope");
    // The helper's completion wakes the worker with its findings: a continuation of the same activation.
    await until("the worker to read the helper's findings", () => thread.fake.requests.some((r) => said(r.body).includes("FINDINGS_OK") && !said(r.body).includes("shepherd_parent_message")));
    await until("the continuation to settle", () => thread.settled() >= 2);
    const last = (await thread.messages()).filter((m) => m.role === "assistant").at(-1);
    assert.match(JSON.stringify(last.content), /REVIEW_MERGED/);
  } finally {
    await thread.stop();
  }
});
