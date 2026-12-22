import "./hermetic-env.mjs";
import test from 'node:test';
import assert from 'node:assert/strict';
import { mcpExtension } from '../../Extensions/shepherd-pi/mcp.mjs';
import { mkdtempSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { pathToFileURL } from 'node:url';

const tool = { name: 'mcp__docs__read', original: 'read', label: 'Read', description: 'Read files',
  inputSchema: { type: 'object' }, exposure: 'deferred', annotations: { readOnlyHint: true } };
const row = { name: 'docs', namespace: { name: 'mcp__docs' }, status: 'docs: connected, 1 tools (deferred)',
  prompt: '- mcp__docs (tool_search)', revision: 'first', tools: [tool] };
function fixture(registrations = []) {
  const events = {}, sent = [], commands = {}, tools = new Map(), pending = new Map();
  let receive, stopped, active = [], closes = 0;
  const connect = (message, close) => {
    receive = message; stopped = close;
    return { send: message => sent.push(message), close: () => ++closes };
  };
  mcpExtension({ connect })({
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
  f.events.before_agent_start({ systemPromptOptions: { sections } });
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
