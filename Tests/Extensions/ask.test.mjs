// The ask-the-user extension against a stand-in for pi's extension API: inert without its
// variable, one tool, a question that goes through pi's native dialog in the shape Shepherd's
// question dock reads, and a cancel that is never an answer.
// Run: PI_PACKAGE_DIR=/path/to/pi-coding-agent node --test Tests/Extensions/ask.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as path from "node:path";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to the installed Pi package");
const { createJiti } = createRequire(path.join(pkg, "package.json"))("jiti");
const jiti = createJiti(import.meta.url, { alias: { typebox: path.join(pkg, "node_modules/typebox/build/index.mjs") } });
const { default: install } = await jiti.import(path.join(root, "Extensions/shepherd-ask.ts"));

function load(env) {
  const saved = process.env.SHEPHERD_EXT_ASK;
  if (env === undefined) delete process.env.SHEPHERD_EXT_ASK; else process.env.SHEPHERD_EXT_ASK = env;
  const tools = new Map();
  try { install({ registerTool: (tool) => tools.set(tool.name, tool), on() {} }); }
  finally { if (saved === undefined) delete process.env.SHEPHERD_EXT_ASK; else process.env.SHEPHERD_EXT_ASK = saved; }
  return tools;
}

test("inert without SHEPHERD_EXT_ASK=1", () => {
  assert.equal(load(undefined).size, 0);
  assert.equal(load("0").size, 0);
  assert.deepEqual([...load("1").keys()], ["ask_user"]);
});

test("a question with options is one native input Shepherd turns into buttons and a field; the answer comes back", async () => {
  const tool = load("1").get("ask_user");
  const dialogs = [];
  const ctx = { hasUI: true, ui: { input: async (title, placeholder) => { dialogs.push({ title, placeholder }); return "30 days"; } } };
  const result = await tool.execute("call-1", { question: "How long should we keep logs?", options: ["7 days", "30 days", "Say anything"], short: "retention?" }, undefined, undefined, ctx);
  assert.deepEqual(dialogs, [{ title: 'How long should we keep logs?\n\nOptions:\n["7 days","30 days"]', placeholder: "Say anything" }]);
  assert.equal(result.isError, undefined);
  assert.deepEqual(result.details, { answer: "30 days" });
  assert.match(result.content[0].text, /answered: 30 days/);
  // Free text: the plain question, no placeholder.
  await tool.execute("call-2", { question: "Which branch?" }, undefined, undefined, ctx);
  assert.deepEqual(dialogs.at(-1), { title: "Which branch?", placeholder: undefined });
  // Details follow the one-line question after a blank line, ahead of the options.
  await tool.execute("call-3", { question: "Keep\nlogs?", details: "They cost disk.\n\nOld ones are rarely read.", options: ["Yes", "No"] }, undefined, undefined, ctx);
  assert.deepEqual(dialogs.at(-1), { title: 'Keep logs?\n\nThey cost disk.\n\nOld ones are rarely read.\n\nOptions:\n["Yes","No"]', placeholder: "Say anything" });
});

test("a dismissed question is reported, never answered, and bad input or no UI is an error", async () => {
  const tool = load("1").get("ask_user");
  const dismissed = await tool.execute("c", { question: "Continue?" }, undefined, undefined, { hasUI: true, ui: { input: async () => undefined } });
  assert.deepEqual(dismissed.details, { cancelled: true });
  assert.match(dismissed.content[0].text, /did not answer/);
  const silent = await tool.execute("c", { question: "Continue?" }, undefined, undefined, { hasUI: false, ui: { input: async () => { throw Error("never"); } } });
  assert.equal(silent.isError, true);
  const asked = [];
  const ctx = { hasUI: true, ui: { input: async () => { asked.push(1); return "x"; } } };
  assert.equal((await tool.execute("c", { question: "   " }, undefined, undefined, ctx)).isError, true);
  assert.equal((await tool.execute("c", { question: "q", options: ["a", "b", "c", "d", "e", "f", "g"] }, undefined, undefined, ctx)).isError, true);
  // A question past one short sentence is refused so the background goes in details.
  assert.equal((await tool.execute("c", { question: "x".repeat(301) }, undefined, undefined, ctx)).isError, true);
  assert.equal((await tool.execute("c", { question: "q", details: "x".repeat(1601) }, undefined, undefined, ctx)).isError, true);
  assert.equal(asked.length, 0, "no dialog opens for a refused call");
});

