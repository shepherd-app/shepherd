import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// The background host's handoff to another build: it drains (keeps serving, exits once no agent
/// is busy, or at the cap) when its bundle changes on disk or a newer app asks over `host.sock`.
@Suite("Host drain", .integrationTimeLimit)
struct HostDrainTests {
    /// A host serving one thread in `status`.
    static func host(_ status: AgentStatus) async throws -> (ScratchServer, ShepherdState) {
        let h = try ScratchServer.fresh()
        let space = Fixture.space("acme-web")
        let state = Fixture.workspace([Fixture.agent(in: space, name: "Fix the checkout", status: status)], space: space)
        try await h.seed(state)
        return (h, state)
    }

    @Test(arguments: [AgentStatus.working, .blocked])
    func aBusyAgentKeepsADrainingHostUpUntilItSettles(_ status: AgentStatus) async throws {
        let (h, state) = try await Self.host(status)
        defer { h.stop() }
        let exited = Locked(false)
        let drain = await HostDrain(server: h.server, poll: .milliseconds(10)) { exited.withValue { $0 = true } }
        await drain.begin("test")
        #expect(await !h.server.quietForDrain)
        #expect(!exited.current, "the host keeps serving while its agent is \(status)")

        var settled = state
        settled.agents[0].status = .done
        try await h.seed(settled)
        try await eventually("the drained host to exit") { exited.current }
    }

    /// A drained host exits once its agents are done; the build that replaces it still shows each
    /// unseen completion as Done.
    @Test func anUnseenDoneSurvivesTheHostsRestart() async throws {
        let (h, state) = try await Self.host(.idle)
        let agentID = state.agents[0].id
        let client = try ExtensionClient(path: h.socketPath)
        for status in [AgentStatus.working, .done] {
            try client.send(.setAgentStatus(agentID: agentID, status: status))
            try await eventually("the agent to read \(status)") { h.server.state.agents.first?.status == status }
        }
        client.closeConnection()
        let completedAt = try #require(h.server.state.agents.first?.completedAt)
        h.stop(keepFiles: true)

        let next = try ScratchServer(dir: h.dir)
        defer { next.stop() }
        let agent = try #require(next.server.state.agents.first)
        #expect(agent.status == .done)
        #expect(agent.completedAt == completedAt && agent.completionSeen == false)
    }

    @Test func aDrainExitsAtItsCapWithAnAgentStillWorking() async throws {
        let (h, _) = try await Self.host(.working)
        defer { h.stop() }
        let exited = Locked(false)
        let drain = await HostDrain(server: h.server, cap: .zero, poll: .milliseconds(10)) { exited.withValue { $0 = true } }
        await drain.begin("test")
        try await eventually("the capped drain to exit") { exited.current }
    }

    /// An update's new app opens while the old host drains for a turn still running: it is let in, shown that turn, and asks
    /// for the drain again (which changes nothing) rather than waiting on the host's exit, which an agent can put off for hours.
    @Test func aDrainingHostStillServesTheNewAppWhileATurnRuns() async throws {
        let (h, state) = try await Self.host(.working)
        defer { h.stop() }
        let exited = Locked(false)
        let drain = await HostDrain(server: h.server, poll: .milliseconds(10)) { exited.withValue { $0 = true } }
        h.server.onDrainRequest = { Task { @MainActor in drain.begin("a newer app asked") } }
        await drain.begin("bundle version 949 is now 950")
        let tokenURL = h.dir.appendingPathComponent("remote-token")
        let path = h.dir.appendingPathComponent("h.sock").path
        try h.server.startLocalListener(path: path, tokenURL: tokenURL)

        let app = RemoteHostClient(localSocket: path)
        let shown = try await app.connect(host: "", port: 0, token: "", clientName: "Shepherd", shouldDrainLocalHost: { _, _ in true })
        defer { app.disconnect() }
        #expect(shown.agents.map(\.id) == state.agents.map(\.id), "the new app is shown the draining host's threads")
        #expect(shown.agents.first?.status == .working)
        #expect(await drain.draining && !exited.current, "the turn keeps running and the host is still up")
        try await app.drain()
    }

    /// An update doesn't wait for a working agent to finish: once the host drains, its status connection hears so, a park at a
    /// boundary its recovery resumes is held (never answered) and counts as quiet, so the drained host exits; Stop's idle
    /// report takes the park back. The pi that holds is the status extension's to stop (update-park.test.mjs).
    @Test func aDrainingHostParksAWorkingAgentAndExitsWithIt() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        let idle = try await pi.ready()
        _ = try await pi.send("slow", from: idle)
        let working = try await pi.snapshot { $0.running && !$0.provisional.isEmpty }
        let piSessionID = try #require(working.piSessionID)
        let agentID = pi.agent.id
        // The agent's status extension: it reports work, then offers a boundary.
        let status = try ExtensionClient(path: h.socketPath)
        defer { status.closeConnection() }
        try status.send(.setAgentStatus(agentID: agentID, status: .working))
        try await eventually("the agent to read working") { h.server.state.agents.first { $0.id == agentID }?.status == .working }
        // A host that isn't draining answers at once.
        try status.send(.parkForUpdate(id: 1, agentID: agentID, piSessionID: piSessionID))
        #expect(try status.readReply() == .ok(id: 1))

