// @ts-nocheck -- loaded by pi/jiti; this project intentionally has no Node TS workspace.
// Publish only Shepherd-owned child runs to the parent's extension socket.
import * as net from "node:net";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

const PUBLISH_DEBOUNCE_MS = 400;
const REFRESH_MS = 5_000;
const MAX_CHILDREN = 20;
// The rows the host's staleness sweep keeps without a refresh (ChildRuns.sweep): settled, asking nothing, with a transcript.
const TERMINAL = new Set(["complete", "failed", "stopped", "paused", "rejected"]);
const keptWithoutRefresh = (row: any) => TERMINAL.has(row?.state) && row?.needsAttention !== true && row?.sessionFile != null;

export default function shepherdSubagents(pi: ExtensionAPI, timers = { setInterval, clearInterval }, connect = net.createConnection) {
  const agentID = process.env.SHEPHERD_AGENT_ID ?? "";
  const socketPath = process.env.SHEPHERD_SOCKET ?? "";
  if (!agentID || !socketPath) return;

  let rootSession = false;
  let parentSessionID = "";
  let children: any[] = [];
  let childrenKey = "[]";
  // A helper's result the parent hasn't taken yet: the host keeps the thread on this pi until it has.
  let resultPending = false;
  let publishTimer: ReturnType<typeof setTimeout> | undefined;
  let refreshTimer: ReturnType<typeof setInterval> | undefined;
  let pendingReport: unknown[] | undefined;
  let reporting = false;
  let retryTimer: ReturnType<typeof setTimeout> | undefined;
  let failures = 0;

  // Coalesce full replacements while preserving socket delivery order.
  function report(rows: unknown[]) {
    pendingReport = rows;
    if (retryTimer) clearTimeout(retryTimer);
    retryTimer = undefined;
    if (reporting) return;
    reporting = true;
    const flush = () => {
      const next = pendingReport;
      if (!next) {
        reporting = false;
        return;
      }
      pendingReport = undefined;
      // Terminal rows have no heartbeat. Retry a failed write, never an older snapshot
      // over a newer one. A session change queues its clear behind any in-flight write.
      const failed = () => {
        if (pendingReport) { flush(); return; }
        reporting = false;
        if (!rootSession) return;
        retryTimer = setTimeout(() => report(next), Math.min(250 * 2 ** failures++, REFRESH_MS));
        retryTimer.unref?.();
      };
      try {
        let error = false;
        const socket = connect(socketPath, () => {
          try {
            socket.end(JSON.stringify({ type: "setAgentChildren", agentID, children: next, ...(resultPending ? { resultPending } : {}) }) + "\n");
          } catch {
            error = true; socket.destroy();
          }
        });
        socket.on("error", () => { error = true; });
        socket.on("close", (hadError) => {
          if (error || hadError || !socket.writableFinished) { failed(); return; }
          failures = 0; flush();
        });
        socket.setTimeout(REFRESH_MS, () => { error = true; socket.destroy(); });
        socket.unref();
      } catch { failed(); }
    };
    flush();
  }

  function publish() {
    if (!rootSession) return;
    const rows = [...children].sort((a, b) =>
      Number(b.state === "running" || b.state === "queued") - Number(a.state === "running" || a.state === "queued")
      || Number(b.needsAttention === true) - Number(a.needsAttention === true)).slice(0, MAX_CHILDREN);
    report(rows);
    // Keep the host's staleness guard fed while a row it would drop is visible. Rows it keeps anyway need no refresh: a pi whose
    // helpers all finished hours ago otherwise reconnected every five seconds for as long as it lived.
    if (!rows.every(keptWithoutRefresh) && !refreshTimer) {
      refreshTimer = timers.setInterval(publish, REFRESH_MS);
      refreshTimer.unref?.();
    } else if (rows.every(keptWithoutRefresh) && refreshTimer) {
      timers.clearInterval(refreshTimer);
      refreshTimer = undefined;
    }
  }

  pi.events.on("shepherd:children:v1", (data: any) => {
    if (!rootSession || data?.owner !== parentSessionID || !Array.isArray(data.children)) return;
    const next = data.children;
    const key = JSON.stringify(next);
    const pending = data.noticePending === true;
    if (key === childrenKey && pending === resultPending) return;
    childrenKey = key;
    children = next;
    resultPending = pending;
    if (publishTimer) return;
    publishTimer = setTimeout(() => {
      publishTimer = undefined;
      publish();
    }, PUBLISH_DEBOUNCE_MS);
    publishTimer.unref?.();
  });

  function clear() {
    children = [];
    childrenKey = "[]";
    resultPending = false;
    failures = 0;
    if (retryTimer) clearTimeout(retryTimer);
    retryTimer = undefined;
    if (publishTimer) clearTimeout(publishTimer);
    if (refreshTimer) timers.clearInterval(refreshTimer);
    publishTimer = undefined;
    refreshTimer = undefined;
  }

  pi.on("session_start", (_event, ctx) => {
    const wasRootSession = rootSession;
    clear();
    rootSession = !process.env.SHEPHERD_CHILD && (ctx as { hasUI?: boolean }).hasUI !== false;
    parentSessionID = ctx.sessionManager.getSessionId();
    if (wasRootSession) report([]);
  });

  pi.on("session_shutdown", () => {
    const wasRootSession = rootSession;
    rootSession = false;
    clear();
    if (wasRootSession) report([]);
  });
}
