import "./hermetic-env.mjs";
import { scratchHome } from './hermetic-env.mjs';
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { PassThrough } from 'node:stream';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';
import { runRpc } from '../../Extensions/shepherd-pi/rpc.mjs';

const sdk = await import(pathToFileURL(join(process.env.PI_PACKAGE_DIR, 'dist/index.js')));

test('stock SDK delivers startup and command dialogs over one control channel without inference', { timeout: 10000 }, async () => {
  const modelRuntime = await sdk.ModelRuntime.create({ modelsPath: null, refreshOnCreate: false, credentials: {
    read: async () => undefined, list: async () => [], modify: async () => assert.fail(), delete: async () => assert.fail(),
  } });
  let allowed = false;
  const runtime = await sdk.createAgentSessionRuntime(async ({ cwd, agentDir, sessionManager }) => {
    const services = await sdk.createAgentSessionServices({
      cwd, agentDir, modelRuntime, settingsManager: sdk.SettingsManager.inMemory({ cacheWarming: 'off' }),
      resourceLoaderOptions: {
        noExtensions: true, noContextFiles: true, noPromptTemplates: true, noSkills: true, noThemes: true,
        extensionFactories: [pi => {
          pi.on('session_start', async (_, ctx) => {
            allowed = ctx.hasUI && ctx.mode === 'rpc' && await ctx.ui.confirm('Start?', 'Allow test?');
          });
          pi.registerCommand('fixture', { description: 'Fixture command', async handler(args, ctx) {
            const answer = await ctx.ui.input('Text?', args);
            ctx.ui.notify(`${allowed}:${answer}`, 'info');
            ctx.shutdown();
          } });
        }],
      },
    });
    const result = await sdk.createAgentSessionFromServices({ services, sessionManager, noTools: 'all' });
    return { ...result, services, diagnostics: services.diagnostics };
  }, { cwd: scratchHome, agentDir: scratchHome, sessionManager: sdk.SessionManager.inMemory(scratchHome) });
  const input = new PassThrough();
  const output = new PassThrough();
  const events = [];
  const send = command => input.write(JSON.stringify(command) + '\n');
  output.setEncoding('utf8').on('data', line => {
    const event = JSON.parse(line);
    events.push(event);
    if (event.method === 'confirm') send({ type: 'extension_ui_response', id: event.id, confirmed: true });
    if (event.method === 'input') send({ type: 'extension_ui_response', id: event.id, value: 'answer' });
  });
  send({ type: 'get_commands' });
  send({ type: 'prompt', message: '/fixture sample' });
  assert.equal(await runRpc({ runtime, input, output }), 0);
  assert.equal(events[0].method, 'confirm');
  assert.ok(events.find(e => e.command === 'get_commands').data.commands.some(c => c.source === 'extension' && c.name === 'fixture'));
  assert.equal(events.find(e => e.method === 'input').placeholder, 'sample');
  assert.equal(events.find(e => e.method === 'notify').message, 'true:answer');
  assert.deepEqual(events.filter(e => e.command === 'prompt').map(e => e.data), [{ disposition: 'handled' }]);
  assert.equal(events.some(e => e.type === 'extension_error'), false);
});
