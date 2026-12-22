// Pass the package location explicitly: most fixtures give the child a fresh environment and cwd.
// Only this test entry can select the bundled SDK. The default path runs Shepherd's production CLI.
import * as path from "node:path";
import { fileURLToPath } from "node:url";

export function piCLI(pkg, sdkEntry = "dist/index.js") {
  return [fileURLToPath(import.meta.url), path.resolve(pkg), sdkEntry];
}

if (import.meta.main) {
  const [pkg, sdkEntry] = process.argv.splice(2, 2);
  if (!path.isAbsolute(pkg) || !process.env.PI_CODING_AGENT_DIR) throw Error("Specify a Pi package and isolated agent home");
  process.env.PI_PACKAGE_DIR = pkg;
  // Mirror the installed launcher's sibling helper even with a scrubbed child environment.
  if (process.platform === 'darwin') process.env.SHEPHERD_MCP_EXECUTABLE ??=
    fileURLToPath(new URL('../../../.build/debug/shepherd-kestrel-engine', import.meta.url));
  if (sdkEntry === "dist/index.js") {
    // Nested children reuse the parent entry rather than falling back to stock Pi's bundled CLI.
    process.argv[1] = fileURLToPath(new URL('../../../Extensions/shepherd-pi/cli.mjs', import.meta.url));
    await import("../../../Extensions/shepherd-pi/cli.mjs");
  } else if (sdkEntry === "stock-bundle") {
    // Isolate the bundle's virtual extension modules from the modular adapter.
    const { main } = await import(path.join(pkg, "dist/bundle/index.js"));
    await main(process.argv.slice(2));
  } else if (sdkEntry === "dist/bundle/index.js") {
    const { runCLI } = await import("../../../Extensions/shepherd-pi/main.mjs");
    process.exitCode = await runCLI(process.argv.slice(2), { sdkEntry });
  } else {
    throw Error(`Unknown Pi SDK entry: ${sdkEntry}`);
  }
}
