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

const ui = await jiti.import(path.join(root, "Extensions/shepherd-children-ui.ts"));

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
});

// The two commands Shepherd's thread has its own surfaces for (the tray, the inspector and Stop).
const coveredByShepherd = ['subagents-fleet', 'subagents-stop'];
const nativeCommandFixture = (existing = [{name:'run'}]) => {
  const commands = new Map(), entries = [], messages = [], calls = [];
  const pi = {getCommands:()=>existing,getAllTools:()=>[],registerCommand:(n,c)=>commands.set(n,c),registerEntryRenderer(){},appendEntry:(_t,e)=>entries.push(e),sendMessage:(m,o)=>messages.push({m,o})};
  const run = {id:'native-a',role:'scout',task:'task',state:'running'};
  const runtime = {defaults:{scope:'bundled',context:'fresh'},catalog:()=>({agents:[],diagnostics:[]}),doctor:()=>['supported'],list:()=>[run],get:()=>run,
    workflow:async(p)=>{calls.push(p);return{id:'w',state:'complete',output:'ok'};},stop:async(id)=>{calls.push(id);return{id,state:'stopped'};},workflows:()=>[]};
  return {commands,entries,messages,calls,pi,runtime};
};

test("native command handlers use direct operations, gate overlays by mode, and require stop confirmation", async () => {
  const {commands,entries,messages,calls,pi,runtime} = nativeCommandFixture();
  ui.registerNativeCommands(pi,runtime,{});
  assert.deepEqual([...commands.keys()].sort(), ui.commandNames.map((n)=>`shepherd-${n}`).sort());
  const ctx = {mode:'rpc',hasUI:true,ui:{custom:()=>assert.fail('RPC must not open a custom overlay'),notify:()=>assert.fail('RPC has no toast: a notify never reaches the thread'),confirm:async()=>false,select:async()=>undefined}};
  await commands.get('shepherd-run').handler('scout inspect --fork',ctx); assert.equal(calls[0].async,false);
  await commands.get('shepherd-run').handler('scout inspect --bg',ctx); assert.equal(calls[1].async,true);
  await commands.get('shepherd-subagents-fleet').handler('',ctx);
  await commands.get('shepherd-subagents-stop').handler('native-a',ctx); assert.equal(calls.length,2);
  ctx.ui.confirm=async()=>true; await commands.get('shepherd-subagents-stop').handler('native-a',ctx); assert.equal(calls.at(-1),'native-a');
  await commands.get('shepherd-subagents-doctor').handler('',ctx); assert(messages.at(-1).m.content.includes('/shepherd-run'));
  await commands.get('shepherd-subagents-fleet').handler('',{mode:'print',hasUI:false});
  assert(messages.every(({m,o})=>m.customType==='shepherd-native-report' && m.display===true && o.triggerTurn===false && o.deliverAs !== 'nextTurn'));
  assert(messages.some(({m})=>m.content.includes('native-a')));
  assert.deepEqual(entries,[],'only the TUI draws an entry; a message already carries the report');
  const tui = {mode:'tui',hasUI:true,ui:{custom:async()=>{},notify:()=>assert.fail('the TUI draws the entry')}};
  await commands.get('shepherd-subagents-doctor').handler('',tui); assert(entries.at(-1).text.includes('/shepherd-run'));
});

test("under Shepherd the fleet overlay and Stop are not registered, and every command that is says something in the thread", async () => {
  const env = {SHEPHERD_AGENT_ID: 'agent'};
  assert.deepEqual(ui.listedCommandNames(env), ui.commandNames.filter((n)=>!coveredByShepherd.includes(n)));
  assert.deepEqual(ui.listedCommandNames({}), ui.commandNames, 'any other use keeps every command');
  const {commands,entries,messages,pi,runtime} = nativeCommandFixture([]);
  const names = ui.registerNativeCommands(pi,runtime,env);
  assert.deepEqual([...commands.keys()].sort(), ['run','subagents','subagents-doctor','subagents-models','workflows']);
  assert.equal(names.run,'run');
  // What Shepherd's pi does with each: RPC mode, a UI whose notify the thread never draws.
  const ctx = {mode:'rpc',hasUI:true,isProjectTrusted:()=>true,ui:{notify:()=>assert.fail('a notify is not drawn'),confirm:async()=>false,select:async()=>undefined}};
  for (const [name,command] of commands) {
    const before = messages.length;
    await command.handler(name === 'run' ? 'scout inspect' : '',ctx);
    assert.equal(messages.length,before+1,`/${name} answers with one message`);
    assert.equal(messages.at(-1).m.display,true);
    assert.equal(messages.at(-1).o.triggerTurn,false);
  }
  assert.deepEqual(entries,[]);
  // Doctor lists the names that exist, and a collision elsewhere on a command that is not registered changes nothing.
  assert(!messages.find(({m})=>m.content.includes('NATIVE SUBAGENTS')).m.content.includes('/subagents-fleet'));
  assert.equal(ui.nativeCommandNames([{name:'subagents-fleet'}],ui.listedCommandNames(env)).run,'run');
  assert.equal(ui.nativeCommandNames([{name:'subagents-fleet'}]).run,'shepherd-run');
});


