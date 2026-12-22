import "./hermetic-env.mjs";
import assert from 'node:assert/strict';
import { PassThrough } from 'node:stream';
import { test } from 'node:test';
import { runRpc } from '../../Extensions/shepherd-pi/rpc.mjs';

function fixture(t, { start, ...options } = {}) {
  const input = new PassThrough();
  const output = new PassThrough();
  const events = [];
  const waiting = new Set();
  output.setEncoding('utf8').on('data', line => {
    events.push(JSON.parse(line));
    for (const check of waiting) check();
  });
  function until(match) {
    return new Promise(resolve => {
      const check = () => {
        const found = events.find(match);
        if (found) {
          waiting.delete(check);
          resolve(found);
        }
      };
      waiting.add(check);
      check();
    });
  }
  const send = cmd => input.write(JSON.stringify(cmd) + '\r\n');
  let count = 0;
  const command = (type, fields = {}) => {
    const id = String(++count);
    send({ type, id, ...fields });
    return until(e => e.type === 'response' && e.id === id);
  };
  const session = {
    messages: [], isIdle: true, sessionId: 's1',
    extensionRunner: { getUIContext: () => ({ theme: 'dark', getEditorText: () => '' }) },
    subscribe(listener) { this.emit = listener; return () => { delete this.emit; }; },
    agent: { subscribe: () => () => {} },
    bindExtensions(bindings) { this.bindings = bindings; return start?.(bindings); },
  };
  const runtime = {
    session, disposed: 0,
    dispose() { this.disposed++; },
    setRebindSession(handler) { this.rebind = handler; },
    takeUnreportedDiagnostics: () => [],
  };
  const controller = new AbortController();
  const exit = runRpc({ runtime, input, output, signal: controller.signal, ...options });
  t.after(async () => {
    controller.abort();
    assert.equal(await exit, 0);
    assert.equal(runtime.disposed, 1);
    assert.equal(session.emit, undefined);
    assert.equal(runtime.rebind, undefined);
  });
  return { command, send, until, session, runtime, input, events, exit };
}

test('startup allows only UI replies; UTF-8 and Unicode separators survive split records', async t => {
  let permission;
  const f = fixture(t, {
    async start({ mode, uiContext }) {
      assert.equal(mode, 'rpc');
      assert.equal(uiContext.theme, 'dark');
      assert.equal(uiContext.getEditorText(), '');
      permission = await uiContext.confirm('Startup?', 'Continue?');
    },
    state: () => ({ permission }),
  });
  const state = f.command('get_state');
  const text = 'a\u2028b\u2029🌐';
  const line = Buffer.from(JSON.stringify({ type: 'prompt', message: text }) + '\n');
  f.input.write(line.subarray(0, line.length - 4));
  f.input.write(line.subarray(line.length - 4));
  let runs = 0;
  f.session.prompt = async (message, opts) => {
    runs++;
    assert.equal(message, text);
    assert.equal(permission, true);
    assert.equal(opts.source, 'rpc');
    opts.preflightResult('started');
  };
  const question = await f.until(e => e.method === 'confirm');
  assert.equal(f.events.length, 1);
  assert.equal(runs, 0);
  f.send({ type: 'extension_ui_response', id: question.id, confirmed: true });
  assert.equal((await state).data.permission, true);
  assert.deepEqual((await f.until(e => e.command === 'prompt')).data, { disposition: 'started' });
  assert.equal(runs, 1);
});

test('abort stays responsive after acceptance, only one response, skill refresh retries after settlement', async t => {
  let invalidate;
  const f = fixture(t, {
    onBound(ctx) { invalidate = ctx.invalidateSkills; },
    commands: {
      refresh_skills(_, ctx) {
        if (ctx.prompting) throw new Error('skills_busy');
        return { changed: true };
      },
    },
  });
  const run = Promise.withResolvers();
  f.session.prompt = async (message, { preflightResult }) => {
    if (!message) throw new Error('missing message');
    preflightResult('started');
    await run.promise;
    throw new Error('after preflight');
  };
  f.session.abort = () => run.resolve();
  assert.equal((await f.command('prompt')).error, 'missing message');
  const reply = await f.command('prompt', { message: 'hello' });
  assert.equal(reply.success, true);
  invalidate();
  assert.equal((await f.command('refresh_skills')).error, 'skills_busy');
  assert.equal((await f.command('abort')).success, true);
  assert.equal((await f.command('refresh_skills')).success, true);
  assert.equal(f.events.filter(e => e.type === 'skills_changed').length, 2);
  assert.equal(f.events.filter(e => e.id === reply.id).length, 1);
});

test('dialog cancellation is local; a stale answer cannot answer the next question; EOF dismisses editor', async t => {
  const f = fixture(t, { state: ctx => ({ blocked: ctx.pendingUI }) });
  await f.command('get_state');
  const ui = f.session.bindings.uiContext;
  const controller = new AbortController();
  const first = ui.input('First?', undefined, { signal: controller.signal });
  const { id } = await f.until(e => e.method === 'input');
  assert.equal((await f.command('get_state')).data.blocked, true);
  controller.abort();
  assert.equal(await first, undefined);
  assert.equal((await f.command('get_state')).data.blocked, false);
  const choice = ui.select('Next?', ['a', 'b']);
  f.send({ type: 'extension_ui_response', id, value: 'a' });
  f.send({ type: 'extension_ui_response', id: (await f.until(e => e.method === 'select')).id, value: 'b' });
  assert.equal(await choice, 'b');
  const editor = ui.editor('More?');
  f.input.end();
  assert.equal(await editor, undefined);
  await f.exit;
});

