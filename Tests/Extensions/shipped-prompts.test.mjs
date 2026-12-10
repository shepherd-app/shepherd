// The slash commands Shepherd ships (Extensions/shepherd-prompts/, installed by ShippedPrompts as <name>.md) and the
// GitHub issue forms /issue files against (.github/ISSUE_TEMPLATE/). Loads pi's own template loader and YAML parser.
// Run: PI_PACKAGE_DIR=/path/to/pi/package node --test Tests/Extensions/shipped-prompts.test.mjs
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to the installed Pi package");
const require = createRequire(path.join(pkg, "package.json"));
const { createJiti } = require("jiti");
const YAML = require("yaml");
const jiti = createJiti(import.meta.url, { alias: { "@earendil-works/pi-coding-agent": path.join(pkg, "dist/index.js") } });
const { default: install } = await jiti.import(path.join(root, "Extensions/shepherd-status.ts"));
const { loadPromptTemplates, expandPromptTemplate } = await import(path.join(pkg, "dist/core/prompt-templates.js"));

const forms = path.join(root, ".github/ISSUE_TEMPLATE");
const source = fs.readFileSync(path.join(root, "Extensions/shepherd-prompts/prompt-issue.md"), "utf8");

/** The prompts folder as ShippedPrompts installs it: prompt-<name>.md becomes <name>.md, placeholders filled. */
function installed() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "sh-prompts-"));
  fs.writeFileSync(path.join(dir, "issue.md"), source.replaceAll("{{SHEPHERD_APP}}", "Shepherd Nightly")
    .replaceAll("{{SHEPHERD_VERSION}}", "0.0.0-nightly.1").replaceAll("{{SHEPHERD_BUILD}}", "1071"));
  return dir;
}

async function discover(prompts) {
  const saved = { ...process.env };
  Object.assign(process.env, { SHEPHERD_SOCKET: "/tmp/no-such.sock", SHEPHERD_AGENT_ID: "agent-1" });
  if (prompts !== undefined) process.env.SHEPHERD_PROMPTS_DIR = prompts;
  const handlers = [];
  try {
    install({ on: (event, cb) => { if (event === "resources_discover") handlers.push(cb); }, registerTool() {}, registerCommand() {},
      registerMessageRenderer() {}, getCommands: () => [], sendMessage() {}, sendUserMessage() {} });
  } finally {
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key];
  }
  const results = await Promise.all(handlers.map((h) => h({ type: "resources_discover", cwd: "/work", reason: "startup" }, { cwd: "/work" })));
  return results.flatMap((r) => r?.promptPaths ?? []);
}

function issue() {
  const { templates, diagnostics } = loadPromptTemplates({ cwd: "/work", agentDir: "/no-agent-dir", promptPaths: [installed()], includeDefaults: false });
  assert.deepEqual(diagnostics, []);
  assert.deepEqual(templates.map((t) => t.name), ["issue"]);
  return templates;
}

test("every agent's status extension hands pi the shipped prompts folder, and nothing without one", async () => {
  const dir = installed();
  assert.deepEqual(await discover(dir), [dir]);
  assert.deepEqual(await discover(path.join(os.tmpdir(), "no-such-prompts")), []);
  assert.deepEqual(await discover(undefined), []);
});

