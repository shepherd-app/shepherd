// Rebuilds pi's `dist/bundle` from the staged, patched modular `dist/` (pi_engine.py stage runs it
// on the engine's own node). It is pi 1.10.0's scripts/build-coding-agent-bundle.mjs
// (https://github.com/earendil-works/pi/blob/v1.10.0/scripts/build-coding-agent-bundle.mjs, MIT),
// with the monorepo's paths moved to the installed package layout: `packages/ai/dist` is
// `node_modules/@earendil-works/pi-ai/dist`. pi builds its published bundle the same way, from the
// tsc output, so Shepherd's patches to the modular files reach the bundle without a second copy.
//
// The one addition: it prints every package file each output was built from, as JSON on stdout.
// pi_engine.py checks the patched files against it, so a patch that misses the bundle fails the
// stage. Upstream's own checks (external imports, lazy OAuth entries, the codemode worker's
// imports) all still run. Under `PI_BUNDLED_NODE` pi's extension loader hands an extension the
// bundle's own modules (virtual-modules.js), so pi and its extensions share one core.
//
// usage: node pi-engine-bundle.mjs <esbuild-wasm package dir> <pi package dir>

import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { isBuiltin } from "node:module";
import { dirname, join, relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const [esbuildDir, packageDir] = process.argv.slice(2);
if (!esbuildDir || !packageDir) throw new Error("usage: pi-engine-bundle.mjs <esbuild-wasm dir> <pi package dir>");
const { build } = (await import(pathToFileURL(join(esbuildDir, "lib", "main.js")).href)).default;

const repoRoot = resolve(packageDir);
const codingAgentDistDir = join(repoRoot, "dist");
const aiDistDir = join(repoRoot, "node_modules", "@earendil-works", "pi-ai", "dist");
const bundleDir = join(codingAgentDistDir, "bundle");
const banner = {
	js: 'import { createRequire as __piCreateRequire } from "node:module"; const require = __piCreateRequire(import.meta.url);',
};
const allowedExternalPackages = new Set([
	"@silvia-odwyer/photon-node",
	"jiti",
	// Optional native accelerators. Their callers fall back to JavaScript when absent.
	"bufferutil",
	"utf-8-validate",
	// Optional native proxy authentication. Its caller reports an install hint when absent.
	"kerberos",
	// Optional debug output coloring.
	"supports-color",
]);

const lazyJitiPlugin = {
	name: "lazy-jiti-transform",
	setup(build) {
		build.onResolve({ filter: /^jiti\/static$/ }, () => ({
			namespace: "lazy-jiti",
			path: "jiti/static",
		}));
		build.onLoad({ filter: /.*/, namespace: "lazy-jiti" }, () => ({
			contents: `
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
let createJitiImpl;

export function createJiti(...args) {
	createJitiImpl ??= require("jiti").createJiti;
	return createJitiImpl(...args);
}
`,
			loader: "js",
		}));
	},
};

const httpsProxyAgentNamedExportPlugin = {
	name: "https-proxy-agent-named-export",
	setup(build) {
		build.onResolve({ filter: /^https-proxy-agent$/ }, (args) => {
			if (args.kind !== "dynamic-import") return undefined;
			return {
				namespace: "https-proxy-agent-named-export",
				path: args.path,
				// The importer's own copy (pi-ai pins 9.1.0), wherever npm put it: nested under pi-ai, or hoisted.
				pluginData: { resolveDir: args.resolveDir },
			};
		});
		build.onLoad(
			{
				filter: /^https-proxy-agent$/,
				namespace: "https-proxy-agent-named-export",
			},
			(args) => ({
				contents: 'export { HttpsProxyAgent } from "https-proxy-agent";',
				loader: "js",
				resolveDir: args.pluginData.resolveDir,
			}),
		);
	},
};

function commonBuildOptions() {
	return {
		absWorkingDir: repoRoot,
		banner,
		bundle: true,
		define: { PI_BUNDLED_NODE: "true" },
		external: ["@silvia-odwyer/photon-node"],
		format: "esm",
		legalComments: "none",
		logLevel: "warning",
		metafile: true,
		minifySyntax: true,
		minifyWhitespace: true,
		platform: "node",
		plugins: [lazyJitiPlugin, httpsProxyAgentNamedExportPlugin],
		sourcemap: false,
		target: "node22.19",
		tsconfigRaw: { compilerOptions: {} },
	};
}

function validateExternalImports(metafiles) {
	const unexpected = new Set();
	for (const metafile of metafiles) {
		for (const input of Object.values(metafile.inputs)) {
			for (const imported of input.imports) {
				if (!imported.external || isBuiltin(imported.path) || allowedExternalPackages.has(imported.path)) {
					continue;
				}
				unexpected.add(imported.path);
			}
		}
	}
	if (unexpected.size > 0) {
		throw new Error(`Bundle left unexpected external imports: ${Array.from(unexpected).sort().join(", ")}`);
	}
}

function findContainingOutput(metafile, inputSuffix) {
	for (const [outputPath, output] of Object.entries(metafile.outputs)) {
		if (Object.keys(output.inputs).some((inputPath) => inputPath.endsWith(inputSuffix))) {
			return resolve(repoRoot, outputPath);
		}
	}
	throw new Error(`Could not locate bundled output containing ${inputSuffix}`);
}

for (const entry of [
	join(codingAgentDistDir, "cli.js"),
	join(codingAgentDistDir, "index.js"),
	join(codingAgentDistDir, "rpc-entry.js"),
	join(codingAgentDistDir, "utils", "image-resize-worker.js"),
	join(codingAgentDistDir, "extensions", "codemode", "worker.js"),
	join(aiDistDir, "api", "bedrock-converse-stream.js"),
	join(aiDistDir, "auth", "oauth", "anthropic.js"),
]) {
	if (!existsSync(entry)) throw new Error(`Bundle input is missing: ${relative(repoRoot, entry)}`);
}

rmSync(bundleDir, { force: true, recursive: true });
mkdirSync(bundleDir, { recursive: true });

const mainResult = await build({
	...commonBuildOptions(),
	entryNames: "[name]",
	entryPoints: {
		"cli-runtime": join(codingAgentDistDir, "cli.js"),
		index: join(codingAgentDistDir, "index.js"),
		"rpc-entry": join(codingAgentDistDir, "rpc-entry.js"),
	},
	outdir: bundleDir,
	chunkNames: "chunks/[name]-[hash]",
	splitting: true,
});

const piAI = "node_modules/@earendil-works/pi-ai/dist";
const bedrockLoaderOutput = findContainingOutput(mainResult.metafile, `${piAI}/api/bedrock-converse-stream.lazy.js`);
const oauthLoaderOutput = findContainingOutput(mainResult.metafile, `${piAI}/auth/oauth/load.js`);
const imageResizeOutput = findContainingOutput(mainResult.metafile, "dist/utils/image-resize.js");
const configOutput = findContainingOutput(mainResult.metafile, "dist/config.js");
if (dirname(bedrockLoaderOutput) !== dirname(oauthLoaderOutput)) {
	throw new Error("Bedrock and OAuth lazy loaders were emitted into different directories");
}

const lazyEntryPoints = {
	anthropic: join(aiDistDir, "auth", "oauth", "anthropic.js"),
	"bedrock-converse-stream": join(aiDistDir, "api", "bedrock-converse-stream.js"),
	"github-copilot": join(aiDistDir, "auth", "oauth", "github-copilot.js"),
	"google-ai-ultra": join(aiDistDir, "auth", "oauth", "google-ai-ultra.js"),
	"image-resize-worker": join(codingAgentDistDir, "utils", "image-resize-worker.js"),
	"kimi-coding": join(aiDistDir, "auth", "oauth", "kimi-coding.js"),
	meta: join(aiDistDir, "auth", "oauth", "meta.js"),
	"openai-chatgpt": join(aiDistDir, "auth", "oauth", "openai-chatgpt.js"),
	"openai-codex": join(aiDistDir, "auth", "oauth", "openai-codex.js"),
	openrouter: join(aiDistDir, "auth", "oauth", "openrouter.js"),
	radius: join(aiDistDir, "auth", "oauth", "radius.js"),
	xai: join(aiDistDir, "auth", "oauth", "xai.js"),
};

// Every OAuth flow loaded through importOAuthModule() must have a lazy entry. The compiled
// load.js keeps the source's `.ts` specifiers.
const oauthLoadSource = readFileSync(join(aiDistDir, "auth", "oauth", "load.js"), "utf8");
let oauthFlows = 0;
for (const match of oauthLoadSource.matchAll(/importOAuthModule\("\.\/([^"]+)\.ts"\)/g)) {
	oauthFlows++;
	if (!(match[1] in lazyEntryPoints)) {
		throw new Error(`OAuth flow "${match[1]}" is lazily imported but has no lazy bundle entry`);
	}
}
if (oauthFlows === 0) throw new Error("load.js names no OAuth flow; its import pattern changed");

const lazyResult = await build({
	...commonBuildOptions(),
	entryNames: "[name]",
	entryPoints: lazyEntryPoints,
	outdir: dirname(bedrockLoaderOutput),
	splitting: false,
});

const codemodeWorkerResult = await build({
	...commonBuildOptions(),
	banner: undefined,
	entryNames: "[name]",
	entryPoints: { "codemode-worker": join(codingAgentDistDir, "extensions", "codemode", "worker.js") },
	outdir: dirname(bedrockLoaderOutput),
	splitting: false,
});
for (const [outputPath, output] of Object.entries(codemodeWorkerResult.metafile.outputs)) {
	const invalid = output.imports.filter((imported) => imported.kind !== "import-statement" || !isBuiltin(imported.path));
	if (invalid.length > 0) {
		throw new Error(`Codemode worker must only import Node builtins: ${invalid.map((imported) => imported.path).join(", ")}`);
	}
	if (readFileSync(resolve(repoRoot, outputPath), "utf8").includes("import.meta")) {
		throw new Error("Codemode worker must not use import.meta");
	}
}

const imageResizeWorkerOutput = resolve(dirname(bedrockLoaderOutput), "image-resize-worker.js");
if (dirname(imageResizeOutput) !== dirname(imageResizeWorkerOutput)) {
	throw new Error("Image resize implementation and worker were emitted into different directories");
}
if (dirname(configOutput) !== dirname(bedrockLoaderOutput)) {
	throw new Error("config.ts and the codemode worker were emitted into different directories");
}

const metafiles = [mainResult.metafile, lazyResult.metafile, codemodeWorkerResult.metafile];
validateExternalImports(metafiles);
const cliLauncher = `#!/usr/bin/env node
import { createRequire, enableCompileCache } from "node:module";

enableCompileCache();
createRequire(import.meta.url)("./cli-runtime.js");
`;
writeFileSync(join(bundleDir, "cli.js"), cliLauncher);
chmodSync(join(bundleDir, "cli.js"), 0o755);
chmodSync(join(bundleDir, "rpc-entry.js"), 0o755);

// What each output was built from, package-relative, for the stage's patch check.
const inputs = {};
for (const metafile of metafiles) {
	for (const [outputPath, output] of Object.entries(metafile.outputs)) {
		inputs[relative(repoRoot, resolve(repoRoot, outputPath))] = Object.entries(output.inputs)
			.filter(([, info]) => info.bytesInOutput > 0)
			.map(([inputPath]) => inputPath)
			.sort();
	}
}
process.stdout.write(JSON.stringify(inputs));
