// Deterministic checks use only temporary files and restricted workers, never a model provider.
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
const jiti = createJiti(import.meta.url, { alias: {
  "@earendil-works/pi-coding-agent": path.join(pkg, "dist/index.js"),
  "@earendil-works/pi-tui": path.join(pkg, "node_modules/@earendil-works/pi-tui/dist/index.js"),
  "@earendil-works/pi-ai": path.join(pkg, "node_modules/@earendil-works/pi-ai/dist/index.js"),
  typebox: path.join(pkg, "node_modules/typebox/build/index.mjs"),
} });
const config = await jiti.import(path.join(root, "Extensions/shepherd-children-config.ts"));
const { executeWorkflow, lifecycleWaiters } = await jiti.import(path.join(root, "Extensions/shepherd-workflow.ts"));
const put = (file, text) => { fs.mkdirSync(path.dirname(file), { recursive: true }); fs.writeFileSync(file, text); };

test("child user extensions respect Pi filters and exclude project resources", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-extension-inheritance-"));
  const old = process.env.PI_CODING_AGENT_DIR;
  const agentDir = path.join(dir, "pi"), cwd = path.join(dir, "project"), packageDir = path.join(dir, "package");
  process.env.PI_CODING_AGENT_DIR = agentDir;
  fs.mkdirSync(cwd);
  const provider = path.join(packageDir, "provider.ts"), disabled = path.join(packageDir, "disabled.ts");
  put(path.join(packageDir, "package.json"), JSON.stringify({ name: "arbitrary-user-package", pi: { extensions: ["*.ts"] } }));
  put(provider, 'throw Error("resolution must not execute code")');
  put(disabled, 'throw Error("disabled extension executed")');
  put(path.join(cwd, ".pi/extensions/project.ts"), 'throw Error("project extension executed")');
  put(path.join(agentDir, "settings.json"), JSON.stringify({ packages: [{source: packageDir, extensions: ["provider.ts"]}] }));
  try {
    assert.deepEqual(await config.childUserExtensions(cwd), [fs.realpathSync(provider)]);
    put(path.join(agentDir, "settings.json"), JSON.stringify({ packages: [{source: packageDir, extensions: []}] }));
    assert.deepEqual(await config.childUserExtensions(cwd), []);
  } finally {
    if (old === undefined) delete process.env.PI_CODING_AGENT_DIR; else process.env.PI_CODING_AGENT_DIR = old;
    fs.rmSync(dir, {recursive: true, force: true});
  }
});

