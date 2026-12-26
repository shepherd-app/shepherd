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
