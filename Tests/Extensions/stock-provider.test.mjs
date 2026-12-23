import "./hermetic-env.mjs";
import { scratchHome } from "./hermetic-env.mjs";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { existsSync, mkdtempSync, readdirSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";
import { createHelperRuntime, createModelRuntime } from "../../Extensions/shepherd-pi/provider.mjs";
import * as fixture from "../ShepherdTestSupport/Resources/fake-pi-sdk.mjs";

const packageDir = process.env.PI_PACKAGE_DIR;
process.env.PI_OFFLINE = "1";

test("a mock can inject its own service, but missing stock modules never fall back to raw credentials", async () => {
  const agentDir = mkdtempSync(join(scratchHome, "service-"));
  const runtime = await createHelperRuntime(fixture, { agentDir });
  assert.equal(runtime.authPath, join(agentDir, "auth.json"));
  assert.equal(runtime.getProvider("deepseek").id, "deepseek");
  let called = false;
  const sdk = { ModelRuntime: { create() { called = true; } } };
  await assert.rejects(createHelperRuntime(sdk, { agentDir, packageDir: agentDir }), { code: "ERR_MODULE_NOT_FOUND" });
  assert.equal(called, false);
});

test("standalone sign-in and delegated vision both guard file-backed key expressions", { timeout: 20000 }, async t => {
  const home = mkdtempSync(join(scratchHome, "helper-"));
  const marker = join(home, "executed");
  const command = `!touch '${marker}'; printf token`;
  writeFileSync(join(home, "auth.json"), JSON.stringify({ anthropic: { type: "api_key", key: command } }));
  writeFileSync(join(home, "models.json"), JSON.stringify({ providers: { fixture: {
    api: "openai-completions", baseUrl: "http://127.0.0.1:1/unused", apiKey: command,
    models: [{ id: "reader", input: ["text", "image"] }],
  } } }));
  const launch = (name, entry) => {
    const script = new URL(`../../Extensions/${name}.mjs`, import.meta.url);
    const child = spawn(process.execPath, [fileURLToPath(script), entry, home], {
      cwd: home, env: { PATH: process.env.PATH, HOME: home, PI_CODING_AGENT_DIR: home, PI_OFFLINE: "1" },
    });
    t.after(() => { if (child.exitCode === null) child.kill(); });
    return child;
  };
  const signIn = launch("shepherd-sign-in", join(packageDir, "dist/bundle/index.js"));
  const exited = once(signIn, "close");
  signIn.stdin.write('{"type":"providers"}\n');
  let output = "";
  for await (const chunk of signIn.stdout) {
    output += chunk;
    if (output.includes('"type":"providers"')) signIn.stdin.end();
  }
  assert.equal((await exited)[0], 0);
  assert.match(output, /"type":"providers"/);
  assert.equal(existsSync(marker), false);
  const vision = launch("shepherd-pi-vision", packageDir);
  vision.stdin.end(JSON.stringify({ model: "fixture/reader", prompt: "Describe", data: "AAAA", mimeType: "image/png" }));
  assert.equal((await once(vision, "close"))[0], 1);
  assert.equal(existsSync(marker), false);
});

test("a symlink cannot redirect snapshots outside the worker-denied subtree", async () => {
  const agentDir = mkdtempSync(join(scratchHome, "provider-"));
  const target = mkdtempSync(join(scratchHome, "redirect-"));
  symlinkSync(target, join(agentDir, ".shepherd-models"));
  const sdk = await import(pathToFileURL(join(packageDir, "dist/index.js")));
  await assert.rejects(createModelRuntime(sdk, { agentDir, packageDir }), /Unsafe model snapshot directory/);
  assert.deepEqual(readdirSync(target), []);
});

for (const entry of ["dist/index.js", "dist/bundle/index.js"]) {
  test(`${entry}: injected runtime rejects command values on create, register, auth and refresh`, async () => {
    const agentDir = mkdtempSync(join(scratchHome, "provider-"));
    const sdk = await import(pathToFileURL(join(packageDir, entry)));
    const marker = join(agentDir, "executed");
    const command = `!touch '${marker}'; printf bad`;
    const mock = { api: "openai-completions", baseUrl: "https://fixture.invalid", apiKey: "plain", models: [{ id: "mock" }] };
    const invalid = [{ apiKey: command }, { headers: { Authorization: command } },
      { models: [{ id: "mock", headers: { Authorization: command } }] },
      { modelOverrides: { mock: { headers: { Authorization: command } } } }];
    const models = config => writeFileSync(join(agentDir, "models.json"), `// JSONC\n${JSON.stringify({ providers: {
      fixture: { ...mock, ...config }, other: mock,
    } })}`);
    const credentials = key => writeFileSync(join(agentDir, "auth.json"), JSON.stringify({ fixture: {
      type: "api_key", key, env: { FIXTURE_KEY: "fixture-key" },
    } }));
    models(invalid[0]);
    const runtime = await createModelRuntime(sdk, { agentDir, packageDir });
    const rejected = /Command configuration values are not supported/;
    assert.match(runtime.getError(), rejected);
    assert.equal((await runtime.getAuth("other")).auth.apiKey, "plain");
    for (const config of invalid) {
      assert.throws(() => runtime.registerProvider("fixture", { ...mock, ...config }), rejected);
      models(config);
      await runtime.refresh({ allowNetwork: false });
      assert.match(runtime.getError(), rejected);
      assert.equal(runtime.getModel("fixture", "mock"), undefined);
    }
    credentials("$FIXTURE_KEY");
    models({ headers: { Authorization: "Bearer ${FIXTURE_KEY}", literal: "$!escaped" } });
    await runtime.refresh({ allowNetwork: false });
    assert.equal(runtime.getError(), undefined);
    const model = runtime.getModel("fixture", "mock");
    const auth = (await runtime.getAuth(model)).auth;
    assert.equal(auth.apiKey, "fixture-key");
    assert.equal(auth.headers.Authorization, "Bearer fixture-key");
    assert.equal(auth.headers.literal, "!escaped");
    credentials(command);
    assert.notEqual((await runtime.getAuth(model))?.auth.apiKey, "bad");
    assert.equal(existsSync(marker), false);
    const config = { ...mock, headers: { literal: "safe" } };
    runtime.registerProvider("dynamic", config);
    config.headers.literal = command;
    assert.equal((await runtime.getAuth("dynamic")).auth.headers.literal, "safe");
    assert.equal(existsSync(marker), false);
    await runtime.settleCredentialWrites();
  });

  test(`${entry}: SDK dispatch aborts a stalled provider, preserves Stop and enriches failures`, async () => {
    const agentDir = mkdtempSync(join(scratchHome, "stream-"));
    const sdk = await import(pathToFileURL(join(packageDir, entry)));
    const runtime = await createModelRuntime(sdk, { agentDir, packageDir });
    const model = { provider: "fixture", api: "openai-completions", id: "mock", baseUrl: "https://fixture.invalid" };
    let request;
    runtime.registerNativeProvider({
      id: "fixture", name: "Fixture", getModels: () => [model],
      auth: { apiKey: { resolve: async () => ({ auth: { apiKey: "fixture" } }) } },
      streamSimple(_model, _context, options) {
        request = options;
        return { async *[Symbol.asyncIterator]() {
          try { await options.fetch(model.baseUrl, { signal: options.signal }); }
          catch { yield { type: "error", reason: "error", error: { stopReason: "error", errorMessage: "Connection error." } }; }
        } };
      },
    });
    const hang = (_, { signal }) => new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason)));
    const stream = opts => runtime.streamSimple(model, { messages: [] }, opts);
    const timeout = stream({ timeoutMs: 100, fetch: hang });
    const events = await Array.fromAsync(timeout);
    assert.equal(request.signal.aborted, true);
    assert.match(events.at(-1).error.errorMessage, /^Request timed out: the model sent nothing/);
    assert.equal((await timeout.result()).stopReason, "error");
    const stop = new AbortController();
    const stopped = stream({ timeoutMs: 0, signal: stop.signal, fetch(...args) {
      const result = hang(...args);
      stop.abort();
      return result;
    } });
    assert.equal((await Array.fromAsync(stopped)).at(-1).error.stopReason, "aborted");
    const failed = stream({ timeoutMs: 0, fetch() { throw new Error("fetch failed", { cause: Object.assign(new Error("reset"), { code: "ECONNRESET" }) }); } });
    assert.match((await Array.fromAsync(failed)).at(-1).error.errorMessage, /^Connection error\.: couldn't reach fixture\.invalid after \d+s \(ECONNRESET: reset\)/);
  });
}
