// A helper's answer, or a workflow's result, past 16 KiB is cut: whoever reads it is told so and where the rest is.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import { projectConfigHost } from "./fixtures/project-config-host.mjs";
import { childrenSource, harness, providerServer, scratchHome, tempDir, until, withEnv } from "./fixtures/children-harness.mjs";

test("a cut answer says where the rest is, and its notice still ends with the session", { timeout: 120000 }, async () => {
  const dir = tempDir("long"), fixture = providerServer(() => ({ text: "é".repeat(20000) }));
  const port = await fixture.listen();
  const host = await projectConfigHost(path.join(dir, "shepherd.sock"));
  try {
    const home = scratchHome(dir, { port });
    await withEnv({
      HOME: dir, PI_CODING_AGENT_DIR: home, PI_OFFLINE: "1", SHEPHERD_CLIPROXYAPI_CONFIG: undefined,
      SHEPHERD_NATIVE_CHILDREN: "1", SHEPHERD_AGENT_ID: "fixture", SHEPHERD_SOCKET: path.join(dir, "shepherd.sock"), SHEPHERD_EXT_CHILDREN: childrenSource,
    }, async () => {
      const h = await harness(dir);
      const noticeFor = async (title) => {
        await until(() => h.messages.some((m) => m.message.content.includes(title)));
        return h.messages.find((m) => m.message.content.includes(title)).message.content;
      };
      try {
        const { id } = await h.call("start", { task: "report at length" });
        const notice = await noticeFor(`Child ${id}`);
        const done = await h.call("result", { id });
        const mark = `[Cut at 16 KiB. The full conversation is in ${done.sessionFile}]`;
        assert.ok(Buffer.byteLength(done.output) <= 16 * 1024);
        assert.ok(done.output.endsWith(`\n${mark}`), done.output.slice(-300));
        assert.ok(notice.includes(`${mark}\nSession: ${done.sessionFile}\nAttempt: `), notice.slice(-600));

        const workflow = (await h.tools.get("shepherd_workflow").execute("call", { workflowScript: 'return "x".repeat(20000);' }, undefined, undefined, h.ctx)).details;
        const report = await noticeFor(`Workflow ${workflow.id}`);
        assert.ok(report.includes(`[Cut at 16 KiB. shepherd_workflow {action: "status", id: "${workflow.id}"} returns the whole output.]`), report.slice(-600));
      } finally { await h.shutdown(); }
    });
  } finally { await host.close(); await fixture.close(); fs.rmSync(dir, { recursive: true, force: true }); }
});
