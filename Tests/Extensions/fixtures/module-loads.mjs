// Observe the scripts V8 compiles (including jiti's transpiled extensions), without modifying
// resolution, source or filesystem APIs. Ignore child processes that inherited NODE_OPTIONS.
import fs from "node:fs";
import { Session } from "node:inspector";
import path from "node:path";
import { fileURLToPath } from "node:url";

const out = process.env.MODULE_LOADS_OUT;
if (out && process.argv[1] === fileURLToPath(new URL("./pi-cli.mjs", import.meta.url))) {
  const seen = new Set();
  const session = new Session();
  session.connect();
  session.on("Debugger.scriptParsed", ({ params: { url } }) => {
    const file = url.startsWith("file:") ? fileURLToPath(url) : url;
    if (!path.isAbsolute(file) || !/\.[cm]?[jt]s$/.test(file) || seen.has(file)) return;
    seen.add(file);
    fs.appendFileSync(out, JSON.stringify(file) + "\n");
  });
  session.post("Debugger.enable");
}
