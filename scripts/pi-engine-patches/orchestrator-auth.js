import { Socket } from "node:net";
import { createInterface } from "node:readline";
import { join } from "node:path";
import { AuthStorage } from "./auth-storage.js";
import { ModelRuntime } from "./model-runtime.js";
import { DefaultResourceLoader } from "./resource-loader.js";
import { SettingsManager } from "./settings-manager.js";

// Only the host's private RPC launch inherits fd 3. Never fall back to the
// writable file backend: even attempting refresh can burn a single-use token.
export async function orchestratorRuntime(agentDir) {
    delete process.env.SHEPHERD_ORCHESTRATOR_AUTH;
    const socket = new Socket({ fd: 3, readable: true, writable: true });
    const lines = createInterface({ input: socket })[Symbol.asyncIterator]();
    const receive = async () => {
        try {
            const line = await lines.next();
            if (!line.done) return JSON.parse(line.value);
        } catch {}
        throw new Error("Lost the Orchestrator sign-in connection. Retry this assignment.");
    };
    const { provider, id, paths, oauth } = await receive();
    if (!provider || !id || !Array.isArray(paths))
        throw new Error("Model unavailable. Check the provider extension and sign-in in Settings, then retry.");
    // Availability and subscription checks only need the credential kind.
    const credentials = AuthStorage.inMemory({ [provider]: oauth
        ? { type: "oauth", expires: Number.MAX_SAFE_INTEGER }
        : { type: "api_key", key: "host-resolved" } });
    const runtime = await ModelRuntime.create({
        credentials, modelsPath: join(agentDir, "models.json"), refreshOnCreate: false,
    });
    if (paths.length) {
        // A separate loader retains only provider registrations. In particular
        // no tools, hooks or project extensions enter the private session.
        const loader = new DefaultResourceLoader({
            cwd: agentDir, agentDir, noExtensions: true, additionalExtensionPaths: paths,
            settingsManager: SettingsManager.create(agentDir, agentDir, { projectTrusted: false }),
            noSkills: true, noThemes: true, noPromptTemplates: true, noContextFiles: true,
        });
        await loader.reload();
        const loaded = loader.getExtensions();
        const registered = new Set();
        for (const entry of loaded.runtime.pendingProviderRegistrations) {
            if (entry.name !== provider) continue;
            runtime.registerProvider(provider, entry.config);
            registered.add(entry.extensionPath);
        }
        for (const entry of loaded.runtime.pendingNativeProviderRegistrations) {
            if (entry.provider.id !== provider) continue;
            runtime.registerNativeProvider(entry.provider);
            registered.add(entry.extensionPath);
        }
        if (paths.some(path => !registered.has(path)))
            throw new Error("The selected provider extension could not load. Check Settings and retry.");
    }
    let pending;
    runtime.getAuth = async model => {
        if (typeof model === "string" ? model !== provider : model.provider !== provider || model.id !== id)
            throw new Error("The selected model changed. Start a new assignment with an available model.");
        // Coalesce concurrent requests, but never cache auth across calls.
        return pending ??= (async () => {
            socket.write(Buffer.of(1));
            const result = await receive();
            if (!result.auth)
                throw new Error("Authentication failed for " + provider + ". Check sign-in in Settings and retry.");
            return result;
        })().finally(() => { pending = undefined; });
    };
    await runtime.refresh({ allowNetwork: false });
    return runtime;
}
