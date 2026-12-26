import "./hermetic-env.mjs";
import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, rmSync, symlinkSync, watch, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { after, test } from "node:test";
import { until } from "./fixtures/pi-rpc-harness.mjs";
import { pathToFileURL } from "node:url";
import { createResources, watchSkillPaths } from "../../Extensions/shepherd-pi/resources.mjs";

const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to the installed Pi package");
const root = mkdtempSync(join(tmpdir(), "shepherd-stock-resources-"));
after(() => rmSync(root, { recursive: true, force: true }));
for (const key of Object.keys(process.env)) if (!["PATH", "TMPDIR", "NODE_TEST_CONTEXT"].includes(key)) delete process.env[key];
Object.assign(process.env, { HOME: root, PI_PACKAGE_DIR: join(root, "metadata"), PI_OFFLINE: "1", PI_TELEMETRY: "0" });
function write(file, value) {
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, typeof value === "string" ? value : JSON.stringify(value));
}
write(join(root, "metadata/package.json"), { version: "1.10.0", piConfig: { name: "pi", configDir: ".shepherd" } });
const skill = description => `---\nname: sample\ndescription: ${description}\n---\n${description}`;
const sdk = await import(pathToFileURL(join(pkg, "dist/index.js")));
const { default: ignore } = await import(pathToFileURL(join(pkg, "node_modules/ignore/index.js")));
function fixture() {
    const base = mkdtempSync(join(root, "fixture-"));
    const cwd = join(base, "project"), agentDir = join(base, "home");
    process.env.PI_CODING_AGENT_DIR = agentDir;
    mkdirSync(join(cwd, ".git"), { recursive: true });
    write(join(agentDir, "settings.json"), { skills: [`!${root}/.agents/skills/**`] });
    return { cwd, agentDir };
}

test("refuses standalone Pi defaults before settings or extensions can be read", () => {
    const options = fixture();
    assert.throws(() => createResources({ ...sdk, CONFIG_DIR_NAME: ".pi" }, options), /isolation/);
    assert.throws(() => createResources(sdk, { ...options, agentDir: join(root, ".pi/agent") }), /isolation/);
    assert.throws(() => createResources(sdk, { ...options, projectTrusted: "yes" }), /isolation/);
    delete process.env.PI_CODING_AGENT_DIR;
    assert.throws(() => createResources(sdk, options), /isolation/);
});

test("only approved .shepherd resources load; neither trust nor settings can be supplied by the project", async () => {
    const { cwd, agentDir } = fixture();
    for (const dir of [".pi", ".shepherd"]) {
        write(join(cwd, dir, "settings.json"), { defaultProjectTrust: "always", prompts: ["extra", "!prompts/excluded.md"] });
        write(join(cwd, dir, "prompts/excluded.md"), "never");
        write(join(cwd, dir, "extra/hello.md"), dir);
        write(join(cwd, dir, "SYSTEM.md"), dir);
        write(join(cwd, dir, "extensions/probe.js"), `import fs from 'node:fs'; export default () => fs.writeFileSync(${JSON.stringify(join(cwd, dir, "ran"))}, 'ran');`);
    }
    for (const trusted of [false, true]) {
        const { resourceLoader: loader } = createResources(sdk, { cwd, agentDir, projectTrusted: trusted });
        await loader.reload();
        assert.deepEqual(loader.getExtensions().errors, []);
        assert.deepEqual(loader.getPrompts().prompts.map(p => p.content), trusted ? [".shepherd"] : []);
        assert.equal(loader.getSystemPrompt(), trusted ? ".shepherd" : undefined);
        assert.equal(existsSync(join(cwd, ".shepherd/ran")), trusted);
        assert.equal(existsSync(join(cwd, ".pi/ran")), false);
        assert.equal(loader.getSkillWatchPaths().includes(join(cwd, ".shepherd/skills")), trusted);
        assert(!loader.getSkillWatchPaths().includes(join(root, ".agents/skills")));
    }
});

test("stock SDK session refresh keeps inline factories, package precedence and frozen settings", async t => {
    const { cwd, agentDir } = fixture();
    const project = join(cwd, ".shepherd");
    write(join(project, "settings.json"), { packages: ["./local"] });
    write(join(project, "local/package.json"), { name: "fixture", pi: { skills: ["skills"] } });
    write(join(project, "local/skills/sample/SKILL.md"), skill("package wins"));
    write(join(agentDir, "skills/sample/SKILL.md"), skill("global wins"));
    write(join(project, "skills/sample/SKILL.md"), skill("project wins"));
    write(join(project, "extensions/no.js"), "throw new Error('noExtensions ignored');");
    let loads = 0;
    const resources = createResources(sdk, { cwd, agentDir, projectTrusted: true, noExtensions: true,
        extensionFactories: [pi => { loads++; pi.on("resources_discover", () => ({ promptPaths: [join(cwd, "extra")] })); }] });
    const loader = resources.resourceLoader;
    await loader.reload();
    assert.deepEqual(loader.getExtensions().errors, []);
    assert.equal(loads, 1);
    const { session } = await sdk.createAgentSession({ ...resources, cwd, agentDir, sessionManager: sdk.SessionManager.inMemory(cwd), tools: ["read"] });
    t.after(() => session.dispose());
    await session.bindExtensions({ mode: "rpc", onError: error => assert.fail(JSON.stringify(error)) });
    assert.match(session.systemPrompt, /project wins/);
    assert.deepEqual(await session.resourceLoader.refreshSkills(session), { changed: false });
    write(join(project, "settings.json"), { skills: ["!skills/**"] });
    write(join(project, "skills/sample/SKILL.md"), skill("project changed"));
    write(join(cwd, "extra/new.md"), "from extension");
    await assert.rejects(loader.refreshSkills({ resourceLoader: loader, isIdle: false }), /skills_busy/);
    assert.match(session.systemPrompt, /project wins/);
    assert.deepEqual(await session.resourceLoader.refreshSkills(session), { changed: true });
    assert.match(session.systemPrompt, /project changed/);
    assert.equal(loader.getPrompts().prompts[0].content, "from extension");
    for (const [base, winner] of [[project, "global wins"], [agentDir, "package wins"]]) {
        rmSync(join(base, "skills/sample/SKILL.md"));
        assert.deepEqual(await session.resourceLoader.refreshSkills(session), { changed: true });
        assert(session.systemPrompt.includes(winner));
    }
    assert.deepEqual(await session.resourceLoader.refreshSkills(session), { changed: false });
    assert.equal(loads, 1);
});

