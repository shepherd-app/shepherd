import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite(.integrationTimeLimit)
struct OrchestratorRetirementTests {
    private func assign(_ host: ScratchServer, reader: Agent, opening: UUID?) async throws -> AgentID {
        let now = Date(), worker = AgentID(), owner = AgentID(), space = reader.spaceID
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Target", brief: "Build", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "target", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Built", pullRequest: nil, at: now)
        try lead.add(.init(title: "Review", brief: "Read", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(2, thread: reader.id, branch: "review", reviewToken: opening, at: now)
        _ = lead.started(2, thread: reader.id, model: nil)
        if opening == nil { try lead.settle(2, .done, note: "Done", at: now) }
        let pane = LeafPane(cwd: host.dir.path, agentID: owner)
        let tab = Tab(spaceID: space, order: 1, layout: .leaf(pane))
        var agent = Agent(id: owner, name: "Lead", spaceID: space, tabID: tab.id, paneID: pane.id)
        agent.orchestrator = lead
        try await host.server.addAgent(agent, withTab: tab)
        return owner
    }

    @Test func clientCannotBorrowOpeningIDOrReviewText() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host)
        let ready = try await pi.ready()
        let id = try #require(UUID(uuidString: pi.agent.id.rawValue))
        // Deliberately collide even with the host token. No trusted dispatch was sent.
        let owner = try await assign(host, reader: pi.agent, opening: id)
        let sent = try await pi.send("tools:0 private", operationID: id, from: ready)
        #expect(sent == .accepted(operationID: id))
        try await eventually("client reply") {
            try await pi.thread { !$0.running && $0.operationsByEntry.values.contains(id) }
        }
        await host.server.flushReviewReports()
        let item = try #require(host.server.state.agents.first { $0.id == owner }?.orchestrator?[2])
        #expect(item.reviewOperations == [id] && item.state == .working)
        let reports = OrchestratorReports(root: host.dir, owner: owner, archive: try #require(item.reviewArchive))
        #expect(!FileManager.default.fileExists(atPath: reports.directory.path))
    }

