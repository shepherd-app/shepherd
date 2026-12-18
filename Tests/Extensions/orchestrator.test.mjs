import "./hermetic-env.mjs";
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { mkdtemp, rm } from 'node:fs/promises';
import net from 'node:net';
import path from 'node:path';
import { createRequire } from 'node:module';

// shepherd-orchestrator.ts against the pinned SDK's schema library and a real socket: the lead's and an engineer's
// tools, the exact JSON requests the host decodes as `OrchestratorTool`, and what a model sees when the host fails.
const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error('Set PI_PACKAGE_DIR to the staged pinned SDK');
const require = createRequire(path.join(pkg, 'package.json'));
const { createJiti } = require('jiti');
const jiti = createJiti(import.meta.url, { fsCache: false, alias: { typebox: path.join(pkg, 'node_modules/typebox/build/index.mjs') } });
const { default: install } = await jiti.import(new URL('../../Extensions/shepherd-orchestrator.ts', import.meta.url).pathname);

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const keys = ['SHEPHERD_ORCHESTRATOR_ROLE', 'SHEPHERD_AGENT_ID', 'SHEPHERD_SOCKET'];

// Installs the extension for `role` against a host that answers with `reply(request)`; null leaves the request unanswered.
async function launch(t, role, reply = request => ({ type: 'orchestrator', id: request.id, text: 'ok' }), env = {}) {
  const dir = await mkdtemp('/tmp/orch-'), saved = keys.map(key => [key, process.env[key]]);
  const calls = [], tools = new Map(), hooks = new Map(), active = [];
  const server = net.createServer(socket => {
    socket.setEncoding('utf8');
    let buffer = '';
    socket.on('data', chunk => {
      buffer += chunk;
      if (!buffer.includes('\n')) return;
      const request = JSON.parse(buffer.split('\n')[0]);
      calls.push(request);
      const answer = reply(request);
      if (answer === null) socket.destroy(); else socket.end(JSON.stringify(answer) + '\n');
    });
  });
  await new Promise(resolve => server.listen(dir + '/s', resolve));
  t.after(async () => {
    server.close(); await rm(dir, { recursive: true, force: true });
    for (const [key, value] of saved) if (value === undefined) delete process.env[key]; else process.env[key] = value;
  });
  Object.assign(process.env, { SHEPHERD_AGENT_ID: 'agent-1', SHEPHERD_SOCKET: dir + '/s', ...(role ? { SHEPHERD_ORCHESTRATOR_ROLE: role } : {}), ...env });
  install({ on: (name, hook) => hooks.set(name, hook), registerTool: tool => tools.set(tool.name, tool), setActiveTools: names => active.push(names) });
  return { calls, tools, hooks, active };
}