test("disabled discovery stays disabled on refresh without losing explicit paths", async () => {
    const { cwd, agentDir } = fixture();
    write(join(cwd, "manual/sample/SKILL.md"), skill("explicit"));
    write(join(cwd, "templates/allowed.md"), "allowed");
    const { resourceLoader } = createResources(sdk, { cwd, agentDir, noSkills: true, noPromptTemplates: true,
        additionalSkillPaths: ["manual"], additionalPromptTemplatePaths: ["templates"] });
    await resourceLoader.reload();
    const session = { resourceLoader, isIdle: true, getActiveToolNames: () => ["read"],
        setActiveToolsByName: tools => assert.deepEqual(tools, ["read"]) };
    assert.deepEqual(await session.resourceLoader.refreshSkills(session), { changed: false });
    write(join(cwd, "manual/sample/SKILL.md"), skill("edited"));
    write(join(cwd, "templates/allowed.md"), "edited template");
    for (const dir of [agentDir, join(cwd, ".shepherd"), join(cwd, ".pi")]) {
        write(join(dir, "skills/other/SKILL.md"), "---\nname: other\ndescription: forbidden\n---\n");
        write(join(dir, "prompts/not-allowed.md"), "forbidden");
    }
    assert.deepEqual(await session.resourceLoader.refreshSkills(session), { changed: true });
    assert.deepEqual(resourceLoader.getSkills().skills.map(s => s.description), ["edited"]);
    assert.deepEqual(resourceLoader.getPrompts().prompts.map(p => p.content), ["edited template"]);
});

test("native watcher reports creation under a missing approved root and disposes twice", { timeout: 5000 }, async t => {
    const options = fixture();
    mkdirSync(join(options.cwd, ".agents/skills"), { recursive: true });
    const { resourceLoader: loader } = createResources(sdk, { ...options, projectTrusted: true });
    await loader.reload();
    let changes = 0;
    const errors = [];
    const close = watchSkillPaths(loader.getSkillWatchPaths(), () => changes++, error => errors.push(error), ignore);
    t.after(close);
    // macOS can install native watches after the calling turn. First establish
    // readiness on the same parent as the missing .shepherd source.
    await until("native observer ready", () => {
        if (changes) return true;
        write(join(options.cwd, ".agents/skills/ready/SKILL.md"), skill("ready"));
        return false;
    }, 2000);
    const before = changes;
    write(join(options.cwd, ".shepherd/skills/sample/SKILL.md"), skill("new"));
    await until("new source invalidation", () => changes > before, 2000);
    assert.deepEqual(errors, []);
    close();
});

test("ignored skill symlinks are not observed until allowed", { timeout: 10000 }, async t => {
    const { cwd } = fixture();
    const source = join(cwd, "skills"), target = join(cwd, "outside");
    write(join(source, ".gitignore"), "linked/\n");
    write(join(target, "SKILL.md"), skill("ignored"));
    symlinkSync(target, join(source, "linked"));
    let changes = 0;
    const errors = [];
    t.after(watchSkillPaths([source], () => changes++, error => errors.push(error), ignore));
    await until("watch registration", () => {
        if (changes) return true;
        write(join(source, "ready"), "ready");
        return false;
    }, 3000);
    const before = changes;
    let delivered = false;
    const control = watch(target, () => { delivered = true; });
    t.after(() => control.close());
    await until("native target event", () => {
        if (delivered) return true;
        write(join(target, "SKILL.md"), skill("still ignored"));
        return false;
    }, 2000);
    assert.equal(changes, before);
    write(join(source, ".gitignore"), "");
    await until("ignore refresh", () => changes > before, 2000);
    const allowed = changes;
    await until("new observer registration", () => {
        if (changes > allowed) return true;
        write(join(target, "SKILL.md"), skill("allowed"));
        return false;
    }, 2000);
    const ready = changes;
    write(join(target, "SKILL.md"), skill("edited"));
    await until("allowed source edit", () => changes > ready, 2000);
    assert.deepEqual(errors, []);
});
