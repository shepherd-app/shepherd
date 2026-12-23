import * as net from "node:net";

// Stand-in owning host for extension tests: it accepts connections and reads nothing.
export async function projectConfigHost(path) {
  const sockets = new Set();
  const server = net.createServer((socket) => {
    sockets.add(socket); socket.on("close", () => sockets.delete(socket)); socket.on("error", () => {});
    socket.resume();
  });
  await new Promise((resolve) => server.listen(path, resolve));
  return { async close() { for (const socket of sockets) socket.destroy(); await new Promise((resolve) => server.close(resolve)); } };
}
