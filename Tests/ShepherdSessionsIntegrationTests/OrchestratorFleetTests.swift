import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdTestKit
@testable import ShepherdSessions

@Suite("Orchestrator Fleet", .mainActorExclusive)
@MainActor
struct OrchestratorFleetTests {
    typealias Fleet = FleetDispatchTests
    static let model = "stub/model-a"

    func lead(on mac: Fleet.Mac) async throws -> (Fleet.Parent, OrchestratorDesk) {
        let parent = try await mac.parent()
        try parent.hello()
        try await mac.server.setOrchestrator(parent.agent.id, true)
        mac.server.serveOrchestrators(ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .off, serviceTier: .standard,
                                   worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        return (parent, try #require(mac.server.orchestratorDesk))
    }

    @Test func automaticWorkerCarriesUnpushedCommitAndOnlyTheDeskWakesItsLead() async throws {
        let (a, b, origin) = try await Fleet.pair(busyA: 90, busyB: 10, isolatedPi: true, loopbackOnly: true,
                                                 modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        // Only the identity uses a URL. Fetches go to the scratch bare repository.
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        try git(["switch", "-c", "unpushed"], in: a.folder)
        try git(["commit", "--allow-empty", "-m", "Only on A"], in: a.folder)
        let sha = try Fleet.head(a.folder)
        #expect(sha != origin.sha)
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id
        func work() -> OrchestratorWork? { a.server.state.agents.first { $0.id == id }?.orchestrator?[1] }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "stall", kind: .research)]), from: id)
        try await Fleet.wait("Fleet admission") { !a.sent().isEmpty || work()?.state == .failed || work()?.threadID != nil }
        let receipt = try #require(work()?.placement?.remote, "\(String(describing: work()))")
        #expect(receipt.commit == sha)
        let target = try await b.hostID()
        #expect(receipt.hostID == target)
        try await Fleet.wait("W1 running or refused", timeout: .seconds(45)) { a.sent().first?.state != .preparing }
        let record = try #require(a.sent().first)
        try #require(record.state == .running, "\(record)")
        let thread = try await b.runningThread(dispatch: receipt.dispatchID)
        let path = try #require(thread.worktreePath)
        try await Fleet.wait("checkout at exact SHA") { (try? Fleet.head(URL(fileURLWithPath: path))) == sha }
        try b.report(thread.id, .working)
        try await Fleet.wait("started") { b.server.queue.sync { b.server.fleet?.dispatch.inbound[receipt.dispatchID]?.startedWorking } == true }
        try await Fleet.wait("confirmed worker receipt") { work()?.state == .working }
        let status = try await desk.perform(.status(work: 1), from: id)
        #expect(status.contains("W1") && status.contains("Mac mini") && status.contains("running"))
        #expect(work()?.threadID == nil && work()?.placement?.remote?.agentID == thread.id)
        try b.report(thread.id, .done)
        let message = try #require(await parent.nextMessage())
        #expect(message.text.contains("W1") && message.text.contains("finished a turn"))
        try await Fleet.wait("acknowledgement") { work()?.state == .done && a.sent().first?.state == .done }
        await desk.workerChanged(id, receipt.dispatchID)
        let repeated = await parent.nextMessage(timeout: .milliseconds(200))
        #expect(repeated == nil)
        #expect(b.dispatched.count == 1 && a.sent().count == 1)
    }

    @Test(arguments: ["pin", "sender", "receiver", "launch"])
    func ledgerWriteFailuresNeverLaunch(_ boundary: String) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let mac = boundary == "sender" || boundary == "pin" ? a : b
        let failed = Locked(false)
        await mac.server.queue.run {
            mac.server.fleet?.dispatch.writeLedger = { data, url in
                let name = boundary == "pin" ? FleetDispatch.pinsFile : boundary == "sender" ? FleetDispatch.outboundFile : FleetDispatch.inboundFile
                if url.lastPathComponent == name, data.count > 2,
                   boundary != "launch" || String(decoding: data, as: UTF8.self).contains("\"branch\":") {
                    failed.withValue { $0 = true }
                    return false
                }
                return FleetStore.write(data, to: url)
            }
        }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Write fence", brief: "stall", host: b.name)]), from: parent.agent.id)
        try await Fleet.wait("injected \(boundary) failure") { failed.current }
        if boundary == "launch" {
            try await Fleet.wait("local launch refusal") { b.taken().first?.state == .failed }
            #expect(a.sent().first?.state != .failed)
            #expect(b.dispatched.isEmpty)
            await b.server.queue.run {
                b.server.fleet?.dispatch.writeLedger = FleetStore.write
                b.server.fleet?.dispatch.pushPending()
            }
        }
        try await Fleet.wait("terminal refusal") { a.sent().first?.state == .failed }
        #expect(b.dispatched.isEmpty)
        if boundary != "launch" { #expect(b.taken().isEmpty) }
        await mac.server.queue.run { mac.server.fleet?.dispatch.writeLedger = FleetStore.write }
    }

    @Test func workerRejectsGenericControlsAndForgedPushes() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Scoped", brief: "stall", host: b.name)]), from: owner)
        try await Fleet.wait("running worker") { a.sent().first?.state == .running }
        let worker = try #require(a.sent().first)
        let target = try #require(worker.targetHostID)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            let commands: [FleetDispatchControl] = [.message(text: "again", delivery: .followUp), .cancel, .close, .rename(name: "Other"), .commit]
            for command in commands {
                let denied = Locked(false)
                engine.agentControl(from: owner, key: worker.id.uuidString, command) { result in
                    if case .failure(let problem) = result, problem == FleetDispatch.workerOwnershipRefusal { denied.withValue { $0 = true } }
                }
                #expect(denied.current)
            }
            engine.cancel(worker.id)
            let before = try #require(engine.record(worker.id))
            #expect(before.state == .running)
            #expect(!engine.result(worker.id, text: "no receipt", facts: nil, from: target))
            let mutations: [(inout FleetDispatchRecord) -> Void] = [
                { $0.targetHostID = UUID() }, { $0.parentHostID = UUID() }, { $0.parentAgentID = AgentID() },
                { $0.orchestratorWork = 99 }, { $0.repoKey = "wrong" }, { $0.commitSHA = "bad" },
                { $0.remoteAgentID = AgentID() }, { $0.workerRevision = 0 }, { $0.id = UUID() }
            ]
            for mutate in mutations {
                var forged = before
                forged.state = .delivering
                forged.resultText = "untrusted"
                forged.workerRevision = (before.workerRevision ?? 0) + 1
                mutate(&forged)
                #expect(!engine.changed(forged, from: target))
                #expect(engine.record(worker.id) == before)
            }
        }
        await #expect(throws: (any Error).self) { try await a.local.fleetAction(.cancelDispatch(id: worker.id)) }
        try await desk.stop(owner)
        try await Fleet.wait("coordinated cancellation") { b.taken().first?.state == .cancelled }
    }

    @Test func restartAfterUnreachableReceiptReplacesOnlyThatAttempt() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        try git(["switch", "-c", "source"], in: a.folder)
        try git(["commit", "--allow-empty", "-m", "pinned"], in: a.folder)
        let commit = try Fleet.head(a.folder)
        let (parent, desk) = try await lead(on: a)
        // Stop the sender on the ledger write, before the queued replacement can run.
        await a.server.queue.run {
            guard let engine = a.server.fleet?.dispatch else { return }
            engine.writeLedger = { [weak engine] data, url in
                guard FleetStore.write(data, to: url) else { return false }
                if url.lastPathComponent == FleetDispatch.outboundFile, engine?.pins.values.first?.workerCommitRetry != nil {
                    engine?.stop()
                }
                return true
            }
        }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Recover", brief: "stall", host: b.name)]), from: parent.agent.id)
        try await Fleet.wait("durable failed receipt") { a.server.queue.sync { a.server.fleet?.dispatch.stopped == true } }
        let failed = try #require(b.taken().first)
        #expect(failed.failure == FleetDispatchCode.commitUnreachable && b.dispatched.isEmpty)
        try git(["commit", "--allow-empty", "-m", "new tip"], in: a.folder)
        try git(["switch", "-c", "other", "HEAD~2"], in: a.folder)
        try "private".write(to: a.folder.appendingPathComponent("dirty"), atomically: true, encoding: .utf8)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            engine.writeLedger = FleetStore.write
            engine.outbound.removeAll()
            engine.pins.removeAll()
            engine.releaseSnapshot(id: failed.id)
            engine.load()
            let saved = try #require(engine.record(failed.id))
            #expect(saved.workerRevision == failed.workerRevision && saved.workerBundle == nil)
            #expect(engine.pins[failed.id]?.workerCommitRetry == failed)
            let target = try #require(saved.targetHostID)
            for state in [FleetDispatchState.preparing, .failed, .running] {
                var conflict = failed
                conflict.state = state
                conflict.failure = FleetDispatchCode.refused
                #expect(!engine.changed(conflict, from: target))
            }
            #expect(engine.record(failed.id) == saved)
            engine.stopped = false
            engine.scheduleEvaluation()
            engine.reconcile()
            engine.reconcile()
        }
        let thread = try await b.runningThread(dispatch: failed.id)
        let checkout = URL(fileURLWithPath: try #require(thread.worktreePath))
        try await Fleet.wait("original pin") { (try? Fleet.head(checkout)) == commit }
        try await Fleet.wait("newer revision") { a.sent().first?.state == .running }
        #expect((a.sent().first?.workerRevision ?? 0) > (failed.workerRevision ?? 0))
        #expect(!FileManager.default.fileExists(atPath: checkout.appendingPathComponent("dirty").path))
        #expect(b.dispatched.count == 1 && b.taken().count == 1)
    }

    @Test func interruptedCleanBundleResumesByHashWithoutEdits() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        try git(["commit", "--allow-empty", "-m", "unpublished"], in: a.folder)
        let commit = try Fleet.head(a.folder)
        let (parent, desk) = try await lead(on: a)
        await a.server.queue.run { a.server.fleet?.dispatch.wire = { _ in throw RemoteHostClientError.disconnected } }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Resume", brief: "stall", host: b.name)]), from: parent.agent.id)
        try await Fleet.wait("lost transfer") {
            guard let record = a.sent().first else { return false }
            return record.workerBundle != nil && record.checkingDelivery == true
        }
        let sent = try #require(a.sent().first)
        let digest = try #require(sent.workerBundle)
        try git(["commit", "--allow-empty", "-m", "advance"], in: a.folder)
        try git(["switch", "-c", "different", "HEAD~2"], in: a.folder)
        let outgoing = try await a.server.queue.runThrowing {
            try #require(a.server.fleet?.dispatch.directory.appendingPathComponent("outgoing"))
        }
        let file = outgoing.appendingPathComponent("\(sent.id.uuidString.lowercased()).bundle")
        #expect(FleetSnapshotBlobs.hash(of: file) == digest)
        let other = try Fleet.head(a.folder)
        #expect(throws: FleetSnapshotSender.Failure.self) {
            _ = try FleetSnapshotSender.workerRepository(id: sent.id, root: a.folder.path, commit: other,
                expected: digest, directory: outgoing, warnAbove: .max, refuseAbove: .max)
        }
        #expect(FleetSnapshotBlobs.hash(of: file) == digest)
        try "not part of the worker".write(to: a.folder.appendingPathComponent("dirty"), atomically: true, encoding: .utf8)
        await a.server.queue.run {
            guard let engine = a.server.fleet?.dispatch else { return }
            engine.wire = nil
            // Erase only process-local transfer state as a sender restart would.
            engine.releaseSnapshot(id: sent.id)
            engine.reconcile()
        }
        let thread = try await b.runningThread(dispatch: sent.id)
        let checkout = URL(fileURLWithPath: try #require(thread.worktreePath))
        try await Fleet.wait("same commit") { (try? Fleet.head(checkout)) == commit }
        #expect(a.sent().first?.workerBundle == digest)
        #expect(!FileManager.default.fileExists(atPath: checkout.appendingPathComponent("dirty").path))
        #expect(b.dispatched.count == 1)
    }

    @Test func namedWorkerChecksDestinationAndDoesNotFallBack() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: a.folder)
        // B still advertises the key but its checkout doesn't have that identity.
        let (parent, desk) = try await lead(on: a)
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "stall", host: b.name)]), from: parent.agent.id)
        let message = try #require(await parent.nextMessage())
        #expect(message.text.contains("W1") && message.text.contains("failed"))
        #expect(a.sent().first?.targetHostName == b.name)
        #expect(b.dispatched.isEmpty && a.server.state.agents.count == 1)
    }

    @Test(arguments: [false, true])
    func lostCreateAnswerChecksOnlyTheOriginalMacOrCancels(cancel: Bool) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true)
        defer { a.stop(); b.stop() }
        let parent = try await a.parent()
        try parent.hello()
        let info = try parent.info(try await parent.dispatch("stall", host: b.name))
        let id = try #require(UUID(uuidString: info.dispatchID))
        let original = try await b.runningThread(dispatch: id)
        let here = try await a.hostID(), there = try await b.hostID()
        try await Fleet.wait("sender to see one worker") { a.sent().first?.state == .running }

        // B really accepted it. Rewind only A's knowledge of that answer and drive the
        // actual create completion with a transport error and a queued Run here press.
        let checked = try await a.server.queue.runThrowing { () -> FleetDispatchRecord in
            let engine = try #require(a.server.fleet?.dispatch)
            var waiting = try #require(engine.record(id))
            waiting.state = .waitingRoom
            engine.roomWaits[id] = waiting
            engine.outbound[id]?.state = .preparing
            engine.outbound[id]?.remoteAgentID = nil
            let pressed = Locked(false)
            engine.roomPresses[id] = (here, { result in
                if case .failure = result { pressed.withValue { $0 = true } }
            })
            engine.created(id, .failure(RemoteHostClientError.disconnected), completion: nil)
            #expect(pressed.current && engine.roomWaits[id] == nil)
            let record = try #require(engine.record(id))
            let saved = try Data(contentsOf: engine.directory.appendingPathComponent(FleetDispatch.outboundFile))
            let restored = try JSONDecoder().decode([FleetDispatchRecord].self, from: saved)
            #expect(restored.first?.checkingDelivery == true && restored.first?.targetHostID == there)
            let refused = Locked(false)
            engine.retry(id, host: here) { result in
                if case .failure = result { refused.withValue { $0 = true } }
            }
            #expect(refused.current)
            engine.evaluate()
            if cancel { engine.cancel(id) }
            return record
        }
        #expect(checked.state == .preparing && checked.checkingDelivery == true)
        #expect(FleetDispatchInfo(checked).activity?.contains("Checking") == true)
        try await Fleet.wait("reconcile by ID or stop the receiver") {
            if cancel { return a.sent().first?.state == .cancelled && b.taken().first?.state == .cancelled }
            return a.sent().first?.state == .running && a.sent().first?.remoteAgentID == original.id
        }
        #expect(a.sent().first?.checkingDelivery == nil && a.sent().first?.targetHostID == there)
        #expect(a.dispatched.isEmpty && b.dispatched.map(\.id) == [original.id])
    }

    @Test func launchProviderUsesTheHarnessQualifiedModel() {
        #expect(FleetDispatch.launchProvider("kestrel:anthropic/claude") == "anthropic")
        #expect(FleetDispatch.launchProvider("openrouter/vendor/model:free") == "openrouter")
        #expect(FleetDispatch.launchProvider(nil) == nil)
    }

    @Test(arguments: [false, true])
    func stopFencesAReplayedNamedDispatch(offline: Bool) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id
        let call = OrchestratorCall.dispatch(work: [.init(title: "Stop", brief: "stall", host: b.name)], callID: "named-1")
        _ = try await desk.perform(call, from: id)
        _ = try await desk.perform(call, from: id)
        let thread = try await b.runningThread()
        let sent = try #require(a.sent().first)
        #expect(a.sent().count == 1 && sent.orchestratorWork == 1)
        let disconnected = Locked(offline)
        let target = try await b.hostID()
        if offline {
            try await Fleet.wait("sender sees running worker") { a.sent().first?.state == .running }
            // B accepted the create, but A restarted without confirmation and cannot reach B.
            try await a.server.queue.runThrowing {
                let engine = try #require(a.server.fleet?.dispatch)
                let connected = engine.client
                engine.client = { disconnected.current ? nil : connected($0) }
                engine.outbound[sent.id]?.state = .heldRestart
                engine.save()
            }
            try await Fleet.wait("only worker is uncertain") {
                a.server.state.agents.first { $0.id == id }?.orchestrator?[1]?.state == .needsYou
            }
            #expect(desk.lead(id)?.isBusy == true)
        }
        try await desk.stop(id)
        if offline {
            try await desk.resume(id)
            try await a.server.queue.runThrowing {
                let engine = try #require(a.server.fleet?.dispatch)
                var late = try #require(engine.record(sent.id))
                late.state = .delivering
                late.workerRevision = (late.workerRevision ?? 0) + 1
                late.remoteAgentID = thread.id
                late.resultText = "Late result"
                let accepted = engine.changed(late, from: target)
                #expect(accepted)
                let saved = try Data(contentsOf: engine.directory.appendingPathComponent(FleetDispatch.outboundFile))
                let records = try JSONDecoder().decode([FleetDispatchRecord].self, from: saved)
                let pending = try #require(records.first { $0.id == sent.id })
                #expect(pending.state == .cancelled && pending.cancelPending == true)
                #expect(pending.targetHostID == target && pending.parentAgentID == id && pending.resultText == nil)
                disconnected.withValue { $0 = false }
                engine.evaluate()
            }
            try await Fleet.wait("cancel acknowledged") { a.sent().first?.cancelPending == nil }
            #expect(desk.lead(id)?.updates.isEmpty == true && a.sent().count == 1)
        }
        try await Fleet.wait("receiver to honor Stop") { b.taken().first?.state == .cancelled }
        var create = FleetDispatchCreate(dispatchID: sent.id, task: sent.task, title: sent.title, repoKey: sent.repoKey,
            commitSHA: sent.commitSHA, model: sent.model, thinking: sent.thinking,
            from: .init(hostID: sent.parentHostID, hostName: sent.parentHostName, agentID: id, agentTitle: sent.parentTitle))
        create.orchestratorWork = 1
        let replay = create
        let answer = await b.server.queue.run { () -> FleetDispatchState? in
            var state: FleetDispatchState?
            b.server.fleet?.dispatch.receiveCreate(replay, from: sent.parentHostID) { state = try? $0.get().state }
            return state
        }
        #expect(answer == .cancelled)
        #expect(b.dispatched.map(\.id) == [thread.id])
        #expect(a.server.state.agents.first { $0.id == id }?.orchestrator?[1]?.state == .stopped)
    }

    @Test func oldAndStalePeersAreNotEligibleEvenByName() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        let target = try await b.hostID()
        let record = FleetDispatchRecord(parentHostID: try await a.hostID(), parentHostName: a.name, title: "Check", task: "Read",
                                         repoKey: Fleet.repoKey, model: Self.model, createdAt: 0)
        func eligible() -> Bool {
            a.server.queue.sync { a.server.fleet?.dispatch.readyMacs(record).contains { $0.hostID == target } == true }
        }
        #expect(eligible())
        a.server.queue.sync { a.server.fleet?.dispatch.capabilityOverride = { _ in [] } }
        #expect(!eligible())
        a.server.queue.sync { a.server.fleet?.dispatch.capabilityOverride = nil }
        a.clock.advance(FleetRoom.staleAfter + 1)
        #expect(!eligible())
    }

    @Test func sendingOffIsLocalAndRefusesExplicitRemoteAtomically() async throws {
        let (a, b, _) = try await Fleet.pair(sendWork: false, isolatedPi: true, loopbackOnly: true)
        defer { a.stop(); b.stop() }
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id
        await #expect(throws: OrchestratorRefusal.self) {
            try await desk.perform(.dispatch(work: [.init(title: "Here", brief: "stall", host: "local"),
                                                     .init(title: "There", brief: "stall", host: b.name)]), from: id)
        }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Automatic", brief: "stall")]), from: id)
        try await Fleet.wait("local W1") { a.server.state.agents.contains { $0.startedBy?.agentID == id } }
        let current = try #require(a.server.state.agents.first { $0.id == id }?.orchestrator)
        #expect(current.work.count == 1 && current[1]?.placement == .local)
        #expect(a.sent().isEmpty && b.taken().isEmpty)
    }

    @Test func explicitServiceTierCannotBeDroppedForRemotePlacement() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true,
                                             modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id
        await #expect(throws: OrchestratorRefusal.self) {
            try await desk.perform(.dispatch(work: [.init(title: "Tiered", brief: "stall", speed: .standard,
                                                          host: b.name)]), from: id)
        }
        #expect(a.server.state.agents.first { $0.id == id }?.orchestrator?.work.isEmpty == true)
        #expect(a.sent().isEmpty && b.taken().isEmpty)
    }
}
