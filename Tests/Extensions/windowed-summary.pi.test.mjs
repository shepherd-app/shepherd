import "./hermetic-env.mjs";
import { windowedCompact } from '../../Extensions/shepherd-pi/history.mjs';
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';
import path from 'node:path';

const sdk = await import(pathToFileURL(path.join(process.env.PI_PACKAGE_DIR, 'dist/index.js')));
const ai = await import(pathToFileURL(path.join(process.env.PI_PACKAGE_DIR, 'node_modules/@earendil-works/pi-ai/dist/index.js')));
const model = { contextWindow: 272000, maxTokens: 128000 };
const usage = { input: 10, output: 1, totalTokens: 11, cacheRead: 0, cacheWrite: 0,
  cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
function run(text, reply, split = false) {
  const messages = [{ role: 'user', content: text, timestamp: 1 }];
  return windowedCompact(sdk, ai, { firstKeptEntryId: 'recent', tokensBefore: 987000, previousSummary: 'old decisions',
    messagesToSummarize: split ? [] : messages, turnPrefixMessages: split ? messages : [],
    isSplitTurn: split, fileOps: { read: new Set(), written: new Set(), edited: new Set() } },
    model, 'fake', undefined, 'keep the plan', undefined, undefined,
    (_, context) => ({ result: async () => ({ stopReason: 'stop', usage, ...reply(context.messages.find(message => message.role === 'user').content[0].text) }) }));
}
const summary = text => ({ content: [{ type: 'text', text }] });
for (const split of [false, true]) {
  test(`smaller window rolls forward all ${split ? 'turn prefix' : 'history'} chunks`, async () => {
    const text = 'abc🙂'.repeat(500000);
    let calls = 0, seen = '';
    const result = await run(text, prompt => {
      assert.ok(Buffer.byteLength(prompt) < 2 * model.contextWindow);
      assert.ok(prompt.includes('keep the plan'));
      if (calls) assert.ok(prompt.includes(`progress-${calls}`));
      else if (!split) assert.ok(prompt.includes('old decisions'));
      const part = split ? prompt.split('# Conversation\n')[1].split('\n\n# Instructions')[0]
        : prompt.split('<conversation>\n')[1].split('\n</conversation>')[0];
      assert.ok(part.isWellFormed());
      seen += part;
      return summary(`progress-${++calls}`);
    }, split);
    assert.ok(calls > 1);
    assert.ok(seen.includes(text));
    assert.ok(result.summary.includes(`progress-${calls}`));
    assert.equal(result.firstKeptEntryId, 'recent');
    assert.equal(result.usage.totalTokens, 11 * calls);
  });
}

test('a failed chunk cannot become a partial checkpoint', async () => {
  let calls = 0;
  await assert.rejects(run('a'.repeat(900000), () => ++calls === 1 ? summary('partial') :
    { ...summary('truncated'), stopReason: 'length' }), /incomplete/);
  assert.equal(calls, 2);
});

test('provider overflow retries a smaller slice without skipping input', async () => {
  let calls = 0, seen = '';
  const text = '1234567890'.repeat(10000);
  await run(text, prompt => {
    if (!calls++) return { ...summary(''), stopReason: 'error', errorMessage: 'maximum context length exceeded' };
    seen += prompt.split('<conversation>\n')[1].split('\n</conversation>')[0];
    return summary('progress');
  });
  assert.ok(calls >= 3);
  assert.ok(seen.includes(text));
});

test('short conversations still need one request', async () => {
  let calls = 0;
  await run('hello', () => summary(`done-${++calls}`));
  assert.equal(calls, 1);
});
