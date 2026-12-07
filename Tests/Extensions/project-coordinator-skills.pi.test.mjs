// A Project's coordinator takes the person's skills and prompt templates as any thread does: what its composer's "$" and "/"
// menus list, and what a sent `/skill:name` or `/template` becomes. The flags are the coordinator's (PiLaunch.agent, coordinator: true).
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import { withPi, until, requestSummary } from "./fixtures/pi-rpc-harness.mjs";

const COORDINATOR = ["--no-approve", "--no-builtin-tools", "--no-extensions", "--no-context-files"];
const write = (file, text) => { fs.mkdirSync(path.dirname(file), { recursive: true }); fs.writeFileSync(file, text); };

test("a coordinator lists and expands the person's skills and prompt templates, not its project's", { timeout: 30000 }, async t => {
  const requests = [];
  await withPi(t, {
    args: COORDINATOR,
    files: () => ({
      "skills/tidy/SKILL.md": "---\nname: tidy\ndescription: Tidy the space\n---\nTIDY INSTRUCTIONS\n",
      "prompts/plan.md": "---\ndescription: Plan the work\n---\nPLAN FOR $ARGUMENTS",
    }),
    // The space the coordinator runs in is not trusted (`--no-approve`): its own skills and prompts stay out.
    project: (_dir, work) => {
      write(path.join(work, ".pi/skills/local/SKILL.md"), "---\nname: local\ndescription: Project skill\n---\nLOCAL\n");
      write(path.join(work, ".shepherd/prompts/local-prompt.md"), "LOCAL PROMPT");
    },
    onRequest: (request) => { requests.push(request); return { text: "ok" }; },
  }, async pi => {
    const commands = (await pi.commands()).map(c => `${c.source}:${c.name}`).sort();
    assert.deepEqual(commands, ["prompt:plan", "skill:skill:tidy"]);

    assert.equal((await pi.request({ type: "prompt", message: "/skill:tidy the desk" })).success, true);
    await until("the skill's turn", () => requests.length >= 1);
    const skillTurn = requestSummary(requests[0]);
    const said = JSON.stringify(skillTurn.messages.filter(m => m.role === "user"));
    assert.match(said, /<skill name=\\"tidy\\"/);
    assert.match(said, /TIDY INSTRUCTIONS/);
    assert.match(said, /the desk/);
    // No read tool: pi lists no skill in the coordinator's system prompt, so the menus cost it no context.
    assert.deepEqual(skillTurn.tools, []);
    assert.doesNotMatch(skillTurn.system, /tidy/);

    await until("idle", async () => !(await pi.request({ type: "get_state" })).data.isStreaming);
    assert.equal((await pi.request({ type: "prompt", message: "/plan the launch" })).success, true);
    await until("the template's turn", () => requests.length >= 2);
    assert.match(JSON.stringify(requestSummary(requests[1]).messages), /PLAN FOR the launch/);
  });
});
