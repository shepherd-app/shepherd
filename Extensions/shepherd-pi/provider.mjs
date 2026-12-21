import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { Socket } from "node:net";
import { basename, dirname, join } from "node:path";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

// Pi's documented package-root override selects branding and the project
// namespace before its first import. Never write to the publisher's package.
export function packageRoot(root) {
    const { version, name } = JSON.parse(readFileSync(join(root, "package.json"), "utf8"));
    if (name !== "@earendil-works/pi-coding-agent" || !version) throw new Error("Invalid Pi package");
    const facade = mkdtempSync(join(tmpdir(), "shepherd-pi-"));
    process.once("exit", () => rmSync(facade, { recursive: true, force: true }));
    writeFileSync(join(facade, "package.json"), JSON.stringify({ name, version, piConfig: { configDir: ".shepherd" } }));
    for (const file of ["dist", "node_modules", "docs", "examples", "README.md", "CHANGELOG.md"]) {
        if (existsSync(join(root, file))) symlinkSync(join(root, file), join(facade, file));
    }
    return facade;
}

// Only load peers from the engine selected by the host, never from a project.
export async function providerSDK(sdk, packageDir) {
    const module = path => import(pathToFileURL(join(packageDir, path)).href);
    const { AuthStorage, FileAuthStorageBackend } = await module("dist/core/auth-storage.js");
    const { ModelConfig } = await module("dist/core/model-config.js");
    const configValues = safeConfigValues(await module("dist/core/resolve-config-value.js"));
    return { ...sdk, AuthStorage, FileAuthStorageBackend, ModelConfig, configValues, module };
}

const commandValue = value => typeof value === "string" && value.startsWith("!");

function checkValue(value) {
    if (commandValue(value)) {
        throw new Error("Command configuration values are not supported");
    }
}

// Only literals and templates reach Pi's interpolator. Take one snapshot of
// header values so a getter cannot change between validation and resolution.
export function safeConfigValues(stock) {
    return {
        resolveConfigValue: (value, env) => commandValue(value) ? undefined : stock.resolveConfigValue(value, env),
        resolveConfigValueUncached: (value, env) => commandValue(value) ? undefined : stock.resolveConfigValueUncached(value, env),
        resolveConfigValueOrThrow(value, description, env) {
            checkValue(value);
            return stock.resolveConfigValueOrThrow(value, description, env);
        },
        resolveHeaders(headers, env) {
            const safe = Object.entries(headers ?? {}).filter(([, value]) => !commandValue(value));
            return stock.resolveHeaders(Object.fromEntries(safe), env);
        },
        resolveHeadersOrThrow(headers, description, env) {
            const copy = { ...headers };
            Object.values(copy).forEach(checkValue);
            return stock.resolveHeadersOrThrow(copy, description, env);
        },
        clearConfigValueCache: () => stock.clearConfigValueCache(),
    };
}

// Check exactly the inputs the SDK treats as configuration expressions. Names,
// model IDs and literal request data are not expressions. Do not interpolate here:
// a literal $! or an environment value starting with ! is not a command.
export function assertSafeProviderConfig(config) {
    checkValue(config.apiKey);
    const checkHeaders = entry => Object.values(entry.headers ?? {}).forEach(checkValue);
    checkHeaders(config);
    config.models?.forEach(checkHeaders);
    Object.values(config.modelOverrides ?? {}).forEach(checkHeaders);
}

// Read a single, locked snapshot for each concurrent batch of credential reads.
// Only hand the SDK's interpolator a key after inspecting that very same value.
// Writes (including OAuth refresh under the file lock) remain SDK transactions.
function safeCredentials({ AuthStorage, FileAuthStorageBackend, configValues }, path) {
    const backend = new FileAuthStorageBackend(path);
    const storage = AuthStorage.create(path);
    let pending;
    return {
        async read(provider, options) {
            options?.signal?.throwIfAborted();
            pending ??= backend.withLockAsync(async text => {
                const data = text ? JSON.parse(text.replace(/^\uFEFF/, "")) : {};
                return { result: data };
            }).finally(() => { pending = undefined; });
            const data = await pending;
            options?.signal?.throwIfAborted();
            const credential = Object.hasOwn(data, provider) ? data[provider] : undefined;
            if (credential?.type !== "api_key" || credential.key === undefined) return credential;
            return { ...credential, key: configValues.resolveConfigValue(credential.key, credential.env) };
        },
        list: storage.list.bind(storage),
        modify: storage.modify.bind(storage),
        delete: storage.delete.bind(storage),
    };
}