        let exited = Locked(false)
        let drain = await HostDrain(server: h.server, poll: .milliseconds(10)) { exited.withValue { $0 = true } }
        await drain.begin("bundle version 965 is now 970")
        #expect(try status.readReply() == .drainingForUpdate)
        #expect(await !h.server.quietForDrain, "a working agent that hasn't parked holds the drain")

        try status.send(.parkForUpdate(id: 2, agentID: agentID, piSessionID: piSessionID))
        // A stale boundary is answered in order behind it: the park before it got no answer.
        try status.send(.nativeQueueBoundary(id: 3, agentID: agentID, piSessionID: "stale", expiresAt: 0))
        guard case .error(3, "stale_boundary", _) = try status.readReply() else { Issue.record("the park was answered"); return }
        try await eventually("the parked host to exit") { exited.current }
        #expect(h.server.state.agents.first { $0.id == agentID }?.status == .working, "parked, not finished")
        #expect(try AgentRecoveryStore(directory: h.dir.appendingPathComponent("agent-recovery")).checkpoint(for: agentID)?.active == true,
                "the next build resumes the turn")

        try status.send(.setAgentStatus(agentID: agentID, status: .idle))
        try status.send(.setAgentStatus(agentID: agentID, status: .working))
        try await eventually("Stop's idle to take the park back") { await !h.server.quietForDrain }
    }

    /// A park is only for a turn the next build resumes: one with a helper still running (it would end with its parent's pi) is
    /// answered, and the agent carries on.
    @Test func aDrainingHostAnswersAParkItCannotResume() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        let idle = try await pi.ready()
        _ = try await pi.send("slow", from: idle)
        let working = try await pi.snapshot { $0.running && !$0.provisional.isEmpty }
        let status = try ExtensionClient(path: h.socketPath)
        defer { status.closeConnection() }
        try status.send(.setAgentChildren(agentID: pi.agent.id, children: [ChildRun(runID: "r1", label: "reviewer", state: "running")]))
        let drain = await HostDrain(server: h.server, poll: .milliseconds(10)) {}
        await drain.begin("test")
        try status.send(.parkForUpdate(id: 1, agentID: pi.agent.id, piSessionID: try #require(working.piSessionID)))
        #expect(try status.readReply() == .ok(id: 1))
        try status.send(.parkForUpdate(id: 2, agentID: pi.agent.id, piSessionID: "another-session"))
        #expect(try status.readReply() == .ok(id: 2))
    }

    @Test func onlyTheLocalAppMayAskTheHostToDrain() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let asked = Locked(0)
        h.server.onDrainRequest = { asked.withValue { $0 += 1 } }
        let tokenURL = h.dir.appendingPathComponent("remote-token")
        let path = h.dir.appendingPathComponent("h.sock").path
        try h.server.startLocalListener(path: path, tokenURL: tokenURL)
        let port = try h.server.startRemoteListener(port: 0, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)

        let app = RemoteHostClient(localSocket: path)
        _ = try await app.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        defer { app.disconnect() }
        #expect(app.capabilities.contains(RemoteProtocol.hostDrainCapability))
        try await app.drain()
        try await eventually("the host to be asked to drain") { asked.current == 1 }

        let phone = RemoteHostClient()
        _ = try await phone.connect(host: "127.0.0.1", port: port, token: token, clientName: "iPhone")
        defer { phone.disconnect() }
        #expect(!phone.capabilities.contains(RemoteProtocol.hostDrainCapability))
        await #expect(throws: RemoteHostClientError.self) { try await phone.drain() }
        #expect(asked.current == 1, "a paired device never drains the host")
    }

    @Test func theWatchSeesTheBundleReplacedOrRemoved() async throws {
        let dir = try makeScratchDirectory("bundle")
        defer { try? FileManager.default.removeItem(at: dir) }
        func bundle(_ name: String, version: String) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let contents = url.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try (["CFBundleVersion": version] as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
            return url
        }
        let app = try bundle("Acme.app", version: "100")
        #expect(BundleVersionWatch.version(of: app) == "100")

        // Sparkle's way: the new bundle is moved over the old one.
        let seen = Locked<[String?]>([])
        let watch = BundleVersionWatch(bundle: app, running: "100", every: .seconds(3600)) { version in
            seen.withValue { $0.append(version) }
        }
        defer { watch.cancel() }
        let update = try bundle("Update.app", version: "101")
        _ = try FileManager.default.replaceItemAt(app, withItemAt: update)
        try await eventually("the watch to see the new build") { seen.current == ["101"] }

        // Moved to the Trash: the bundle is gone.
        let gone = Locked<[String?]>([])
        let trashed = BundleVersionWatch(bundle: app, running: "101", every: .seconds(3600)) { version in
            gone.withValue { $0.append(version) }
        }
        defer { trashed.cancel() }
        try FileManager.default.moveItem(at: app, to: dir.appendingPathComponent("Trash.app"))
        try await eventually("the watch to see the bundle gone") { gone.current == [nil] }
    }
}
