import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Another agent's message through the host: queued with its card while the thread works,
/// landed with it when pi reads it, and still the agent's after a restart. A person's paste
/// of the same framed words never earns the card, and an edit can't transfer it.
@Suite("Agent message delivery", .integrationTimeLimit)
struct AgentMessageDeliveryTests {
    /// The record as a turn-boundary delivery stamps it: the same sender and words, known not a steer.
    private func boundary(_ agent: NativeAgentMessage) -> NativeAgentMessage {
        var stamped = agent
        stamped.isSteer = false
        return stamped
    }

    /// One steer request over the socket and its reply. A refused attempt has no side effects.
    private func steered(_ client: ExtensionClient, _ sender: AgentID, _ target: AgentID, id: Int) async throws -> ExtensionReply {
        try client.send(.coordinateAgent(id: id, agentID: sender, targetAgentID: target,
                                         request: .init(operation: .steer, text: "hold the release")))
        return try await client.reply()
    }

    @Test func aQueuedAgentMessageKeepsItsCardWhileAnIdenticalPasteHasNone() async throws {
        let t = try ThreadEventTests.Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let sent = AgentMessageFraming.framedMessage(from: "Release", senderID: "agent-1", "rerun the tests")
        let agentID = UUID(), pasteID = UUID()
        await withCheckedContinuation { done in
            t.queue.async {
                t.state.handle(.agentStart)
                t.state.send(id: agentID, text: sent.text, delivery: .followUp, images: [], agentMessage: sent.agent) { _ in }
                t.state.send(id: pasteID, text: sent.text, delivery: .followUp, images: []) { _ in }
                done.resume()
            }
        }
        let queued: [NativeQueuedMessage] = await withCheckedContinuation { done in
            t.queue.async { done.resume(returning: t.state.items.map(\.presented)) }
        }
        #expect(queued.map(\.id) == [agentID, pasteID])
        #expect(queued.first?.agentMessage == boundary(sent.agent))
        #expect(queued.last?.agentMessage == nil)
        let editAgent: NativeThreadResult = await withCheckedContinuation { done in
            t.queue.async { t.state.perform(.edit(id: agentID, text: sent.text), operationID: UUID()) { done.resume(returning: $0) } }
        }
        #expect(editAgent.failureCode == "read_only")
        let editPaste: NativeThreadResult = await withCheckedContinuation { done in
            t.queue.async { t.state.perform(.edit(id: pasteID, text: sent.text), operationID: UUID()) { done.resume(returning: $0) } }
        }
        #expect(editPaste.failureCode == nil)
        let kept: [NativeQueuedMessage] = await withCheckedContinuation { done in
            t.queue.async { done.resume(returning: t.state.items.map(\.presented)) }
        }
        #expect(kept.first?.text == sent.text && kept.first?.agentMessage == boundary(sent.agent))
        #expect(kept.last?.agentMessage == nil)
    }