// ModelRuntime rereads its path during provider registration as well as refresh.
// A preflight of the original file would leave a check/use race. Feed it only
// snapshots of the SDK's parsed, validated JSONC, keeping the real catalog store.
function modelSnapshots({ ModelConfig }, path, agentDir) {
    // models.json may itself contain credentials. Never put its snapshot in a
    // general temp directory: the host denies this entire subtree to workers.
    const root = join(agentDir, ".shepherd-models");
    mkdirSync(root, { recursive: true, mode: 0o700 });
    if (!lstatSync(root).isDirectory()) throw new Error("Unsafe model snapshot directory");
    const dir = mkdtempSync(join(root, "runtime-"));
    const modelsPath = join(dir, "models.json");
    const cleanup = () => rmSync(dir, { force: true, recursive: true });
    process.once("exit", cleanup);
    let error;
    return {
        modelsPath,
        getError: () => error,
        async update() {
            const config = await ModelConfig.load(path);
            const providers = Object.create(null);
            const errors = [config.getError()];
            for (const id of config.getProviderIds()) {
                const provider = config.getProvider(id);
                try {
                    assertSafeProviderConfig(provider);
                    providers[id] = provider;
                } catch (err) {
                    errors.push(`Provider ${id}: ${err.message}`);
                }
            }
            writeFileSync(modelsPath + ".new", JSON.stringify({ providers }), { mode: 0o600, flag: "wx" });
            renameSync(modelsPath + ".new", modelsPath);
            error = errors.filter(Boolean).join("\n\n") || undefined;
        },
    };
}

// Explicitly delegate the public API. Do not expose SDK internals, mutate the
// ModelRuntime, or let callbacks entered by the runtime bypass input checks.
function delegate(runtime, methods) {
    return Object.fromEntries(methods.split(/\s+/).filter(Boolean).map(name => [name, runtime[name].bind(runtime)]));
}

const queries = `getProviders getProvider getModels getModel getModelsOfType getModelOfType getAllModels
    getAvailableOfType getAllAvailable checkAuth getAvailable`;

// Helpers may receive either the bundled or modular entry and don't inherit
// PI_PACKAGE_DIR from a login shell. Only an explicitly injected service (e.g.
// a fixture SDK) may replace the factory; missing stock dependencies fail closed.
export async function createHelperRuntime(sdk, { agentDir, packageDir, sdkPath }) {
    if (sdk.ModelRuntime.createShepherdRuntime) {
        return sdk.ModelRuntime.createShepherdRuntime({ agentDir, authPath: join(agentDir, "auth.json"), refreshOnCreate: false });
    }
    if (!packageDir) {
        const folder = dirname(sdkPath);
        const dist = basename(folder) === "bundle" ? dirname(folder) : folder;
        if (basename(dist) !== "dist") throw new Error("Invalid provider SDK entry");
        packageDir = dirname(dist);
    }
    return createModelRuntime(sdk, { agentDir, packageDir, refreshOnCreate: false });
}

