import { Socket } from "node:net";
import { createInterface } from "node:readline";
import { getApiProvider } from "@earendil-works/pi-ai/compat";
import { AuthStorage } from "./auth-storage.js";
import { ModelRuntime } from "./model-runtime.js";
import { DefaultResourceLoader } from "./resource-loader.js";
import { SettingsManager } from "./settings-manager.js";

// Load only the transport code. Never run extension credential checks or
// refreshModels in the worker: the broker owns those and any stored overlays.
async function transportFor(agentDir, model, registrations, builtin) {
    const { provider, id, api } = model;
    let native;
    const legacy = {};
    if (registrations.length) {
        const paths = [...new Set(registrations.map(entry => entry[0]))];
        const loader = new DefaultResourceLoader({
            cwd: agentDir, agentDir, noExtensions: true, additionalExtensionPaths: paths,
            settingsManager: SettingsManager.create(agentDir, agentDir, { projectTrusted: false }),
            noSkills: true, noThemes: true, noPromptTemplates: true, noContextFiles: true,
        });
        await loader.reload();
        const loaded = loader.getExtensions();
        if (loaded.errors.length) throw new Error();
        const actual = [];
        for (const { name, config, extensionPath } of loaded.runtime.pendingProviderRegistrations) {
            if (name !== provider) continue;
            const entry = config.models?.find(m => m.id === id && (!m.type || m.type === "chat"));
            actual.push([extensionPath, "legacy", config.name, config.api, config.baseUrl,
                !!config.streamSimple, !!entry, entry?.api, entry?.baseUrl]);
            if (config.api !== undefined) legacy.api = config.api;
            if (config.streamSimple !== undefined) legacy.streamSimple = config.streamSimple;
        }
        for (const { provider: candidate, extensionPath } of loaded.runtime.pendingNativeProviderRegistrations) {
            if (candidate.id !== provider) continue;
            const entry = candidate.getModels().find(m => m.id === id);
            actual.push([extensionPath, "native", candidate.name, candidate.baseUrl, entry?.provider, entry?.api, entry?.baseUrl]);
            native = candidate;
        }
        if (JSON.stringify(actual) !== JSON.stringify(registrations)) throw new Error();
    }
    // Match Pi's provider composer: native registrations replace the provider,
    // legacy streams override their API, custom models can use a built-in API.
    if (native) return native;
    if (legacy.streamSimple && legacy.api === api) return { ...legacy, stream: legacy.streamSimple };
    if (builtin?.getModels().some(m => m.api === api)) return builtin;
    return getApiProvider(api);
}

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
    try {
        const { provider, id, model, registrations, oauth, subscription } = await receive();
        if (!provider || !id || !Array.isArray(registrations) || model?.provider !== provider || model.id !== id ||
            !model.api || typeof model.baseUrl !== "string" || (model.type && model.type !== "chat")) throw new Error();
        const { api, baseUrl } = model;
        const runtime = await ModelRuntime.create({
            credentials: AuthStorage.inMemory(), modelsPath: null, refreshOnCreate: false,
        });
        const transport = await transportFor(agentDir, model, registrations, runtime.getProvider(provider));
        if (!transport?.streamSimple || !transport.stream) throw new Error();
        // Keep even subsequent SDK refreshes (including session creation) on
        // the one host-checked model. No dummy key or ambient auth probe.
        runtime.defaultBuiltins.clear();
        const selected = {
            id: provider, name: transport.name ?? provider,
            getModels: () => [model],
            auth: {
                apiKey: { check: async () => ({ type: oauth ? "oauth" : "api_key", source: "host" }) },
                oauth: oauth ? { isSubscription: subscription } : undefined,
            },
            stream: transport.stream.bind(transport),
            streamSimple: transport.streamSimple.bind(transport),
            fetchDeferred: transport.fetchDeferred?.bind(transport),
            cancelDeferred: transport.cancelDeferred?.bind(transport),
        };
        runtime.registerNativeProvider(selected);
        let pending;
        runtime.getAuth = async target => {
            const matches = candidate => candidate?.provider === provider && candidate.id === id &&
                candidate.api === api && candidate.baseUrl === baseUrl && (!candidate.type || candidate.type === "chat");
            if (runtime.getProvider(provider) !== selected || !matches(model) ||
                !(typeof target === "string" ? target === provider : matches(target)))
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
        const { aborted, errors } = await runtime.refresh({ allowNetwork: false });
        if (aborted || errors.has(provider) || runtime.getError() || !runtime.hasConfiguredAuth(provider)) throw new Error();
        return runtime;
    } catch {
        socket.destroy();
        throw new Error("Model unavailable. Check the provider extension and sign-in in Settings, then retry.");
    }
}
