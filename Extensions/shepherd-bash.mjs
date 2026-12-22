import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { closeSync, realpathSync, writeSync } from "node:fs";
import { constants } from "node:os";
import { fileURLToPath } from "node:url";

const executable = fileURLToPath(import.meta.url);
// How long output must be quiet, once the shell has reported, before a call stops waiting for a background job that still
// holds stdout or stderr. Pi's own runner gives the same grace.
const QUIET_AFTER_EXIT_MS = 100;

// One supervisor per Bash call. It leads the group until the jobs leave it, so neither an
// intermediary's exit nor a normal tool return loses ownership of a background process.
export function managedBash(sweep) {
  const groups = new Set();
  const pendingSweeps = new Set();
  const stoppedByUs = new WeakSet();
  const stop = (group) => group.stdin.destroy(); // EOF is an owned handle, not a reusable PID.
  return {
    stopAll() {
      for (const group of groups) { stoppedByUs.add(group); stop(group); }
      // Request sweeps now: closing stdin can settle these calls before pi's abort arrives.
      for (const requestSweep of pendingSweeps) requestSweep();
    },
    async exec(command, cwd, { onData, signal, timeout, env }) {
      // Pi's bash tool keeps what a command printed only for an error reading exactly "aborted" or "timeout:<seconds>".
      if (signal?.aborted) throw new Error("aborted");
      if (timeout !== undefined && (!Number.isFinite(timeout) || timeout <= 0 || timeout > 2147483.647)) throw new Error("Invalid bash timeout");
      const thread = process.env.SHEPHERD_OWNED_THREAD;
      const scope = sweep && thread ? randomUUID() : undefined;
      // Child Bash calls share the attempt's scope, including when Pi supplies a custom env.
      const ownership = scope ?? (process.env.SHEPHERD_CHILD === "1" ? process.env.SHEPHERD_OWNED_BASH : undefined);
      const group = spawn(process.execPath, [executable, "--supervise", command], {
        cwd, env: thread && ownership ? { ...(env ?? process.env), SHEPHERD_OWNED_THREAD: thread, SHEPHERD_OWNED_BASH: ownership } : env,
        detached: true, stdio: ["pipe", "ignore", "ignore", "pipe", "pipe", "pipe"],
      });
      const [, , , stdout, stderr, status] = group.stdio;
      groups.add(group);
      group.once("exit", () => groups.delete(group));
      group.on("error", () => groups.delete(group));
      group.stdin.on("error", () => {});
      stdout.on("data", onData); stderr.on("data", onData);
      let timedOut = false, sweepRequested = false;
      const requestSweep = () => {
        if (!scope || sweepRequested) return;
        sweepRequested = true;
        sweep(scope);
      };
      if (scope) pendingSweeps.add(requestSweep);
      const abort = () => { stop(group); requestSweep(); };
      const timer = timeout === undefined ? undefined : setTimeout(() => { timedOut = true; abort(); }, timeout * 1000);
      signal?.addEventListener("abort", abort, { once: true });
      // Supervisors that survive a successful call do not keep the engine alive. Its pipe closes
      // at engine exit, including when Fleet cancels or closes the entire thread.
      group.unref(); group.stdin.unref();
      let exitCode = null, ended = false, succeeded = false, quietTimer;
      const restartQuiet = () => quietTimer.refresh();
      try {
        const output = Promise.all([complete(group, stdout), complete(group, stderr)]).then(() => { ended = true; });
        const reported = complete(group, status, (text) => { if (/^\d+\n$/.test(text)) exitCode = Number(text); });
        // A background job inherits stdout and stderr and holds them open for as long as it lives.
        const quiet = reported.then(() => new Promise((resolve) => {
          quietTimer = setTimeout(resolve, QUIET_AFTER_EXIT_MS);
          stdout.on("data", restartQuiet); stderr.on("data", restartQuiet);
        }));
        await Promise.race([Promise.all([output, reported]), quiet]);
        if (signal?.aborted) throw new Error("aborted");
        if (timedOut) throw new Error(`timeout:${timeout}`);
        if (exitCode === null) throw new Error(stoppedByUs.has(group) ? "aborted" : "Bash supervisor exited without reporting a status");
        succeeded = true;
        return { exitCode };
      } finally {
        pendingSweeps.delete(requestSweep);
        clearTimeout(timer); clearTimeout(quietTimer); signal?.removeEventListener("abort", abort);
        status.destroy();
        for (const stream of [stdout, stderr]) {
          stream.off("data", restartQuiet); stream.off("data", onData);
          if (succeeded && !ended) {
            // The job outlives the call: closing its pipe would break its next write, so drain and drop what it says.
            stream.on("error", () => {});
            stream.resume(); stream.unref();
          } else stream.destroy();
        }
      }
    },
  };
}