    @Test func museBackgroundWaitDrainsHostQueueOnlyAfterKeepingFirstPass() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host)
        let ready = try await pi.ready()
        let reader = pi.agent.id, first = UUID(), second = UUID(), now = Date()
        let owner = try await assign(host, reader: pi.agent, opening: first)
        let opening = try #require(OpeningPrompt("stall-review-pass", agentID: reader))
        await host.server.sendOpeningPrompt(opening, sessionID: pi.sessionID, review: .init(thread: reader, token: first))
        try await eventually("opening consumed") {
            try await pi.thread { $0.running && $0.operationsByEntry.values.contains(opening.operationID) }
        }
        func send(_ token: UUID) async throws {
            try await host.server.commitStateOffQueue { state in
                let index = try #require(state.agents.firstIndex { $0.id == owner })
                try state.agents[index].orchestrator?.reserveReviewSend(reader, token: token)
            }
            let sent = await host.server.pushMessage(toAgent: reader, text: "next", wake: nil, review: token)
            #expect(sent)
            try await host.server.commitStateOffQueue { state in
                let index = try #require(state.agents.firstIndex { $0.id == owner })
                state.agents[index].orchestrator?.resolveReviewSend(reader, token: token, accepted: sent, at: now)
            }
        }
        func work() throws -> OrchestratorWork {
            try #require(host.server.state.agents.first { $0.id == owner }?.orchestrator?[2])
        }
        let edited = UUID(), deleted = UUID()
        try await send(edited)
        _ = try await pi.queue(.edit(id: edited, text: "personal"), from: ready)
        #expect(try work().reviewOperations == [first])
        _ = try await pi.queue(.delete(id: edited), from: ready)
        try await send(deleted)
        _ = try await pi.queue(.delete(id: deleted), from: ready)
        #expect(try work().reviewOperations == [first])
        try await send(second)
        #expect(try work().reviewOperations == [first, second])

        // Real MSP projection and RPC decoding. The stub holds the transport open;
        // only the host knows about the next message when Muse starts waiting.
        let config = try MuseConfiguration(environment: [
            "SHEPHERD_MUSE_HOME": host.dir.appendingPathComponent("muse").path,
            "SHEPHERD_MUSE_BINARY": "/fixture/muse", "SHEPHERD_MUSE_SESSION": "test",
            "SHEPHERD_MUSE_MODEL": "spark"
        ], cwd: host.dir.path)
        let bridge = try MuseBridge(configuration: config, host: { frame in
            let event = try JSONDecoder().decode(RPCEvent.self, from: JSONSerialization.data(withJSONObject: frame))
            host.server.queue.sync { host.server.rpcThread(forAgent: reader)?.handle(event) }
        }, server: { _ in })
        try bridge.history.bind("native")
        try bridge.event("turn/started", ["turnId": "t1"])
        try bridge.event("item/started", ["item": [
            "kind": "toolCall", "itemId": "m", "turnId": "t1", "tool": "monitor", "callId": "watch",
            "status": "inProgress", "args": #"{"command":"unused","description":"monitor"}"#
        ]])
        try bridge.event("item/completed", ["item": ["kind": "agentMessage", "turnId": "t1", "itemId": "first", "text": "first finding"]])
        #expect(bridge.queued.isEmpty)
        try bridge.event("turn/completed", ["turnId": "t1", "terminal": "completed"])
        #expect(bridge.waitingOn != nil)
        let request = try await pi.waitForStdin("prompt", count: 2)
        #expect(request["message"] as? String == "next")
        try bridge.event("turn/started", ["turnId": "t2"])
        try bridge.event("item/completed", ["item": ["kind": "userMessage", "turnId": "t2", "itemId": "input", "text": "next"]])
        try bridge.event("item/completed", ["item": ["kind": "agentMessage", "turnId": "t2", "itemId": "second", "text": "second finding"]])
        try bridge.event("turn/completed", ["turnId": "t2", "terminal": "completed"])
        await host.server.flushReviewReports()
        let item = try work()
        #expect(item.state == .done && item.reviewOperations == nil)
        let reports = OrchestratorReports(root: host.dir, owner: owner, archive: try #require(item.reviewArchive))
        let page = try reports.page(work: item, number: 1, offset: 0)
        #expect(page.count == 2 && page.text == "first finding")
        #expect(try reports.page(work: item, number: 2, offset: 0).text == "second finding")
    }

    @Test(arguments: ["items", "pending", "corrupt"])
    func offlineRetirementPreservesUnreadInput(kind: String) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let space = Fixture.space(path: host.dir.path)
        try await host.server.addSpace(space)
        let (agent, tab) = Fixture.agent(in: space)
        try await host.server.addAgent(agent, withTab: tab)
        let owner = try await assign(host, reader: agent, opening: nil)
        let item = try #require(host.server.state.agents.first { $0.id == owner }?.orchestrator?[2])
        let retirement = OrchestratorRetirement(owner: owner, work: item, agent: agent)
        let store = AgentRecoveryStore(directory: host.dir.appendingPathComponent("agent-recovery"))
        let input = RPCThreadState.QueueItem(entry: .init(id: UUID(), text: "private", sentAt: 1), images: [])
        try store.save(.init(sessionID: "test", active: false, items: kind == "items" ? [input] : [],
                             pending: kind == "pending" ? [input] : [], paused: true, mode: .oneAtATime), for: agent.id)
        let file = store.file(for: agent.id)
        if kind == "corrupt" { try Data("{".utf8).write(to: file) }
        let prior = try Data(contentsOf: file)
        await #expect(throws: OrchestratorRefusal.self) { try await host.server.deleteAgent(agent.id, retirement: retirement) }
        #expect(host.server.state.agents.contains { $0.id == agent.id })
        #expect(try Data(contentsOf: file) == prior)
    }

    @Test(arguments: ["edit", "commit"])
    func scratchCheckoutChangesInvalidateRetirement(kind: String) throws {
        let repo = try makeScratchRepo()
        defer { try? FileManager.default.removeItem(at: repo) }
        let root = try makeScratchDirectory("review-checkout")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("linked")
        try git(["worktree", "add", "-b", "review", path.path], in: repo)
        let proof = try GitWorktree.AutomaticClose(repo: repo.path, path: path.path, branch: "review", pushedHead: "")
        let file = path.appendingPathComponent("README.md")
        try "new work".write(to: file, atomically: true, encoding: .utf8)
        if kind == "commit" { try git(["commit", "-am", "unpushed"], in: path) }
        #expect(throws: GitWorktree.Failure.self) { try proof.validate() }
        // Even when a new branch makes the new commit safe in isolation, the proof is stale.
        if kind == "commit" {
            try git(["branch", "other"], in: path)
            #expect(throws: GitWorktree.Failure.self) { try proof.validate() }
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "new work")
    }
}