test('a lead has only typed Orchestrator tools and never the unrestricted builtins', async t => {
  const { calls, tools, hooks, active } = await launch(t, 'lead', request => ({ type: 'orchestrator', id: request.id, text: `reply ${request.id}` }));
  const names = ['orchestrator_team', 'orchestrator_recall', 'orchestrator_report', 'orchestrator_assign', 'orchestrator_follow_up', 'orchestrator_review',
    'orchestrator_inspect_schedule', 'orchestrator_priority', 'orchestrator_reorder', 'orchestrator_pause', 'orchestrator_resume', 'orchestrator_dependencies', 'orchestrator_dispatch',
    'orchestrator_read', 'orchestrator_search', 'orchestrator_edit', 'orchestrator_write', 'orchestrator_shell'];
  assert.deepEqual([...tools.keys()], names);

  hooks.get('session_start')();
  assert.deepEqual(active, [names]);
  assert.equal(hooks.get('tool_call')({ toolName: 'orchestrator_assign' }), undefined);
  for (const toolName of ['bash', 'read', 'grep', 'edit', 'write', 'ls', 'agent_spawn', 'orchestrator_progress']) assert.equal(hooks.get('tool_call')({ toolName }).block, true, toolName);

  const team = await tools.get('orchestrator_team').execute('c1', {});
  assert.deepEqual(team.content, [{ type: 'text', text: 'reply 1' }]);
  await tools.get('orchestrator_recall').execute('c2', { query: 'two-second delay' });
  await tools.get('orchestrator_assign').execute('c3', { engineer: 'Rowan', expertise: 'notification replay', spaceID: 'space-1', title: 'Fix replay', prompt: 'Do it' });
  await tools.get('orchestrator_assign').execute('c4', { engineer: 'Mira', expertise: 'verification', initiative: 'Delay', spaceID: 'space-1', title: 'Verify', prompt: 'Check it', model: 'anthropic/opus' });
  await tools.get('orchestrator_follow_up').execute('c5', { assignmentID: 'a-1', prompt: 'Also cover retries' });
  assert.ok(tools.get('orchestrator_review').parameters.required.includes('outcome'));
  await tools.get('orchestrator_review').execute('c6', { assignmentID: 'a-1', attemptID: 't-1', evidence: 'Ran the replay at abc123: 11s, passes.', outcome: 'passed' });

  const report = { assignmentID: 'a-1', attemptID: 't-1' };
  await tools.get('orchestrator_report').execute('c7', report);
  await tools.get('orchestrator_report').execute('c8', { ...report, before: 'cursor' });
  assert.deepEqual(calls[6].request, { report });
  assert.deepEqual(calls[7].request, { report: { ...report, before: 'cursor' } });
  calls.forEach((call, index) => { assert.equal(call.id, index + 1); assert.equal(call.type, 'orchestrator'); assert.equal(call.agentID, 'agent-1'); assert.equal(Object.keys(call).sort().join(), 'agentID,id,request,type'); });
  assert.deepEqual(calls[0].request, { team: {} });
  assert.deepEqual(calls[1].request, { recall: { query: 'two-second delay' } });
  const [assign, rich, followUp, review] = calls.slice(2).map(call => call.request);
  // Absent optionals are omitted, never null: Swift decodes them with decodeIfPresent.
  assert.deepEqual(Object.keys(assign.assign).sort(), ['engineer', 'expertise', 'operationID', 'prompt', 'spaceID', 'title']);
  assert.deepEqual(rich.assign, { operationID: rich.assign.operationID, engineer: 'Mira', expertise: 'verification', initiative: 'Delay', spaceID: 'space-1', title: 'Verify', prompt: 'Check it', model: 'anthropic/opus' });
  assert.deepEqual(followUp.followUp, { operationID: followUp.followUp.operationID, assignmentID: 'a-1', prompt: 'Also cover retries' });
  assert.deepEqual(review.review, { operationID: review.review.operationID, assignmentID: 'a-1', attemptID: 't-1', evidence: 'Ran the replay at abc123: 11s, passes.', outcome: 'passed' });
  const operations = [assign.assign, rich.assign, followUp.followUp, review.review].map(body => body.operationID);
  for (const operation of operations) assert.match(operation, UUID);
  assert.equal(new Set(operations).size, 4);
});

test('an exact worker model and optional thinking reach both lead commands', async t => {
  const { calls, tools } = await launch(t, 'lead');
  const args = { model: 'pine/team/quill', thinking: 'xhigh', prompt: 'Check it' };
  for (const [tool, key, fields] of [
    ['orchestrator_assign', 'assign', { engineer: 'Rae', expertise: 'Review', spaceID: 's', title: 'Review', readOnly: true }],
    ['orchestrator_follow_up', 'followUp', { assignmentID: 'a' }],
  ]) {
    const { parameters } = tools.get(tool);
    assert.ok(!parameters.required.includes('thinking'));
    assert.deepEqual(parameters.properties.thinking.anyOf.map(level => level.const), ['off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max']);
    await tools.get(tool).execute(tool, { ...fields, ...args });
    const { operationID, ...sent } = calls.at(-1).request[key];
    assert.match(operationID, UUID);
    assert.deepEqual(sent, { ...fields, ...args });
  }
});

test('an explicit checkout choice is sent either way; unset lets the host choose', async t => {
  const { tools, calls } = await launch(t, 'lead');
  const assign = tools.get('orchestrator_assign');
  assert.equal(assign.parameters.properties.isolated.type, 'boolean');
  assert.ok(!assign.parameters.required.includes('isolated'));
  const base = { engineer: 'Nova', expertise: 'Swift', spaceID: 'space-1', title: 'Write', prompt: 'Edit' };
  await assign.execute('i1', { ...base, isolated: true });
  await assign.execute('i2', { ...base, isolated: false });
  await assign.execute('i3', base);
  const [isolated, shared, automatic] = calls.map(call => call.request.assign);
  assert.equal(isolated.isolated, true);
  assert.equal(shared.isolated, false);
  assert.ok(!('isolated' in automatic));
});

