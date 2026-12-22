// Real SDKs on both ends of the inherited descriptor. No account or external requests.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const broker = fileURLToPath(new URL("../../Extensions/shepherd-orchestrator-auth.mjs", import.meta.url));
const provider = new URL("../../Extensions/shepherd-pi/provider.mjs", import.meta.url);
const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to the verified stock engine");

function fixture(t) {
  const home = fs.mkdtempSync(path.join(os.tmpdir(), "orch-auth-"));
  t.after(() => fs.rmSync(home, { recursive: true, force: true }));
  return home;
}

function environment(home) {
  return { PATH: process.env.PATH, HOME: home, PI_CODING_AGENT_DIR: home, PI_PACKAGE_DIR: pkg,
    PI_OFFLINE: "1", PI_SKIP_VERSION_CHECK: "1", PI_TELEMETRY: "0" };
}

async function start(t, sdk, home, selection, extraEnv = {}) {
  const child = spawn(process.execPath, [broker, path.join(pkg, sdk), home, selection], {
    cwd: home, env: { ...environment(home), ...extraEnv }, stdio: ["ignore", "pipe", "pipe", "pipe"],
  });
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const exited = once(child, "exit");
  const channel = child.stdio[3];
  const line = await new Promise((resolve, reject) => {
    let buffer = "";
    const collect = chunk => {
      buffer += chunk;
      if (!buffer.endsWith("\n")) return;
      channel.off("data", collect);
      resolve(buffer);
    };
    channel.on("data", collect);
    channel.once("end", () => reject(Error("No metadata")));
    channel.once("error", reject);
  });
  assert.doesNotMatch(line, /secret-|unrelated-|"headers"|"env"|"apiKey"/);
  return { child, exited, channel, metadata: JSON.parse(line) };
}

// Give the worker a separate, empty home. Relay the private channel so a
// rejected registration/model can be proven not to request credentials.
async function worker(t, sdk, host, check, extraEnv = {}) {
  const home = fixture(t);
  const code = `
    import assert from "node:assert/strict";
    import * as sdk from ${JSON.stringify(pathToFileURL(path.join(pkg, sdk)).href)};
    import { createModelRuntime } from ${JSON.stringify(provider.href)};
    const load = async () => (await sdk.createAgentSessionServices({
      cwd: process.cwd(), agentDir: process.cwd(), resourceLoaderOptions: { noExtensions: true },
      modelRuntime: await createModelRuntime(sdk),
    })).modelRuntime;
    await (${check})(load, assert);
    process.exit(0);`;
  const child = spawn(process.execPath, ["--input-type=module", "-e", code], {
    cwd: home, env: { ...environment(home), SHEPHERD_ORCHESTRATOR_AUTH: "1", ...extraEnv },
    stdio: ["ignore", "pipe", "pipe", "pipe"],
  });
  t.after(() => { if (child.exitCode === null) child.kill(); });
  const channel = child.stdio[3];
  const closed = once(child, "close");
  let stderr = "", requests = 0;
  child.stderr.on("data", chunk => { stderr += chunk; });
  channel.write(JSON.stringify(host.metadata) + "\n");
  channel.on("data", chunk => { requests += chunk.length; });
  channel.pipe(host.channel, { end: false });
  host.channel.pipe(channel);
  const [status] = await closed;
  host.channel.unpipe(channel);
  assert.equal(status, 0, stderr);
  assert.equal(child.stdout.readableLength, 0);
  assert.deepEqual(fs.readdirSync(home).filter(file => /^(auth|models|models-store)\.json/.test(file)), []);
  return requests;
}

const override = `
  export default pi => {
    const model = {provider:"anthropic", id:"claude-haiku-4-5", name:"Synthetic", api:"anthropic-messages",
      baseUrl:process.env.FIXTURE_URL ?? "https://fixture.invalid", input:["text"], reasoning:false,
      contextWindow:4096, maxTokens:1024, cost:{input:0, output:0, cacheRead:0, cacheWrite:0}};
    if (process.env.LEGACY) return pi.registerProvider("anthropic", { models:[model] });
    pi.registerProvider({
      id:"anthropic", name:"Synthetic", getModels:() => [model],
      auth:{apiKey:{resolve:async () => ({auth:{apiKey:"secret-native"}})}},
      refreshModels:async () => { if (process.env.BAD_REFRESH) throw Error("secret-refresh"); },
      stream() { throw Error(); }, streamSimple() { throw Error(); }
    });
    if (process.env.BAD_LOAD) throw Error("secret-loader");
  };`;

