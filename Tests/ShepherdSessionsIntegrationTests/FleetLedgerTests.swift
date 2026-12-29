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

    private func localEngine(_ dir: URL) -> FleetDispatch {
        let fleet = engine(dir)
        fleet.host.localStopMarkers = { _ in ["scratch-launch"] }
        fleet.host.confirmLocalExit = { _, markers, done in done(markers == ["scratch-launch"]) }
        return fleet
    }

    @Test func localStopCrashBeforeTerminationRequiresPositiveExitProof() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        var local = record()
        local.targetHostID = host
        local.remoteAgentID = AgentID()
        let id = local.id
        let fleet = localEngine(dir)
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: local)
        try #require(fleet.commitLedger())
        // Snapshot exactly what is durable at entry to terminateThread, before any signal.
        let entered = Locked(false)
        fleet.host.terminateThread = { _ in entered.withValue { $0 = true } }
        fleet.host.confirmLocalExit = { _, _, done in done(false) }
        fleet.cancel(id)
        #expect(entered.current)
        #expect(fleet.savedInbound[id]?.record.state == .cancelled)
        #expect(fleet.record(id)?.cancelPending == true)
        fleet.stop()

        let restarted = engine(dir)
        defer { restarted.stop() }
        restarted.host.terminateThread = { _ in Issue.record("Replayed a signal from a terminal receipt") }
        restarted.load()
        restarted.evaluate()
        #expect(restarted.record(id)?.cancelPending == true)
        let quiet = Locked(false)
        let agent = local.remoteAgentID
        restarted.host.confirmLocalExit = { receipt, markers, done in
            #expect(receipt.id == id && receipt.remoteAgentID == agent)
            #expect(markers == ["scratch-launch"])
            done(quiet.current)
        }
        restarted.evaluate()
        #expect(restarted.record(id)?.cancelPending == true)
        quiet.withValue { $0 = true }
        restarted.evaluate()
        #expect(restarted.record(id)?.cancelPending == nil)
        #expect(restarted.record(id)?.state == .cancelled)
    }

    @Test(arguments: [false, true])
    func localStopWaitsForDurableReceiver(parentStop: Bool) throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), child = AgentID()
        let stops = Locked<[AgentID]>([])
        fleet.host.terminateThread = { agent in stops.withValue { $0.append(agent) } }
        var local = record()
        local.parentAgentID = parent
        local.remoteAgentID = child
        local.targetHostID = host
        let id = local.id
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: local)
        let unrelated = record()
        fleet.outbound[unrelated.id] = unrelated
        try #require(fleet.commitLedger())
        fail(FleetDispatch.inboundFile, on: fleet)
        if parentStop {
            fleet.cancelDispatches(ownedBy: parent)
        } else {
            var refusal: FleetDispatchRefusal?
            fleet.agentControl(from: parent, key: id.uuidString, .cancel) {
                if case .failure(let error) = $0 { refusal = error }
            }
            #expect(refusal == FleetDispatch.stopPendingRefusal)
        }
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(fleet.inbound[id]?.record == local)
        #expect(fleet.log().first { $0.id == id }?.state == .running)
        #expect(stops.current.isEmpty)
        #expect(fleet.result(id, text: "late", facts: nil, from: host))
        #expect(fleet.record(id)?.resultText == nil)
        #expect(fleet.result(unrelated.id, text: "finished", facts: nil, from: peer))
        #expect(fleet.record(unrelated.id)?.state == .done)

        let retry: FleetDispatch
        if parentStop {
            fleet.stop()
            retry = localEngine(dir)
            retry.load()
            retry.host.terminateThread = fleet.host.terminateThread
            #expect(retry.record(id)?.cancelPending == true)
            #expect(retry.savedInbound[id]?.record == local)
            retry.evaluate()
        } else {
            retry = fleet
            retry.writeLedger = FleetStore.write
            var answer: FleetDispatchRecord?
            retry.agentControl(from: parent, key: id.uuidString, .cancel) { answer = try? $0.get() }
            #expect(answer?.state == .cancelled)
        }
        defer { retry.stop() }
        retry.evaluate()
        #expect(stops.current == [child])
        #expect(retry.changed(local, from: host))
        #expect(retry.result(id, text: "late again", facts: nil, from: host))
        let after = engine(dir)
        after.load()
        #expect(after.record(id)?.state == .cancelled)
        #expect(after.record(id)?.cancelPending == nil)
        #expect(after.record(id)?.resultText == nil)
        #expect(after.savedInbound[id]?.record.state == .cancelled)
        #expect(after.record(unrelated.id)?.resultText == "finished")
    }

    @Test func localStopReplaysOnlyTheReceiptAfterFailedSenderClear() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        var local = record()
        local.targetHostID = host
        local.remoteAgentID = AgentID()
        let id = local.id
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: local)
        try #require(fleet.commitLedger())
        let stops = Locked(0)
        fleet.host.terminateThread = { _ in stops.withValue { $0 += 1 } }
        let quiet = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in done(quiet.current) }
        fleet.cancel(id)
        for offset in 1...110 {
            var newer = record()
            newer.updatedAt = fleet.now + Double(offset)
            newer.state = .done
            fleet.outbound[newer.id] = newer
            fleet.inbound[newer.id] = .init(record: newer)
        }
        fleet.save()
        quiet.withValue { $0 = true }
        let rejectedClear = Locked(false)
        fleet.writeLedger = { data, url in
            if url.lastPathComponent == FleetDispatch.outboundFile,
               !String(decoding: data, as: UTF8.self).contains("cancelPending") {
                rejectedClear.withValue { $0 = true }
                return false
            }
            return FleetStore.write(data, to: url)
        }
        fleet.evaluate()
        #expect(rejectedClear.current)
        #expect(fleet.savedInbound[id]?.record.state == .cancelled)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(fleet.outbound[id]?.cancelPending == true)
        #expect(stops.current == 1)
        fleet.writeLedger = FleetStore.write
        let other = record()
        fleet.outbound[other.id] = other
        try #require(fleet.commitLedger(.outbound(other.id)))
        fleet.stop()
        let restarted = localEngine(dir)
        defer { restarted.stop() }
        restarted.host.terminateThread = fleet.host.terminateThread
        restarted.load()
        #expect(restarted.record(id)?.cancelPending == true)
        #expect(restarted.savedInbound[id]?.record.state == .cancelled)
        #expect(restarted.record(other.id) == other)
        restarted.evaluate()
        #expect(restarted.record(id)?.state == .cancelled)
        #expect(restarted.record(id)?.cancelPending == nil)
        #expect(stops.current == 1)
    }

    @Test func localStopAfterUnknownDispatchNeedsMatchingReceiver() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), child = AgentID()
        let stops = Locked<[AgentID]>([])
        fleet.host.terminateThread = { agent in stops.withValue { $0.append(agent) } }
        var local = record()
        local.parentAgentID = parent
        local.remoteAgentID = child
        local.targetHostID = host
        let id = local.id
        var foreign = local
        foreign.parentHostID = peer
        fleet.inbound[id] = .init(record: foreign)
        fleet.save()
        var refusal: FleetDispatchRefusal?
        fleet.control(id, .status, from: host) {
            if case .failure(let error) = $0 { refusal = error }
        }
        #expect(refusal?.code == FleetDispatchProtocol.Code.unknownDispatch)

        // The sender's persisted state after reconciling that status miss.
        var missed = local
        missed.state = .failed
        missed.failure = FleetDispatchCode.peerGone
        fleet.outbound[id] = missed
        fleet.save()
        fleet.cancelDispatches(ownedBy: parent)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(fleet.savedInbound[id]?.record == foreign)
        fleet.inbound[id] = nil
        fleet.save()
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current.isEmpty)

        fleet.inbound[id] = .init(record: local)
        fleet.save()
        fleet.evaluate()
        #expect(stops.current == [child])
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(fleet.savedInbound[id]?.record.state == .cancelled)
    }

    @Test func localStopDoesNotControlWorkerOrAnotherParent() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        fleet.host.terminateThread = { _ in Issue.record("Stopped unrelated work") }
        var local = record()
        local.parentAgentID = AgentID()
        local.remoteAgentID = AgentID()
        local.targetHostID = host
        let id = local.id
        fleet.outbound[id] = local
        var other = local
        other.orchestratorWork = 1
        fleet.inbound[id] = .init(record: other)
        fleet.save()
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(fleet.savedInbound[id]?.record.state == .running)
        other.orchestratorWork = nil
        other.parentAgentID = AgentID()
        other.state = .done
        fleet.inbound[id] = .init(record: other)
        fleet.save()
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(fleet.savedInbound[id]?.cancelledBySender == false)
        other.parentAgentID = local.parentAgentID
        fleet.inbound[id] = .init(record: other)
        fleet.save()
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(fleet.savedInbound[id]?.record.state == .done)
    }

    @Test func localStopSettlesWhenNoThreadWasEverMade() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        fleet.host.terminateThread = { _ in Issue.record("Stopped a thread that was never made") }
        let consulted = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(false) }
        var local = record()
        local.parentAgentID = AgentID()
        local.targetHostID = host
        local.state = .preparing
        let id = local.id
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: local)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(fleet.record(id)?.state == .cancelled)
        #expect(fleet.savedInbound[id]?.record.state == .cancelled)
        #expect(!consulted.current)
    }

    @Test func localStopSettlesFailedReceiptWithoutAgentAtOnce() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        fleet.host.terminateThread = { _ in Issue.record("Stopped a thread that was never made") }
        let consulted = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(false) }
        var local = record()
        local.parentAgentID = AgentID()
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = .failed
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(fleet.record(id)?.state == .cancelled)
        #expect(fleet.savedInbound[id]?.cancelledBySender == false)
        #expect(!consulted.current)
    }

    @Test(arguments: [FleetDispatchState.done, FleetDispatchState.failed])
    func localStopSettlesWhenRunEndedBeforeStop(_ state: FleetDispatchState) throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), child = AgentID()
        fleet.host.threadFacts = { [child] id in
            id == child ? FleetThreadFacts(status: .idle, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil) : nil
        }
        fleet.host.terminateThread = { _ in Issue.record("Stopped an idle thread") }
        let consulted = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(false) }
        var local = record()
        local.parentAgentID = parent
        local.remoteAgentID = child
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = state
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        var answer: FleetDispatchRecord?
        fleet.agentControl(from: parent, key: id.uuidString, .cancel) { answer = try? $0.get() }
        #expect(answer?.state == .cancelled)
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(fleet.log().first { $0.id == id }?.state == .cancelled)
        #expect(!consulted.current)
    }

    @Test func localStopRetainsWhileTerminalThreadStillWorking() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), child = AgentID()
        fleet.host.threadFacts = { [child] id in
            id == child ? FleetThreadFacts(status: .working, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil) : nil
        }
        let stops = Locked<[AgentID]>([])
        fleet.host.terminateThread = { agent in stops.withValue { $0.append(agent) } }
        let consulted = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(false) }
        var local = record()
        local.parentAgentID = parent
        local.remoteAgentID = child
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = .failed
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current.isEmpty)
        #expect(consulted.current)
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current.isEmpty)
    }

    @Test func localStopProvesExitAfterDrivingToCancelled() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let child = AgentID()
        fleet.host.threadFacts = { [child] id in
            id == child ? FleetThreadFacts(status: .idle, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil) : nil
        }
        let stops = Locked<[AgentID]>([])
        fleet.host.terminateThread = { agent in stops.withValue { $0.append(agent) } }
        let consulted = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(false) }
        var local = record()
        local.remoteAgentID = child
        local.targetHostID = host
        let id = local.id
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: local)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(stops.current == [child])
        #expect(fleet.record(id)?.cancelPending == true)
        fleet.evaluate()
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current == [child])
        #expect(consulted.current)
    }

    @Test func localStopProvesExitForFrozenIdleReceipt() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let child = AgentID()
        fleet.host.threadFacts = { [child] id in
            id == child ? FleetThreadFacts(status: .done, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil) : nil
        }
        fleet.host.terminateThread = { _ in Issue.record("Stopped an idle thread") }
        let consulted = Locked(false)
        let quiet = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(quiet.current) }
        var sent = record()
        sent.remoteAgentID = child
        sent.targetHostID = host
        sent.state = .cancelled
        sent.cancelPending = true
        let id = sent.id
        var received = sent
        received.state = .done
        received.cancelPending = nil
        var entry = FleetDispatch.Inbound(record: received)
        entry.cancelledBySender = true
        entry.localStopMarkers = ["scratch-launch"]
        fleet.outbound[id] = sent
        fleet.inbound[id] = entry
        try #require(fleet.commitLedger())
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(consulted.current)
        quiet.withValue { $0 = true }
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
    }

    @Test func localStopSettlesMarkedIdleReceiptWithoutFrozenMarkers() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let child = AgentID()
        fleet.host.threadFacts = { [child] id in
            id == child ? FleetThreadFacts(status: .idle, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil) : nil
        }
        fleet.host.terminateThread = { _ in Issue.record("Stopped an idle thread") }
        let consulted = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(false) }
        var sent = record()
        sent.remoteAgentID = child
        sent.targetHostID = host
        sent.state = .cancelled
        sent.cancelPending = true
        let id = sent.id
        var received = sent
        received.state = .done
        received.cancelPending = nil
        var entry = FleetDispatch.Inbound(record: received)
        entry.cancelledBySender = true
        fleet.outbound[id] = sent
        fleet.inbound[id] = entry
        try #require(fleet.commitLedger())
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(fleet.record(id)?.state == .cancelled)
        #expect(!consulted.current)
    }

    @Test func localStopAdoptsLiveOrphanThread() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), orphan = AgentID()
        let stops = Locked<[AgentID]>([])
        fleet.host.terminateThread = { agent in stops.withValue { $0.append(agent) } }
        let quiet = Locked(false)
        fleet.host.confirmLocalExit = { _, markers, done in
            #expect(markers == ["scratch-launch"])
            done(quiet.current)
        }
        var local = record()
        local.parentAgentID = parent
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = .failed
        received.failure = FleetDispatchCode.restarted
        var thread = Agent(id: orphan, name: "Check", spaceID: SpaceID(), tabID: TabID())
        thread.dispatchedFrom = DispatchedFrom(hostID: host, hostName: "A", agentID: parent, agentTitle: "P",
                                              dispatchID: id, at: received.createdAt)
        fleet.host.state = { [thread] in
            var state = ShepherdState()
            state.agents = [thread]
            return state
        }
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current == [orphan])
        #expect(fleet.savedInbound[id]?.record.remoteAgentID == orphan)
        #expect(fleet.savedInbound[id]?.localStopMarkers == ["scratch-launch"])
        #expect(fleet.savedInbound[id]?.localStopUnprovable == false)
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current == [orphan])
        quiet.withValue { $0 = true }
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(stops.current == [orphan])
    }

    @Test func localStopAdoptsOrphanThreadAfterColdRestart() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), orphan = AgentID()
        let stops = Locked<[AgentID]>([])
        fleet.host.terminateThread = { agent in stops.withValue { $0.append(agent) } }
        let consulted = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(true) }
        // Real cold restart: the pre-crash launch markers are gone.
        fleet.host.localStopMarkers = { _ in nil }
        var local = record()
        local.parentAgentID = parent
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = .failed
        received.failure = FleetDispatchCode.restarted
        var thread = Agent(id: orphan, name: "Check", spaceID: SpaceID(), tabID: TabID())
        thread.dispatchedFrom = DispatchedFrom(hostID: host, hostName: "A", agentID: parent, agentTitle: "P",
                                              dispatchID: id, at: received.createdAt)
        fleet.host.state = { [thread] in
            var state = ShepherdState()
            state.agents = [thread]
            return state
        }
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current == [orphan])
        #expect(fleet.savedInbound[id]?.record.remoteAgentID == orphan)
        #expect(fleet.savedInbound[id]?.localStopMarkers == nil)
        #expect(fleet.savedInbound[id]?.localStopUnprovable == true)
        // A later session on the orphan must neither fast-settle nor substitute its markers.
        fleet.host.localStopMarkers = { _ in ["m2"] }
        fleet.host.threadFacts = { [orphan] agent in
            agent == orphan ? FleetThreadFacts(status: .idle, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil) : nil
        }
        fleet.evaluate()
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(fleet.savedInbound[id]?.localStopMarkers == nil)
        #expect(stops.current == [orphan])
        #expect(!consulted.current)
    }

    @Test func localStopRetainsWithAmbiguousOrphans() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID()
        fleet.host.terminateThread = { _ in Issue.record("Stopped an ambiguous orphan") }
        var local = record()
        local.parentAgentID = parent
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = .failed
        let origin = DispatchedFrom(hostID: host, hostName: "A", agentID: parent, agentTitle: "P",
                                    dispatchID: id, at: received.createdAt)
        var first = Agent(id: AgentID(), name: "Check", spaceID: SpaceID(), tabID: TabID())
        first.dispatchedFrom = origin
        var second = Agent(id: AgentID(), name: "Check", spaceID: SpaceID(), tabID: TabID())
        second.dispatchedFrom = origin
        fleet.host.state = { [first, second] in
            var state = ShepherdState()
            state.agents = [first, second]
            return state
        }
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(fleet.savedInbound[id]?.record.remoteAgentID == nil)
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(fleet.savedInbound[id]?.record.remoteAgentID == nil)
    }

    @Test func localStopRetainsWithMovedOrphan() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), orphan = AgentID()
        fleet.host.terminateThread = { _ in Issue.record("Stopped a moved-away orphan") }
        var local = record()
        local.parentAgentID = parent
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = .failed
        var thread = Agent(id: orphan, name: "Check", spaceID: SpaceID(), tabID: TabID())
        thread.dispatchedFrom = DispatchedFrom(hostID: host, hostName: "A", agentID: parent, agentTitle: "P",
                                              dispatchID: id, at: received.createdAt)
        thread.movedTo = MovedTo(hostID: peer, hostName: "B", at: 2, moveID: UUID())
        fleet.host.state = { [thread] in
            var state = ShepherdState()
            state.agents = [thread]
            return state
        }
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(fleet.savedInbound[id]?.record.remoteAgentID == nil)
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(fleet.savedInbound[id]?.record.remoteAgentID == nil)
    }

    @Test func localStopProvesExitWhenDesignPiecesFailAfterCreate() async throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), child = AgentID()
        let stops = Locked<[AgentID]>([])
        fleet.host.terminateThread = { agent in stops.withValue { $0.append(agent) } }
        let quiet = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in done(quiet.current) }
        fleet.host.createThread = { _ in .success(.init(agentID: child)) }
        fleet.host.sendDesignReferences = { _, _, _ in throw RemoteCreateAgentError("pieces unavailable") }
        var local = record()
        local.parentAgentID = parent
        local.targetHostID = host
        local.state = .preparing
        local.designReferences = ["piece"]
        let id = local.id
        fleet.inbound[id] = .init(record: local)
        try #require(fleet.commitLedger(.inbound(id)))
        fleet.prepare(id, space: Space(name: "repo", path: dir.path), requestedBranch: nil)
        try await FleetDispatchTests.wait("design pieces to fail") {
            fleet.working[id] == nil && fleet.inbound[id]?.record.state == .failed
        }
        #expect(stops.current == [child])
        #expect(fleet.savedInbound[id]?.record.remoteAgentID == child)
        #expect(fleet.savedInbound[id]?.localStopMarkers == ["scratch-launch"])
        var sender = local
        sender.state = .running
        fleet.outbound[id] = sender
        try #require(fleet.commitLedger(.outbound(id)))
        fleet.cancel(id)
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current == [child])
        quiet.withValue { $0 = true }
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(stops.current == [child])
    }

    @Test func localStopRequiresServingSessionForIdleFastSettle() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let child = AgentID()
        fleet.host.threadFacts = { [child] id in
            id == child ? FleetThreadFacts(status: .idle, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil,
                                            served: false) : nil
        }
        fleet.host.terminateThread = { _ in Issue.record("Stopped an idle thread") }
        let consulted = Locked(false)
        let quiet = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(quiet.current) }
        var local = record()
        local.remoteAgentID = child
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = .failed
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(consulted.current)
        quiet.withValue { $0 = true }
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
    }

    @Test func localStopRetainsWhileHelpersRun() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let child = AgentID()
        fleet.host.threadFacts = { [child] id in
            id == child ? FleetThreadFacts(status: .done, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil,
                                            served: true, waitingOnHelpers: true) : nil
        }
        fleet.host.terminateThread = { _ in Issue.record("Stopped an idle thread") }
        let consulted = Locked(false)
        let quiet = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(quiet.current) }
        var local = record()
        local.remoteAgentID = child
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = .done
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(consulted.current)
        quiet.withValue { $0 = true }
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
    }

    @Test func localStopRetainsWhenIdleOwnerUnverifiable() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let child = AgentID()
        fleet.host.threadFacts = { [child] id in
            id == child ? FleetThreadFacts(status: .idle, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil) : nil
        }
        fleet.host.localStopMarkers = { _ in nil }
        fleet.host.terminateThread = { _ in Issue.record("Stopped an idle thread") }
        let consulted = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(false) }
        var local = record()
        local.remoteAgentID = child
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = .failed
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(!consulted.current)
        #expect(fleet.savedInbound[id]?.cancelledBySender == false)
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(!consulted.current)
    }

    @Test func localStopNamesLateThreadAndProvesItsExit() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), late = AgentID()
        let stops = Locked<[AgentID]>([])
        fleet.host.terminateThread = { agent in stops.withValue { $0.append(agent) } }
        let quiet = Locked(false)
        fleet.host.confirmLocalExit = { _, markers, done in
            #expect(markers == ["scratch-launch"])
            done(quiet.current)
        }
        var local = record()
        local.parentAgentID = parent
        local.targetHostID = host
        local.state = .preparing
        let id = local.id
        // The creation is still in flight when the stop lands: the agent already exists in host state.
        var thread = Agent(id: late, name: "Check", spaceID: SpaceID(), tabID: TabID())
        thread.dispatchedFrom = DispatchedFrom(hostID: host, hostName: "A", agentID: parent, agentTitle: "P",
                                              dispatchID: id, at: local.createdAt)
        fleet.host.state = { [thread] in
            var state = ShepherdState()
            state.agents = [thread]
            return state
        }
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: local)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current.isEmpty)
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current == [late])
        #expect(fleet.savedInbound[id]?.record.remoteAgentID == late)
        #expect(fleet.savedInbound[id]?.localStopMarkers == ["scratch-launch"])
        fleet.prepared(id, .success(.init(agentID: late)))
        #expect(stops.current == [late])
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        quiet.withValue { $0 = true }
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(stops.current == [late])
    }

    @Test func localStopRefreezesBeforeFirstSignal() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let child = AgentID()
        let markers = Locked(Set(["m1"]))
        fleet.host.localStopMarkers = { _ in markers.current }
        let stops = Locked<[AgentID]>([])
        fleet.host.terminateThread = { agent in stops.withValue { $0.append(agent) } }
        fleet.host.confirmLocalExit = { _, frozen, done in done(frozen == ["m1", "m2"]) }
        var local = record()
        local.remoteAgentID = child
        local.targetHostID = host
        let id = local.id
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: local)
        try #require(fleet.commitLedger())
        fail(FleetDispatch.inboundFile, on: fleet)
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current.isEmpty)
        #expect(fleet.savedInbound[id]?.cancelledBySender == false)
        markers.withValue { $0 = ["m1", "m2"] }
        fleet.writeLedger = FleetStore.write
        fleet.evaluate()
        #expect(stops.current == [child])
        #expect(fleet.savedInbound[id]?.localStopMarkers == ["m1", "m2"])
        #expect(fleet.record(id)?.cancelPending == nil)
    }

    @Test func localStopKeepsFrozenMarkersAcrossColdRestart() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let child = AgentID()
        fleet.host.threadFacts = { [child] id in
            id == child ? FleetThreadFacts(status: .idle, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil) : nil
        }
        fleet.host.terminateThread = { _ in Issue.record("Stopped an idle thread") }
        // Cold restart: current markers unknown, but M1 is durably frozen.
        fleet.host.localStopMarkers = { _ in nil }
        let consulted = Locked(false)
        let quiet = Locked(false)
        fleet.host.confirmLocalExit = { _, markers, done in
            #expect(markers == ["m1"])
            consulted.withValue { $0 = true }
            done(quiet.current)
        }
        var sent = record()
        sent.remoteAgentID = child
        sent.targetHostID = host
        sent.state = .cancelled
        sent.cancelPending = true
        let id = sent.id
        var received = sent
        received.state = .failed
        received.cancelPending = nil
        var entry = FleetDispatch.Inbound(record: received)
        entry.localStopMarkers = ["m1"]
        fleet.outbound[id] = sent
        fleet.inbound[id] = entry
        try #require(fleet.commitLedger())
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(consulted.current)
        #expect(fleet.savedInbound[id]?.localStopMarkers == ["m1"])
        quiet.withValue { $0 = true }
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(fleet.savedInbound[id]?.localStopMarkers == ["m1"])
    }

    @Test func localStopAdoptCommitsBeforeSignalling() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), orphan = AgentID()
        let stops = Locked<[AgentID]>([])
        var local = record()
        local.parentAgentID = parent
        local.targetHostID = host
        let id = local.id
        fleet.host.terminateThread = { [id, orphan] agent in
            stops.withValue { $0.append(agent) }
            #expect(agent == orphan)
            #expect(fleet.savedInbound[id]?.record.remoteAgentID == orphan)
        }
        var received = local
        received.state = .failed
        var thread = Agent(id: orphan, name: "Check", spaceID: SpaceID(), tabID: TabID())
        thread.dispatchedFrom = DispatchedFrom(hostID: host, hostName: "A", agentID: parent, agentTitle: "P",
                                              dispatchID: id, at: received.createdAt)
        fleet.host.state = { [thread] in
            var state = ShepherdState()
            state.agents = [thread]
            return state
        }
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fail(FleetDispatch.inboundFile, on: fleet)
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(stops.current.isEmpty)
        #expect(fleet.inbound[id]?.record.remoteAgentID == nil)
        fleet.writeLedger = FleetStore.write
        fleet.evaluate()
        #expect(stops.current == [orphan])
        #expect(fleet.savedInbound[id]?.record.remoteAgentID == orphan)
        #expect(fleet.record(id)?.cancelPending == true)
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
        #expect(stops.current == [orphan])
    }

    @Test func localStopSignalsDesignThreadDespiteFailedNote() async throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let parent = AgentID(), child = AgentID()
        let stops = Locked<[AgentID]>([])
        fleet.host.terminateThread = { agent in stops.withValue { $0.append(agent) } }
        let failWrites = Locked(false)
        fleet.writeLedger = { [failWrites] data, url in
            if failWrites.current, url.lastPathComponent == FleetDispatch.inboundFile { return false }
            return FleetStore.write(data, to: url)
        }
        fleet.host.createThread = { [failWrites] _ in
            failWrites.withValue { $0 = true }
            return .success(.init(agentID: child))
        }
        fleet.host.sendDesignReferences = { _, _, _ in throw RemoteCreateAgentError("pieces unavailable") }
        var local = record()
        local.parentAgentID = parent
        local.targetHostID = host
        local.state = .preparing
        local.designReferences = ["piece"]
        let id = local.id
        fleet.inbound[id] = .init(record: local)
        try #require(fleet.commitLedger(.inbound(id)))
        fleet.prepare(id, space: Space(name: "repo", path: dir.path), requestedBranch: nil)
        try await FleetDispatchTests.wait("design pieces to fail") {
            fleet.working[id] == nil && fleet.inbound[id]?.record.state == .failed
        }
        // One-shot: the signal cannot wait for the write, but the receipt stays clean for adoption.
        #expect(stops.current == [child])
        #expect(fleet.inbound[id]?.record.remoteAgentID == nil)
        #expect(fleet.savedInbound[id]?.record.state == .preparing)
    }

    @Test func localStopProvesExitWhenBoundSessionDead() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = localEngine(dir)
        defer { fleet.stop() }
        let child = AgentID()
        fleet.host.threadFacts = { [child] id in
            id == child ? FleetThreadFacts(status: .idle, waitingOn: nil, lastThreadEventAt: nil, completedAt: nil, worktree: nil, failure: nil,
                                            served: true, waitingOnHelpers: false, alive: false) : nil
        }
        fleet.host.terminateThread = { _ in Issue.record("Stopped an idle thread") }
        let consulted = Locked(false)
        let quiet = Locked(false)
        fleet.host.confirmLocalExit = { _, _, done in consulted.withValue { $0 = true }; done(quiet.current) }
        var local = record()
        local.remoteAgentID = child
        local.targetHostID = host
        let id = local.id
        var received = local
        received.state = .failed
        fleet.outbound[id] = local
        fleet.inbound[id] = .init(record: received)
        try #require(fleet.commitLedger())
        fleet.cancel(id)
        #expect(fleet.record(id)?.cancelPending == true)
        #expect(consulted.current)
        quiet.withValue { $0 = true }
        fleet.evaluate()
        #expect(fleet.record(id)?.cancelPending == nil)
    }

    @Test func workerTickCannotReadUnpublishedResult() throws {
        let dir = try makeScratchDirectory("ledger")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        var worker = record()
        worker.model = "pi:stub/model-a"
        worker.thinking = "off"
        worker.branch = "fleet/work"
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

    @Test func sameRevisionDeliveringRetryConvergesWithSavedWorkerDone() throws {
        let dir = try makeScratchDirectory("ledger-worker-done-retry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        var worker = record(.loopStep)
        worker.model = "pi:stub/model-a"
        worker.thinking = "off"
        worker.branch = "fleet/work"
        worker.parentAgentID = AgentID()
        worker.orchestratorWork = 4
        worker.loopStep = FleetLoopStep(automationID: AutomationID(rawValue: "loop"), cycleID: UUID(),
                                        step: .solutions, suggestionID: "s1", agentID: AgentID())
        worker.workerRevision = 9
        worker.workerStarted = true
        worker.remoteAgentID = AgentID()
        worker.state = .done
        worker.resultText = "finished"
        worker.resultBranchFacts = FleetBranchFacts(branch: "fleet/work", head: String(repeating: "a", count: 40),
                                                    ahead: 1, filesChanged: 1, insertions: 2)
        worker.loopReport = LoopStepReport(notes: ["completed"])
        fleet.outbound[worker.id] = worker
        try #require(fleet.commitLedger(.outbound(worker.id)))

        var retry = worker
        retry.state = .delivering
        var workerNotices = 0
        var loopNotices = 0
        let firstRestart = engine(dir)
        firstRestart.onWorker = { _, _ in workerNotices += 1 }
        firstRestart.onLoopStep = { _ in loopNotices += 1 }
        firstRestart.load()
        #expect(firstRestart.changed(retry, from: peer))
        #expect(firstRestart.outbound[worker.id] == worker)

        // The receiver didn't get the acknowledgement and repeats after the sender restarts again.
        let secondRestart = engine(dir)
        secondRestart.onWorker = { _, _ in workerNotices += 1 }
        secondRestart.onLoopStep = { _ in loopNotices += 1 }
        secondRestart.load()
        #expect(secondRestart.outbound[worker.id] == worker)
        #expect(secondRestart.changed(retry, from: peer))
        #expect(secondRestart.outbound[worker.id] == worker)

        var conflictingText = retry
        conflictingText.resultText = "different result"
        #expect(!secondRestart.changed(conflictingText, from: peer))
        var conflictingFacts = retry
        conflictingFacts.resultBranchFacts?.branch = "fleet/other"
        #expect(!secondRestart.changed(conflictingFacts, from: peer))
        var conflictingReport = retry
        conflictingReport.loopReport = LoopStepReport(notes: ["different report"])
        #expect(!secondRestart.changed(conflictingReport, from: peer))
        #expect(secondRestart.outbound[worker.id] == worker)
        #expect(workerNotices == 0 && loopNotices == 0)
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
        let staged = Locked(false)
        fleet.writeLedger = { data, url in
            switch url.lastPathComponent {
            case FleetDispatch.leftFile:
                if boundary == "left" || boundary == "both" || (boundary == "cleanup" && staged.current) { return false }
                staged.withValue { $0 = true }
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
        let checked = Locked(false)
        fleet.writeLedger = { data, url in
            switch url.lastPathComponent {
            case FleetDispatch.cancelsFile:
                guard FleetStore.write(data, to: url) else { return false }
                // Power loss immediately after rolling back the newly staged debt.
                let left = try? JSONDecoder().decode([String: UUID].self, from: Data(contentsOf: dir.appendingPathComponent(FleetDispatch.leftFile)))
                #expect(left?[id.uuidString] == peer)
                checked.withValue { $0 = true }
                return true
            case FleetDispatch.leftFile where boundary == "left" || boundary == "both": return false
            case FleetDispatch.outboundFile where boundary == "outbound" || boundary == "both": return false
            default: return FleetStore.write(data, to: url)
            }
        }
        fleet.save()
        #expect(checked.current)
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
        let writes = Locked(0)
        fleet.writeLedger = { data, url in
            if url.lastPathComponent == FleetDispatch.outboundFile {
                let attempt = writes.withValue { $0 += 1; return $0 }
                if attempt == 1 || failTerminal { return false }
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
        let writes = Locked(0)
        fleet.writeLedger = { data, url in
            if url.lastPathComponent == FleetDispatch.outboundFile {
                let attempt = writes.withValue { $0 += 1; return $0 }
                if attempt == 1 || failTerminal { return false }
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
        let writes = Locked(0)
        fleet.writeLedger = { data, url in
            if url.lastPathComponent == FleetDispatch.outboundFile {
                let attempt = writes.withValue { $0 += 1; return $0 }
                if attempt == 1 { return false }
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