test('rebind replaces subscriptions and handlers; streamed tool calls omit cumulative snapshots', async t => {
  const releases = [];
  const f = fixture(t, { onBound: ({ session }) => () => releases.push(session.sessionId) });
  await f.command('get_state');
  const next = { ...f.session, sessionId: 's2' };
  f.runtime.switchSession = async () => { await f.runtime.rebind(next); return { cancelled: false }; };
  await f.session.bindings.commandContextActions.switchSession('example.jsonl');
  assert.equal(f.session.emit, undefined);
  assert.deepEqual(releases, ['s1']);
  assert.equal((await f.command('get_state')).data.sessionId, 's2');
  next.emit({ type: 'message_update', message: { role: 'assistant', usage: { input: 100 } },
    assistantMessageEvent: { type: 'toolcall_start', contentIndex: 0,
      partial: { content: [{ type: 'toolCall', id: 'a', name: 'read' }] } } });
  assert.deepEqual(f.events.at(-1), { type: 'message_update', usage: { input: 100 },
    assistantMessageEvent: { type: 'toolcall_start', contentIndex: 0, id: 'a', toolName: 'read' } });
  next.bindings.shutdownHandler();
  await f.exit;
  assert.deepEqual(releases, ['s1', 's2']);
});

test('guards see the completed binding, reject conflicting mutations, and preserve every state field', async t => {
  const gates = [Promise.withResolvers(), Promise.withResolvers()];
  const starting = [Promise.withResolvers(), Promise.withResolvers()];
  const checks = [];
  let binding = 0, busy = false, mutations = 0;
  const f = fixture(t, {
    async onBound({ session }) {
      const index = binding++;
      starting[index].resolve();
      await gates[index].promise;
      session.bound = true;
    },
    beforeCommand(type, ctx) {
      assert.equal(ctx.session.bound, true);
      checks.push([type, ctx.session.sessionId]);
      if (busy && type !== 'get_state') throw new Error('recovery_busy');
    },
    commands: {
      recover_checkpoint() { busy = true; },
      custom_edit() { mutations++; },
    },
    state: () => ({ checkpointRecovery: { version: 1, refusal: 'recovery_busy' } }),
  });
  const stock = {
    model: { id: 'fixture' }, thinkingLevel: 'high', isStreaming: false, isCompacting: false,
    steeringMode: 'all', followUpMode: 'one-at-a-time', sessionFile: '/test.jsonl', sessionId: 's1',
    sessionName: 'Fixture', autoCompactionEnabled: true, pendingMessageCount: 3,
  };
  Object.assign(f.session, stock, { messages: [{ role: 'user' }], setThinkingLevel() { mutations++; } });
  const recover = f.command('recover_checkpoint');
  const edit = f.command('set_thinking_level', { level: 'off' });
  await starting[0].promise;
  assert.deepEqual(checks, []);
  gates[0].resolve();
  assert.equal((await recover).success, true);
  assert.equal((await edit).error, 'recovery_busy');
  assert.equal((await f.command('custom_edit')).error, 'recovery_busy');
  const actions = f.session.bindings.commandContextActions;
  await assert.rejects(actions.reload(), /recovery_busy/);
  await assert.rejects(actions.navigateTree('leaf'), /recovery_busy/);
  assert.equal(mutations, 0);
  assert.deepEqual((await f.command('get_state')).data, {
    ...stock, messageCount: 1, checkpointRecovery: { version: 1, refusal: 'recovery_busy' },
  });
  const replacement = f.runtime.rebind({ ...f.session, sessionId: 's2', bound: false });
  await starting[1].promise;
  const state = f.command('get_state');
  await Promise.resolve();
  assert.deepEqual(checks.map(([type]) => type), ['recover_checkpoint', 'set_thinking_level', 'custom_edit', 'reload', 'navigate_tree', 'get_state']);
  gates[1].resolve();
  await replacement;
  assert.equal((await state).data.sessionId, 's2');
  assert.deepEqual(checks.at(-1), ['get_state', 's2']);
});

test('EOF can dispose a session even when an initializing extension has not returned', async t => {
  const started = Promise.withResolvers();
  const finish = Promise.withResolvers();
  const f = fixture(t, { async start() { started.resolve(); await finish.promise; } });
  await started.promise;
  f.input.end();
  await f.exit;
  assert.equal(f.runtime.disposed, 1);
  finish.resolve();
});

test('parse and command failures do not poison the stream; only declared command names dispatch', async t => {
  const f = fixture(t);
  f.input.write('{\n');
  assert.equal((await f.until(e => e.command === 'parse')).success, false);
  assert.equal((await f.command('constructor')).error, 'Unknown command: constructor');
  assert.equal((await f.command('get_state')).success, true);
});
