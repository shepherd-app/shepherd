// Host-side companion for one Orchestrator turn. Descriptor 3 is a private socketpair,
// not the RPC transcript. The worker can request only the fixed model's request auth.
// Nothing from the worker selects a provider, file, URL, extension or refresh callback.
import { Socket } from "node:net";
import { pathToFileURL } from "node:url";

const [sdkPath, home, selection] = process.argv.slice(2);
const peer = new Socket({ fd: 3, readable: true, writable: true });
peer.on("error", () => peer.destroy());

// A catalog entry can carry headers and arbitrary extension data. Only send
// the selected chat model's rendering, sizing and transport fields at startup.
function snapshot(model) {
  const fields = ["provider", "id", "name", "api", "baseUrl", "type", "reasoning", "thinkingLevelMap",
    "input", "inputLimits", "cost", "promptCache", "contextWindow", "maxTokens", "samplingParams",
    "samplingParamsByThinkingLevel", "compat"];
  return Object.fromEntries(fields.map(key => [key, model[key]]));
}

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
  // Pi discards a throwing extension's registrations. We can't determine which
  // provider it meant to override, so never try the built-in after a load error.
  if (loaded.errors.length) throw new Error();
  const slash = selection.indexOf("/");
  if (slash < 1 || slash === selection.length - 1) throw new Error();
  const provider = selection.slice(0, slash);
  const id = selection.slice(slash + 1);
  runtime = await sdk.ModelRuntime.create({ refreshOnCreate: false });
  // Compare the actual registrations, before any host-only overlays. The same
  // path can register a different kind of provider or endpoint in the sandbox.
  const registrations = [];
  // Each registration otherwise starts an unawaited refresh of *all* providers.
  // Batch them so the one checked, selected-provider refresh owns the snapshot.
  runtime.refresh = async () => {};
  for (const { name, config, extensionPath } of loaded.runtime.pendingProviderRegistrations) {
    if (name !== provider) continue;
    const entry = config.models?.find(m => m.id === id && (!m.type || m.type === "chat"));
    registrations.push([extensionPath, "legacy", config.name, config.api, config.baseUrl,
      !!config.streamSimple, !!entry, entry?.api, entry?.baseUrl]);
    runtime.registerProvider(provider, config);
  }
  for (const { provider: native, extensionPath } of loaded.runtime.pendingNativeProviderRegistrations) {
    if (native.id !== provider) continue;
    const entry = native.getModels().find(m => m.id === id);
    registrations.push([extensionPath, "native", native.name, native.baseUrl, entry?.provider, entry?.api, entry?.baseUrl]);
    runtime.registerNativeProvider(native);
  }
  delete runtime.refresh;
  const { aborted, errors } = await runtime.refresh({ allowNetwork: false, providers: [provider] });
  if (aborted || errors.has(provider) || runtime.getError()) throw new Error();
  const model = runtime.getModel(provider, id);
  // Azure has an empty catalog URL; its actual endpoint comes from AuthResult.env.
  if (!model || model.provider !== provider || !model.api || typeof model.baseUrl !== "string" ||
      !runtime.getAvailableSnapshot().some(m => m.provider === provider && m.id === id)) throw new Error();
  peer.write(JSON.stringify({ provider, id, registrations, model: snapshot(model),
    oauth: runtime.isUsingOAuth(provider), subscription: runtime.isUsingSubscription(provider) }) + "\n");
  // Resolve each request, not only at launch: a long-running turn can cross expiry.
  // Pi rechecks under the same file lock ordinary threads take and persists rotation
  // before releasing it. Don't abort a refresh if a stop closes the other end.
  for await (const chunk of peer) {
    if (chunk.length !== 1 || chunk[0] !== 1) break;
    try {
      const result = await runtime.getAuth(model);
      if (!result || result.env === process.env) throw new Error();
      const { apiKey, headers, baseUrl } = result.auth;
      // AuthResult.env is provider-scoped request data (e.g. Cloudflare's
      // account ID), not a process environment for the worker to inherit.
      peer.write(JSON.stringify({ auth: { apiKey, headers, baseUrl }, env: result.env, source: result.source }) + "\n");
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