function withOverride(t) {
  const home = fixture(t);
  fs.mkdirSync(path.join(home, "extensions"));
  fs.writeFileSync(path.join(home, "extensions", "provider.ts"), override);
  fs.writeFileSync(path.join(home, "auth.json"), JSON.stringify({ anthropic: { type: "api_key", key: "secret-builtin" } }));
  return home;
}

for (const sdk of ["dist/index.js", "dist/bundle/index.js"]) {
  test(sdk + ": throwing override and failed offline refresh cannot fall back to Anthropic", { timeout: 25000 }, async t => {
    for (const flag of ["BAD_LOAD", "BAD_REFRESH"]) {
      const host = await start(t, sdk, withOverride(t), "anthropic/claude-haiku-4-5", { [flag]: "1" });
      assert.deepEqual(host.metadata, {});
      await host.exited;
      assert.equal(host.child.stdout.readableLength + host.child.stderr.readableLength, 0);
    }
  });

  test(sdk + ": worker requires the same registration, endpoint and model", { timeout: 35000 }, async t => {
    const host = await start(t, sdk, withOverride(t), "anthropic/claude-haiku-4-5");
    assert.equal(host.metadata.model.baseUrl, "https://fixture.invalid");
    for (const env of [{ LEGACY: "1" }, { FIXTURE_URL: "https://other.invalid" }, { BAD_LOAD: "1" }]) {
      assert.equal(await worker(t, sdk, host, async (load, assert) => {
        await assert.rejects(load, /Model unavailable/);
      }, env), 0);
    }
    assert.equal(await worker(t, sdk, host, async (load, assert) => {
      const runtime = await load();
      const [model] = runtime.getAvailableSnapshot();
      for (const target of ["other", { ...model, id: "other" }, { ...model, provider: "other" },
        { ...model, api: "openai-completions" }, { ...model, baseUrl: "https://other.invalid" }]) {
        await assert.rejects(runtime.getAuth(target), /selected model changed/);
      }
      assert.equal((await runtime.getAuth(model)).auth.apiKey, "secret-native");
    }), 1);
  });

  test(sdk + ": worker uses only request-scoped Cloudflare env and host availability", { timeout: 25000 }, async t => {
    const home = fixture(t);
    fs.writeFileSync(path.join(home, "auth.json"), JSON.stringify({
      "cloudflare-workers-ai": { type: "api_key", key: "secret-key", env: { CLOUDFLARE_ACCOUNT_ID: "secret-account" } },
      other: { type: "api_key", key: "unrelated-key" },
    }));
    const host = await start(t, sdk, home, "cloudflare-workers-ai/@cf/openai/gpt-oss-20b", { OTHER_API_KEY: "unrelated-env" });
    assert.equal(await worker(t, sdk, host, async (load, assert) => {
      const runtime = await load();
      const [model] = runtime.getAvailableSnapshot();
      assert.equal(model.id, "@cf/openai/gpt-oss-20b");
      assert.ok(runtime.hasConfiguredAuth(model.provider));
      assert.deepEqual(await runtime.getAvailable(), [model]);
      assert.deepEqual(await runtime.listCredentials(), []);
      const { options } = await runtime.prepareRequest(model);
      assert.equal(options.apiKey, "secret-key");
      assert.deepEqual(options.env, { CLOUDFLARE_ACCOUNT_ID: "secret-account" });
      assert.equal(process.env.CLOUDFLARE_ACCOUNT_ID, undefined);
    }), 1);
  });

  test(sdk + ": Azure can resolve its empty catalog URL from request env", { timeout: 25000 }, async t => {
    const home = fixture(t);
    fs.writeFileSync(path.join(home, "auth.json"), JSON.stringify({
      azure: { type: "api_key", key: "secret-key", env: { AZURE_OPENAI_BASE_URL: "https://secret-resource.invalid" } },
    }));
    const host = await start(t, sdk, home, "azure/gpt-4.1");
    assert.equal(await worker(t, sdk, host, async (load, assert) => {
      const runtime = await load();
      const [model] = runtime.getAvailableSnapshot();
      assert.equal(model.baseUrl, "");
      const { options } = await runtime.prepareRequest(model);
      assert.deepEqual(options.env, { AZURE_OPENAI_BASE_URL: "https://secret-resource.invalid" });
    }), 1);
  });

  test(sdk + ": models.json provider needs no worker stores", { timeout: 25000 }, async t => {
    const home = fixture(t);
    fs.writeFileSync(path.join(home, "models.json"), JSON.stringify({ providers: {
      fixture: { api: "openai-completions", baseUrl: "https://fixture.invalid", apiKey: "$FIXTURE_KEY",
        models: [{ id: "mock", headers: { "x-model": "secret-header" } }, { id: "unrelated-model" }] },
    } }));
    const host = await start(t, sdk, home, "fixture/mock", { FIXTURE_KEY: "secret-key" });
    assert.equal(await worker(t, sdk, host, async (load, assert) => {
      const runtime = await load();
      const model = runtime.getModel("fixture", "mock");
      assert.equal(model.baseUrl, "https://fixture.invalid");
      assert.deepEqual(runtime.getModels(), [model]);
      const { options } = await runtime.prepareRequest(model);
      assert.equal(options.apiKey, "secret-key");
      assert.equal(options.headers["x-model"], "secret-header");
    }), 1);
  });

  test(sdk + ": cached catalog overrides survive worker refresh without leaking headers", { timeout: 25000 }, async t => {
    const home = fixture(t);
    const model = { provider: "anthropic", id: "claude-haiku-4-5", name: "Cached", api: "anthropic-messages",
      baseUrl: "https://cache.invalid", input: ["text"], reasoning: false, contextWindow: 8192, maxTokens: 1024,
      cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 }, headers: { "x-catalog": "secret-header" },
      internal: "secret-opaque" };
    fs.writeFileSync(path.join(home, "models-store.json"), JSON.stringify({ anthropic: {
      models: [model], checkedAt: 1, lastModified: Number.MAX_SAFE_INTEGER,
    } }));
    const host = await start(t, sdk, home, "anthropic/claude-haiku-4-5", { ANTHROPIC_API_KEY: "secret-key" });
    assert.equal(await worker(t, sdk, host, async (load, assert) => {
      const runtime = await load();
      const [model] = runtime.getAvailableSnapshot();
      assert.equal(model.baseUrl, "https://cache.invalid");
      assert.equal(model.contextWindow, 8192);
      assert.equal(model.headers, undefined);
      assert.equal((await runtime.getAuth(model)).auth.headers["x-catalog"], "secret-header");
    }), 1);
  });

  test(sdk + ": stopping during a single-use refresh cannot lose the new credential", { timeout: 25000 }, async t => {
    const home = fixture(t);
    const auth = path.join(home, "auth.json");
    fs.writeFileSync(auth, JSON.stringify({ fixture: { type: "oauth", access: "old", expires: 1, refresh: "once" } }));
    const endpoint = path.join(home, "refresh.sock");
    const { createServer } = await import("node:net");
    const server = createServer();
    server.listen(endpoint);
    t.after(() => server.close());
    await once(server, "listening");
    fs.mkdirSync(path.join(home, "extensions"));
    fs.writeFileSync(path.join(home, "extensions", "provider.ts"), `
      import net from "node:net";
      export default pi => pi.registerProvider({
        id: "fixture", name: "Synthetic", auth: { oauth: {
          name: "Fixture", login() { throw Error(); },
          async refresh(credential) {
            if (credential.refresh !== "once") throw Error();
            await new Promise((resolve, reject) => net.connect(${JSON.stringify(endpoint)}).once("data", resolve).once("error", reject));
            return {type:"oauth", access:"fresh", refresh:"rotated", expires:Date.now()+3600000};
          },
          async toAuth(c) { return { apiKey:c.access }; }
        } },
        getModels: () => [{provider:"fixture", id:"mock", name:"Mock", api:"openai-completions",
          baseUrl:"http://127.0.0.1:1/unused", input:["text"], reasoning:false, contextWindow:4096, maxTokens:1024,
          cost:{input:0, output:0, cacheRead:0, cacheWrite:0}}],
        stream() { throw Error(); }, streamSimple() { throw Error(); }
      });`);
    // Descriptor 3 is the full-duplex host socket, not a command stream.
    const { child, channel, metadata, exited } = await start(t, sdk, home, "fixture/mock");
    assert.equal(metadata.provider, "fixture");
    assert.equal(metadata.id, "mock");
    assert.doesNotMatch(JSON.stringify(metadata), /"once"|"old"/);
    const refresh = once(server, "connection");
    channel.write(Buffer.of(1));
    const [request] = await refresh;
    channel.destroy();
    request.end("ok");
    await exited;
    assert.equal(JSON.parse(fs.readFileSync(auth)).fixture.refresh, "rotated");
    assert.equal(child.stdout.readableLength + child.stderr.readableLength, 0);
  });
}