test("/issue is a template with a short description and hint, and wraps the person's words, or asks for them", () => {
  const templates = issue();
  assert.equal(templates[0].description, "File a bug, feature request or question about Shepherd on GitHub");
  assert.equal(templates[0].argumentHint, "[what happened, or what you'd like]");
  const told = expandPromptTemplate("/issue The sidebar forgets its width after a restart", templates);
  assert.match(told, /<report>\nThe sidebar forgets its width after a restart\n<\/report>/);
  assert.match(expandPromptTemplate("/issue", templates), /<report>\n\(nothing yet: ask what they'd like to report\)\n<\/report>/);
  assert.match(told, /Shepherd: Shepherd Nightly 0\.0\.0-nightly\.1 \(build 1071\)/);
  assert(!/\{\{|\$[@1-9]/.test(told), "no placeholder or argument left unfilled");
});

test("/issue files only to shepherd-app/shepherd, only after the person confirms, and with secrets left out", () => {
  const told = expandPromptTemplate("/issue x", issue());
  assert.match(told, /File only to `shepherd-app\/shepherd`, always with `-R shepherd-app\/shepherd`\. Never file to the repository this thread is working in/);
  assert.match(told, /ask them to confirm before you file\. File only after they say yes/);
  assert.match(told, /Never include secrets/);
  assert.match(told, /security\/policy and stop/);
  assert.match(told, /gh issue create -R shepherd-app\/shepherd /);
  assert.match(told, /https:\/\/github\.com\/shepherd-app\/shepherd\/issues\/new\?template=/);
  for (const [, repo] of told.matchAll(/(?:-R|--repo) ([^\s`]+)/g)) assert.equal(repo, "shepherd-app/shepherd");
  for (const [, repo] of told.matchAll(/github\.com\/([\w.-]+\/[\w.-]+)/g)) assert.equal(repo, "shepherd-app/shepherd");
});

const kinds = { checkboxes: true, dropdown: true, input: true, markdown: false, textarea: true };
const labels = ["bug", "enhancement", "question"];

test("every issue form is a valid GitHub issue form, and /issue names each one's label and fields", () => {
  const files = fs.readdirSync(forms).filter((f) => f.endsWith(".yml") && f !== "config.yml").sort();
  assert.deepEqual(files, ["bug.yml", "feature.yml", "question.yml"]);
  for (const file of files) {
    const form = YAML.parse(fs.readFileSync(path.join(forms, file), "utf8"));
    assert.equal(typeof form.name, "string", file);
    assert.equal(typeof form.description, "string", file);
    assert.equal(form.labels.length, 1, file);
    assert(labels.includes(form.labels[0]), `${file}: ${form.labels[0]} is one of the repository's labels`);
    assert(Array.isArray(form.body) && form.body.some((item) => kinds[item.type]), `${file} asks something`);
    const ids = new Set();
    for (const item of form.body) {
      assert(item.type in kinds, `${file}: ${item.type}`);
      if (item.type === "markdown") { assert.equal(typeof item.attributes.value, "string"); continue; }
      assert.match(item.id, /^[a-z_]+$/, file);
      assert(!ids.has(item.id), `${file}: ${item.id} is unique`);
      ids.add(item.id);
      assert.equal(typeof item.attributes.label, "string", `${file}: ${item.id}`);
      if (item.type === "dropdown" || item.type === "checkboxes") assert(item.attributes.options.length > 0, `${file}: ${item.id}`);
      if (item.validations) assert.equal(typeof item.validations.required, "boolean", `${file}: ${item.id}`);
      if (item.type === "checkboxes") continue;
      // The draft's headings and the link's fields come from /issue, so it must name every field the form asks.
      const required = item.validations?.required ? "\\*" : "(?!\\*)";
      const escaped = item.attributes.label.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
      assert.match(source, new RegExp(`\`${file}\`:.*\`${item.id}\` ${escaped}${required}`), `/issue names ${file}'s ${item.id}`);
      for (const option of item.type === "dropdown" ? item.attributes.options : []) assert(source.includes(option), `${file}: ${option}`);
    }
    assert(source.includes(`| \`${file}\` | \`${form.labels[0]}\` |`), `/issue's type table maps to ${file} and its label`);
    const named = source.split("\n").find((line) => line.startsWith(`\`${file}\`: `));
    const fields = form.body.filter((item) => item.id && item.type !== "checkboxes").map((item) => item.id);
    assert.deepEqual([...named.matchAll(/`([a-z_]+)` /g)].map((m) => m[1]), fields, `/issue names only ${file}'s fields, in order`);
  }
  const config = YAML.parse(fs.readFileSync(path.join(forms, "config.yml"), "utf8"));
  assert.equal(typeof config.blank_issues_enabled, "boolean");
});