export async function createModelRuntime(sdk, {
    agentDir = process.env.PI_CODING_AGENT_DIR, packageDir = process.env.PI_PACKAGE_DIR,
    authPath = join(agentDir, "auth.json"), modelsPath = join(agentDir, "models.json"),
    compat, ...options
} = {}) {
    const orchestrator = process.env.SHEPHERD_ORCHESTRATOR_AUTH === "1";
    if (orchestrator) delete process.env.SHEPHERD_ORCHESTRATOR_AUTH;
    if (!sdk.AuthStorage) sdk = await providerSDK(sdk, packageDir);
    if (orchestrator) return orchestratorRuntime(sdk, agentDir, compat);
    const models = modelsPath && modelSnapshots(sdk, modelsPath, agentDir);
    await models?.update();
    const credentials = options.credentials ?? safeCredentials(sdk, authPath);
    const modelsStorePath = options.modelsStorePath ?? join(modelsPath ? dirname(modelsPath) : agentDir, "models-store.json");
    const runtime = await sdk.ModelRuntime.create({
        modelsStorePath, ...options, credentials,
        modelsPath: models?.modelsPath ?? null,
    });
    return {
        ...delegate(runtime, `${queries} getAvailableSnapshot getRegisteredProviderIds
            getRegisteredNativeProvider getCompatibilityRequestConfig isUsingOAuth isUsingSubscription hasConfiguredAuth
            getAuth setRuntimeApiKey removeRuntimeApiKey settleCredentialWrites listCredentials getProviderAuthStatus
            stream complete completeSimple streamDeferred fetchDeferred cancelDeferred generateImages classify login logout
            registerNativeProvider unregisterProvider registerVirtualModel unregisterVirtualModel resolveModel getPhysicalModel`),
        // Registration starts unawaited refreshes that can supersede an explicit
        // refresh and silently discard its errors. A broker must fail closed. Put
        // the composed provider in a separate, single-provider SDK collection so
        // no registration can supersede this offline catalog/availability check.
        async brokerSelection(provider, id) {
            const { createModels } = await sdk.module("node_modules/@earendil-works/pi-ai/dist/index.js");
            const { FileModelsStore } = await sdk.module("dist/core/models-store.js");
            const selected = createModels({ credentials, modelsStore: options.modelsStore ?? new FileModelsStore(modelsStorePath) });
            selected.setProvider(runtime.getProvider(provider));
            const { aborted, errors } = await selected.refresh({ allowNetwork: false });
            if (aborted || errors.size || models?.getError() || runtime.getError()) throw new Error("Model unavailable");
            const available = await selected.getAvailable(provider);
            const model = available.find(m => m.provider === provider && m.id === id);
            const status = await selected.checkAuth(provider);
            if (!model || !status) throw new Error("Model unavailable");
            const oauth = status.type === "oauth";
            const subscription = oauth && selected.getProvider(provider).auth.oauth?.isSubscription === true;
            return { model, oauth, subscription };
        },
        getRegisteredProviderConfig(name) {
            const config = runtime.getRegisteredProviderConfig(name);
            return config && { ...config };
        },
        getError: () => [models?.getError(), runtime.getError()].filter(Boolean).join("\n\n") || undefined,
        async refresh(options) {
            await models?.update();
            return runtime.refresh(options);
        },
        registerProvider(name, config) {
            // Detach mutable headers before validation, retaining extension functions.
            const copy = { ...config };
            if (copy.headers) copy.headers = Object.freeze({ ...copy.headers });
            if (copy.models) copy.models = Object.freeze(copy.models.map(model => Object.freeze({
                ...model, headers: model.headers && Object.freeze({ ...model.headers }),
            })));
            assertSafeProviderConfig(copy);
            runtime.registerProvider(name, copy);
        },
        streamSimple(model, context, options) {
            return withStreamIdleTimeout(model, options, request => runtime.streamSimple(model, context, request));
        },
    };
}

