// A provider request that fails before any response names where it never reached, how long it
// took, and what the connection said — the Shepherd provider adapter over a
// fake provider stream and stub servers that reset or hang, with no pi launch.
import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import * as net from "node:net";
import { withStreamIdleTimeout } from "../../Extensions/shepherd-pi/provider.mjs";

const model = { id: "fixture", provider: "anthropic", api: "anthropic-messages" };
const usage = { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0, cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, total: 0 } };
const errorEvent = (errorMessage) => ({ type: "error", reason: "error",
  error: { role: "assistant", content: [], api: model.api, provider: model.provider, model: model.id, usage, timestamp: Date.now(), stopReason: "error", errorMessage } });
const streamOf = (events, final) => ({
  [Symbol.asyncIterator]: () => events[Symbol.asyncIterator](),
  result: async () => final,
});

/** A stub server on a loopback port; `hang` never answers, anything else resets the connection. */
async function stub(t, hang) {
  const sockets = new Set();
  const server = net.createServer((socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    if (!hang) socket.destroy();
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => { for (const socket of sockets) socket.destroy(); server.close(); });
  return `http://127.0.0.1:${server.address().port}/v1/messages`;
}

/** A provider stream like pi-ai's: it tries the fetch and, on failure, reports the SDK's bare words. */
function failingProvider(url, words, init) {
  return (options) => streamOf((async function* () {
    yield { type: "start", partial: {} };
    try {
      await options.fetch(url, init);
      yield errorEvent("unexpected success");
    } catch {
      yield errorEvent(words);
    }
  })(), errorEvent(words).error);
}

async function collect(stream) {
  const events = [];
  for await (const event of stream) events.push(event);
  return events;
}

test("a reset connection keeps its cause, the host and the elapsed time", { timeout: 20000 }, async (t) => {
  const url = await stub(t, false);
  const wrapped = withStreamIdleTimeout(model, { timeoutMs: 60000 }, failingProvider(url, "Connection error."));
  const events = await collect(wrapped);
  const message = events.findLast((e) => e.type === "error").error.errorMessage;
  assert.match(message, /^Connection error\./);
  assert.match(message, /couldn't reach 127\.0\.0\.1:\d+ after \d+s/);
  // undici names a server that hung up either way, by platform.
  assert.match(message, /ECONNRESET|UND_ERR_SOCKET/);
  assert.match((await wrapped.result()).errorMessage, /couldn't reach/);
});

test("the SDK's bare timeout keeps the undici cause it dropped", { timeout: 20000 }, async (t) => {
  const url = await stub(t, true);
  // No response headers ever arrive; the fetch aborts at its own deadline, as the SDK's timeout does.
  const wrapped = withStreamIdleTimeout(model, { timeoutMs: 60000 },
    failingProvider(url, "Request timed out.", { signal: AbortSignal.timeout(700) }));
  const events = await collect(wrapped);
  const message = events.findLast((e) => e.type === "error").error.errorMessage;
  assert.match(message, /^Request timed out\.: couldn't reach 127\.0\.0\.1:\d+ after \d+s \((?:AbortError|TimeoutError):/);
});

test("an error that already names its cause only gains the host and time", { timeout: 20000 }, async (t) => {
  const url = await stub(t, false);
  const wrapped = withStreamIdleTimeout(model, { timeoutMs: 60000 },
    failingProvider(url, "Connection error.: socket hang up (ECONNRESET)"));
  const events = await collect(wrapped);
  const message = events.findLast((e) => e.type === "error").error.errorMessage;
  assert.match(message, /^Connection error\.: socket hang up \(ECONNRESET\) \(couldn't reach 127\.0\.0\.1:\d+ after \d+s\)$/);
});

test("the idle timeout names the endpoint it was still waiting on", { timeout: 20000 }, async (t) => {
  const url = await stub(t, true);
  // A stream that awaits a fetch the idle abort ends: no event ever arrives before the timeout.
  const hanging = (options) => streamOf((async function* () {
    try {
      await options.fetch(url, { signal: options.signal });
      yield errorEvent("unexpected success");
    } catch {
      yield errorEvent("Request was aborted.");
    }
  })(), errorEvent("Request was aborted.").error);
  const wrapped = withStreamIdleTimeout(model, { timeoutMs: 800 }, hanging);
  const events = await collect(wrapped);
  const message = events.findLast((e) => e.type === "error").error.errorMessage;
  assert.match(message, /^Request timed out: the model sent nothing for 1s \(couldn't reach 127\.0\.0\.1:\d+ after \d+s: AbortError/);
});

test("an HTTP error and a mid-stream failure stand as they are", { timeout: 20000 }, async (t) => {
  const url = await stub(t, false);
  const denied = withStreamIdleTimeout(model, { timeoutMs: 60000 }, failingProvider(url, "401: Incorrect API key provided"));
  assert.equal((await collect(denied)).findLast((e) => e.type === "error").error.errorMessage, "401: Incorrect API key provided");

  const midStream = withStreamIdleTimeout(model, { timeoutMs: 60000 }, () => streamOf((async function* () {
    yield { type: "start", partial: {} };
    yield { type: "text_start", contentIndex: 0, partial: {} };
    yield errorEvent("Connection error.");
  })(), errorEvent("Connection error.").error));
  assert.equal((await collect(midStream)).findLast((e) => e.type === "error").error.errorMessage, "Connection error.");
});
