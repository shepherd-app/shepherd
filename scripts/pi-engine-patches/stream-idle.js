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
        if (!message || message.stopReason !== "error" || options?.signal?.aborted) return message;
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
    async function* events() {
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
                    yield enriched === step.value.error ? step.value : { ...step.value, error: enriched };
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
            const final = timedOut ?? (await source.result());
            return timedOut ? final : enrich(final);
        },
    };
}
