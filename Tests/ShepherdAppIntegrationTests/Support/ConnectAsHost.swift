import Foundation
@testable import ShepherdApp
import ShepherdCore
import ShepherdRemote
import ShepherdTestSupport
import ShepherdSessions

/// A view model a test made itself, taking `scratch`'s server as its host as `ShepherdApp` does.
@MainActor
func connectAsHost(_ vm: ShepherdViewModel, to scratch: ScratchServer) async throws {
    let socket = scratch.dir.appendingPathComponent("h.sock").path, tokenURL = scratch.dir.appendingPathComponent("remote-token")
    try scratch.server.startLocalListener(path: socket, tokenURL: tokenURL)
    let connection = vm.connectLocalHost(socket: socket)
    try await eventuallyOnMain("the host's workspace", timeout: .seconds(30)) { connection.phase == .connected && vm.state == scratch.server.state }
}

/// A client of `scratch`'s local socket.
@MainActor
func connectedClient(of scratch: ScratchServer) async throws -> RemoteHostClient {
    let socket = scratch.dir.appendingPathComponent("h.sock").path
    try scratch.server.startLocalListener(path: socket)
    let client = RemoteHostClient(localSocket: socket)
    _ = try await client.connect(host: "", port: 0, token: "", clientName: "Shepherd")
    return client
}

/// A client of `scratch`, serving its host stores with these harness accounts.
@MainActor
func connectedAccountClient(of scratch: ScratchServer, claude: ClaudeAccountStore? = nil, codex: CodexAccountStore? = nil) async throws -> RemoteHostClient {
    let pi = scratch.server.pi
    HostStores(mcp: MCPStore(dependencies: .app(pi: pi, openURL: { _ in }, copy: { _ in })),
               subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: PiAuthStore(pi: pi), yourPi: YourPiModel(pi: pi),
               remoteSignIns: RemoteSignIns(), claude: claude ?? .app(), codex: codex ?? .app()).serve(on: scratch.server)
    return try await connectedClient(of: scratch)
}
