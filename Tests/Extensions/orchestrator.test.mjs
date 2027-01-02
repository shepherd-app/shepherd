import "./hermetic-env.mjs";
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { mkdtemp, rm } from 'node:fs/promises';
import net from 'node:net';
import { createRequire } from 'node:module';
import path from 'node:path';
import { test } from 'node:test';

// shepherd-orchestrator.ts against a real socket: only an Orchestrator's own thread gets the tools, each sends the request the
// host decodes as `OrchestratorCall`, and the thread keeps every other tool it has.
const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error('Set PI_PACKAGE_DIR to the staged pinned SDK');
const { createJiti } = createRequire(path.join(pkg, 'package.json'))('jiti');
const jiti = createJiti(import.meta.url, { fsCache: false });
const { default: install } = await jiti.import(new URL('../../Extensions/shepherd-orchestrator.ts', import.meta.url).pathname);
const spec = JSON.parse(readFileSync(new URL('../../Extensions/shepherd-orchestrator.json', import.meta.url), 'utf8'));
const keys = ['SHEPHERD_ORCHESTRATOR', 'SHEPHERD_AGENT_ID', 'SHEPHERD_SOCKET'];

async function launch(t, on, reply = request => ({ type: 'orchestrator', id: request.id, text: 'ok' })) {
  const dir = await mkdtemp('/tmp/orch-'), saved = keys.map(key => [key, process.env[key]]);
  const calls = [], tools = new Map(), hooks = new Map(), used = [];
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
  Object.assign(process.env, { SHEPHERD_ORCHESTRATOR: on, SHEPHERD_AGENT_ID: 'lead', SHEPHERD_SOCKET: dir + '/s' });
  install(new Proxy({ registerTool: tool => tools.set(tool.name, tool), on: (name, handler) => hooks.set(name, handler) },
    { get: (target, key) => { used.push(key); return target[key]; } }));
  return { calls, tools, hooks, used };
}

test('an ordinary thread gets nothing', async t => {
  const { tools, hooks } = await launch(t, '');
  assert.equal(tools.size + hooks.size, 0);
});

test('an Orchestrator gets its tools and its way of working, and loses no tool', async t => {
  const { tools, hooks, used } = await launch(t, '1');
  assert.deepEqual([...tools.keys()], spec.tools.map(tool => tool.name));
  const { systemPrompt } = hooks.get('before_agent_start')({ systemPrompt: 'Base' });
  assert.match(systemPrompt, /^Base\n\n\[Shepherd Orchestrator\]/);
  assert.ok(!used.includes('setActiveTools'));
});

test('a worker gets only an advisory channel, with no answer or authority parameters', async t => {
  const { calls, tools, hooks } = await launch(t, 'worker');
  assert.deepEqual([...tools.keys()], ['consult_lead']);
  assert.equal(hooks.size, 0);
  const tool = tools.get('consult_lead');
  assert.match(tool.description, /Never ask about presentation/);
  assert.doesNotMatch(tool.description, /report\.(format|order)/);
  assert.deepEqual(Object.keys(tool.parameters.properties), ['question', 'details', 'options', 'pictures']);
  const prompt = { question: 'Layout?', options: ['One', 'Two'], pictures: ['a.png', ''] };
  await tool.execute('q', prompt);
  assert.deepEqual(calls[0].request, { consult: prompt });
});

test('a worker never retries a lost reply or needs lead-only tools', async t => {
  const lost = await launch(t, 'worker', () => null);
  await assert.rejects(lost.tools.get('consult_lead').execute('q', { question: 'report.format' }),
    error => /outcome unknown.*Do not repeat/.test(error.message) && !error.message.includes('orchestrator_status'));
  assert.equal(lost.calls.length, 1);
});

