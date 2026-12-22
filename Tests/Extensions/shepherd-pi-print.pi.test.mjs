import "./hermetic-env.mjs";
import { scratchHome } from './hermetic-env.mjs';
import { piCLI } from './fixtures/pi-cli.mjs';
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, writeFileSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import test from 'node:test';

function fixture() {
  const cwd = mkdtempSync(join(scratchHome, 'print-'));
  const env = { HOME: cwd, PATH: process.env.PATH, PI_OFFLINE: '1', PI_CODING_AGENT_DIR: join(cwd, 'agent') };
  const args = [...piCLI(process.env.PI_PACKAGE_DIR), '--no-session', '--no-mcp', '-ne', '-e', join(cwd, 'capture.mjs')];
  // Observe real session prompts, handling them before any provider is called.
  writeFileSync(join(cwd, 'capture.mjs'), `
    import { appendFileSync } from 'node:fs';
    export default pi => pi.on('input', ({ text, images }) => {
      appendFileSync('inputs', JSON.stringify({ text, images: images ?? [] }) + '\\n');
      return { action: 'handled' };
    });
  `);
  function run(input, ...flags) {
    const result = spawnSync(process.execPath, [...args, ...flags], { cwd, env, input, encoding: 'utf8', timeout: 30000 });
    assert.ifError(result.error);
    return result;
  }
  const inputs = () => readFileSync(join(cwd, 'inputs'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
  return { cwd, env, args, run, inputs };
}

test('print accepts piped UTF-8 without positional messages', () => {
  const f = fixture();
  const result = f.run('  hello 🌎\nsecond line\n', '-p');
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(f.inputs(), [{ text: 'hello 🌎\nsecond line', images: [] }]);
});

test('JSON print combines stdin, @files and first message; later prompts stay separate', () => {
  const f = fixture();
  const png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=';
  writeFileSync(join(f.cwd, 'note.txt'), '\uFEFFa note');
  writeFileSync(join(f.cwd, 'dot.png'), Buffer.from(png, 'base64'));
  const result = f.run(' prefix\n', '--mode', 'json', '@note.txt', '@dot.png', 'first', 'next');
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(f.inputs(), [
    { text: `prefix<file name="${f.cwd}/note.txt">\na note\n</file>\n<file name="${f.cwd}/dot.png"></file>\nfirst`,
      images: [{ type: 'image', mimeType: 'image/png', data: png }] },
    { text: 'next', images: [] },
  ]);
});

test('a file alone creates a prompt, ignoring whitespace-only stdin', () => {
  const f = fixture();
  writeFileSync(join(f.cwd, 'note.txt'), 'a note');
  const result = f.run(' \n\t', '-p', '@note.txt');
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(f.inputs(), [{ text: `<file name="${f.cwd}/note.txt">\na note\n</file>\n`, images: [] }]);
});

test('missing @file fails rather than sending an incomplete prompt', () => {
  const result = fixture().run('', '-p', '@missing', 'first');
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /File not found: .*missing/);
});

test('RPC rejects @files without trying to open them', () => {
  const result = fixture().run('', '--mode', 'rpc', '@missing');
  assert.equal(result.status, 1, result.stderr);
  assert.match(result.stderr, /@file arguments are not supported in RPC mode/);
});

test('RPC reads commands while stdin stays open', { timeout: 30000 }, async t => {
  const { cwd, env, args } = fixture();
  const child = spawn(process.execPath, [...args, '--mode', 'rpc'], { cwd, env });
  t.after(() => child.kill());
  const lines = createInterface({ input: child.stdout });
  const exit = once(child, 'exit');
  child.stdin.write('{"id":"probe","type":"get_state"}\n');
  for await (const line of lines) {
    const event = JSON.parse(line);
    if (event.id !== 'probe') continue;
    assert.equal(event.success, true);
    child.stdin.end();
    assert.deepEqual(await exit, [0, null]);
    return;
  }
  assert.fail('RPC closed without answering get_state');
});
