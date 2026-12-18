// Host-side companion for one Orchestrator turn. Descriptor 3 is a private socketpair,
// not the RPC transcript. The worker can request only the fixed model's request auth.
// Nothing from the worker selects a provider, file, URL, extension or refresh callback.
import { Socket } from "node:net";
import { pathToFileURL } from "node:url";

const [sdkPath, home, selection] = process.argv.slice(2);
const peer = new Socket({ fd: 3, readable: true, writable: true });
peer.on("error", () => peer.destroy());

let runtime;
try {
  const sdk = await import(pathToFileURL(sdkPath).href);
  // Like Settings' sign-in bridge: use only enabled home extensions. No project,
  // session handlers, prompts or tools, and no model network refresh.
  const settingsManager = sdk.SettingsManager.create(home, home, { projectTrusted: false });
  const loader = new sdk.DefaultResourceLoader({
    cwd: home, agentDir: home, settingsManager, noSkills: true, noThemes: true,
    noPromptTemplates: true, noContextFiles: true,
  });
  await loader.reload();
  const loaded = loader.getExtensions();
  const slash = selection.indexOf("/");
  const provider = selection.slice(0, slash);
  const id = selection.slice(slash + 1);
  runtime = await sdk.ModelRuntime.create({ refreshOnCreate: false });
  const paths = new Set();
  for (const entry of loaded.runtime.pendingProviderRegistrations) {
    if (entry.name !== provider) continue;
    runtime.registerProvider(provider, entry.config);
    paths.add(entry.extensionPath);
  }
  for (const entry of loaded.runtime.pendingNativeProviderRegistrations) {
    if (entry.provider.id !== provider) continue;
    runtime.registerNativeProvider(entry.provider);
    paths.add(entry.extensionPath);
  }
  await runtime.refresh({ allowNetwork: false });
  const model = runtime.getModel(provider, id);
  if (!model || !runtime.hasConfiguredAuth(provider)) throw new Error();
  peer.write(JSON.stringify({ provider, id, paths: [...paths], oauth: runtime.isUsingOAuth(provider) }) + "\n");
  // Resolve each request, not only at launch: a long-running turn can cross expiry.
  // Pi rechecks under the same file lock ordinary threads take and persists rotation
  // before releasing it. Don't abort a refresh if a stop closes the other end.
  for await (const chunk of peer) {
    if (chunk.length !== 1 || chunk[0] !== 1) break;
    try {
      const result = await runtime.getAuth(model);
      if (!result) throw new Error();
      const { apiKey, headers, baseUrl } = result.auth;
      peer.write(JSON.stringify({ auth: { apiKey, headers, baseUrl }, source: result.source }) + "\n");
    } catch {
      // Provider errors may contain HTTP bodies or credentials. Never relay them.
      peer.write("{}\n");
    }
  }
} catch {
  if (!peer.destroyed) peer.write("{}\n");
} finally {
  await runtime?.settleCredentialWrites();
  peer.end();
}
