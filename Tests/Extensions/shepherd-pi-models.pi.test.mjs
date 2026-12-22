import "./hermetic-env.mjs";
import { scratchHome } from './hermetic-env.mjs';
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';
import { createSession } from '../../Extensions/shepherd-pi/main.mjs';

const load = path => import(pathToFileURL(join(process.env.PI_PACKAGE_DIR, path)));
const sdk = await load('dist/index.js');
const ai = await load('node_modules/@earendil-works/pi-ai/dist/compat.js');

async function start(t, { argv = [], ids = ['alpha', 'beta', 'gamma'], resume } = {}) {
  const models = ids.map(id => ({ id, name: id, provider: 'fixture', reasoning: true,
    api: 'openai-completions', input: ['text'], contextWindow: 64000, maxTokens: 1024 }));
  const modelRuntime = {
    refresh: async () => {}, getError: () => undefined,
    getModel: (provider, id) => models.find(model => model.provider === provider && model.id === id),
    getModels: () => models, getAvailable: async () => models, getAvailableSnapshot: () => models,
    hasConfiguredAuth: provider => provider === 'fixture',
  };
  const services = await sdk.createAgentSessionServices({ cwd: scratchHome, agentDir: scratchHome, modelRuntime,
    settingsManager: sdk.SettingsManager.inMemory({ defaultProvider: 'fixture', defaultModel: 'beta',
      enabledModels: ['fixture/alpha', 'fixture/beta:high'], cacheWarming: 'off' }),
    resourceLoaderOptions: { noExtensions: true, noContextFiles: true, noPromptTemplates: true, noSkills: true, noThemes: true },
  });
  const manager = sdk.SessionManager.inMemory(scratchHome);
  if (resume) {
    manager.appendModelChange('fixture', resume);
    manager.appendMessage({ role: 'user', content: 'Previous turn', timestamp: 1 });
  }
  const result = await createSession(sdk, ai, sdk.parseArgs(['--no-tools', ...argv]), services, manager);
  t.after(() => result.session.dispose());
  return result;
}

test('enabledModels prefers the saved in-scope model and cycles only within scope', async t => {
  const { session } = await start(t);
  assert.equal(session.model.id, 'beta');
  assert.equal(session.thinkingLevel, 'high');
  assert.equal(session.scopedModels[0].thinkingLevel, undefined);
  const next = await session.cycleModel();
  assert.equal(next.isScoped, true);
  assert.equal(next.model.id, 'alpha');
  assert.equal((await session.cycleModel()).model.id, 'beta');
});

test('--models replaces enabledModels and falls back to the first match outside the saved default', async t => {
  const { session, diagnostics } = await start(t, { argv: ['--models', 'missing,fixture/gamma:low,fixture/alpha'] });
  assert.equal(session.model.id, 'gamma');
  assert.equal(session.thinkingLevel, 'low');
  assert.equal((await session.cycleModel()).model.id, 'alpha');
  assert.ok(diagnostics.some(item => item.type === 'warning' && item.message.includes('missing')));
});

test('explicit model and thinking override the scope without replacing it', async t => {
  const { session } = await start(t, { argv: ['--model', 'fixture/gamma:low', '--thinking', 'high'] });
  assert.equal(session.model.id, 'gamma');
  assert.equal(session.thinkingLevel, 'high');
  assert.deepEqual(session.scopedModels.map(entry => entry.model.id), ['alpha', 'beta']);
});

test('an empty catalog preserves stock login guidance for the SDK placeholder model', async t => {
  const result = await start(t, { ids: [] });
  assert.equal(result.session.model.id, 'unknown');
  assert.ok(result.modelFallbackMessage);
  assert.ok(result.diagnostics.some(item => item.type === 'warning' && item.message === result.modelFallbackMessage));
});

test('resume restores an out-of-scope model and reports a missing model fallback', async t => {
  const restored = await start(t, { resume: 'gamma' });
  assert.equal(restored.session.model.id, 'gamma');
  assert.equal(restored.modelFallbackMessage, undefined);
  const fallback = await start(t, { resume: 'removed' });
  assert.equal(fallback.session.model.id, 'beta');
  assert.match(fallback.modelFallbackMessage, /Could not restore model fixture\/removed\. Using fixture\/beta/);
  assert.ok(fallback.diagnostics.some(item => item.type === 'warning' && item.message === fallback.modelFallbackMessage));
});