// Load only the selected transport. Never run an extension credential check or
// refreshModels in the worker: the broker owns those and any stored overlays.
async function transportFor(sdk, agentDir, model, registrations, compat) {
    const { provider, id, api } = model;
    let native;
    const legacy = {};
    if (registrations.length) {
        const paths = [...new Set(registrations.map(entry => entry[0]))];
        const loader = new sdk.DefaultResourceLoader({
            cwd: agentDir, agentDir, noExtensions: true, additionalExtensionPaths: paths,
            settingsManager: sdk.SettingsManager.create(agentDir, agentDir, { projectTrusted: false }),
            noSkills: true, noThemes: true, noPromptTemplates: true, noContextFiles: true,
        });
        await loader.reload();
        const loaded = loader.getExtensions();
        if (loaded.errors.length) throw new Error();
        const actual = [];
        for (const { name, config, extensionPath } of loaded.runtime.pendingProviderRegistrations) {
            if (name !== provider) continue;
            assertSafeProviderConfig(config);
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
    if (native) return native;
    if (legacy.streamSimple && legacy.api === api) return { ...legacy, stream: legacy.streamSimple };
    const catalog = await sdk.ModelRuntime.create({
        credentials: sdk.AuthStorage.inMemory(), modelsPath: null, refreshOnCreate: false,
    });
    const builtin = catalog.getProvider(provider);
    if (builtin?.getModels().some(m => m.api === api)) return builtin;
    return (compat ?? await sdk.module("node_modules/@earendil-works/pi-ai/dist/compat.js")).getApiProvider(api);
}

// Only the private RPC launch inherits fd 3. Compose an empty pi-ai Models
// collection with a single transport and a broker-backed provider auth method.
// No ambient provider, auth.json, models.json or worker refresh can take over.
async function orchestratorRuntime(sdk, agentDir, compat) {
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
        Object.freeze(model);
        const transport = await transportFor(sdk, agentDir, model, registrations, compat);
        if (!transport?.streamSimple || !transport.stream) throw new Error();
        const { createModels } = await sdk.module("node_modules/@earendil-works/pi-ai/dist/index.js");
        const models = createModels({ credentials: sdk.AuthStorage.inMemory() });
        let pending;
        const resolve = () => pending ??= (async () => {
            socket.write(Buffer.of(1));
            const result = await receive();
            if (!result.auth) throw new Error("Authentication failed for " + provider + ". Check sign-in in Settings and retry.");
            return result;
        })().finally(() => { pending = undefined; });
        models.setProvider(Object.freeze({
            id: provider, name: transport.name ?? provider, getModels: () => [model],
            auth: { apiKey: { check: async () => ({ type: oauth ? "oauth" : "api_key", source: "host" }), resolve } },
            stream: transport.stream.bind(transport),
            streamSimple: transport.streamSimple.bind(transport),
            fetchDeferred: transport.fetchDeferred?.bind(transport),
            cancelDeferred: transport.cancelDeferred?.bind(transport),
        }));
        const changed = () => { throw new Error("The selected model changed. Start a new assignment with an available model."); };
        function selected(candidate) {
            if (candidate?.provider !== provider || candidate.id !== id || candidate.api !== model.api ||
                candidate.baseUrl !== model.baseUrl || (candidate.type && candidate.type !== "chat")) changed();
            return model;
        }
        async function getAuth(target) {
            if (target !== provider) selected(target);
            return resolve();
        }
        return {
            ...delegate(models, `${queries} refresh`),
            getAuth,
            getError: () => undefined,
            getPhysicalModel: models.getModel.bind(models),
            getAvailableSnapshot: () => [model],
            hasConfiguredAuth: name => name === provider,
            isUsingOAuth: name => name === provider && oauth,
            isUsingSubscription: name => name === provider && subscription,
            getProviderAuthStatus: name => ({ configured: name === provider, source: "host" }),
            getRegisteredProviderIds: () => [provider],
            listCredentials: async () => [],
            settleCredentialWrites: async () => {},
            registerProvider: changed, unregisterProvider: changed, registerNativeProvider: changed,
            registerVirtualModel: changed, unregisterVirtualModel: changed,
            async prepareRequest(target) {
                const { auth, env } = await getAuth(selected(target));
                return { model: auth.baseUrl ? { ...model, baseUrl: auth.baseUrl } : model,
                    options: { apiKey: auth.apiKey, headers: auth.headers, env } };
            },
            streamSimple(target, context, options) {
                selected(target);
                return withStreamIdleTimeout(model, options, request => models.streamSimple(model, context, request));
            },
            ...Object.fromEntries(["stream", "complete", "completeSimple", "streamDeferred", "fetchDeferred", "cancelDeferred"]
                .map(method => [method, (target, ...args) => models[method](selected(target), ...args)])),
        };
    } catch {
        socket.destroy();
        throw new Error("Model unavailable. Check the provider extension and sign-in in Settings, then retry.");
    }
}

// Shepherd: bounds a model request that goes quiet, and names a request that never got going.
//
// pi's HTTP idle timeout counts bytes, so a provider that keeps a stalled response open with
// keep-alives (Anthropic's `ping` events) never trips it and the turn waits forever. This counts
// pi's own stream events instead, and after `options.timeoutMs` without one it aborts the request
// and ends the stream with an error ("timed out"), which pi's automatic retry already handles.
// A timeout of 0 (`httpIdleTimeoutMs: "disabled"`) leaves the stream alone.
//
// It also wraps the request's fetch. When a connection fails before any response — a connect
// timeout, DNS, a reset — the provider SDKs replace the reason with a bare "Request timed out." or
// "Connection error." (the Anthropic SDK drops the undici cause entirely on its timeout path), so
// nothing downstream could tell the failures apart. The wrapped fetch keeps the deepest cause, and
// a pre-response failure's message gains the host, the elapsed time and that cause:
// "Request timed out.: couldn't reach api.anthropic.com after 60s (UND_ERR_CONNECT_TIMEOUT: …)".
// The original words stay first, so pi's retry classification and the host's error reading are
// unchanged. Retry behaviour itself is untouched.
const IDLE = Symbol("idle");
const MAX_TIMER_MS = 2147483647;
const GENERIC_FAILURE = /^(request timed out\.?|connection error\.?|fetch failed\.?|network error\.?)$/i;
const FAILURE_WORDS = /timed ?out|connection error|fetch failed/i;
const IDLE_MESSAGE = "Request timed out: the model sent nothing";

function errorMessage(model, partial, text) {
    const base = partial ?? {
        role: "assistant", content: [], api: model.api, provider: model.provider, model: model.id,
        usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } },
        timestamp: Date.now(),
    };
    const content = (base.content ?? []).map(({ index, partialJson, ...block }) => block);
    return { ...base, content, stopReason: "error", errorMessage: text };
}

