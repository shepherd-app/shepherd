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
