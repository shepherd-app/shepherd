// Preloaded (`--import`) into a pi under test: records every file the process loads as code, through Node's
// loader (ESM and require) and through jiti, which reads an extension's modules itself. Writes the list as JSON to
// `MODULE_LOADS_OUT` after each new file. Only the pi itself records; the processes it starts inherit the preload
// and do nothing.
import fs from "node:fs";
import { registerHooks, syncBuiltinESMExports } from "node:module";
import { fileURLToPath } from "node:url";

const out = process.env.MODULE_LOADS_OUT;
if (out && /dist[\\/]bundle[\\/]cli\.js$/.test(process.argv[1] ?? "")) {
  const seen = new Set();
  const write = fs.writeFileSync;
  const note = (file) => {
    const text = String(file);
    const filePath = text.startsWith("file:") ? fileURLToPath(text) : text;
    if (!/\.[cm]?[jt]s$/.test(filePath) || seen.has(filePath)) return;
    seen.add(filePath);
    write(out, JSON.stringify([...seen]));
  };
  registerHooks({ load(url, context, next) { note(url); return next(url, context); } });
  const read = fs.readFileSync;
  fs.readFileSync = function (file, ...rest) {
    if (typeof file === "string" || file instanceof URL) note(file);
    return read.call(this, file, ...rest);
  };
  syncBuiltinESMExports();
}
