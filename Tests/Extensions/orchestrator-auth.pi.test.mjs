// A real SDK talking to a simulated worker over the inherited descriptor. No account or external requests.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const broker = fileURLToPath(new URL("../../Extensions/shepherd-orchestrator-auth.mjs", import.meta.url));
const pkg = process.env.PI_PACKAGE_DIR;
if (!pkg) throw Error("Set PI_PACKAGE_DIR to the verified patched engine");

for (const sdk of ["dist/index.js", "dist/bundle/index.js"]) {
  test(sdk + ": stopping during a single-use refresh cannot lose the new credential", { timeout: 25000 }, async t => {
    const home = fs.mkdtempSync(path.join(os.tmpdir(), "orch-auth-"));
    t.after(() => fs.rmSync(home, { recursive: true, force: true }));
    const env = { PATH: process.env.PATH, HOME: home, PI_CODING_AGENT_DIR: home, PI_PACKAGE_DIR: pkg,
      PI_OFFLINE: "1", PI_SKIP_VERSION_CHECK: "1", PI_TELEMETRY: "0" };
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
    const child = spawn(process.execPath, [broker, path.join(pkg, sdk), home, "fixture/mock"], {
      cwd: home, env, stdio: ["ignore", "pipe", "pipe", "pipe"],
    });
    t.after(() => { if (child.exitCode === null) child.kill(); });
    const exited = once(child, "exit");
    const channel = child.stdio[3];
    const metadata = JSON.parse((await Promise.race([once(channel, "data"), exited.then(() => { throw Error("No metadata"); })]))[0]);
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
