// A stand-in pi, an environment swap and a stand-in Shepherd socket for the extension tests.
import * as fs from "node:fs";
import * as net from "node:net";
import * as os from "node:os";
import * as path from "node:path";

/** A pi stand-in: the handlers and tools the extension registers. */
export function fakePi() {
  const handlers = {};
  const tools = new Map();
  return {
    handlers, tools,
    api: { on: (name, handler) => { (handlers[name] ??= []).push(handler); }, registerTool: (tool) => tools.set(tool.name, tool) },
  };
}

/** Runs `body`, sync or async, with each of `keys` set to `values[key]` (unset when undefined). */
export function withEnv(keys, values, body) {
  const saved = keys.map((key) => process.env[key]);
  for (const key of keys) {
    if (values[key] === undefined) delete process.env[key]; else process.env[key] = values[key];
  }
  const restore = () => keys.forEach((key, index) => {
    if (saved[index] === undefined) delete process.env[key]; else process.env[key] = saved[index];
  });
  let result;
  try {
    result = body();
  } catch (error) {
    restore();
    throw error;
  }
  if (result && typeof result.then === "function") return result.finally(restore);
  restore();
  return result;
}

/**
 * A stand-in Shepherd on a unix socket in a new temporary directory. `frames` holds `record(frame, conn)` for every
 * frame in arrival order, and `answer(frame, { socket, conn, dir })` returns its reply (the frame's id is added),
 * or nothing to leave it unanswered.
 */
export async function fakeShepherd(prefix, answer, record = (frame) => frame) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  const socketPath = path.join(dir, "s");
  const frames = [];
  const sockets = [];
  const server = net.createServer((socket) => {
    const conn = sockets.push(socket) - 1;
    let buffer = "";
    socket.setEncoding("utf8");
    socket.on("error", () => {});
    socket.on("data", (chunk) => {
      buffer += chunk;
      for (let at = buffer.indexOf("\n"); at >= 0; at = buffer.indexOf("\n")) {
        const frame = JSON.parse(buffer.slice(0, at));
        buffer = buffer.slice(at + 1);
        frames.push(record(frame, conn));
        const reply = answer(frame, { socket, conn, dir });
        if (reply) socket.write(JSON.stringify({ id: frame.id, ...reply }) + "\n");
      }
    });
  });
  await new Promise((resolve) => server.listen(socketPath, resolve));
  const close = async () => {
    for (const socket of sockets) socket.destroy();
    await new Promise((resolve) => server.close(resolve));
    fs.rmSync(dir, { recursive: true, force: true });
  };
  return { dir, socketPath, frames, sockets, close };
}
