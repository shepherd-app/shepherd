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
    nonisolated static let model = "stub/model-a"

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
        let done = try #require(a.sent().first)
        #expect(done.workerReceiptHash != nil && done.resultBranchFacts?.branch == thread.worktreeBranch)
        #expect(done.remoteAgentID == thread.id && done.branch == thread.worktreeBranch)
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

    @Test func workerReceiptIsAtomicAndExactAcrossLedgerRoundTrip() async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true)
        defer { a.stop(); b.stop() }
        let peer = try await b.hostID()
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            var receipt = FleetDispatchRecord(parentAgentID: AgentID(), parentHostID: engine.hostID, parentHostName: a.name,
                targetHostID: peer, state: .preparing, title: "W1", task: "Read", repoKey: Fleet.repoKey,
                commitSHA: origin.sha, model: Self.model, thinking: "off", createdAt: 1)
            receipt.orchestratorWork = 1
            let id = receipt.id
            engine.outbound[id] = receipt
            func reject(_ bad: FleetDispatchRecord, from sender: UUID) {
                let before = engine.record(id)
                #expect(!engine.changed(bad, from: sender))
                #expect(engine.record(id) == before)
            }
            reject(receipt, from: peer)
            receipt.workerRevision = 0
            reject(receipt, from: peer)
            receipt.workerRevision = 1
            receipt.workerStarted = false
            let delayed = receipt
            receipt.workerRevision = 2
            receipt.branch = "fleet/read"
            receipt.remoteAgentID = AgentID()
            reject(receipt, from: peer)
            receipt.remoteAgentID = nil
            reject(receipt, from: UUID())
            #expect(engine.changed(receipt, from: peer))
            let ledger = engine.directory.appendingPathComponent(FleetDispatch.outboundFile)
            let preparing = try #require(engine.record(id))
            let bytes = try Data(contentsOf: ledger)
            engine.outbound[id] = nil
            engine.load()
            #expect(engine.record(id) == preparing)
            engine.created(id, .success(delayed), completion: nil)
            #expect(engine.record(id) == preparing)
            #expect(try Data(contentsOf: ledger) == bytes)
            var conflict = delayed
            conflict.parentAgentID = AgentID()
            #expect(engine.workerReceipt(conflict, preparing, createReply: true) == .reject)
            receipt.workerRevision = 3
            receipt.remoteAgentID = AgentID()
            receipt.state = .running
            receipt.activity = "Reading"
            #expect(engine.changed(receipt, from: peer))
            let saved = try Data(contentsOf: engine.directory.appendingPathComponent(FleetDispatch.outboundFile))
            let restored = try #require(JSONDecoder().decode([FleetDispatchRecord].self, from: saved).first)
            engine.outbound[id]?.workerReceiptHash = nil
            reject(receipt, from: peer) // A legacy projection cannot prove equal-revision identity.
            engine.outbound[id] = restored
            #expect(engine.changed(receipt, from: peer))
            #expect(engine.record(id) == restored)
            let conflicts: [(inout FleetDispatchRecord) -> Void] = [
                { $0.title = "changed"; $0.titleRevision = 5 }, { $0.activity = "changed" },
                { $0.updatedAt += 1 }, { $0.failureDetail = "changed" }, { $0.workerStarted = true },
                { $0.resultBranchFacts = .init(branch: "fleet/read") }
            ]
            for conflict in conflicts {
                var bad = receipt
                conflict(&bad)
                reject(bad, from: peer)
            }
            receipt.workerRevision = 4
            receipt.workerStarted = true
            receipt.state = .delivering
            receipt.resultText = "Finished"
            receipt.activity = nil
            receipt.resultBranchFacts = .init(branch: "fleet/read")
            for state in [FleetDispatchState.delivering, .done] {
                var unstarted = receipt
                unstarted.state = state
                unstarted.workerStarted = false
                reject(unstarted, from: peer)
                unstarted.workerStarted = nil
                reject(unstarted, from: peer)

                var separate = restored
                separate.id = UUID()
                engine.outbound[separate.id] = separate
                var incomplete = receipt
                incomplete.id = separate.id
                incomplete.state = state
                incomplete.resultBranchFacts = nil
                #expect(engine.changed(incomplete, from: peer))
                let failed = try #require(engine.record(separate.id))
                #expect(failed.state == .failed && failed.failure == FleetDispatchCode.turnFailed)
                #expect(failed.resultText == nil && failed.failureDetail?.contains("branch") == true)
                engine.load()
                #expect(engine.changed(incomplete, from: peer))
                #expect(engine.record(separate.id) == failed)
            }
            let swaps: [(inout FleetDispatchRecord) -> Void] = [
                { $0.branch = nil }, { $0.branch = "other"; $0.resultBranchFacts = .init(branch: "other") },
                { $0.resultBranchFacts = .init(branch: "other") }, { $0.remoteAgentID = AgentID() },
                { $0.remoteAgentID = nil }, { $0.workerRevision = 1 }, { $0.workerRevision = nil }
            ]
            for swap in swaps {
                var bad = receipt
                bad.titleRevision = 5
                bad.title = "Do not merge"
                swap(&bad)
                reject(bad, from: peer)
            }
            #expect(engine.changed(receipt, from: peer))
            let accepted = try #require(engine.record(id))
            #expect(accepted.resultText == "Finished" && accepted.resultBranchFacts == receipt.resultBranchFacts)
            engine.outbound[id]?.state = .done
            #expect(engine.changed(receipt, from: peer))
            #expect(engine.record(id)?.state == .done)
            receipt.resultBranchFacts?.ahead = 42
            reject(receipt, from: peer)
        }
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
        try await Fleet.wait("lost transfer") { a.sent().first?.checkingDelivery == true }
        let sent = try #require(a.sent().first)
        let digest = try #require(sent.workerBundle)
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

    @Test func changedParentDepthCannotReplayOrReplaceAWorker() async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true)
        defer { a.stop(); b.stop() }
        let sender = try await a.hostID()
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            let parent = AgentID()
            var known = FleetDispatchRecord(parentAgentID: parent, parentHostID: sender, parentHostName: a.name,
                targetHostID: engine.hostID, state: .failed, failure: FleetDispatchCode.commitUnreachable,
                title: "W1", task: "Read", repoKey: Fleet.repoKey, commitSHA: origin.sha, createdAt: 1)
            known.orchestratorWork = 1
            known.parentDepth = 2
            engine.inbound[known.id] = .init(record: known)
            #expect(engine.commitLedger())
            let original = try #require(engine.inbound[known.id])
            var replay = FleetDispatchCreate(dispatchID: known.id, task: known.task, title: known.title,
                repoKey: known.repoKey, commitSHA: origin.sha,
                from: .init(hostID: sender, hostName: a.name, agentID: parent, agentTitle: "", depth: 1))
            replay.orchestratorWork = 1
            let hash = FleetHash(of: Data())
            for recovery in [false, true] {
                if recovery {
                    replay.snapshot = .init(commit: origin.sha, rootHash: hash, digest: hash, files: 0,
                        directories: 0, deletions: 0, parts: 0, fileCount: 0, bytes: 0, repoOnly: true)
                }
                var refusal: FleetDispatchRefusal?
                engine.receiveCreate(replay, from: sender) {
                    if case .failure(let error) = $0 { refusal = error }
                }
                #expect(refusal?.code == FleetDispatchCode.invalid)
                #expect(engine.inbound[known.id] == original)
            }
        }
        #expect(b.dispatched.isEmpty)
    }

    @Test func stopFencesAReplayedNamedDispatch() async throws {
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
        try await desk.stop(id)
        try await Fleet.wait("receiver to honor Stop") { b.taken().first?.state == .cancelled }
        var create = FleetDispatchCreate(dispatchID: sent.id, task: sent.task, title: sent.title, repoKey: sent.repoKey,
            commitSHA: sent.commitSHA, model: sent.model, thinking: sent.thinking,
            from: .init(hostID: sent.parentHostID, hostName: sent.parentHostName, agentID: id, agentTitle: sent.parentTitle, depth: sent.parentDepth))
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
        let (parent, desk) = try await lead(on: a)
        a.server.queue.sync {
            a.server.fleet?.dispatch.capabilityOverride = { _ in [RemoteProtocol.fleetDispatchOrchestratorCapability] }
        }
        #expect(!eligible())
        for name in [b.name, target.uuidString] {
            await #expect(throws: OrchestratorRefusal.self) {
                try await desk.perform(.dispatch(work: [.init(title: "Old", brief: "stall", host: name)]), from: parent.agent.id)
            }
        }
        #expect(a.sent().isEmpty && b.taken().isEmpty)
        a.server.queue.sync { a.server.fleet?.dispatch.capabilityOverride = nil }
        #expect(eligible())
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
}