function hostOf(input) {
    try {
        const url = typeof input === "string" ? input : input instanceof URL ? input.href : input?.url;
        return url ? new URL(url).host || undefined : undefined;
    } catch {
        return undefined;
    }
}

// The deepest cause in the chain, as the code and words a person can act on ("UND_ERR_CONNECT_TIMEOUT:
// Connect Timeout Error (attempted address: …)"), plus the endpoint host the fetch aimed at.
function describeFetchFailure(error, input, model) {
    let deepest = error;
    let current = error;
    for (let depth = 0; depth < 5; depth++) {
        const cause = current instanceof Error ? current.cause : undefined;
        if (!(cause instanceof Error)) break;
        deepest = cause;
        current = cause;
    }
    const code = typeof deepest.code === "string" && deepest.code ? deepest.code : deepest.name || "Error";
    const detail = (deepest.message || code).trim();
    return { host: hostOf(input) ?? hostOf(model?.baseUrl), code, detail: detail.includes(code) ? detail : `${code}: ${detail}` };
}

export function withStreamIdleTimeout(model, options, start) {
    const timeoutMs = options?.timeoutMs;
    const idleMs = timeoutMs > 0 && timeoutMs < MAX_TIMER_MS ? timeoutMs : 0;
    const startedAt = Date.now();
    let failure;
    let lastHost;
    let sawData = false;
    const underlyingFetch = options?.fetch ?? globalThis.fetch;
    const requestFetch = underlyingFetch
        ? async (...args) => {
            lastHost = hostOf(args[0]) ?? lastHost;
            try {
                return await underlyingFetch(...args);
            } catch (error) {
                failure = describeFetchFailure(error, args[0], model);
                throw error;
            }
        }
        : options?.fetch;
    // A request that failed before any response event: name where it never reached, how long it
    // took, and what the connection said. Anything already detailed keeps its words and only gains
    // the host and time; an HTTP status means a response came back, so those errors stand as-is.
    function enrich(message, includeCause = false) {
        if (!message || message.stopReason !== "error") return message;
        if (options?.signal?.aborted) return { ...message, stopReason: "aborted", errorMessage: "Request was aborted." };
        const text = message.errorMessage;
        if (typeof text !== "string" || !text || sawData || text.includes("couldn't reach ")) return message;
        // Our own idle words name no cause; the idle path below opts in once the aborted fetch has landed.
        if (text.startsWith(IDLE_MESSAGE) && !includeCause) return message;
        const bare = GENERIC_FAILURE.test(text.trim());
        if (!bare && !FAILURE_WORDS.test(text)) return message;
        if (/^\d{3}\b/.test(text)) return message;
        const host = failure?.host ?? lastHost ?? hostOf(model?.baseUrl);
        if (!host) return message;
        const seconds = Math.max(0, Math.round((Date.now() - startedAt) / 1000));
        const reach = `couldn't reach ${host} after ${seconds}s`;
        const enriched = bare && failure ? `${text}: ${reach} (${failure.detail})`
            : bare ? `${text}: ${reach}`
            : `${text} (${reach}${includeCause && failure ? `: ${failure.detail}` : ""})`;
        return { ...message, errorMessage: enriched };
    }
    const request = new AbortController();
    const outer = options?.signal;
    const relay = () => request.abort(outer.reason);
    if (outer?.aborted) relay();
    else outer?.addEventListener("abort", relay, { once: true });
    const source = start({ ...options, fetch: requestFetch, signal: request.signal });
    let timedOut;
    let consuming = false;
    async function* events() {
        consuming = true;
        const iterator = source[Symbol.asyncIterator]();
        let partial;
        try {
            for (;;) {
                let step;
                if (idleMs) {
                    let timer;
                    const idle = new Promise((resolve) => { timer = setTimeout(resolve, idleMs, IDLE); });
                    try { step = await Promise.race([iterator.next(), idle]); } finally { clearTimeout(timer); }
                    if (step === IDLE) {
                        request.abort();
                        // Let the aborted fetch land (briefly) so its cause is on record before the
                        // timeout is named — a request that never got going says where it aimed.
                        const drainBy = Date.now() + 500;
                        try {
                            for (;;) {
                                const remaining = drainBy - Date.now();
                                if (remaining <= 0) break;
                                let drainTimer;
                                const waited = await Promise.race([iterator.next(), new Promise((resolve) => { drainTimer = setTimeout(resolve, remaining, IDLE); })]);
                                clearTimeout(drainTimer);
                                if (waited === IDLE || waited.done) break;
                            }
                        } catch { /* the timeout message below stands */ }
                        timedOut = enrich(errorMessage(model, partial, `Request timed out: the model sent nothing for ${Math.round(timeoutMs / 1000)}s`), true);
                        yield { type: "error", reason: "error", error: timedOut };
                        return;
                    }
                } else {
                    step = await iterator.next();
                }
                if (step.done) return;
                partial = step.value.partial ?? partial;
                if (step.value.type === "error") {
                    const enriched = enrich(step.value.error);
                    yield enriched === step.value.error ? step.value : { ...step.value, reason: enriched.stopReason, error: enriched };
                } else {
                    if (step.value.type !== "start") sawData = true;
                    yield step.value;
                }
            }
        } finally {
            outer?.removeEventListener("abort", relay);
        }
    }
    return {
        [Symbol.asyncIterator]: events,
        result: async () => {
            // Some SDK consumers only request the terminal message. They must
            // also run the event watchdog rather than awaiting a stalled result.
            if (!consuming) for await (const _ of events()) { /* drain */ }
            const final = timedOut ?? (await source.result());
            return timedOut ? final : enrich(final);
        },
    };
}
