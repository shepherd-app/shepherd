// Stock Pi still supports command expressions. Shepherd must never hand it one.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as os from "node:os";
import * as path from "node:path";
import { pathToFileURL } from "node:url";
import { createModelRuntime, providerSDK } from "../../Extensions/shepherd-pi/provider.mjs";

const pkg = process.env.PI_PACKAGE_DIR;
const adapter = new URL("../../Extensions/shepherd-pi/provider.mjs", import.meta.url);

test("Shepherd's provider adapter has no command resolver or shell execution path", () => {
  const source = fs.readFileSync(adapter, "utf8");
  assert.doesNotMatch(source, /executeCommand|executeWithConfiguredShell|executeWithDefaultShell|commandResultCache|child_process/);
  assert.match(source, /Command configuration values are not supported/);
});

for (const entry of ["dist/index.js", "dist/bundle/index.js"]) {
  test(`${entry}: configuration values never execute commands, including cached and uncached auth and headers`, async t => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "shepherd-config-values-"));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const marker = path.join(dir, "executed");
    const command = `!touch '${marker}'; printf token`;
    const stock = await import(pathToFileURL(path.join(pkg, entry)));
    const service = await providerSDK(stock, pkg);
    const sdk = service.configValues;
    assert.equal(sdk.resolveConfigValue(command), undefined);
    assert.equal(sdk.resolveConfigValueUncached(command), undefined);
    assert.throws(() => sdk.resolveConfigValueOrThrow(command, "MCP env"), /Command configuration values are not supported/);
    assert.equal(sdk.resolveHeaders({ Authorization: command }), undefined);
    assert.throws(() => sdk.resolveHeadersOrThrow({ Authorization: command }, "MCP"), /Command configuration values are not supported/);
    sdk.clearConfigValueCache();
    assert.equal(fs.existsSync(marker), false);
    assert.equal(sdk.resolveConfigValue("Bearer ${TOKEN}", { TOKEN: "scratch-token" }), "Bearer scratch-token");
    assert.equal(sdk.resolveConfigValue("plain value"), "plain value");
    assert.deepEqual(sdk.resolveHeaders({ good: "$!literal", bad: command }), { good: "!literal" });

    // Verify the entry point's own dispatch through the injected service, not
    // merely the standalone resolver: no cached key or reload may run a command.
    const auth = path.join(dir, "auth.json");
    fs.writeFileSync(auth, JSON.stringify({ anthropic: { type: "api_key", key: command } }));
    const runtime = await createModelRuntime(service, { agentDir: dir });
    for (let i = 0; i < 2; i++) {
      assert.notEqual((await runtime.getAuth("anthropic"))?.auth.apiKey, "token");
      assert.equal(fs.existsSync(marker), false);
      await runtime.refresh({ allowNetwork: false });
    }
    fs.writeFileSync(auth, JSON.stringify({ anthropic: { type: "api_key", key: "$TOKEN", env: { TOKEN: "safe" } } }));
    assert.equal((await runtime.getAuth("anthropic")).auth.apiKey, "safe");
    assert.equal(fs.existsSync(marker), false);
  });
}
