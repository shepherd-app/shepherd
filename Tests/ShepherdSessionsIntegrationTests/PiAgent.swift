import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// An RPC agent on a scratch server: the stub pi in its own pane, with its stdin logged.
struct PiAgent {
    let host: ScratchServer
    let agent: Agent
    let sessionID: SessionID
    let log: URL

    var server: SessionServer { host.server }

    /// `env` adds to the stub's environment (its `STUB_PI_STARTUP_*` options, for one).
    /// `cwd` is where the stub runs (the server's scratch directory unless a test needs a repository).
    /// `resuming`: the pi session the stub is launched to resume (`--session-id`).
    static func launch(on host: ScratchServer, env: [String: String] = [:], cwd: URL? = nil, resuming: String? = nil,
                       engine: AgentEngine? = nil, startup: AgentStartup? = nil) async throws -> PiAgent {
        let log = host.dir.appendingPathComponent("stdin-\(UUID().uuidString.prefix(6)).log")
        let directory = (cwd ?? host.dir).path
        let session = try await host.server.createSession(params: CreateSessionParams(
            cwd: directory, command: StubPi.command + (resuming.map { ["--session-id", $0] } ?? []),
            env: env.merging(["STUB_PI_LOG": log.path]) { $1 }, runtime: .rpc), resuming: resuming, startup: startup)
        let existing = host.server.state.spaces.first { $0.path == directory }
        let space = existing ?? Space(name: "rpc", path: directory)
        if existing == nil { try await host.server.addSpace(space) }
        let pane = LeafPane(sessionID: session.id, cwd: directory)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        var agent = Agent(name: "rpc", spaceID: space.id, tabID: tab.id, paneID: pane.id)
        agent.engine = engine
        try await host.server.addAgent(agent, withTab: tab)
        return PiAgent(host: host, agent: agent, sessionID: session.id, log: log)
    }

    /// Makes the pane the agent's own, as the app does: a move starts the new harness only into one.
    func bindPane() async throws {
        var tab = try #require(server.state.tabs.first { $0.id == agent.tabID })
        tab.layout = tab.layout.updatingLeaf(agent.paneID!) { $0.agentID = agent.id }
        try await server.updateTab(tab)
    }

    /// A history whose first message has a picture, for `STUB_PI_MESSAGES_FILE`.
    static func pictureHistory(in directory: URL) throws -> URL {
        let file = directory.appendingPathComponent("history.json")
        let history: [[String: Any]] = [
            ["role": "user", "content": [["type": "text", "text": "look"], ["type": "image", "data": ThreadImagesTests.png(side: 16).base64EncodedString(), "mimeType": "image/png"]], "timestamp": 1_733_234_000_000],
            ["role": "assistant", "content": [["type": "text", "text": "seen"]], "stopReason": "stop", "timestamp": 1_733_234_000_001],
        ]
        try JSONSerialization.data(withJSONObject: history).write(to: file)
        return file
    }

    func request(_ request: NativeThreadRequest) async throws -> NativeThreadResult {
        try await server.nativeThread(agentID: agent.id, request: request)
    }

    /// The first snapshot satisfying `condition`, polling until it appears.
    func snapshot(
        _ what: String = "the expected snapshot",
        timeout: Duration = .seconds(15),
        where condition: (NativeThreadSnapshot) -> Bool = { _ in true }
    ) async throws -> NativeThreadSnapshot {
        var match: NativeThreadSnapshot?
        try await eventually(what, timeout: timeout) {
            guard let value = try await request(.snapshot()).snapshotValue, condition(value) else { return false }
            match = value
            return true
        }
        return try #require(match)
    }

    /// Runs `body` on the agent's thread state, on the server queue.
    func thread<T>(_ body: @escaping (RPCThreadState) -> T) async throws -> T {
        let host = host, id = agent.id
        return try await host.server.enqueue { body(host.server.rpcThread(forAgent: id)!) }
    }

    /// Once no fold or read is due or in flight and no history check is outstanding.
    func historySettled() async throws {
        try await eventually("the history work to settle") { try await thread { !$0.historyWorkPending } }
    }

    /// Once pi has reported its session and history.
    func ready() async throws -> NativeThreadSnapshot {
        try await snapshot("the agent to bootstrap") { !$0.piSessionID.isEmpty && !$0.messages.isEmpty }
    }

    func send(_ text: String, delivery: NativeThreadDelivery = .followUp, images: [NativeImage]? = nil,
              operationID: UUID = UUID(), from s: NativeThreadSnapshot) async throws -> NativeThreadResult {
        try await request(.send(expectedSessionID: s.piSessionID, generation: s.generation, operationID: operationID,
                                text: text, delivery: delivery, images: images))
    }

    /// Every record the stub read from stdin, in order.
    func stdin(_ type: String? = nil) -> [[String: Any]] {
        guard let data = try? Data(contentsOf: log) else { return [] }
        return data.split(separator: UInt8(ascii: "\n"))
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
            .filter { type == nil || $0["type"] as? String == type }
    }

    /// The `count`-th stdin record of `type`, once the stub has read it.
    func waitForStdin(_ type: String, count: Int = 1) async throws -> [String: Any] {
        try await eventually("stdin record \(count) of \(type)") { stdin(type).count >= count }
        return stdin(type)[count - 1]
    }

    /// Releases one of the stub's "slow" turn pauses.
    func release(_ pause: Int) {
        FileManager.default.createFile(atPath: host.dir.appendingPathComponent("continue-\(pause)").path, contents: nil)
    }

    /// Lets the stub's `k`-th tool call (of a "tools:N" run) finish.
    func finishTool(_ k: Int) {
        FileManager.default.createFile(atPath: host.dir.appendingPathComponent("tool-\(k)").path, contents: nil)
    }

    /// Lets a "hold-settle" run settle.
    func releaseSettle() {
        FileManager.default.createFile(atPath: host.dir.appendingPathComponent("settle").path, contents: nil)
    }

    func queue(_ action: NativeQueueAction, operationID: UUID = UUID(), from s: NativeThreadSnapshot) async throws -> NativeThreadResult {
        try await request(.queue(expectedSessionID: s.piSessionID, generation: s.generation, operationID: operationID, action: action))
    }
}
