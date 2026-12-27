import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import ShepherdTestSupport
import ShepherdRemote
@testable import ShepherdSessions

@Suite("Fleet ledger isolation", .mainActorExclusive)
@MainActor
struct FleetLedgerTests {
    private let host = UUID()
    private let peer = UUID()

    private func engine(_ directory: URL) -> FleetDispatch {
        let queue = DispatchQueue(label: "scratch-ledger")
        return FleetDispatch(queue: queue, directory: directory, hostID: host,
                             pressure: FleetPressure(queue: queue, clock: Date.init))
    }

    private func record(_ kind: FleetDispatchRecord.Kind = .agentDispatch) -> FleetDispatchRecord {
        FleetDispatchRecord(kind: kind, parentHostID: host, parentHostName: "A", targetHostID: peer,
                            state: .running, title: "Check", task: "Check", repoKey: "repo", createdAt: 1)
    }

    private func messageEngine(_ dir: URL, calls: Locked<Int>) -> FleetDispatch {
        let fleet = engine(dir)
        fleet.stop() // Suppress timers and pushes: replies can be dropped deterministically.
        fleet.load()
        fleet.host.threadFacts = { _ in .init(status: .done, completedAt: 1) }
        fleet.host.messageThread = { _, _, _ in
            calls.withValue { $0 += 1 }
            return .accepted
        }
        return fleet
    }

    private func message(_ fleet: FleetDispatch, _ item: FleetDispatchRecord, _ control: FleetDispatchControl,
                         receiver: Bool = false, operationID: UUID? = nil) async -> Result<FleetDispatchRecord, FleetDispatchRefusal> {
        await withCheckedContinuation { continuation in
            let answer: (Result<FleetDispatchRecord, FleetDispatchRefusal>) -> Void = { continuation.resume(returning: $0) }
            if receiver {
                fleet.control(item.id, control, from: host, reply: answer)
            } else {
                fleet.agentControl(from: item.parentAgentID!, key: item.id.uuidString, control, operationID: operationID, reply: answer)
            }
        }
    }

    private func finishedMessageRecord() -> FleetDispatchRecord {
        var item = record()
        item.parentAgentID = AgentID()
        item.remoteAgentID = AgentID()
        item.targetHostID = host
        item.state = .done
        item.resultText = "previous"
        return item
    }

