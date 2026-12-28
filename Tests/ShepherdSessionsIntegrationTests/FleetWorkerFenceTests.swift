import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Fleet worker fence", .mainActorExclusive)
@MainActor
struct FleetWorkerFenceTests {
    typealias Fleet = FleetDispatchTests
    private let host = UUID()
    private let peer = UUID()

    private func engine(_ directory: URL) -> FleetDispatch {
        let queue = DispatchQueue(label: "scratch-worker-fence")
        return FleetDispatch(queue: queue, directory: directory, hostID: host,
                             pressure: FleetPressure(queue: queue, clock: Date.init))
    }

    private func workerRecord(_ state: FleetDispatchState = .preparing) -> FleetDispatchRecord {
        var record = FleetDispatchRecord(kind: .agentDispatch, parentHostID: peer, parentHostName: "A",
                                         targetHostID: host, state: state, title: "W",
                                         task: "Do the work.", repoKey: "repo", createdAt: 1)
        record.orchestratorWork = 1
        record.parentAgentID = AgentID()
        record.commitSHA = String(repeating: "a", count: 40)
        record.model = "model"
        record.thinking = "off"
        return record
    }

    private func repeatCreate(for record: FleetDispatchRecord) -> FleetDispatchCreate {
        var create = FleetDispatchCreate(dispatchID: record.id, task: record.task, title: record.title,
                                         repoKey: record.repoKey, commitSHA: record.commitSHA,
                                         model: record.model, thinking: record.thinking,
                                         from: .init(hostID: peer, hostName: "A", agentID: record.parentAgentID, agentTitle: "Lead"))
        create.orchestratorWork = record.orchestratorWork
        return create
    }

    private func fail(_ file: String, on fleet: FleetDispatch) {
        fleet.writeLedger = { data, url in
            url.lastPathComponent != file && FleetStore.write(data, to: url)
        }
    }