    @Test func onlyASteerDeliveryReadsAsOne() async throws {
        let t = try ThreadEventTests.Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let note = AgentMessageFraming.framedMessage(from: "Release", senderID: "agent-1", "rerun the tests")
        let held = AgentMessageFraming.framedMessage(from: "Docs", senderID: "agent-2", "hold the release")
        let noteID = UUID(), heldID = UUID()
        await withCheckedContinuation { done in
            t.queue.async {
                t.state.handle(.agentStart)
                t.state.send(id: UUID(), text: "mine first", delivery: .followUp, images: []) { _ in }
                t.state.send(id: noteID, text: note.text, delivery: .followUp, images: [], agentMessage: note.agent) { _ in }
                t.state.send(id: heldID, text: held.text, delivery: .steer, images: [], agentMessage: held.agent) { _ in }
                done.resume()
            }
        }
        let queued: [NativeQueuedMessage] = await withCheckedContinuation { done in
            t.queue.async { done.resume(returning: t.state.items.map(\.presented)) }
        }
        #expect(queued.count == 3)
        #expect(queued.first { $0.id == noteID }?.agentMessage?.isSteer == false)
        #expect(queued.first { $0.id == heldID }?.agentMessage?.isSteer == true)
        // A steer request overtaken by a settle reads at the boundary.
        let settled = try await drained(items: [
            RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: UUID(), text: held.text, sentAt: 1),
                                     images: [], agentMessage: held.agent),
        ], mode: .oneAtATime)
        #expect(settled.agentMessage?.isSteer == false)
    }

    @Test func steeringAnAgentMessageFlipsItsKindAndBack() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host, engine: .kestrel)
        _ = try await pi.send("tools:1 build", from: try await pi.ready())
        _ = try await pi.snapshot { $0.running && $0.provisional.contains { $0.toolCallID != nil && $0.status == "running" } }
        let sent = AgentMessageFraming.framedMessage(from: "Docs", senderID: AgentID().rawValue, "hold the release")
        #expect(await host.server.pushMessage(toAgent: pi.agent.id, text: sent.text, agentMessage: sent.agent))
        var snap = try await pi.snapshot { $0.queue?.items.count == 1 }
        let id = try #require(snap.queue?.items.first?.id)
        #expect(snap.queue?.items.first?.agentMessage == boundary(sent.agent))
        #expect(try await pi.queue(.steer(ids: [id]), from: snap).failureCode == nil)
        snap = try await pi.snapshot { $0.queue?.items.first?.state == .steering }
        #expect(snap.queue?.items.first?.agentMessage?.isSteer == true)
        #expect(try await pi.queue(.unsteer(id: id), from: snap).failureCode == nil)
        snap = try await pi.snapshot { $0.queue?.items.first?.state == .queued }
        #expect(snap.queue?.items.first?.agentMessage == boundary(sent.agent))
        pi.finishTool(1)
        let landed = try await pi.snapshot("steered delivery") { !$0.running && $0.messages.contains { $0.agentMessage != nil } }
        #expect(landed.messages.first { $0.agentMessage != nil }?.agentMessage == boundary(sent.agent))
    }

    @Test func aDirectSteerIntoARunningTurnReadsAsOne() async throws {
        let t = try ThreadEventTests.Thread()
        defer { t.stop() }
        _ = try await t.ready()
        let sent = AgentMessageFraming.framedMessage(from: "Docs", senderID: "agent-2", "hold the release")
        let landed: NativeQueuedMessage? = await withCheckedContinuation { done in
            t.queue.async {
                t.state.handle(.agentStart)
                t.state.send(id: UUID(), text: sent.text, delivery: .steer, images: [], agentMessage: sent.agent) { _ in }
                done.resume(returning: t.state.items.map(\.presented).first)
            }
        }
        #expect(landed?.state == .steering && landed?.agentMessage?.isSteer == true)
    }

    @Test func aSteeredAgentMessageLandsInTheTurnThatReadIt() async throws {
        let t = try ThreadEventTests.Thread(bootstrap: false)
        defer { t.stop() }
        let sent = AgentMessageFraming.framedMessage(from: "Release", senderID: "agent-1", reference: "W1", "rerun the tests")
        var steeredAgent = sent.agent
        steeredAgent.isSteer = true
        let rows: [NativeThreadMessage] = await withCheckedContinuation { done in
            t.queue.async {
                t.state.items = [
                    .init(entry: NativeQueuedMessage(id: UUID(), text: sent.text, sentAt: 1, state: .steering),
                          images: [], agentMessage: steeredAgent),
                    .init(entry: NativeQueuedMessage(id: UUID(), text: sent.text, sentAt: 2, state: .steering),
                          images: []),
                ]
                t.state.userMessageStarted(RPCMessage(role: "user", content: [.text(sent.text)], timestamp: 1000))
                t.state.userMessageStarted(RPCMessage(role: "user", content: [.text(sent.text)], timestamp: 1001))
                done.resume(returning: t.state.live.map(\.value).filter { $0.role == "user" })
            }
        }
        #expect(rows.count == 2)
        #expect(rows.first?.agentMessage == steeredAgent && rows.first?.origin == .steered)
        #expect(rows.first?.agentMessage?.isSteer == true && rows.first?.agentMessage?.reference == "W1")
        #expect(rows.last?.agentMessage == nil && rows.last?.origin == .steered)
        let origins: [String: ThreadOriginStore.Record] = await withCheckedContinuation { done in
            t.queue.async { done.resume(returning: t.state.origins) }
        }
        #expect(origins["user:1000"]?.agentMessage == steeredAgent)
        #expect(origins["user:1001"]?.agentMessage == nil)
        #expect(origins["user:1000"]?.operationID != nil && origins["user:1001"]?.operationID != nil)
    }

    @Test func onlyASingleDeliveryKeepsTheCard() async throws {
        let sent = AgentMessageFraming.framedMessage(from: "Release", senderID: "agent-1", "rerun the tests")
        let agentItem = RPCThreadState.QueueItem(
            entry: NativeQueuedMessage(id: UUID(), text: sent.text, sentAt: 1), images: [], agentMessage: sent.agent)
        let personItem = RPCThreadState.QueueItem(
            entry: NativeQueuedMessage(id: UUID(), text: "my own words", sentAt: 2), images: [])
        let joined = try await drained(items: [agentItem, personItem], mode: .all)
        #expect(joined.agentMessage == nil)
        #expect(joined.parts?.count == 2)
        let single = try await drained(items: [agentItem], mode: .oneAtATime)
        #expect(single.agentMessage == boundary(sent.agent))
        #expect(single.parts == nil)
        #expect(single.pending?.agentMessage == boundary(sent.agent))
    }

    private func drained(items: [RPCThreadState.QueueItem], mode: NativeQueueMode)
        async throws -> (agentMessage: NativeAgentMessage?, parts: [NativeQueuePart]?, pending: NativeThreadMessage?) {
        let t = try ThreadEventTests.Thread()
        defer { t.stop() }
        _ = try await t.ready()
        return await withCheckedContinuation { done in
            t.queue.async {
                t.state.modeOverride = mode
                t.state.items = items
                t.state.drainIfReady()
                let dispatch = t.state.dispatches.first
                let pending = t.state.live.map(\.value).first { $0.operationID == dispatch?.id }
                done.resume(returning: (dispatch?.agentMessage, dispatch?.parts, pending))
            }
        }
    }

    /// Stub RPC on both paths: pi's extension receipt and the other harnesses' direct delivery.
    @Test(arguments: [AgentEngine.pi, .kestrel])
    func onlyTheHostDeliveryShowsTheAgentCard(engine: AgentEngine) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host, engine: engine)
        _ = try await pi.ready()
        #expect(pi.agent.engine == engine)
        let sent = AgentMessageFraming.framedMessage(from: "Release", senderID: AgentID().rawValue, "rerun the tests")
        let id = pi.agent.id
        if engine == .pi {
            let client = try ExtensionClient(path: host.socketPath)
            defer { client.closeConnection() }
            try client.send(.helloAgent(agentID: id))
            try await eventually("extension registration") {
                await host.server.pushMessage(toAgent: id, text: sent.text, agentMessage: sent.agent)
            }
            guard case .message(let delivery, let words, .task) = try client.readReply() else {
                Issue.record("Missing agent delivery")
                return
            }
            #expect(words == sent.text)
            try client.send(.peerMessageReceived(agentID: id, deliveryID: delivery))
            _ = try await pi.waitForStdin("prompt")
        } else {
            #expect(await host.server.pushMessage(toAgent: id, text: sent.text, agentMessage: sent.agent))
        }
        let delivered = try await pi.snapshot("agent delivery") { !$0.running && $0.messages.contains { $0.agentMessage == boundary(sent.agent) } }
        let row = try #require(delivered.messages.first { $0.agentMessage == boundary(sent.agent) })
        #expect(row.blocks.first?.text == sent.text && row.origin == nil)
        // A fresh history projection proves the same row from the host's origins.
        host.server.originStore.flush()
        var reopened = delivered.messages
        for index in reopened.indices {
            reopened[index].agentMessage = nil
            reopened[index].operationID = nil
        }
        let records = Dictionary(host.server.originStore.loadSession(sessionID: delivered.piSessionID).entries.map { ($0.id, $0.record) },
                                 uniquingKeysWith: { $1 })
        for index in reopened.indices where reopened[index].role == "user" {
            reopened[index].restoreDelivery(operation: records[reopened[index].entryID]?.operationID,
                                            batch: records[reopened[index].entryID]?.workReportBatch,
                                            agent: records[reopened[index].entryID]?.agentMessage)
        }
        let restored = try #require(reopened.first { $0.agentMessage == boundary(sent.agent) })
        #expect(restored.operationID == row.operationID)
        // The person's identical paste stays the person's.
        _ = try await pi.send(sent.text, from: delivered)
        let pasted = try await pi.snapshot("pasted prompt") { snapshot in
            !snapshot.running && snapshot.messages.filter { $0.role == "user" && $0.blocks.first?.text == sent.text }.count == 2
        }
        #expect(pasted.messages.filter { $0.agentMessage == boundary(sent.agent) }.count == 1)
        #expect(pasted.messages.last { $0.role == "user" }?.agentMessage == nil)
    }

    @Test func anAgentCardSurvivesBusyQueueingAndARestart() async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h, engine: .kestrel)
        _ = try await pi.send("tools:1 build", from: try await pi.ready())
        let running = try await pi.snapshot { $0.running && $0.provisional.contains { $0.toolCallID != nil && $0.status == "running" } }
        let sent = AgentMessageFraming.framedMessage(from: "Release", senderID: AgentID().rawValue, "rerun the tests")
        #expect(await h.server.pushMessage(toAgent: pi.agent.id, text: sent.text, agentMessage: sent.agent))
        let queued = try await pi.snapshot { $0.queue?.items.count == 1 }
        #expect(queued.queue?.items.first?.agentMessage == boundary(sent.agent))
        pi.finishTool(1)
        let delivered = try await pi.snapshot("queued delivery") {
            !$0.running && $0.messages.contains { $0.agentMessage == boundary(sent.agent) }
        }
        let row = try #require(delivered.messages.first { $0.agentMessage == boundary(sent.agent) })
        let stamp = try #require(row.timestamp)
        let messages = h.dir.appendingPathComponent("messages.json")
        let rows = delivered.messages.filter { ($0.role == "user" || $0.role == "assistant") && $0.timestamp != nil }.map {
            ["role": $0.role, "content": $0.blocks.filter { $0.kind == .text }.map(\.text).joined(),
             "timestamp": $0.timestamp ?? 0] as [String: Any]
        }
        try JSONSerialization.data(withJSONObject: rows).write(to: messages)
        h.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_MESSAGES_FILE": messages.path])
        let latest = try await restored.snapshot("restored card") { $0.messages.contains { $0.agentMessage == boundary(sent.agent) } }
        let kept = try #require(latest.messages.first { $0.agentMessage == boundary(sent.agent) })
        #expect(kept.blocks.first?.text == sent.text && kept.timestamp == stamp)
        #expect(kept.operationID == row.operationID)
        #expect(latest.queue?.items.isEmpty != false)
    }

    @Test func aWorkerMessageToItsLeadCarriesItsWorkReference() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let leadPi = try await PiAgent.launch(on: host)
        let workerPi = try await PiAgent.launch(on: host)
        let peerPi = try await PiAgent.launch(on: host, engine: .kestrel)
        _ = try await leadPi.ready()
        _ = try await workerPi.ready()
        _ = try await peerPi.ready()
        // A realistic scratch lead: orchestrator record with the worker verified on its work.
        var workerAgent = workerPi.agent
        workerAgent.name = "Docs writer"
        try await host.server.updateAgent(workerAgent)
        var record = OrchestratorLead()
        let now = Date()
        let work = try record.add(.init(title: "Docs", brief: "write", spaceID: leadPi.agent.spaceID), at: now)
        let claimed = record.claim(work, thread: workerPi.agent.id, branch: nil, at: now)
        let started = record.started(work, thread: workerPi.agent.id, model: nil)
        #expect(claimed && started)
        var leadAgent = leadPi.agent
        leadAgent.orchestrator = record
        try await host.server.updateAgent(leadAgent)
        // The real peer-send path; hosting never fires for a send.
        await host.server.serveAgentPeers(AgentPeerHosting(
            defaults: { preconditionFailure("send-only test") },
            startAgent: { _ in preconditionFailure("send-only test") },
            deleteAgent: { _, _ in preconditionFailure("send-only test") },
            moveThread: { _, _ in preconditionFailure("send-only test") }))
        let workerClient = try ExtensionClient(path: host.socketPath)
        defer { workerClient.closeConnection() }
        try workerClient.send(.helloAgent(agentID: workerPi.agent.id))
        let leadClient = try ExtensionClient(path: host.socketPath)
        defer { leadClient.closeConnection() }
        try leadClient.send(.helloAgent(agentID: leadPi.agent.id))
        try workerClient.send(.sendToAgent(id: 1, agentID: workerPi.agent.id, targetAgentID: leadPi.agent.id,
                                           text: "finished the docs", delivery: .task))
        #expect(try await workerClient.reply() == .ok(id: 1))
        guard case .message(let delivery, _, .task) = try await leadClient.reply() else {
            Issue.record("Missing lead delivery")
            return
        }
        try leadClient.send(.peerMessageReceived(agentID: leadPi.agent.id, deliveryID: delivery))
        _ = try await leadPi.waitForStdin("prompt")
        let delivered = try await leadPi.snapshot("lead delivery") { $0.messages.contains { $0.agentMessage?.reference == "W\(work)" } }
        let row = try #require(delivered.messages.first { $0.agentMessage?.reference == "W\(work)" })
        #expect(row.agentMessage?.senderName == "Docs writer")
        #expect(row.agentMessage?.senderID == workerPi.agent.id.rawValue)
        #expect(row.agentMessage?.body == "finished the docs")
        #expect(row.agentMessage?.isSteer == false)
        // A reload proves the same labeled row from the host's origins.
        host.server.originStore.flush()
        var reopened = delivered.messages
        for index in reopened.indices {
            reopened[index].agentMessage = nil
            reopened[index].operationID = nil
        }
        let records = Dictionary(host.server.originStore.loadSession(sessionID: delivered.piSessionID).entries.map { ($0.id, $0.record) },
                                 uniquingKeysWith: { $1 })
        for index in reopened.indices where reopened[index].role == "user" {
            reopened[index].restoreDelivery(operation: records[reopened[index].entryID]?.operationID,
                                            batch: records[reopened[index].entryID]?.workReportBatch,
                                            agent: records[reopened[index].entryID]?.agentMessage)
        }
        let relabeled = try #require(reopened.first { $0.agentMessage?.reference == "W\(work)" })
        #expect(relabeled.agentMessage?.senderName == "Docs writer" && relabeled.agentMessage?.body == "finished the docs")
        #expect(relabeled.operationID == row.operationID)
        // The same words to an unrelated ordinary chat carry no label.
        try workerClient.send(.sendToAgent(id: 2, agentID: workerPi.agent.id, targetAgentID: peerPi.agent.id,
                                           text: "finished the docs", delivery: .task))
        #expect(try await workerClient.reply() == .ok(id: 2))
        let plain = try await peerPi.snapshot("unlabeled delivery") { $0.messages.contains { $0.agentMessage?.senderName == "Docs writer" } }
        let unlabeled = try #require(plain.messages.first { $0.agentMessage?.senderName == "Docs writer" })
        #expect(unlabeled.agentMessage?.reference == nil)
        #expect(unlabeled.agentMessage?.senderID == workerPi.agent.id.rawValue)
        #expect(unlabeled.agentMessage?.body == "finished the docs")
    }

    @Test func anExtensionRelayedSteerKeepsItsSender() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let senderPi = try await PiAgent.launch(on: host)
        let targetPi = try await PiAgent.launch(on: host)
        _ = try await senderPi.ready()
        _ = try await targetPi.send("tools:1 build", from: try await targetPi.ready())
        _ = try await targetPi.snapshot { $0.running && $0.provisional.contains { $0.toolCallID != nil && $0.status == "running" } }
        let senderClient = try ExtensionClient(path: host.socketPath)
        defer { senderClient.closeConnection() }
        try senderClient.send(.helloAgent(agentID: senderPi.agent.id))
        let targetClient = try ExtensionClient(path: host.socketPath)
        defer { targetClient.closeConnection() }
        try targetClient.send(.helloAgent(agentID: targetPi.agent.id))
        // The hellos above race the steer; a refused attempt only proves they have not
        // landed yet, so steer again until the server answers (as sends already do).
        var attempt = 0
        var senderReply = try await steered(senderClient, senderPi.agent.id, targetPi.agent.id, id: attempt)
        try await eventually("extension registration") {
            if case .agentResult = senderReply { return true }
            attempt += 1
            senderReply = try await steered(senderClient, senderPi.agent.id, targetPi.agent.id, id: attempt)
            return false
        }
        guard case .agentResult(_, let result) = senderReply else {
            Issue.record("Missing steer result, got \(senderReply)")
            return
        }
        #expect(result.text == "steering dispatch requested; acceptance and consumption are not confirmed")
        // The host injects: the target extension gets a receipt to acknowledge, not an order to inject.
        let targetReply = try await targetClient.reply()
        guard case .message(let delivery, let words, .task) = targetReply else {
            Issue.record("Missing steer receipt, got \(targetReply)")
            return
        }
        let framed = AgentMessageFraming.framed(from: senderPi.agent.name, "hold the release")
        #expect(words == framed)
        try targetClient.send(.peerMessageReceived(agentID: targetPi.agent.id, deliveryID: delivery))
        let steering = try await targetPi.snapshot("steer to inject") { $0.queue?.items.first?.state == .steering }
        #expect(steering.queue?.items.first?.agentMessage?.isSteer == true)
        targetPi.finishTool(1)
        let done = try await targetPi.snapshot("steer to land") {
            !$0.running && $0.messages.contains { $0.agentMessage?.isSteer == true }
        }
        let row = try #require(done.messages.first { $0.agentMessage?.isSteer == true })
        #expect(row.agentMessage?.senderID == senderPi.agent.id.rawValue)
        #expect(row.agentMessage?.senderName == senderPi.agent.name)
        #expect(row.agentMessage?.body == "hold the release")
        #expect(row.origin == .steered)
        #expect(done.messages.filter { $0.role == "user" && $0.blocks.first?.text == framed }.count == 1)
        // A reload proves the same steered row from the host's origins.
        host.server.originStore.flush()
        var reopened = done.messages
        for index in reopened.indices {
            reopened[index].agentMessage = nil
            reopened[index].operationID = nil
            reopened[index].origin = nil
        }
        let records = Dictionary(host.server.originStore.loadSession(sessionID: done.piSessionID).entries.map { ($0.id, $0.record) },
                                 uniquingKeysWith: { $1 })
        for index in reopened.indices where reopened[index].role == "user" {
            reopened[index].restoreDelivery(operation: records[reopened[index].entryID]?.operationID,
                                            batch: records[reopened[index].entryID]?.workReportBatch,
                                            agent: records[reopened[index].entryID]?.agentMessage)
        }
        let relabeled = try #require(reopened.first { $0.agentMessage?.isSteer == true })
        #expect(relabeled.agentMessage?.senderID == senderPi.agent.id.rawValue)
        #expect(relabeled.operationID == row.operationID)
        // The person's identical paste stays the person's.
        _ = try await targetPi.send(framed, from: done)
        let pasted = try await targetPi.snapshot("pasted steer") { snapshot in
            !snapshot.running && snapshot.messages.filter { $0.role == "user" && $0.blocks.first?.text == framed }.count == 2
        }
        #expect(pasted.messages.filter { $0.agentMessage?.isSteer == true }.count == 1)
        #expect(pasted.messages.last { $0.role == "user" }?.agentMessage == nil)
    }

    @Test @MainActor func aLeadFollowUpShowsTheLeadCard() async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Follow up", brief: "do it"))
        try await s.runs(1)
        let worker = try #require(s.thread(1))
        let server = s.h.server
        try await eventuallyOnMain("the worker to settle its opening") {
            server.queue.sync {
                guard let thread = server.rpcThread(forAgent: worker.id) else { return false }
                return thread.isServable && !thread.running && !thread.history.isEmpty
            }
        }
        let client = try ExtensionClient(path: s.h.socketPath)
        defer { client.closeConnection() }
        try client.send(.helloAgent(agentID: worker.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue the task"), from: s.lead)
        let reader = Unchecked(value: client)
        guard case .message(let delivery, let words, .task) = try await blocking({ try reader.value.readReply() }) else {
            Issue.record("Missing lead delivery")
            return
        }
        let expected = AgentMessageFraming.framedMessage(from: "Shop work", senderID: s.lead.rawValue, "Continue the task")
        #expect(words == expected.text)
        try client.send(.peerMessageReceived(agentID: worker.id, deliveryID: delivery))
        try await eventuallyOnMain("the worker to hold the lead's card") {
            server.queue.sync { server.rpcThread(forAgent: worker.id)?.history.contains { $0.agentMessage == boundary(expected.agent) } == true }
        }
        let row = server.queue.sync { server.rpcThread(forAgent: worker.id)?.history.first { $0.agentMessage == boundary(expected.agent) } }
        #expect(row?.blocks.first?.text == expected.text)
    }

    private func resume(_ original: PiAgent, on host: ScratchServer, env: [String: String] = [:]) async throws -> PiAgent {
        let log = host.dir.appendingPathComponent("resumed-\(UUID().uuidString).log")
        let session = try await host.server.createSession(params: CreateSessionParams(
            cwd: host.dir.path, command: StubPi.command,
            env: env.merging(["STUB_PI_LOG": log.path, "SHEPHERD_AGENT_ID": original.agent.id.rawValue]) { $1 }, runtime: .rpc),
            resuming: "stub-session")
        var tab = try #require(host.server.state.tabs.first { $0.id == original.agent.tabID })
        tab.layout = tab.layout.updatingLeaf(try #require(original.agent.paneID)) { $0.sessionID = session.id }
        try await host.server.updateTab(tab)
        return PiAgent(host: host, agent: original.agent, sessionID: session.id, log: log)
    }
}