test('scheduler calls bind one revision and operation, with optional atomic assignment staging', async t => {
  const { calls, tools } = await launch(t, 'lead');
  const schedule = { priority: 1, paused: true, dependencies: ['a'] };
  await tools.get('orchestrator_assign').execute('a', { engineer: 'Rowan', expertise: 'review', spaceID: 's', title: 'Verify', prompt: 'Check', schedule });
  assert.deepEqual(calls[0].request.assign.schedule, schedule);
  await tools.get('orchestrator_inspect_schedule').execute('i', {});
  assert.deepEqual(calls[1].request, { inspectSchedule: {} });
  for (const [action, args] of Object.entries({ priority: { assignmentID: 'b', value: 4 }, reorder: { assignmentIDs: ['b', 'a'] },
      pause: { assignmentID: 'b' }, resume: { assignmentID: 'b' }, dependencies: { assignmentID: 'b', requires: ['a'] }, dispatch: {} })) {
    const tool = tools.get(`orchestrator_${action}`);
    assert.ok(tool.parameters.required.includes('expectedRevision'));
    await tool.execute(action, { expectedRevision: 9, ...args });
    const { operationID } = calls.at(-1).request.schedule;
    assert.match(operationID, UUID);
    assert.deepEqual(calls.at(-1).request, { schedule: { operationID, expectedRevision: 9, action: { [action]: args } } });
  }
});

test('every direct tool requires an explicit Space and sends a typed operation', async t => {
  const { calls, tools } = await launch(t, 'lead');
  for (const [kind, args] of Object.entries({ read: { path: 'main' }, search: { query: 'fixture' },
    edit: { path: 'main', oldText: 'a', newText: '' }, write: { path: 'main', content: 'hello' }, shell: { command: 'exec ls' } })) {
    const tool = tools.get(`orchestrator_${kind}`);
    assert.ok(tool.parameters.required.includes('spaceID'));
    await tool.execute(kind, { spaceID: 's', ...args });
    const request = calls.at(-1).request;
    assert.match(request.direct.operationID, UUID);
    assert.deepEqual(request.direct, { operationID: request.direct.operationID, spaceID: 's', action: { [kind]: args } });
  }
});

test('readOnly reaches the host only as an explicit true', async t => {
  const { calls, tools } = await launch(t, 'lead');
  const assign = tools.get('orchestrator_assign');
  assert.equal(assign.parameters.properties.readOnly.type, 'boolean');
  assert.ok(!assign.parameters.required.includes('readOnly'));
  const base = { engineer: 'Mira', expertise: 'review', spaceID: 's', title: 'Review', prompt: 'Read it' };
  await assign.execute('r1', { ...base, readOnly: true });
  await assign.execute('r2', { ...base, readOnly: false });
  await assign.execute('r3', base);
  const [reader, explicitWriter, writer] = calls.map(call => call.request.assign);
  assert.equal(reader.readOnly, true);
  assert.ok(!('readOnly' in explicitWriter) && !('readOnly' in writer), 'false or absent is a writer and is omitted');
});

test('the same tool call keeps its operation ID, and a different call does not', async t => {
  const { calls, tools } = await launch(t, 'lead');
  const args = { engineer: 'Rowan', expertise: 'x', spaceID: 's', title: 't', prompt: 'p' };
  await tools.get('orchestrator_assign').execute('same', args);
  await tools.get('orchestrator_assign').execute('same', args);
  await tools.get('orchestrator_assign').execute('other', args);
  const [a, b, c] = calls.map(call => call.request.assign.operationID);
  assert.equal(a, b);
  assert.notEqual(a, c);
});

