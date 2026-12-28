import "./hermetic-env.mjs";
import test from 'node:test';
import assert from 'node:assert/strict';
import { mcpExtension } from '../../Extensions/shepherd-pi/mcp.mjs';
import { mkdtempSync, readFileSync, rmSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { tmpdir } from 'node:os';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { createRequire } from 'node:module';

const tool = { name: 'mcp__docs__read', original: 'read', label: 'Read', description: 'Read files',
  inputSchema: { type: 'object' }, exposure: 'deferred', annotations: { readOnlyHint: true } };
const row = { name: 'docs', namespace: { name: 'mcp__docs' }, status: 'docs: connected, 1 tools (deferred)',
  prompt: '- mcp__docs (tool_search)', revision: 'first', tools: [tool] };
const mcpSDK = process.env.PI_PACKAGE_DIR && await import(pathToFileURL(
  join(process.env.PI_PACKAGE_DIR, 'node_modules/@earendil-works/pi-mcp/dist/index.js')).href);

function fixture(registrations = [], options = {}) {
  const events = {}, sent = [], commands = {}, tools = new Map(), pending = new Map();
  let receive, stopped, active = [], closes = 0;
  const connect = (message, close) => {
    receive = message; stopped = close;
    return { send: message => sent.push(message), close: () => ++closes };
  };
  mcpExtension({ connect, ...options })({
    getMcpServers: () => registrations,
    registerTool: definition => tools.set(definition.name, definition),
    registerPendingNamespace: (namespace, promise) => pending.set(namespace.name, promise),
    registerCommand: (name, command) => { commands[name] = command; },
    on: (name, fn) => { events[name] = fn; },
    getActiveTools: () => active, setActiveTools: value => { active = value; },
  });
  return { events, tools, sent, commands, pending, get receive() { return receive; }, get stopped() { return stopped; },
    get active() { return active; }, get closes() { return closes; } };
}

test('host discovery, calls, stale revision fencing, tool withdrawal and prompt', async () => {
  const f = fixture();
  const start = f.events.session_start({}, {});
  f.receive({ servers: [row] }); await start;
  assert.deepEqual(f.active, ['tool_search']);
  const sections = {};
  await f.events.before_agent_start({ systemPromptOptions: { sections } });
  assert.equal(sections.mcp_servers, row.prompt);
  let notice;
  await f.commands.mcp.handler('', { ui: { notify: text => { notice = text; } } });
  assert.equal(notice, row.status);
  const original = f.tools.get(tool.name);
  assert.deepEqual(original.annotations, tool.annotations);
  const call = original.execute('call', { id: 2 });
  assert.deepEqual(f.sent, [{ registrations: {} }, { id: 1, name: tool.name, revision: 'first', arguments: { id: 2 } }]);
  const content = [{ type: 'text', text: 'ok' }, { type: 'image', mimeType: 'image/png', data: 'aQ==' }];
  f.receive({ id: 1, result: { content } });
  assert.deepEqual(await call, { content, details: { server: 'docs', tool: 'read' }, structuredContent: { content } });
  f.receive({ servers: [{ ...row, revision: 'second' }] });
  await assert.rejects(original.execute('stale', {}), /changed/);
  f.receive({ servers: [] });
  assert.equal(f.tools.get(tool.name).exposure, 'hidden');
  await assert.rejects(f.tools.get(tool.name).execute('removed', {}), /changed/);
  f.events.session_shutdown(); assert.equal(f.closes, 1);
});

test('a settings server discovered after Pi starts is callable in the same session', async () => {
  const f = fixture();
  const start = f.events.session_start({}, {});
  f.receive({ servers: [] }); await start;
  assert.equal(f.tools.has(tool.name), false);

  // Pi's thread MCP helper watches the derived settings file. A later snapshot updates tools in
  // place; Pi does not use the Kestrel/Codex session refresh request for this path.
  const live = { ...row, revision: 'approved-live', prompt: '- mcp__docs (tool_search)' };
  f.receive({ servers: [live] });
  const call = f.tools.get(tool.name).execute('first-call', { id: 9 });
  assert.deepEqual(f.sent.at(-1), { id: 1, name: tool.name, revision: 'approved-live', arguments: { id: 9 } });
  f.receive({ id: 1, result: { content: [{ type: 'text', text: 'live settings fixture' }] } });
  assert.deepEqual((await call).content, [{ type: 'text', text: 'live settings fixture' }]);
  f.events.session_shutdown();
});

test('deferred discovery lets startup finish and search waits for the tool list', async () => {
  const f = fixture();
  const start = f.events.session_start({}, {});
  f.receive({ servers: [{ ...row, connecting: true, tools: [] }] });
  await start;
  assert.ok(f.pending.has(row.namespace.name));
  const search = f.events.tool_call({ toolName: 'tool_search' });
  f.receive({ servers: [row] });
  await search;
  const call = f.tools.get(tool.name).execute('structured', {});
  f.receive({ id: 1, result: { structuredContent: { count: 1 } } });
  assert.deepEqual((await call).structuredContent, { structuredContent: { count: 1 } });
  f.events.session_shutdown();
});

test('extension server registry snapshots, resource calls and dynamic withdrawal', async () => {
  const config = { command: '/fixture', exposure: 'direct' };
  const f = fixture([{ name: 'docs', config, extensionPath: '/private/extension' }]);
  const start = f.events.session_start({}, {});
  assert.deepEqual(f.sent, [{ registrations: { docs: config } }]);
  const name = 'list_mcp_resources';
  const resources = { revision: 'resources:1', tools: [{ ...tool, name, original: name }] };
  f.receive({ servers: [row], resources }); await start;
  const list = f.tools.get(name);
  assert.equal(list.annotations.readOnlyHint, true);
  const reordered = Object.fromEntries(Object.entries(resources.tools[0]).reverse());
  f.receive({ servers: [row], resources: { ...resources, tools: [reordered] } });
  assert.equal(f.tools.get(name), list, 'dictionary order does not invalidate queued calls');
  const pending = list.execute('list', { server: 'docs' });
  assert.deepEqual(f.sent.at(-1), { id: 1, name, revision: 'resources:1', arguments: { server: 'docs' } });
  f.receive({ id: 1, result: { structuredContent: { resources: [] } } });
  assert.deepEqual((await pending).structuredContent, { resources: [] });
  f.events.mcp_servers_change({ servers: [] });
  assert.deepEqual(f.sent.at(-1), { registrations: {} });
  f.receive({ servers: [] });
  await assert.rejects(list.execute('removed', {}), /changed/);
  assert.equal(f.tools.get(name).exposure, 'hidden');
  f.events.session_shutdown();
});

test('pristine SDK registerMcpServer and unregisterMcpServer update the live declaration set',
  { skip: !process.env.PI_PACKAGE_DIR && 'requires the pinned SDK' }, async t => {
    const root = mkdtempSync(join(tmpdir(), 'shepherd-mcp-sdk-'));
    t.after(() => rmSync(root, { recursive: true, force: true }));
    const { DefaultResourceLoader, SettingsManager, SessionManager, createAgentSession } =
      await import(pathToFileURL(join(process.env.PI_PACKAGE_DIR, 'dist/index.js')).href);
    const settingsManager = SettingsManager.inMemory({ extensions: ['-builtin:mcp', '-builtin:codemode', '-builtin:tool-search'] });
    const options = { cwd: root, agentDir: join(root, 'agent'), settingsManager };
    const sent = [];
    let extension;
    const register = pi => {
      extension = pi;
      pi.registerMcpServer('docs', { command: '/fixture', exposure: 'direct' });
    };
    const connect = receive => ({
      send(message) {
        sent.push(message);
        const present = message.registrations.docs !== undefined;
        const direct = { ...tool, exposure: 'direct' };
        queueMicrotask(() => receive({ servers: present ? [{ ...row, tools: [direct], prompt: undefined }] : [],
          resources: present ? { revision: 'resources:first', tools: [{ ...direct, name: 'list_mcp_resources' }] } : undefined }));
      },
      close() {},
    });
    const resourceLoader = new DefaultResourceLoader({ ...options, noExtensions: true, extensionFactories: [mcpExtension({ connect }), register] });
    await resourceLoader.reload();
    const { session } = await createAgentSession({ ...options, sessionManager: SessionManager.inMemory(root), resourceLoader });
    t.after(() => session.dispose());
    await session.bindExtensions({});
    assert.equal(sent[0].registrations.docs.command, '/fixture');
    assert.ok(session.getActiveToolNames().includes(tool.name));
    assert.ok(session.getActiveToolNames().includes('list_mcp_resources'));
    extension.unregisterMcpServer('docs');
    await new Promise(setImmediate);
    assert.ok(!session.getActiveToolNames().includes(tool.name));
    assert.ok(!session.getActiveToolNames().includes('list_mcp_resources'));
  });

test('abort sends cancellation, EOF rejects inflight work and ignores late messages', async () => {
  const f = fixture();
  const start = f.events.session_start({}, {});
  f.receive({ servers: [row] }); await start;
  const signal = new AbortController();
  const call = f.tools.get(tool.name).execute('cancel', {}, signal.signal);
  signal.abort(); await assert.rejects(call, /abort/i);
  assert.deepEqual(f.sent.at(-1), { cancel: 1 });
  const second = f.tools.get(tool.name).execute('stop', {});
  f.stopped(); await assert.rejects(second, /stopped/);
  f.receive({ servers: [row] });
  assert.equal(f.tools.get(tool.name).exposure, 'hidden');
});

const connectingDirect = { ...row, connecting: true, direct: true, tools: [] };
const settled = async promise => {
  let done = false;
  promise.then(() => { done = true; });
  await new Promise(setImmediate);
  return done;
};

test('a connecting direct server holds the first prompt, not startup', async () => {
  const f = fixture([], { directWait: 60_000 });
  const start = f.events.session_start({}, {});
  assert.equal(await settled(start), false, 'startup waits for the first snapshot');
  f.receive({ servers: [connectingDirect] });
  assert.equal(await settled(start), true);
  const first = f.events.before_agent_start({});
  assert.equal(await settled(first), false);
  f.receive({ servers: [row] });
  await first;
  assert.ok(f.tools.has(tool.name));
  f.events.session_shutdown();
});

test('a direct server that never answers delays one prompt by the limit, and shutdown ends the wait', async () => {
  const slow = fixture([], { directWait: 1 });
  const start = slow.events.session_start({}, {});
  slow.receive({ servers: [connectingDirect] });
  assert.equal(await settled(start), true);
  await slow.events.before_agent_start({});
  assert.equal(await settled(slow.events.before_agent_start({})), true, 'only the first prompt waits');
  slow.events.session_shutdown();

  const stopped = fixture([], { directWait: 60_000 });
  const second = stopped.events.session_start({}, {});
  stopped.receive({ servers: [connectingDirect] });
  await second;
  const prompt = stopped.events.before_agent_start({});
  stopped.stopped();
  await prompt;
});

test('a missing host service does not hold startup', async () => {
  const events = {};
  mcpExtension({ connect: () => { throw new Error('missing'); } })({
    on: (name, fn) => { events[name] = fn; }, registerCommand() {}, registerTool() {},
    getActiveTools: () => [], setActiveTools() {},
  });
  await events.session_start({}, {});
  await events.before_agent_start({});
});

test('a loop write pattern names the whole tool when its name was shortened',
  { skip: !process.env.PI_PACKAGE_DIR && 'requires the pinned SDK' }, async () => {
    const { createJiti } = createRequire(join(process.env.PI_PACKAGE_DIR, 'package.json'))('jiti');
    const scope = await createJiti(import.meta.url).import(fileURLToPath(new URL('../../Extensions/shepherd-loop-scope.ts', import.meta.url)));
    const handlers = {};
    Object.assign(process.env, { SHEPHERD_LOOP_STEP: 'loop:cycle:suggest',
      SHEPHERD_LOOP_MCP: JSON.stringify({ servers: ['docs'], writes: { tools: ['docs/post-a-long-reply'] } }) });
    try {
      (scope.default.default ?? scope.default)({ on: (name, fn) => { handlers[name] = fn; }, getAllTools: () => [{
        name: 'mcp__docs__post_0123abcd', namespace: { name: 'mcp__docs' },
        annotations: { readOnlyHint: true, shepherdFullName: 'mcp__docs__post_a_long_reply' } }] });
    } finally { // Never assign process.env: os.tmpdir() would stop seeing changes to it.
      delete process.env.SHEPHERD_LOOP_STEP;
      delete process.env.SHEPHERD_LOOP_MCP;
    }
    assert.equal(handlers.tool_call({ toolName: 'mcp__docs__post_0123abcd' })?.block, true);
  });

test('long text, long errors and binary blobs are cut or saved for the model; scripts get them whole',
  { skip: !mcpSDK && 'requires the pinned SDK' }, async t => {
    const f = fixture([], { sdk: mcpSDK });
    const start = f.events.session_start({}, {});
    f.receive({ servers: [row] }); await start;
    // Delete only the folder made here, never a path read back from text. The space matters: a path cut at the first
    // one names a parent of the temporary folder (~/Library, for a TMPDIR under Application Support).
    const scratch = mkdtempSync(join(tmpdir(), 'shepherd mcp output-')), oldTmp = process.env.TMPDIR;
    process.env.TMPDIR = scratch;
    t.after(() => {
      if (oldTmp === undefined) delete process.env.TMPDIR; else process.env.TMPDIR = oldTmp;
      rmSync(scratch, { recursive: true, force: true });
    });
    let serial = 0;
    const call = async (result, id = 'direct') => {
      const pending = f.tools.get(tool.name).execute(id, {});
      f.receive({ id: ++serial, result });
      return pending;
    };
    const path = text => {
      assert.ok(text.includes(`${scratch}/`), 'the saved output is named in full');
      return /^.*?\/output[^ \]]*/.exec(text.slice(text.indexOf(`${scratch}/`)))[0];
    };
    const long = 'start ' + 'x'.repeat(100_000) + ' end';
    const image = { type: 'image', mimeType: 'image/png', data: 'aQ==' };
    const cut = await call({ content: [{ type: 'text', text: long }, image] });
    assert.ok(cut.content[0].text.length < 22_000);
    assert.match(cut.content[0].text, /start x+…\d+ chars truncated…x+ end/);
    assert.deepEqual(cut.content[1], image);
    const file = path(cut.content[0].text);
    assert.equal(readFileSync(file, 'utf8'), long);
    assert.equal(statSync(file).mode & 0o777, 0o600);
    assert.equal(statSync(dirname(file)).mode & 0o777, 0o700);
    assert.equal(cut.structuredContent.content[0].text, long);

    await assert.rejects(call({ isError: true, content: [{ type: 'text', text: long }] }), error => {
      path(error.message);
      return error.message.length < 22_000 && /chars truncated/.test(error.message);
    });

    const blob = Buffer.from('binary').toString('base64');
    const binary = await call({ content: [{ type: 'resource', resource: { uri: 'file:///a.bin', mimeType: 'application/zip', blob } },
      { type: 'resource_link', uri: 'file:///b', name: 'b' }] });
    assert.ok(!binary.content[0].text.includes(blob));
    assert.equal(readFileSync(path(binary.content[0].text), 'utf8'), 'binary');
    assert.match(binary.content[1].text, /read_mcp_resource \(server "docs"\)/);

    f.events.tool_call({ toolName: tool.name, toolCallId: 'nested', parentToolCallId: 'script' });
    assert.equal((await call({ content: [{ type: 'text', text: long }] }, 'nested')).content[0].text, long);
    f.events.session_shutdown();
  });

test('a declared output schema describes the whole result scripts receive',
  { skip: !mcpSDK && 'requires the pinned SDK' }, async () => {
    const f = fixture([], { sdk: mcpSDK });
    const start = f.events.session_start({}, {});
    const outputSchema = { type: 'object', properties: { items: { type: 'array', items: { $ref: '#/$defs/item' } } },
      $defs: { item: { type: 'string' } } };
    const declared = { ...row, tools: [{ ...tool, outputSchema }, { ...tool, name: 'mcp__docs__text' }] };
    f.receive({ servers: [declared] }); await start;
    const first = f.tools.get(tool.name);
    assert.equal(first.outputSchema.properties.structuredContent.properties.items.items.$ref,
      '#/properties/structuredContent/$defs/item');
    assert.ok(first.outputSchema.properties.content);
    assert.equal(f.tools.get('mcp__docs__text').outputSchema, undefined);
    f.receive({ servers: [declared] });
    assert.equal(f.tools.get(tool.name), first);
    f.events.session_shutdown();
  });