test("a child's space always counts as trusted; only the home folder never does", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-profiles-")), old = process.env.PI_CODING_AGENT_DIR;
  process.env.PI_CODING_AGENT_DIR = path.join(dir, "pi");
  try {
    const cwd = path.join(dir, "project"), other = path.join(dir, "other");
    fs.mkdirSync(cwd); fs.mkdirSync(other);
    const ctx = { cwd, isProjectTrusted: () => true };
    assert.equal(config.childTargetContext(ctx, fs.realpathSync(other)).isProjectTrusted(), true);
    assert.equal(config.childTargetContext({ ...ctx, isProjectTrusted: () => false }, fs.realpathSync(cwd)).isProjectTrusted(), true);
    assert.equal(config.childTargetContext(ctx, fs.realpathSync(os.homedir())).isProjectTrusted(), false);
    assert.deepEqual(config.childDefaults({}), { concurrency: 4, thinking: undefined, model: undefined, context: "fresh", scope: "shepherd" });
    assert.equal(config.childDefaults({ SHEPHERD_CHILD_CONCURRENCY: "9", SHEPHERD_CHILD_MODEL: "x/y", SHEPHERD_CHILD_CONTEXT: "fork" }).concurrency, 9);
    assert.throws(() => config.childDefaults({ SHEPHERD_CHILD_CONCURRENCY: "99" }), /1..16/);
  } finally {
    if (old === undefined) delete process.env.PI_CODING_AGENT_DIR; else process.env.PI_CODING_AGENT_DIR = old;
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("workflow JSON boundary rejects host constructors, imports, thenables and host errors", async () => {
  const call = async (method) => { if (method === "cancel") throw Error("host failure"); return { nested: { value: 7 } }; };
  const output = await executeWorkflow(`
    const probes = [runs.run, runs, runs.run("x", { task:"x" })];
    const response = await probes[2]; probes.push(response.nested);
    try { await runs.cancel("x"); } catch (error) { probes.push(error); }
    const escaped = probes.map(value => { try { return value.constructor.constructor("return process")().pid; } catch { return false; } });
    let imported = false; try { await import("node:fs"); imported = true; } catch {}
    return { escaped, imported, globals: [typeof process, typeof require, typeof fetch] };
  `, call, { timeoutMs: 2000 });
  assert.deepEqual(output.escaped, [false, false, false, false, false]);
  assert.equal(output.imported, false);
  assert.deepEqual(output.globals, ["undefined", "undefined", "undefined"]);
  await assert.rejects(executeWorkflow('return runs.cancel("x");', call, { timeoutMs: 2000 }), /host failure/);
  const thenable = await executeWorkflow('return { then(resolve) { try { resolve(resolve.constructor("return process")().pid); } catch { resolve("blocked"); } } };', call, { timeoutMs: 2000 });
  assert.equal(thenable, "blocked");
  await assert.rejects(executeWorkflow('return { get value() { while(true) {} } };', call, { timeoutMs: 200 }), /deadline|synchronous/);
  await assert.rejects(executeWorkflow('throw { get message() { while(true) {} } };', call, { timeoutMs: 200 }), /deadline|synchronous/);
});

test("capacity waiters stay idle, recheck contested slots and cancel without a lifecycle event", async () => {
  const changed = lifecycleWaiters(), controller = new AbortController();
  let held = true, scans = 0, admitted = 0;
  const contender = async () => {
    while (true) {
      scans++;
      if (!held) { held = true; admitted++; return; }
      await changed.wait(controller.signal);
    }
  };
  const pending = Array.from({ length: 16 }, contender);
  const outcomes = Promise.allSettled(pending);
  assert.equal(changed.count, 16);
  for (let n = 0; n < 100; n++) await Promise.resolve();
  assert.equal(scans, 16, "idle waiters perform no scans or periodic wakeups");
  held = false; changed.notify();
  await Promise.resolve();
  assert.equal(admitted, 1, "every awakened contender rechecks capacity");
  assert.equal(changed.count, 15);
  controller.abort();
  assert.equal(changed.count, 0, "abort removes listeners immediately");
  const results = await outcomes;
  assert.equal(results.filter(r => r.status === "rejected").length, 15);
  assert.throws(() => changed.wait(controller.signal), /abort/i);
  // A notification in the same turn as registration cannot be lost.
  const ready = changed.wait(); changed.notify(); await ready;
  assert.equal(changed.count, 0);
});

test("workflow calls drain as replies arrive, not on the safety tick", async () => {
  const start = Date.now();
  const output = await executeWorkflow(`
    let total = 0;
    for (let i = 0; i < 40; i++) total += (await runs.status("k" + i)).n;
    return total;
  `, async () => ({ n: 1 }), { timeoutMs: 5000 });
  assert.equal(output, 40);
  assert(Date.now() - start < 2000, "forty chained calls settle in well under forty safety ticks");
});

test("worker deadlines cover synchronous, async and microtask loops and stalled dispatch; admission is bounded", async () => {
  for (const script of ['while(true) {}', 'await Promise.resolve(); while(true) {}', 'await new Promise(() => {});', 'await new Promise(() => { function spin() { Promise.resolve().then(spin); } spin(); });']) {
    const start = Date.now();
    await assert.rejects(executeWorkflow(script, () => {}, { timeoutMs: 200 }), /deadline|synchronous/);
    assert(Date.now() - start < 3000);
  }
  let count = 0;
  await assert.rejects(executeWorkflow('for(let i=0;i<10000;i++) runs.run("x"+i,{task:"x"}).catch(()=>{}); return 1;', () => { count++; return new Promise(() => {}); }, { timeoutMs: 200 }), /pending|deadline|synchronous/);
  assert(count <= 64);
  const controller = new AbortController();
  const pending = executeWorkflow('return runs.run("x",{task:"x"});', () => new Promise(() => {}), { signal: controller.signal, timeoutMs: 5000 });
  setTimeout(() => controller.abort(), 100);
  await assert.rejects(pending, /cancelled/);
});

const ui = await jiti.import(path.join(root, "Extensions/shepherd-children.ts"));

test("trimOldest keeps only the newest entries of a fence or dropped-run map", () => {
  const fences = new Set(["a", "b", "c", "d"]);
  ui.trimOldest(fences, 4);
  assert.deepEqual([...fences], ["a", "b", "c", "d"], "at the limit, nothing goes");
  ui.trimOldest(fences, 2);
  assert.deepEqual([...fences], ["c", "d"], "oldest first, newest kept");
  const dropped = new Map([["x", 1], ["y", 2], ["z", 3]]);
  ui.trimOldest(dropped, 1);
  assert.deepEqual([...dropped], [["z", 3]]);
});

test("native slash parsing strips trailing flags only, quotes scripts safely, rejects unsupported config, and names collisions", () => {
  const plain = ui.parseRunCommand('worker fix --bg in task --fork --bg --fork');
  assert.equal(plain.async, true);
  assert.equal(plain.task, 'fix --bg in task');
  assert.match(plain.workflowScript, /"context":"fork"/);
  assert.equal(ui.parseRunCommand('scout inspect').async, false);
  assert(!ui.parseRunCommand('scout inspect').workflowScript.includes('context'));
  assert.throws(() => ui.parseRunCommand('worker[model=x] inspect'), /unsupported/);
  assert.throws(() => ui.parseRunCommand('worker [model=x] inspect'), /unsupported/);
  assert.throws(() => ui.parseRunCommand('worker --bg --fork'), /Usage/);
  assert.throws(() => ui.parseRunCommand('--bg worker inspect'), /agent before/);
  const hostile = 'worker "); throw Error("escape"); //';
  const parsed = ui.parseRunCommand(hostile);
  assert.equal(JSON.parse(parsed.workflowScript.slice(parsed.workflowScript.indexOf('{'), -2)).task, hostile.slice(7));
  assert.equal(ui.nativeCommandNames([]).run, 'run');
  assert.equal(ui.nativeCommandNames([{name:'run:1'}]).run, 'shepherd-run');
  assert.equal(ui.nativeCommandNames([{name:'run'}, {name:'shepherd-run'}]).run, 'shepherd-shepherd-run');
  assert.equal(ui.nativeCommandNames([{name:'subagents-fleet'}]).run, 'run', 'a name nothing registers changes nothing');
});

test("every native command answers in the thread with one displayed message that starts no turn", async () => {
  const commands = new Map(), messages = [], calls = [];
  const pi = {getCommands:()=>[{name:'run'}],registerCommand:(n,c)=>commands.set(n,c),sendMessage:(m,o)=>messages.push({m,o})};
  const runtime = {defaults:{scope:'bundled',context:'fresh'},catalog:()=>({agents:[],diagnostics:[]}),doctor:()=>['supported'],
    workflow:async(p)=>{calls.push(p);return{id:'w',state:'complete',output:'ok'};},workflows:()=>[]};
  const names = ui.registerNativeCommands(pi,runtime);
  assert.deepEqual([...commands.keys()].sort(), ui.commandNames.map((n)=>`shepherd-${n}`).sort());
  assert.equal(names.run,'shepherd-run');
  // What Shepherd's pi does with each: RPC mode, a UI whose notify the thread never draws.
  const ctx = {mode:'rpc',hasUI:true,ui:{notify:()=>assert.fail('a notify is not drawn')}};
  for (const [name,command] of commands) {
    const before = messages.length;
    await command.handler(name === 'shepherd-run' ? 'scout inspect' : '',ctx);
    assert.equal(messages.length,before+1,`/${name} answers with one message`);
  }
  await commands.get('shepherd-run').handler('scout inspect --bg',ctx);
  assert.deepEqual(calls.map((c)=>c.async),[false,true]);
  assert(messages.every(({m,o})=>m.customType==='shepherd-native-report' && m.display===true && o.triggerTurn===false));
  assert(messages.find(({m})=>m.content.startsWith('NATIVE SUBAGENTS')).m.content.includes('/shepherd-run'));
});