test("options with pictures: a Pictures trailer Shepherd draws, names with descriptions, the recommended one tagged, the name heard back", async () => {
  const tool = load("1").get("ask_user");
  const dialogs = [];
  let reply;
  const ctx = { hasUI: true, cwd: "/tmp/acme-web", ui: { input: async (title, placeholder) => { dialogs.push({ title, placeholder }); return reply(title); } } };
  const options = ["Words in the box: They appear in the message as you talk", "Floating pill: They wait in a pill until you let go", "Talk mode"];
  const pictures = ["d-1/A.dc.html@0,400,560,220", "d-1/B.dc.html@0,0,0,20", "shots/talk.png"];
  reply = () => "Floating pill\nThey wait in a pill until you let go";
  const result = await tool.execute("p", { question: "How should the composer show dictation?", options, pictures, recommended: "Words in the box" },
    undefined, undefined, ctx);
  const [question, rest] = dialogs[0].title.split("\n\nOptions:\n");
  assert.equal(question, "How should the composer show dictation?");
  const [shown, trailer] = rest.split("\n\nPictures:\n");
  assert.deepEqual(JSON.parse(shown), [
    "Words in the box (Recommended)\nThey appear in the message as you talk",
    "Floating pill\nThey wait in a pill until you let go",
    "Talk mode",
  ]);
  // A crop that isn't a box drops the picture, never just the crop; a path is made absolute against the thread's folder, and may be cut too.
  assert.deepEqual(JSON.parse(trailer), [
    { design: "d-1", board: "A.dc.html", crop: [0, 400, 560, 220] },
    null,
    { path: "/tmp/acme-web/shots/talk.png" },
  ]);
  assert.deepEqual(result.details, { answer: "Floating pill" });
  assert.match(result.content[0].text, /^The person answered: Floating pill \(A picture from an image path/, "talk.png isn't there");
  for (const crop of ["", "0", "oops", "-1,0,1,2", "0,1,2,0", "1e8,0,2,2", "0,0,2", "0,0,1,1@1,2,3,4"]) {
    await tool.execute("bad", { question: "Which?", options, pictures: ["a.png@" + crop] }, undefined, undefined, ctx);
    assert.ok(!dialogs.at(-1).title.includes("Pictures:"));
  }
  await tool.execute("retina", { question: "Which?", options,
    pictures: ["sidebar@2x.png", "sidebar@2x.png@1,2,3,4", "sidebar@2x.png@0,0,0,4"] }, undefined, undefined, ctx);
  assert.deepEqual(JSON.parse(dialogs.at(-1).title.split("\n\nPictures:\n")[1]), [
    { path: "/tmp/acme-web/sidebar@2x.png" }, { path: "/tmp/acme-web/sidebar@2x.png", crop: [1, 2, 3, 4] }, null,
  ]);
  // The person's own words come back as typed.
  reply = () => "Something with a waveform";
  assert.deepEqual((await tool.execute("p", { question: "Which?", options, pictures }, undefined, undefined, ctx)).details,
                   { answer: "Something with a waveform" });
  await tool.execute("p", { question: "Which?", options, pictures: ["", "/shots/b.png@10,10,100,50"] }, undefined, undefined, ctx);
  assert.deepEqual(JSON.parse(dialogs.at(-1).title.split("\n\nPictures:\n")[1]), [null, { path: "/shots/b.png", crop: [10, 10, 100, 50] }, null]);
});

test("without pictures, options keep their colons and only the recommended tag is added and taken off again", async () => {
  const tool = load("1").get("ask_user");
  const dialogs = [];
  const ctx = { hasUI: true, ui: { input: async (title) => { dialogs.push(title); return "Ratio: 16:9 (Recommended)"; } } };
  const result = await tool.execute("r", { question: "Which ratio?", options: ["Ratio: 16:9", "Ratio: 4:3"], pictures: ["", ""], recommended: "Ratio: 16:9" },
    undefined, undefined, ctx);
  assert.equal(dialogs[0], 'Which ratio?\n\nOptions:\n["Ratio: 16:9 (Recommended)","Ratio: 4:3"]');
  assert.deepEqual(result.details, { answer: "Ratio: 16:9" });
});

test("an option the agent marked (Recommended) itself comes back as its name; typed words come back as typed", async () => {
  const tool = load("1").get("ask_user");
  let reply;
  const ctx = { hasUI: true, cwd: "/tmp", ui: { input: async (title) => reply(title) } };
  const options = ["Words in the box (Recommended): They appear as you talk", "Floating pill: They wait in a pill"];
  reply = (title) => JSON.parse(title.split("\n\nOptions:\n")[1].split("\n\nPictures:\n")[0])[0];
  const picked = await tool.execute("r", { question: "Which?", options, pictures: ["d-1/A.dc.html", "d-1/B.dc.html"] }, undefined, undefined, ctx);
  assert.deepEqual(picked.details, { answer: "Words in the box" });
  // Without pictures the whole option comes back, less the tag.
  reply = () => "Yes (Recommended)";
  assert.deepEqual((await tool.execute("r", { question: "Ship it?", options: ["Yes (Recommended)", "No"] }, undefined, undefined, ctx)).details,
                   { answer: "Yes" });
  reply = () => "Keep it (Recommended)";
  assert.deepEqual((await tool.execute("r", { question: "Which?", options, pictures: ["d-1/A.dc.html", ""] }, undefined, undefined, ctx)).details,
                   { answer: "Keep it (Recommended)" }, "words the person typed are never changed");
});

test("an image path outside the thread's folder and the temp folder is answered with where pictures may come from", async () => {
  const tool = load("1").get("ask_user");
  const ctx = { hasUI: true, cwd: "/tmp", ui: { input: async () => "Floating pill" } };
  const options = ["Words in the box", "Floating pill"];
  const outside = await tool.execute("p", { question: "Which?", options, pictures: ["/bin/sh", ""] }, undefined, undefined, ctx);
  assert.match(outside.content[0].text, /^The person answered: Floating pill \(A picture from an image path shows only from/);
  const fs = await import("node:fs");
  const os = await import("node:os");
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), "ask-"));
  fs.writeFileSync(path.join(folder, "talk.png"), "");
  const inside = await tool.execute("p", { question: "Which?", options, pictures: [path.join(folder, "talk.png"), ""] }, undefined, undefined, ctx);
  fs.rmSync(folder, { recursive: true });
  assert.equal(inside.content[0].text, "The person answered: Floating pill");
});