test('a call reaches the host in the shape it decodes', async t => {
  const { calls, tools } = await launch(t, '1');
  const item = tools.get('orchestrator_dispatch').parameters.properties.work.items;
  assert.deepEqual(item.properties.speed.enum, ['standard', 'fast']);
  assert.ok(!item.required.includes('speed'));
  assert.equal(item.properties.host.type, 'string');
  assert.ok(!item.required.includes('host'));
  const work = [{ title: 'Fix', brief: 'Do it', host: 'Studio', after: ['W1'], thinking: 'high', speed: 'standard' },
    { title: 'Check', brief: 'Review', reviews: 1, speed: 'fast' }];
  const result = await tools.get('orchestrator_dispatch').execute('c1', { work });
  assert.deepEqual(result.content, [{ type: 'text', text: 'ok' }]);
  await tools.get('orchestrator_status').execute('c2', {});
  const page = { work: 51, report: 1, offset: 8192 };
  await tools.get('orchestrator_status').execute('c3', page);
  assert.deepEqual(calls.map(({ agentID, request }) => [agentID, request]), [
    ['lead', { dispatch: { work, callID: 'c1' } }], ['lead', { status: {} }], ['lead', { status: page }],
  ]);
});

test('model discovery sends only the optional harness and offset', async t => {
  const { calls, tools } = await launch(t, '1');
  const models = tools.get('orchestrator_models');
  await models.execute('c1', {});
  const query = { harness: 'antigravity', offset: 50 };
  await models.execute('c2', query);
  assert.deepEqual(calls.map(call => call.request), [{ models: {} }, { models: query }]);
});

test('review decisions carry the observed head and evidence', async t => {
  const { calls, tools } = await launch(t, '1');
  const review = { work: 2, head: 'abc', action: 'readyToMerge', evidence: 'Unit suite passed', proof: 'local' };
  await tools.get('orchestrator_review').execute('c3', review);
  assert.deepEqual(calls[0].request, { review });
  const held = { work: 2, head: 'abc', action: 'verifying', evidence: 'Waiting on integration', waitingOn: 5 };
  await tools.get('orchestrator_review').execute('c4', held);
  assert.deepEqual(calls[1].request, { review: held });
  const params = tools.get('orchestrator_review').parameters;
  assert.equal(params.properties.waitingOn.minimum, 1);
  assert.ok(!params.required.includes('waitingOn'));
});

test("the host's refusal is the model's error; a lost answer says to look first", async t => {
  const refused = await launch(t, '1', ({ id }) => ({ type: 'error', id, code: 'x', message: 'There is no W9.' }));
  await assert.rejects(refused.tools.get('orchestrator_send').execute('c', { work: 9, text: 'hi' }), /^Error: There is no W9\.$/);
  const lost = await launch(t, '1', () => null);
  await assert.rejects(lost.tools.get('orchestrator_send').execute('c', { work: 9, text: 'hi' }), /orchestrator_status/);
});

test('objective tooling sends compatible shapes for create, group dispatch, status and finish', async t => {
  const { calls, tools } = await launch(t, '1');
  const create = { title: 'Fix crash', goal: 'Stop startup crash', kind: 'fix', blockers: ['Need repro'], nextAction: 'Investigate' };
  await tools.get('orchestrator_objective').execute('c1', create);
  await tools.get('orchestrator_dispatch').execute('c2', { objective: 1, work: [{ title: 'Patch', brief: 'Fix it', objective: 1 }] });
  await tools.get('orchestrator_status').execute('c3', { objective: 1 });
  await tools.get('orchestrator_finish').execute('c4', { objective: 1, outcome: 'done', note: 'Merged in PR #5' });
  assert.deepEqual(calls.map(call => call.request), [
    { objective: { ...create, callID: 'c1' } },
    { dispatch: { objective: 1, work: [{ title: 'Patch', brief: 'Fix it', objective: 1 }], callID: 'c2' } },
    { status: { objective: 1 } },
    { finish: { objective: 1, outcome: 'done', note: 'Merged in PR #5' } },
  ]);
});
