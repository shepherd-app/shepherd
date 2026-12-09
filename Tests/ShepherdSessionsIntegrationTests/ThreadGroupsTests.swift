import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A thread's group, set from the app over `host.sock` as from a phone or another Mac (`RemoteAgentAction.setGroup`): the host keeps it on
/// the thread and sends it with the state, and takes it off again.
@Suite("Thread groups", .integrationTimeLimit)
struct ThreadGroupsTests {
    @Test func theHostKeepsAThreadsGroupAndSendsIt() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        await MainActor.run {
            host.server.serveThreads(ThreadHosting(defaults: {
                ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                       worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
            }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        }
        let socket = host.dir.appendingPathComponent("h.sock").path, tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: socket, tokenURL: tokenURL)
        let pi = try await PiAgent.launch(on: host)
        let app = RemoteHostClient(localSocket: socket)
        let pushed = Locked<ShepherdState?>(nil)
        app.onStateChanged = { state in pushed.withValue { $0 = state } }
        _ = try await app.connect(host: "", port: 0, token: try String(contentsOf: tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), clientName: "Shepherd")
        defer { app.disconnect() }
        #expect(app.capabilities.contains(RemoteProtocol.threadGroupsExperimentCapability))
        // `threadGroups.v1` is offered while the experiment is on, and the client hears it switch.
        #expect(!app.capabilities.contains(RemoteProtocol.threadGroupsCapability))
        host.server.setThreadGroupsEnabled(true)
        try await eventually("the host offers thread groups") { app.capabilities.contains(RemoteProtocol.threadGroupsCapability) }

        try await app.agentAction(agentID: pi.agent.id, action: .setGroup(ThreadGroup(id: "launch", name: "  Checkout launch ")))
        #expect(host.server.state.agents.first { $0.id == pi.agent.id }?.group == ThreadGroup(id: "launch", name: "Checkout launch"))
        try await eventually("the client's state carries the group") {
            pushed.current?.agents.first { $0.id == pi.agent.id }?.group?.name == "Checkout launch"
        }

        await #expect(throws: (any Error).self) {
            try await app.agentAction(agentID: pi.agent.id, action: .setGroup(ThreadGroup(id: "launch", name: " ")))
        }
        #expect(host.server.state.agents.first { $0.id == pi.agent.id }?.group?.name == "Checkout launch", "a blank name changes nothing")

        try await app.agentAction(agentID: pi.agent.id, action: .setGroup(nil))
        #expect(host.server.state.agents.first { $0.id == pi.agent.id }?.group == nil)

        host.server.setThreadGroupsEnabled(false)
        try await eventually("the host stops offering thread groups") { !app.capabilities.contains(RemoteProtocol.threadGroupsCapability) }
    }

    /// `agent_group`: refused while Thread groups is off; on, it groups this Mac's threads, joins the group a thread here already has by
    /// that name, and takes them out again.
    @Test func anAgentGroupsThreadsOnlyWhileThreadGroupsIsOn() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Fixture.space()
        let caller = Fixture.agent(in: space, name: "lead"), ci = Fixture.agent(in: space, name: "ci"), notes = Fixture.agent(in: space, name: "notes")
        try await h.seed(Fixture.workspace([caller, ci, notes], space: space))
        let client = try ExtensionClient(path: h.socketPath)
        func group(_ id: AgentID) -> ThreadGroup? { h.server.state.agents.first { $0.id == id }?.group }

        try client.send(.groupAgents(id: 1, agentID: caller.agent.id, targetAgentIDs: [], name: "Checkout launch"))
        guard case .error(1, "unsupported", _) = try await client.reply() else { Issue.record("grouped with the experiment off"); return }
        #expect(group(caller.agent.id) == nil)

        h.server.setThreadGroupsEnabled(true)
        try client.send(.groupAgents(id: 2, agentID: caller.agent.id, targetAgentIDs: [], name: " Checkout launch "))
        guard case .ok(2) = try await client.reply() else { Issue.record("no group for the caller"); return }
        let launch = try #require(group(caller.agent.id))
        #expect(launch.name == "Checkout launch")

        try client.send(.groupAgents(id: 3, agentID: caller.agent.id, targetAgentIDs: [ci.agent.id, notes.agent.id], name: "checkout LAUNCH"))
        guard case .ok(3) = try await client.reply() else { Issue.record("the others weren't grouped"); return }
        #expect(group(ci.agent.id) == launch && group(notes.agent.id) == launch, "they join the group already here")

        try client.send(.groupAgents(id: 4, agentID: caller.agent.id, targetAgentIDs: [notes.agent.id], name: nil))
        guard case .ok(4) = try await client.reply() else { Issue.record("not ungrouped"); return }
        #expect(group(notes.agent.id) == nil && group(ci.agent.id) == launch)
    }
}