    @Test func repeatedCreateDuringWorkerStopIsRefusedBeforeAnyWrite() throws {
        let dir = try makeScratchDirectory("worker-fence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        let stored = workerRecord()
        fleet.inbound[stored.id] = .init(record: stored)
        fleet.inbound[stored.id]?.workerLaunch = FleetDispatch.WorkerLaunch(agent: AgentID(), marker: nil, earliestBirth: nil)
        fleet.inbound[stored.id]?.workerStop = .cancel
        try #require(fleet.commitLedger(.inbound(stored.id)))
        let before = try Data(contentsOf: dir.appendingPathComponent(FleetDispatch.inboundFile))
        var refusal: FleetDispatchRefusal?
        fleet.receiveCreate(repeatCreate(for: stored), from: peer) {
            if case .failure(let problem) = $0 { refusal = problem }
        }
        #expect(refusal == FleetDispatch.workerStopPending)
        #expect(fleet.inbound[stored.id]?.workerStop == .cancel)
        #expect(fleet.inbound[stored.id]?.workerLaunch != nil)
        let after = try Data(contentsOf: dir.appendingPathComponent(FleetDispatch.inboundFile))
        #expect(after == before)
    }

    @Test func failedWorkerAttemptNotReplacedWhileStopPending() throws {
        let dir = try makeScratchDirectory("worker-fence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        var stored = workerRecord(.failed)
        stored.failure = FleetDispatchCode.commitUnreachable
        fleet.inbound[stored.id] = .init(record: stored)
        fleet.inbound[stored.id]?.workerLaunch = FleetDispatch.WorkerLaunch(agent: AgentID(), marker: nil, earliestBirth: nil)
        fleet.inbound[stored.id]?.workerStop = .launchFailed
        try #require(fleet.commitLedger(.inbound(stored.id)))
        var repeated = repeatCreate(for: stored)
        let hash = FleetHash(a: 0, b: 0, c: 0, d: 0)
        repeated.snapshot = FleetSnapshotHeader(commit: stored.commitSHA ?? "", rootHash: hash, digest: hash,
                                                files: 0, directories: 0, deletions: 0, parts: 1,
                                                fileCount: 0, bytes: 0, repoOnly: true)
        var refusal: FleetDispatchRefusal?
        fleet.receiveCreate(repeated, from: peer) {
            if case .failure(let problem) = $0 { refusal = problem }
        }
        #expect(refusal == FleetDispatch.workerStopPending)
        #expect(fleet.inbound[stored.id]?.workerStop == .launchFailed)
        #expect(fleet.inbound[stored.id]?.record.failure == FleetDispatchCode.commitUnreachable)
    }

    @Test func settledWorkerCancelAnswersDurableReceiptWhenOutboundUnwritable() throws {
        let dir = try makeScratchDirectory("worker-fence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        let stored = workerRecord(.cancelled)
        fleet.inbound[stored.id] = .init(record: stored)
        fleet.inbound[stored.id]?.cancelledBySender = true
        try #require(fleet.commitLedger(.inbound(stored.id)))
        fail(FleetDispatch.outboundFile, on: fleet)
        var answer: FleetDispatchRecord?
        var refusal: FleetDispatchRefusal?
        fleet.control(stored.id, .cancel, from: peer) {
            switch $0 {
            case .success(let record): answer = record
            case .failure(let error): refusal = error
            }
        }
        #expect(refusal == nil)
        #expect(answer?.state == .cancelled)
    }

    @Test func reserveWorkerCommitsReservationWhenOutboundUnwritable() throws {
        let dir = try makeScratchDirectory("worker-fence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        let stored = workerRecord()
        fleet.inbound[stored.id] = .init(record: stored)
        try #require(fleet.commitLedger(.inbound(stored.id)))
        let space = Space(name: "repo", path: dir.path, repoKey: "repo")
        fleet.host.state = {
            var state = ShepherdState()
            state.spaces = [space]
            return state
        }
        fail(FleetDispatch.outboundFile, on: fleet)
        let reserved = try #require(fleet.reserveWorker(stored.id, space: space))
        #expect(fleet.launchingWorkers.contains(reserved))
        let data = try Data(contentsOf: dir.appendingPathComponent(FleetDispatch.inboundFile))
        let saved = try #require(JSONDecoder().decode([FleetDispatch.Inbound].self, from: data).first)
        #expect(saved.workerLaunch?.agent == reserved)
    }

    @Test func workerStopFinishRepliesDurableReceiptWhenOutboundUnwritable() throws {
        let dir = try makeScratchDirectory("worker-fence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        let stored = workerRecord()
        fleet.inbound[stored.id] = .init(record: stored)
        try #require(fleet.commitLedger(.inbound(stored.id)))
        fail(FleetDispatch.outboundFile, on: fleet)
        var answer: FleetDispatchRecord?
        var refusal: FleetDispatchRefusal?
        fleet.requestWorkerStop(stored.id, reason: .cancel) {
            switch $0 {
            case .success(let record): answer = record
            case .failure(let error): refusal = error
            }
        }
        #expect(refusal == nil)
        #expect(answer?.state == .cancelled)
        #expect(fleet.inbound[stored.id]?.workerStop == nil)
        let data = try Data(contentsOf: dir.appendingPathComponent(FleetDispatch.inboundFile))
        let saved = try #require(JSONDecoder().decode([FleetDispatch.Inbound].self, from: data).first)
        #expect(saved.record.state == .cancelled && saved.workerStop == nil)
    }

    @Test func workerStopStaysPendingUntilStopWorkerConfirmsQuiet() async throws {
        let dir = try makeScratchDirectory("worker-fence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.queue.sync { fleet.stop() } }
        let stored = workerRecord()
        fleet.inbound[stored.id] = .init(record: stored)
        fleet.inbound[stored.id]?.workerLaunch = FleetDispatch.WorkerLaunch(agent: AgentID(), marker: UUID(), earliestBirth: 1)
        try #require(fleet.commitLedger(.inbound(stored.id)))
        let quiet = Locked(false)
        fleet.host.stopWorker = { _ in Task { quiet.current } }
        // Replies land on the engine queue, so the MainActor test observes settled state instead.
        // Stops and drains run on the queue too, never racing its timer and task mutations.
        func state() -> (stop: FleetDispatch.WorkerStop?, state: FleetDispatchState, stopping: Bool) {
            fleet.queue.sync {
                (fleet.inbound[stored.id]?.workerStop, fleet.inbound[stored.id]?.record.state ?? .failed,
                 fleet.stoppingWorkers.contains(stored.id))
            }
        }
        fleet.queue.sync { fleet.requestWorkerStop(stored.id, reason: .cancel) }
        #expect(state().stop == .cancel && state().state == .preparing)
        try await Fleet.wait("unquiet stop stays pending") { state().stopping == false }
        let loud = state()
        #expect(loud.stop == .cancel && loud.state == .preparing)
        quiet.withValue { $0 = true }
        fleet.queue.sync { fleet.drainWorkerStop(stored.id) }
        try await Fleet.wait("quiet stop settles") { state().stop == nil }
        #expect(state().state == .cancelled)
        let data = try Data(contentsOf: dir.appendingPathComponent(FleetDispatch.inboundFile))
        let saved = try #require(JSONDecoder().decode([FleetDispatch.Inbound].self, from: data).first)
        #expect(saved.record.state == .cancelled && saved.workerStop == nil)
    }

    @Test func statusDuringUncommittedWorkerStopReportsStopPending() throws {
        let dir = try makeScratchDirectory("worker-fence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        var stored = workerRecord(.running)
        stored.remoteAgentID = AgentID()
        fleet.inbound[stored.id] = .init(record: stored)
        fleet.inbound[stored.id]?.workerLaunch = FleetDispatch.WorkerLaunch(agent: stored.remoteAgentID ?? AgentID(),
                                                                            marker: UUID(), earliestBirth: 1)
        try #require(fleet.commitLedger(.inbound(stored.id)))
        var live: FleetDispatchRecord?
        fleet.control(stored.id, .status, from: peer) { live = try? $0.get() }
        #expect(live?.state == .running)
        // The stop intent reaches memory but not disk: polls must not see stale live state.
        fail(FleetDispatch.inboundFile, on: fleet)
        fleet.inbound[stored.id]?.workerStop = .cancel
        var refusal: FleetDispatchRefusal?
        fleet.control(stored.id, .status, from: peer) {
            if case .failure(let problem) = $0 { refusal = problem }
        }
        #expect(refusal == FleetDispatch.workerStopPending)
    }

    @Test func cancelSettledFailedWorkerIsFinal() throws {
        let dir = try makeScratchDirectory("worker-fence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fleet = engine(dir)
        defer { fleet.stop() }
        var stored = workerRecord(.failed)
        stored.failure = FleetDispatchCode.commitUnreachable
        fleet.inbound[stored.id] = .init(record: stored)
        fleet.inbound[stored.id]?.unsent = true
        try #require(fleet.commitLedger(.inbound(stored.id)))
        var answer: FleetDispatchRecord?
        fleet.control(stored.id, .cancel, from: peer) { answer = try? $0.get() }
        #expect(answer?.state == .failed)
        #expect(fleet.inbound[stored.id]?.cancelledBySender == true)
        #expect(fleet.savedInbound[stored.id]?.cancelledBySender == true)
        #expect(fleet.inbound[stored.id]?.unsent == false)
        #expect(fleet.savedInbound[stored.id]?.unsent == false)
        // A delayed replacement bundle must not restart it.
        var repeated = repeatCreate(for: stored)
        let hash = FleetHash(a: 0, b: 0, c: 0, d: 0)
        repeated.snapshot = FleetSnapshotHeader(commit: stored.commitSHA ?? "", rootHash: hash, digest: hash,
                                                files: 0, directories: 0, deletions: 0, parts: 1,
                                                fileCount: 0, bytes: 0, repoOnly: true)
        var replay: FleetDispatchRecord?
        fleet.receiveCreate(repeated, from: peer) { replay = try? $0.get() }
        #expect(replay?.state == .failed)
        #expect(fleet.inbound[stored.id]?.record.failure == FleetDispatchCode.commitUnreachable)
        #expect(fleet.inbound[stored.id]?.cancelledBySender == true)
    }
}