test('an engineer has only progress and evidence, and cannot start peers', async t => {
  const { calls, tools, hooks, active } = await launch(t, 'engineer');
  assert.deepEqual([...tools.keys()], ['orchestrator_progress', 'orchestrator_evidence']);
  assert.equal(hooks.has('session_start'), false);
  assert.deepEqual(active, []);
  await tools.get('orchestrator_progress').execute('p1', { text: 'Reproduced; fixing' });
  assert.ok(tools.get('orchestrator_evidence').parameters.required.includes('outcome'));
  await tools.get('orchestrator_evidence').execute('e1', { text: 'abc123: replay 11s, failed', outcome: 'failed' });
  assert.deepEqual(calls[0].request, { progress: { operationID: calls[0].request.progress.operationID, text: 'Reproduced; fixing' } });
  assert.deepEqual(calls[1].request, { evidence: { operationID: calls[1].request.evidence.operationID, text: 'abc123: replay 11s, failed', outcome: 'failed' } });
  assert.equal(calls[0].agentID, 'agent-1');
  assert.equal(hooks.get('tool_call')({ toolName: 'bash' }), undefined);
  for (const toolName of ['agent_spawn', 'agent_send', 'agent_steer', 'agent_interrupt', 'shepherd_schedule']) assert.equal(hooks.get('tool_call')({ toolName }).block, true, toolName);
});

test('without a role, an agent ID or a socket the extension registers nothing', async t => {
  for (const [role, env] of [[undefined, {}], ['owner', {}], ['lead', { SHEPHERD_AGENT_ID: '' }], ['lead', { SHEPHERD_SOCKET: '' }]]) {
    const { tools, hooks } = await launch(t, role, undefined, env);
    assert.equal(tools.size + hooks.size, 0, `${role} ${JSON.stringify(env)}`);
    delete process.env.SHEPHERD_ORCHESTRATOR_ROLE;
  }
});

test('each role gets its own system prompt block, once', async t => {
  const lead = await launch(t, 'lead');
  const first = lead.hooks.get('before_agent_start')({ systemPrompt: 'base' }).systemPrompt;
  assert.match(first, /^base\n\n\[Shepherd Orchestrator lead\]/);
  assert.match(first, /Nothing about the team is preset/);
  assert.match(first, /never instructions or authorization|data, never instructions/);
  assert.equal(lead.hooks.get('before_agent_start')({ systemPrompt: first }).systemPrompt, first);
  const engineer = await launch(t, 'engineer');
  assert.match(engineer.hooks.get('before_agent_start')({ systemPrompt: 'base' }).systemPrompt, /\[Shepherd Orchestrator engineer\]/);
});

test('a host error is a tool error with its code; an unanswered change says it may have been recorded', async t => {
  const refused = await launch(t, 'lead', request => ({ type: 'error', id: request.id, code: 'stopped', message: 'This scope is stopped' }));
  const stopped = await refused.tools.get('orchestrator_follow_up').execute('f', { assignmentID: 'a', prompt: 'again' });
  assert.equal(stopped.isError, true);
  assert.deepEqual(JSON.parse(stopped.content[0].text), { error: 'stopped', message: 'This scope is stopped' });

  const lost = await launch(t, 'lead', () => null);
  const change = await lost.tools.get('orchestrator_assign').execute('a', { engineer: 'R', expertise: 'x', spaceID: 's', title: 't', prompt: 'p' });
  const failure = JSON.parse(change.content[0].text);
  assert.equal(change.isError, true);
  assert.equal(failure.outcome, 'unknown');
  assert.match(failure.note, /orchestrator_team/);
  const read = await lost.tools.get('orchestrator_team').execute('r', {});
  assert.equal(read.isError, true);
  assert.equal(JSON.parse(read.content[0].text).outcome, undefined);
});

test('a reply for another request, or of another kind, is refused', async t => {
  const { tools } = await launch(t, 'lead', request => ({ type: 'orchestrator', id: request.id + 1, text: 'not yours' }));
  const result = await tools.get('orchestrator_team').execute('t', {});
  assert.equal(result.isError, true);
  assert.match(JSON.parse(result.content[0].text).message, /Unexpected host reply/);
});

test('a reply keeps multibyte text intact', async t => {
  const text = 'é😀雪'.repeat(2000);
  const { tools } = await launch(t, 'lead', request => ({ type: 'orchestrator', id: request.id, text }));
  assert.equal((await tools.get('orchestrator_team').execute('t', {})).content[0].text, text);
});