    @Test(arguments: ["sender", "receiver", "accepted"])
    func ordinaryMessageWriteFailure(_ boundary: String) async throws {
        let dir = try makeScratchDirectory("message-ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let calls = Locked(0)
        let fleet = messageEngine(dir, calls: calls)
        let item = finishedMessageRecord()
        let id = item.id
        fleet.inbound[id] = .init(record: item)
        fleet.outbound[id] = item
        try #require(fleet.commitLedger())
        fleet.writeLedger = { data, url in
            let file = boundary == "sender" ? FleetDispatch.outboundFile : FleetDispatch.inboundFile
            if url.lastPathComponent == file, boundary != "accepted" || calls.current > 0 { return false }
            return FleetStore.write(data, to: url)
        }
        let send = FleetDispatchControl.message(text: "Again", delivery: .followUp)
        let response = await message(fleet, item, send)
        guard case .failure(let problem) = response else { Issue.record("Unpublished success"); return }
        let accepted = boundary == "accepted"
        #expect(problem == (accepted ? FleetDispatch.messageUnknown : FleetDispatch.writeRefusal))
        #expect(calls.current == (accepted ? 1 : 0))
        let restarted = messageEngine(dir, calls: calls)
        #expect(restarted.record(id)?.resultText == "previous")
        #expect(restarted.savedInbound[id]?.record.resultText == "previous")
        if accepted {
            #expect(restarted.savedInbound[id]?.record.messageReceipt?.phase == .pending)
            for command in [send, .status] {
                guard case .failure(let unknown) = await message(restarted, item, command) else {
                    Issue.record("Uncertain admission claimed success"); return
                }
                #expect(unknown == FleetDispatch.messageUnknown)
            }
            #expect(calls.current == 1)
            #expect(restarted.record(id)?.resultText == "previous")
        }
    }

    @Test func ordinaryMessageLostAckRestartAndIdenticalNewSend() async throws {
        let dir = try makeScratchDirectory("message-restart")
        defer { try? FileManager.default.removeItem(at: dir) }
        let calls = Locked(0)
        let fleet = messageEngine(dir, calls: calls)
        let parent = Fixture.agent(in: Fixture.space(path: dir.path)).agent
        var item = finishedMessageRecord()
        item.parentAgentID = parent.id
        let id = item.id
        fleet.inbound[id] = .init(record: item)
        fleet.outbound[id] = item
        let call = UUID()
        fleet.outbound[id]?.pendingMessageCall = call
        fleet.outbound[id]?.messageReceipt = .init(sequence: 1, digest: FleetDispatch.messageDigest("Again", .steer))
        try #require(fleet.commitLedger())
        let first = FleetDispatchControl.messageOnce(sequence: 1, text: "Again", delivery: .steer)
        let ack = try await message(fleet, item, first, receiver: true).get()
        #expect(ack.messageRun == 1)
        #expect(fleet.record(id)?.resultText == "previous") // No ack or push delivered.
        let restarted = messageEngine(dir, calls: calls)
        restarted.host.state = { ShepherdState(agents: [parent]) }
        let replay = try await message(restarted, item, first, receiver: true).get()
        #expect(replay == ack)
        #expect(calls.current == 1)
        var terminal = ack
        terminal.state = .done
        terminal.resultText = "new answer"
        restarted.inbound[id]?.record = terminal
        try #require(restarted.commitLedger())
        let reconciled = try await message(restarted, item, .status).get()
        #expect(reconciled.resultText == "new answer")
        #expect(reconciled.messageRun == 1)
        #expect(restarted.changed(ack, from: host))
        #expect(restarted.record(id)?.resultText == "new answer")
        let send = FleetDispatchControl.message(text: "Again", delivery: .steer)
        let retry = try await message(restarted, item, send, operationID: call).get()
        #expect(retry.messageRun == 1)
        #expect(calls.current == 1)
        let next = try await message(restarted, item, send, operationID: UUID()).get()
        #expect(next.messageRun == 2)
        #expect(calls.current == 2)
        #expect(!restarted.changed(terminal, from: host))
        #expect(!restarted.result(id, text: "stale", facts: nil, from: host))
        #expect(restarted.record(id)?.resultText == nil)
        _ = await message(restarted, item, first, receiver: true)
        let again = messageEngine(dir, calls: calls)
        _ = try await message(again, item, send, operationID: call).get()
        #expect(calls.current == 2)
    }

    @Test func ordinaryMessageAfterAcceptanceRecoversByPushWithoutReplay() async throws {
        let (a, b, _) = try await FleetDispatchTests.pair(isolatedPi: true, loopbackOnly: true)
        defer { a.stop(); b.stop() }
        let parent = try await a.parent()
        try parent.hello()
        let info = try parent.info(try await parent.dispatch(host: b.name))
        let thread = try await b.runningThread()
        try b.report(thread.id, .working)
        try await FleetDispatchTests.wait("opening work") { b.taken().first?.activity == "working" }
        try b.report(thread.id, .done)
        _ = try #require(await parent.nextMessage())
        try await FleetDispatchTests.wait("opening result") { a.sent().first?.state == .done && b.taken().first?.state == .done }

        let calls = Locked(0)
        await b.server.queue.run {
            guard let dispatch = b.server.fleet?.dispatch else { return }
            dispatch.host.messageThread = { _, _, _ in
                calls.withValue { $0 += 1 }
                return .accepted
            }
            dispatch.writeLedger = { data, url in
                if calls.current > 0, url.lastPathComponent == FleetDispatch.inboundFile { return false }
                return FleetStore.write(data, to: url)
            }
        }
        let operation = UUID()
        func send() async throws -> ExtensionReply {
            try await parent.call {
                .fleetDispatchMessage(id: $0, agentID: parent.agent.id, dispatchID: info.dispatchID,
                                      text: "Again", delivery: .followUp, operationID: operation)
            }
        }
        guard case .error(_, "unreachable", _) = try await send() else {
            Issue.record("Expected uncertain delivery"); return
        }
        #expect(a.sent().first?.messageReceipt?.phase == .pending)
        #expect(a.sent().first?.resultText != nil)
        try b.report(thread.id, .working)
        try await FleetDispatchTests.wait("follow-up work") { b.taken().first?.activity == "working" }
        try b.report(thread.id, .done)
        try await FleetDispatchTests.wait("unpublished result") { b.taken().first?.state == .delivering }
        await b.server.queue.run {
            b.server.fleet?.dispatch.writeLedger = FleetStore.write
            b.server.fleet?.dispatch.pushPending()
        }
        _ = try #require(await parent.nextMessage())
        try await FleetDispatchTests.wait("tagged result") { a.sent().first?.state == .done && a.sent().first?.messageRun == 1 }
        _ = try parent.info(try await send())
        #expect(calls.current == 1)
    }

    @Test func ordinaryMessageRequiresReceiverCapability() async throws {
        let dir = try makeScratchDirectory("message-version")
        defer { try? FileManager.default.removeItem(at: dir) }
        let calls = Locked(0)
        let fleet = messageEngine(dir, calls: calls)
        var item = finishedMessageRecord()
        item.targetHostID = peer
        fleet.outbound[item.id] = item
        fleet.capabilityOverride = { _ in [RemoteProtocol.fleetDispatchCapability] }
        let outcome = await message(fleet, item, .message(text: "Again", delivery: .followUp))
        guard case .failure(let refusal) = outcome else { Issue.record("Legacy send succeeded"); return }
        #expect(refusal.code == "unsupported")
        #expect(fleet.outbound[item.id] == item)
        #expect(calls.current == 0)
    }

    @Test func failedNewPinIsolatedFromRunningLoopAndInboundAcrossRestart() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        var loop = record(.loopStep)
        loop.loopStep = FleetLoopStep(automationID: AutomationID(rawValue: "loop"), cycleID: UUID(),
                                      step: .solutions, suggestionID: "s1", agentID: AgentID())
        let pin = FleetDispatchGit.Pin(sha: String(repeating: "a", count: 40), root: dir.path, unpushed: false)
        loop.commitSHA = pin.sha
        fleet.pins[loop.id] = pin
        fleet.outbound[loop.id] = loop
        fleet.save()

        var worker = record()
        worker.orchestratorWork = 1
        worker.parentAgentID = AgentID()
        worker.state = .preparing
        worker.commitSHA = pin.sha
        fleet.outbound[worker.id] = worker
        fleet.pins[worker.id] = pin
        var incoming = record()
        incoming.state = .preparing
        fleet.inbound[incoming.id] = .init(record: incoming)
        var steps: [FleetDispatchState] = []
        var workers: [UUID] = []
        fleet.onLoopStep = { steps.append($0.state) }
        fleet.onWorker = { workers.append($1) }
        fleet.writeLedger = { data, url in
            url.lastPathComponent != FleetDispatch.pinsFile && FleetStore.write(data, to: url)
        }
        #expect(!fleet.commitLedger(.outbound(worker.id)))
        #expect(fleet.commitLedger(.inbound(incoming.id)))
        #expect(fleet.reserved == 1)
        #expect(fleet.result(loop.id, text: "done", facts: nil, loopReport: LoopStepReport(), from: peer))
        #expect(steps == [.delivering])
        #expect(workers.isEmpty)

        let restarted = engine(dir)
        restarted.onLoopStep = { _ in Issue.record("Replayed a completed step") }
        restarted.load()
        #expect(restarted.inbound[incoming.id]?.record.failure == FleetDispatchCode.restarted)
        #expect(restarted.outbound[worker.id] == nil)
        #expect(restarted.outbound[loop.id]?.state == .done)
        #expect(restarted.outbound[loop.id]?.loopReport != nil)
    }