// The optional `description` of a tool call (bash, read, grep, find, ls, edit, write): what the agent says it does, in a few
// words. The thread's activity line says it ("Rendering the iPad Overview", "Finding where rows name their Mac") instead of a
// generic "Ran a command". It is read from the call's arguments (the thread never needs it from the result), so it is dropped
// before the built-in tool runs: execution, output and rendering are pi's own.
export const DESCRIBE = "Five to eight words on what this does, e.g. 'Rendering the iPad Overview'";
export function described(tool) {
  try {
    const parameters = tool?.parameters;
    if (typeof tool?.execute !== "function" || !parameters?.properties || "description" in parameters.properties) return tool;
    const execute = tool.execute;
    return {
      ...tool,
      // Optional: left out of `required`. Spreading keeps the schema's own markers.
      parameters: { ...parameters, properties: { ...parameters.properties, description: { type: "string", description: DESCRIBE } } },
      execute(id, params, ...rest) {
        const { description: _description, ...own } = params && typeof params === "object" ? params : {};
        return execute.call(this, id, own, ...rest);
      },
    };
  } catch { return tool; }
}

// Registers the built-in tools that have no override of Shepherd's own, each with the optional description. Never throws into pi.
export function registerDescribed(pi, tools) {
  for (const tool of tools) {
    try { pi.registerTool(described(tool)); } catch { /* the built-in stays as pi has it */ }
  }
}

function complete(group, stream, read) {
  return new Promise((resolve, reject) => {
    let status = "";
    if (read) stream.on("data", (chunk) => { status += chunk; });
    group.once("error", reject);
    stream.once("error", reject);
    stream.once("end", () => { group.off("error", reject); read?.(status); resolve(); });
  });
}

function isSupervisor() {
  if (process.argv[2] !== "--supervise" || !process.argv[1]) return false;
  try { return realpathSync(process.argv[1]) === realpathSync(executable); }
  catch { return false; }
}

if (isSupervisor()) {
  const ownGroup = String(process.pid);
  const stop = () => process.kill(-process.pid, "SIGKILL");
  process.stdin.on("end", stop).on("error", stop).resume();
  process.on("SIGTERM", stop);
  const command = spawn("/bin/bash", ["-c", 'eval "$1"', "shepherd-bash", process.argv[3]], { stdio: ["ignore", 3, 4] });
  let finished = false;
  command.once("error", () => finish(127));
  command.once("exit", (code, signal) => finish(code ?? 128 + (constants.signals[signal] ?? 0)));
  function finish(code) {
    if (finished) return;
    finished = true;
    writeSync(5, `${code}\n`);
    // Keep stdio open. libuv uses those descriptors when it spawns the group probe.
    for (const fd of [3, 4, 5]) closeSync(fd);
    reapWhenEmpty(100);
  }
  // Probe at once, then back off while a background job keeps the group alive. Any probe
  // failure retries: only a clean listing of our own pid may end the supervisor.
  function reapWhenEmpty(delay) {
    let retried = false;
    const retry = () => {
      if (retried) return;
      retried = true;
      setTimeout(reapWhenEmpty, delay, Math.min(delay * 2, 30_000));
    };
    try {
      // macOS pgrep leaves out itself and its ancestors unless given -a, and the probe is our
      // child, so without it we would never see our own pid. On Linux (procps) -a prints the
      // full command line and pgrep never lists itself, so -g alone is right. Either way the
      // first field of each line is the pid. The live supervisor pins the group during the check.
      const flags = process.platform === "darwin" ? ["-a", "-g"] : ["-g"];
      const probe = spawn("/usr/bin/pgrep", [...flags, ownGroup], { stdio: ["ignore", "pipe", "ignore"] });
      // Listen first: a resource error (EMFILE) can return a child without stdout, then emit error.
      probe.on("error", retry);
      if (!probe.stdout) return retry();
      let listing = "";
      probe.stdout.on("data", (chunk) => { listing += chunk; }).on("error", retry);
      probe.on("close", (code) => {
        const pids = listing.split("\n").filter((line) => line.trim()).map((line) => line.trim().split(/\s+/)[0]);
        if (!retried && code === 0 && pids.length > 0 && pids.every((pid) => pid === ownGroup)) process.exit(0);
        retry();
      });
    } catch { retry(); }
  }
}