    @Test func failedOutboundWithholdsLoopAckButNotInboundAndRetryNotifiesOnce() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        let loop = record(.loopStep)
        fleet.outbound[loop.id] = loop
        fleet.save()
        var notices = 0
        fleet.onLoopStep = { _ in notices += 1 }
        fleet.writeLedger = { data, url in
            url.lastPathComponent != FleetDispatch.outboundFile && FleetStore.write(data, to: url)
        }
        let incoming = record()
        fleet.inbound[incoming.id] = .init(record: incoming)
        #expect(!fleet.result(loop.id, text: "done", facts: nil, from: peer))
        #expect(notices == 0)
        let restarted = engine(dir)
        restarted.load()
        #expect(restarted.outbound[loop.id]?.state == .running)
        #expect(restarted.inbound[incoming.id]?.record == incoming)
        fleet.writeLedger = FleetStore.write
        #expect(fleet.result(loop.id, text: "done", facts: nil, from: peer))
        #expect(notices == 1)
    }

    @Test func failedOutboundRetainsPreviousWaitingPinAcrossRestart() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        var waiting = record()
        waiting.state = .waitingWake
        let pin = FleetDispatchGit.Pin(sha: String(repeating: "b", count: 40), root: dir.path, unpushed: true)
        waiting.commitSHA = pin.sha
        fleet.outbound[waiting.id] = waiting
        fleet.pins[waiting.id] = pin
        try #require(fleet.commitLedger(.outbound(waiting.id)))
        fleet.writeLedger = { data, url in
            url.lastPathComponent != FleetDispatch.outboundFile && FleetStore.write(data, to: url)
        }
        fleet.outbound[waiting.id]?.state = .cancelled
        #expect(!fleet.commitLedger(.outbound(waiting.id)))
        let restarted = engine(dir)
        restarted.load()
        #expect(restarted.outbound[waiting.id]?.state == .heldRestart)
        #expect(restarted.pins[waiting.id] == pin)
    }

    private func fail(_ file: String, on fleet: FleetDispatch) {
        fleet.writeLedger = { data, url in
            url.lastPathComponent != file && FleetStore.write(data, to: url)
        }
    }

    @Test(arguments: [FleetDispatch.pinsFile, FleetDispatch.outboundFile])
    func retryCannotRetireOriginalBeforeReplacement(_ file: String) throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        var original = record()
        original.state = .failed
        let pin = FleetDispatchGit.Pin(sha: String(repeating: "c", count: 40), root: dir.path, unpushed: false)
        original.commitSHA = pin.sha
        fleet.pins[original.id] = pin
        fleet.outbound[original.id] = original
        try #require(fleet.commitLedger(.outbound(original.id)))
        fail(file, on: fleet)
        let unrelated = record()
        fleet.inbound[unrelated.id] = .init(record: unrelated)
        var refusal: FleetDispatchRefusal?
        fleet.retry(original.id, host: peer) {
            if case .failure(let problem) = $0 { refusal = problem }
        }
        #expect(refusal == FleetDispatch.writeRefusal)
        #expect(fleet.outbound == [original.id: original])
        #expect(fleet.sending.isEmpty && fleet.placing.isEmpty)
        let restarted = engine(dir)
        restarted.load()
        #expect(restarted.inbound[unrelated.id]?.record == unrelated)
        #expect(restarted.outbound == [original.id: original])
        #expect(restarted.pins == [original.id: pin])
    }

    @Test(arguments: [FleetDispatchRecord.Kind.agentDispatch, .loopStep])
    func lateResultNeedsDurableCancellation(_ kind: FleetDispatchRecord.Kind) throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        let running = record(kind)
        fleet.outbound[running.id] = running
        try #require(fleet.commitLedger(.outbound(running.id)))
        fail(FleetDispatch.outboundFile, on: fleet)
        fleet.cancel(running.id)
        #expect(!fleet.result(running.id, text: "late", facts: nil, from: peer))
        let before = engine(dir)
        before.load()
        #expect(before.record(running.id) == running)
        fleet.writeLedger = FleetStore.write
        #expect(fleet.result(running.id, text: "late", facts: nil, from: peer))
        let after = engine(dir)
        after.load()
        #expect(after.record(running.id)?.state == .cancelled)
        #expect(after.record(running.id)?.resultText == nil)
    }

    @Test func workerTickCannotReadUnpublishedResult() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        var worker = record()
        worker.parentAgentID = AgentID()
        worker.orchestratorWork = 1
        worker.workerRevision = 1
        worker.remoteAgentID = AgentID()
        fleet.outbound[worker.id] = worker
        try #require(fleet.commitLedger(.outbound(worker.id)))
        fail(FleetDispatch.outboundFile, on: fleet)
        var result = worker
        result.state = .delivering
        result.workerRevision = 2
        result.resultText = "private until durable"
        var notices = 0
        fleet.onWorker = { _, _ in notices += 1 }
        #expect(!fleet.changed(result, from: peer))
        #expect(fleet.outbound[worker.id]?.state == .delivering)
        #expect(fleet.record(worker.id) == worker)
        #expect(notices == 0)
        let restarted = engine(dir)
        restarted.load()
        #expect(restarted.record(worker.id) == worker)
        fleet.writeLedger = FleetStore.write
        #expect(fleet.changed(result, from: peer))
        #expect(fleet.record(worker.id)?.resultText == result.resultText)
        #expect(notices == 1)
    }

    @Test func unpublishedReceiverResultIsNotPushedPolledOrAcknowledged() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        var worker = record()
        worker.orchestratorWork = 1
        worker.parentAgentID = AgentID()
        worker.remoteAgentID = AgentID()
        worker.targetHostID = host
        worker.commitSHA = String(repeating: "a", count: 40)
        let id = worker.id
        fleet.inbound[id] = .init(record: worker)
        try #require(fleet.commitLedger(.inbound(id)))
        let durable = try #require(fleet.savedInbound[id]?.record)
        fail(FleetDispatch.inboundFile, on: fleet)
        fleet.inbound[id]?.record.state = .delivering
        fleet.inbound[id]?.record.resultText = "unpublished"
        fleet.inbound[id]?.unsent = true
        let unrelated = record()
        fleet.outbound[unrelated.id] = unrelated
        #expect(fleet.commitLedger(.outbound(unrelated.id)))
        fleet.pushPending()
        #expect(!fleet.pushing.contains(id))
        var polled: FleetDispatchRecord?
        fleet.control(id, .status, from: host) { polled = try? $0.get() }
        #expect(polled == durable)
        var refusal: FleetDispatchRefusal?
        fleet.control(id, .cancel, from: host) {
            if case .failure(let problem) = $0 { refusal = problem }
        }
        #expect(refusal == FleetDispatch.writeRefusal)
        let restarted = engine(dir)
        restarted.load()
        #expect(restarted.inbound[id]?.record == durable)
        #expect(restarted.record(unrelated.id) == unrelated)
        let create = FleetDispatchCreate(dispatchID: id, task: worker.task, title: worker.title, repoKey: worker.repoKey,
                                         commitSHA: worker.commitSHA, from: .init(hostID: host, hostName: "A", agentID: worker.parentAgentID, agentTitle: "Lead"))
        var repeated = create
        repeated.orchestratorWork = 1
        var accepted: FleetDispatchRecord?
        restarted.receiveCreate(repeated, from: host) { accepted = try? $0.get() }
        #expect(accepted?.remoteAgentID == worker.remoteAgentID)
        #expect(restarted.working.isEmpty)
    }

    @Test func namedRetryCannotEraseFormerTargetWhilePlacing() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        var waiting = record()
        waiting.targetHostID = nil
        waiting.state = .heldRestart
        fleet.outbound[waiting.id] = waiting
        fleet.leftBehind[waiting.id] = peer
        try #require(fleet.commitLedger(.outbound(waiting.id)))
        fail(FleetDispatch.outboundFile, on: fleet)
        var refusal: FleetDispatchRefusal?
        fleet.retry(waiting.id, host: peer) {
            if case .failure(let problem) = $0 { refusal = problem }
        }
        #expect(refusal == FleetDispatch.writeRefusal)
        let restarted = engine(dir)
        restarted.load()
        #expect(restarted.leftBehind[waiting.id] == peer)
    }

    @Test(arguments: ["outbound", "left", "both", "pin", "cleanup", "success"])
    func sameTargetHandoffSurvivesRestart(_ boundary: String) throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        var waiting = record()
        let id = waiting.id
        waiting.targetHostID = nil
        waiting.state = .waitingRoom
        fleet.outbound[id] = waiting
        fleet.leftBehind[id] = peer
        try #require(fleet.commitLedger(.outbound(id)))

        fleet.leftBehind[id] = nil
        fleet.outbound[id]?.targetHostID = peer
        fleet.outbound[id]?.state = .preparing
        if boundary == "pin" {
            fleet.pins[id] = .init(sha: String(repeating: "c", count: 40), root: dir.path, unpushed: false)
        }
        var staged = false
        fleet.writeLedger = { data, url in
            switch url.lastPathComponent {
            case FleetDispatch.leftFile:
                if boundary == "left" || boundary == "both" || (boundary == "cleanup" && staged) { return false }
                staged = true
            case FleetDispatch.outboundFile:
                // At the rename boundary even a sudden stop must leave a target.
                let left = try? JSONDecoder().decode([String: UUID].self, from: Data(contentsOf: dir.appendingPathComponent(FleetDispatch.leftFile)))
                #expect(left?[id.uuidString] == peer)
                if boundary == "outbound" || boundary == "both" { return false }
            case FleetDispatch.pinsFile where boundary == "pin": return false
            default: break
            }
            return FleetStore.write(data, to: url)
        }
        let committed = fleet.commitLedger(.outbound(id))
        #expect(committed == ["left", "cleanup", "success"].contains(boundary))
        let restarted = engine(dir)
        restarted.load()
        #expect(restarted.owedCancels[id] == nil)
        if committed {
            #expect(restarted.record(id)?.targetHostID == peer)
            #expect(restarted.leftBehind[id] == nil)
        } else {
            #expect(restarted.record(id)?.state == .heldRestart)
            #expect(restarted.leftBehind[id] == peer)
        }
    }

    @Test(arguments: ["left", "outbound", "both", "none"])
    func failedRetargetKeepsOwnershipThroughRollback(_ boundary: String) throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        var waiting = record()
        let id = waiting.id
        waiting.state = .heldRestart
        waiting.targetHostID = nil
        fleet.outbound[id] = waiting
        fleet.leftBehind[id] = peer
        try #require(fleet.commitLedger(.outbound(id)))
        fail(FleetDispatch.outboundFile, on: fleet)
        var refusal: FleetDispatchRefusal?
        fleet.retry(id, host: UUID()) {
            if case .failure(let problem) = $0 { refusal = problem }
        }
        #expect(refusal == FleetDispatch.writeRefusal)
        #expect(fleet.leftBehind[id] == peer && fleet.owedCancels[id] == nil)
        let interrupted = engine(dir)
        interrupted.load()
        #expect(interrupted.owedCancels[id] == [peer])
        #expect(interrupted.record(id) == waiting)
        var checked = false
        fleet.writeLedger = { data, url in
            switch url.lastPathComponent {
            case FleetDispatch.cancelsFile:
                guard FleetStore.write(data, to: url) else { return false }
                // Power loss immediately after rolling back the newly staged debt.
                let left = try? JSONDecoder().decode([String: UUID].self, from: Data(contentsOf: dir.appendingPathComponent(FleetDispatch.leftFile)))
                #expect(left?[id.uuidString] == peer)
                checked = true
                return true
            case FleetDispatch.leftFile where boundary == "left" || boundary == "both": return false
            case FleetDispatch.outboundFile where boundary == "outbound" || boundary == "both": return false
            default: return FleetStore.write(data, to: url)
            }
        }
        fleet.save()
        #expect(checked)
        let restarted = engine(dir)
        restarted.load()
        #expect(restarted.record(id) == waiting)
        #expect(restarted.leftBehind[id] == peer && restarted.owedCancels[id] == nil)
    }

    @Test(arguments: [false, true])
    func preCreateFailureRetainsSameTargetStop(failTerminal: Bool) throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        var waiting = record()
        let id = waiting.id
        waiting.targetHostID = nil
        waiting.state = .waitingRoom
        fleet.outbound[id] = waiting
        fleet.leftBehind[id] = peer
        try #require(fleet.commitLedger(.outbound(id)))
        fleet.leftBehind[id] = nil
        fleet.outbound[id]?.targetHostID = peer
        fleet.outbound[id]?.state = .preparing
        try #require(fleet.commitLedger(.outbound(id)))
        let left = try JSONDecoder().decode([String: UUID].self, from: Data(contentsOf: dir.appendingPathComponent(FleetDispatch.leftFile)))
        try #require(left[id.uuidString] == nil)
        var writes = 0
        fleet.writeLedger = { data, url in
            if url.lastPathComponent == FleetDispatch.outboundFile {
                writes += 1
                if writes == 1 || failTerminal { return false }
            }
            return FleetStore.write(data, to: url)
        }
        fleet.sending.insert(id)
        var refusal: FleetDispatchRefusal?
        fleet.sendCreate(id) {
            if case .failure(let problem) = $0 { refusal = problem }
        }
        #expect(refusal == FleetDispatch.writeRefusal)
        #expect(fleet.sending.isEmpty && fleet.creating.isEmpty)
        #expect(fleet.outbound[id]?.cancelPending == true)
        if failTerminal {
            let interrupted = engine(dir)
            interrupted.load()
            #expect(interrupted.record(id)?.state == .preparing && interrupted.record(id)?.targetHostID == peer)
            fleet.writeLedger = FleetStore.write
            fleet.save()
        }
        let restarted = engine(dir)
        restarted.load()
        #expect(restarted.record(id)?.state == .failed && restarted.record(id)?.cancelPending == true)
        #expect(restarted.record(id)?.targetHostID == peer)
        var rejected = false
        restarted.retry(id, host: peer) {
            if case .failure = $0 { rejected = true }
        }
        #expect(rejected && restarted.outbound.count == 1 && restarted.placing.isEmpty)
    }

    @Test(arguments: [false, true])
    func preCreateFailureOnFirstDispatchRetriesOfflineWithoutCancelDebt(failTerminal: Bool) async throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        var fresh = record()
        let id = fresh.id
        fresh.targetHostID = nil
        fresh.state = .placing
        fresh.neverSent = true
        fleet.outbound[id] = fresh
        try #require(fleet.commitLedger(.outbound(id)))
        fleet.outbound[id]?.targetHostID = peer
        fleet.outbound[id]?.state = .preparing
        try #require(fleet.commitLedger(.outbound(id)))
        var writes = 0
        fleet.writeLedger = { data, url in
            if url.lastPathComponent == FleetDispatch.outboundFile {
                writes += 1
                if writes == 1 || failTerminal { return false }
            }
            return FleetStore.write(data, to: url)
        }
        fleet.sending.insert(id)
        var refusal: FleetDispatchRefusal?
        fleet.sendCreate(id) {
            if case .failure(let problem) = $0 { refusal = problem }
        }
        #expect(refusal == FleetDispatch.writeRefusal)
        #expect(fleet.sending.isEmpty && fleet.creating.isEmpty)
        #expect(fleet.outbound[id]?.state == .failed)
        #expect(fleet.outbound[id]?.cancelPending == nil)
        #expect(fleet.owedCancels.isEmpty && fleet.leftBehind.isEmpty)
        if failTerminal {
            let interrupted = engine(dir)
            defer { interrupted.stop() }
            interrupted.peers = { [(self.peer, "B", false)] }
            interrupted.load()
            #expect(interrupted.record(id)?.state == .heldRestart)
            #expect(interrupted.record(id)?.cancelPending == nil)
            #expect(interrupted.owedCancels.isEmpty && interrupted.leftBehind.isEmpty)
            let heldRetry: Result<FleetDispatchRecord, FleetDispatchRefusal> = await withCheckedContinuation { continuation in
                interrupted.queue.async {
                    interrupted.retry(id, host: self.peer) { continuation.resume(returning: $0) }
                }
            }
            let waiting = try heldRetry.get()
            #expect(waiting.state == .waitingWake && waiting.targetHostID == peer && waiting.cancelPending == nil)
            #expect(interrupted.queue.sync { interrupted.owedCancels.isEmpty && interrupted.leftBehind.isEmpty })
            fleet.writeLedger = FleetStore.write
            fleet.save()
        }
        let restarted = engine(dir)
        defer { restarted.stop() }
        restarted.peers = { [(self.peer, "B", false)] }
        restarted.load()
        #expect(restarted.record(id)?.state == .failed && restarted.record(id)?.cancelPending == nil)
        #expect(restarted.owedCancels.isEmpty && restarted.leftBehind.isEmpty)
        let retried: Result<FleetDispatchRecord, FleetDispatchRefusal> = await withCheckedContinuation { continuation in
            restarted.queue.async {
                restarted.retry(id, host: self.peer) { continuation.resume(returning: $0) }
            }
        }
        let next = try retried.get()
        #expect(next.id != id && next.state == .waitingWake && next.targetHostID == peer && next.cancelPending == nil)
        #expect(restarted.queue.sync { restarted.owedCancels.isEmpty && restarted.leftBehind.isEmpty && restarted.outbound[id] == nil })
    }

    @Test func preCreateFailureAfterPriorAttemptRetainsDebtUntilCancelled() async throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        var first = record()
        let id = first.id
        first.targetHostID = peer
        first.state = .preparing
        first.neverSent = true
        fleet.outbound[id] = first
        try #require(fleet.commitLedger(.outbound(id)))
        // Once create crosses the wire, neverSent clears before any response arrives.
        fleet.outbound[id]?.neverSent = nil
        try #require(fleet.commitLedger(.outbound(id)))
        var writes = 0
        fleet.writeLedger = { data, url in
            if url.lastPathComponent == FleetDispatch.outboundFile {
                writes += 1
                if writes == 1 { return false }
            }
            return FleetStore.write(data, to: url)
        }
        fleet.sending.insert(id)
        var refusal: FleetDispatchRefusal?
        fleet.sendCreate(id) {
            if case .failure(let problem) = $0 { refusal = problem }
        }
        #expect(refusal == FleetDispatch.writeRefusal)
        #expect(fleet.outbound[id]?.state == .failed && fleet.outbound[id]?.cancelPending == true)

        let restarted = engine(dir)
        defer { restarted.stop() }
        restarted.peers = { [(self.peer, "B", false)] }
        restarted.load()
        for target in [peer, UUID()] {
            var rejected = false
            restarted.retry(id, host: target) {
                if case .failure = $0 { rejected = true }
            }
            #expect(rejected && restarted.outbound.count == 1 && restarted.placing.isEmpty)
        }
        // Once the previous Mac is no longer owed a cancel, retry succeeds offline.
        restarted.peers = { [] }
        restarted.sendCancel(id)
        #expect(restarted.record(id)?.cancelPending == nil)
        restarted.peers = { [(self.peer, "B", false)] }
        let retried: Result<FleetDispatchRecord, FleetDispatchRefusal> = await withCheckedContinuation { continuation in
            restarted.queue.async {
                restarted.retry(id, host: self.peer) { continuation.resume(returning: $0) }
            }
        }
        let next = try retried.get()
        #expect(next.id != id && next.state == .waitingWake && next.targetHostID == peer)
    }

    @Test func firstDispatchPreCreateFailureNeverCancelsReceiverAndRetriesOffline() async throws {
        let (a, b, _) = try await FleetDispatchTests.pair(isolatedPi: true, loopbackOnly: true)
        defer { a.stop() }
        let bID = try await b.hostID()
        let parent = try await a.parent()
        try parent.hello()
        let failedPreCreate = Locked(false)
        let sawPlacement = Locked(false)
        await a.server.queue.run {
            a.server.fleet?.dispatch.writeLedger = { data, url in
                if url.lastPathComponent == FleetDispatch.outboundFile {
                    let text = String(decoding: data, as: UTF8.self)
                    if text.contains("\"preparing\""), text.contains(bID.uuidString) {
                        if text.contains("\"neverSent\":true") {
                            sawPlacement.withValue { $0 = true }
                        } else if sawPlacement.current, !failedPreCreate.current {
                            failedPreCreate.withValue { $0 = true }
                            return false
                        }
                    }
                }
                return FleetStore.write(data, to: url)
            }
        }
        let reply = try await parent.dispatch("stall", host: b.name)
        guard case .error = reply else { Issue.record("Expected pre-create refusal: \(reply)"); return }
        #expect(sawPlacement.current && failedPreCreate.current)
        #expect(b.taken().isEmpty && b.dispatched.isEmpty)
        let failed = try #require(a.sent().first)
        #expect(failed.state == .failed && failed.failure == FleetDispatch.writeRefusal.code && failed.cancelPending == nil)
        #expect(await a.server.queue.run { a.server.fleet?.dispatch.owedCancels.isEmpty == true && a.server.fleet?.dispatch.leftBehind.isEmpty == true })

        await a.server.queue.run { a.server.fleet?.dispatch.writeLedger = FleetStore.write }
        b.stop()
        try await FleetDispatchTests.wait("A to see B disconnected") {
            await a.server.queue.run { a.server.fleet?.dispatch.isConnected(bID) == false }
        }
        let retried: Result<FleetDispatchRecord, FleetDispatchRefusal> = await withCheckedContinuation { continuation in
            a.server.queue.async {
                guard let dispatch = a.server.fleet?.dispatch else {
                    return continuation.resume(returning: .failure(.init(code: "missing", message: "missing")))
                }
                dispatch.retry(failed.id, host: bID) { continuation.resume(returning: $0) }
            }
        }
        let next = try retried.get()
        #expect(next.id != failed.id && next.state == .waitingWake && next.targetHostID == bID && next.cancelPending == nil)
        #expect(await a.server.queue.run { a.server.fleet?.dispatch.owedCancels.isEmpty == true && a.server.fleet?.dispatch.leftBehind.isEmpty == true })
    }

    @Test func formerTargetSurvivesFailedDebtHandoff() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        var waiting = record()
        waiting.targetHostID = nil
        waiting.state = .waitingRoom
        fleet.outbound[waiting.id] = waiting
        fleet.leftBehind[waiting.id] = peer
        try #require(fleet.commitLedger(.outbound(waiting.id)))
        fail(FleetDispatch.cancelsFile, on: fleet)
        let unrelated = record()
        fleet.outbound[unrelated.id] = unrelated
        fleet.cancel(waiting.id)
        let before = engine(dir)
        before.load()
        #expect(before.leftBehind[waiting.id] == peer)
        #expect(before.record(waiting.id)?.state == .heldRestart)
        #expect(before.record(unrelated.id) == unrelated)
        fleet.writeLedger = FleetStore.write
        try #require(fleet.commitLedger(.outbound(waiting.id)))
        let after = engine(dir)
        after.load()
        #expect(after.leftBehind[waiting.id] == nil)
        #expect(after.owedCancels[waiting.id] == [peer])
        #expect(after.record(waiting.id)?.state == .cancelled)
    }

    @Test(arguments: ["pin", "sender", "receiver", "launch", "unrelated"])
    func ordinaryCreateRequiresOnlyItsOwnWrites(_ boundary: String) async throws {
        let (a, b, _) = try await FleetDispatchTests.pair(isolatedPi: true, loopbackOnly: true)
        defer { a.stop(); b.stop() }
        let parent = try await a.parent()
        try parent.hello()
        let mac = boundary == "pin" || boundary == "sender" ? a : b
        let failed = Locked(false)
        await mac.server.queue.run {
            mac.server.fleet?.dispatch.writeLedger = { data, url in
                let name = switch boundary {
                case "pin", "unrelated": FleetDispatch.pinsFile
                case "sender": FleetDispatch.outboundFile
                default: FleetDispatch.inboundFile
                }
                if url.lastPathComponent == name, boundary == "unrelated" || data.count > 2,
                   boundary != "launch" || String(decoding: data, as: UTF8.self).contains("\"cleanupCandidates\":") {
                    failed.withValue { $0 = true }
                    return false
                }
                return FleetStore.write(data, to: url)
            }
        }
        let reply = try await parent.dispatch("stall", host: b.name)
        if boundary == "unrelated" {
            _ = try await b.runningThread()
            #expect(b.dispatched.count == 1)
        } else {
            if boundary == "launch" {
                try await FleetDispatchTests.wait("local refusal") { b.taken().first?.state == .failed }
                #expect(a.sent().first?.state != .failed)
                #expect(b.dispatched.isEmpty)
                await b.server.queue.run {
                    b.server.fleet?.dispatch.writeLedger = FleetStore.write
                    b.server.fleet?.dispatch.pushPending()
                }
                try await FleetDispatchTests.wait("launch refused") { a.sent().first?.state == .failed }
            } else {
                guard case .error = reply else { Issue.record("Expected refusal: \(reply)"); return }
                #expect(b.taken().isEmpty)
            }
            #expect(b.dispatched.isEmpty)
        }
        #expect(failed.current)
    }
}
