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

    @Test func leadHistorySpillsOnlyCommittedCallsAndFencesMissingStorage() throws {
        let root = try makeScratchDirectory("receipts")
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = AgentID()
        let calls = Dictionary(uniqueKeysWithValues: (1...4096).map { ("call-\($0)", [$0]) })
        let legacy = try JSONEncoder().encode(["dispatchCalls": calls])
        let lead = try JSONDecoder().decode(OrchestratorLead.self, from: legacy)
        let draft = OrchestratorWork.Draft(title: "Ship", brief: "Work", spaceID: SpaceID())
        typealias Lookup = DispatchHistory.LeadLookup
        let db = root.appendingPathComponent(DispatchHistory.file)
        try Data("not a database".utf8).write(to: db)
        #expect(throws: OrchestratorRefusal.self) { try Lookup(lead, owner: owner, call: "new", directory: root) }
        try FileManager.default.removeItem(at: db)
        // Simulate losing the workspace rename after a successful archive.
        _ = try Lookup(lead, owner: owner, call: "new", directory: root)
        var next = lead
        let prior = try Lookup(lead, owner: owner, call: "new", directory: root).apply(to: &next)
        let fresh = try next.dispatchAfterLookup([(draft, [])], callID: "new", archived: prior, at: Date())
        #expect(fresh == [4097])
        let snapshot = try JSONEncoder().encode(next)
        #expect(snapshot.count < 4096)
        var restarted = try JSONDecoder().decode(OrchestratorLead.self, from: snapshot)
        #expect(throws: OrchestratorRefusal.self) { try restarted.dispatch([(draft, [])], callID: "call-1", at: Date()) }
        let archived = try Lookup(restarted, owner: owner, call: "call-1", directory: root).apply(to: &restarted)
        let replay = try restarted.dispatchAfterLookup([(draft, [])], callID: "call-1", archived: archived, at: Date())
        #expect(replay == [1] && restarted.work.count == 1)
        var other = OrchestratorLead()
        let independent = try Lookup(other, owner: AgentID(), call: "call-1", directory: root).apply(to: &other)
        _ = try other.dispatchAfterLookup([(draft, [])], callID: "call-1", archived: independent, at: Date())
        #expect(other.work.count == 1)
        try FileManager.default.removeItem(at: db)
        #expect(throws: OrchestratorRefusal.self) { try Lookup(next, owner: owner, call: "call-1", directory: root) }
    }

    @Test func leadHistoryReplaysCannotLowerTheRollbackFence() throws {
        let root = try makeScratchDirectory("rollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let db = root.appendingPathComponent(DispatchHistory.file)
        let owner = AgentID()
        let draft = OrchestratorWork.Draft(title: "Work", brief: "Run", spaceID: SpaceID())
        var lead = OrchestratorLead()
        func dispatch(_ number: Int) throws -> [Int] {
            let call = "call-\(number)"
            let lookup = try DispatchHistory.LeadLookup(lead, owner: owner, call: call, directory: root)
            let prior = try lookup.apply(to: &lead)
            return try lead.dispatchAfterLookup([(draft, [])], callID: call, archived: prior, at: Date())
        }
        for i in 1...128 { #expect(try dispatch(i) == [i]) }
        let firstSpill = try Data(contentsOf: db)
        for i in 1...64 { #expect(try dispatch(i) == [i]) }
        #expect(try dispatch(1) == [1])
        #expect(lead.dispatchReceipts?.isEmpty == true)
        // A pre-fix host may have already filled the tail entirely with replays.
        lead.dispatchReceipts = Dictionary(uniqueKeysWithValues: (1...64).map {
            (OrchestratorLead.receiptKey("call-\($0)"), $0..<($0 + 1))
        })
        #expect(try dispatch(1) == [1])
        #expect(lead.dispatchWitness == OrchestratorLead.receiptKey("call-128"))
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let file = try FileHandle(forWritingTo: db)
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: firstSpill)
        try file.close()
        // Prove this is a readable earlier index, not a permission or format error.
        var earlier = lead
        earlier.dispatchWitness = OrchestratorLead.receiptKey("call-64")
        let lookup = try DispatchHistory.LeadLookup(earlier, owner: owner, call: "call-1", directory: root)
        #expect(lookup.prior == 1..<2)
        #expect(throws: OrchestratorRefusal.self) { try dispatch(65) }
        #expect(lead.work.count == 128 && lead[129] == nil)
    }

    @Test func retiredWorkerRejectsCreateAcrossRestart() throws {
        let root = try makeScratchDirectory("retired")
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DispatchQueue(label: "retired-worker")
        let sender = UUID(), destination = UUID(), parent = AgentID()
        func receiver() -> FleetDispatch {
            let clock: @Sendable () -> Date = { Date(timeIntervalSince1970: 1) }
            let engine = FleetDispatch(queue: queue, directory: root, hostID: destination,
                                       pressure: FleetPressure(queue: queue, clock: clock), clock: clock)
            engine.load()
            return engine
        }
        var first = FleetDispatchRecord(parentAgentID: parent, parentHostID: sender, parentHostName: "sender",
            targetHostID: destination, state: .running, title: "Old title", task: "Private payload", repoKey: "repo",
            commitSHA: String(repeating: "a", count: 40), createdAt: 0)
        first.orchestratorWork = 1
        // Legacy array, no retirement file. Stop through the actual receiver control.
        let file = root.appendingPathComponent(FleetDispatch.inboundFile)
        try JSONEncoder().encode([FleetDispatch.Inbound(record: first)]).write(to: file)
        let engine = receiver()
        var stopped: FleetDispatchState?
        engine.control(first.id, .cancel, from: sender) { stopped = try? $0.get().state }
        try #require(stopped == .cancelled)
        for i in 0...FleetDispatch.keptFinished {
            let later = FleetDispatchRecord(parentHostID: sender, parentHostName: "sender", state: .done,
                title: "Later", task: "Later", repoKey: "repo", createdAt: 2000 + Double(i))
            engine.inbound[later.id] = .init(record: later)
        }
        let write = engine.writeLedger
        engine.writeLedger = { data, url in url.lastPathComponent != FleetDispatch.retiredFile && write(data, url) }
        #expect(!engine.commitLedger())
        #expect(engine.inbound[first.id]?.cancelledBySender == true)
        #expect(receiver().inbound[first.id] == nil, "The SQLite transaction committed before the failed marker write")
        // Crash after publishing the fence but before retiring the display row.
        engine.writeLedger = { data, url in url.lastPathComponent != FleetDispatch.inboundFile && write(data, url) }
        #expect(!engine.commitLedger())
        let interrupted = receiver()
        #expect(interrupted.inbound[first.id] == nil)
        engine.writeLedger = write
        try #require(engine.commitLedger())
        let retired = try Data(contentsOf: root.appendingPathComponent(FleetDispatch.retiredFile))
        #expect(try JSONDecoder().decode(UUID.self, from: retired) == first.id)
        #expect(try !String(contentsOf: file, encoding: .utf8).contains(first.task))

        var create = FleetDispatchCreate(dispatchID: first.id, task: first.task, title: first.title, repoKey: first.repoKey,
            commitSHA: first.commitSHA, from: .init(hostID: sender, hostName: "sender", agentID: parent, agentTitle: "lead"))
        create.orchestratorWork = 1
        var otherHost = create, otherLead = create, stripped = create
        otherHost.from.hostID = UUID()
        otherLead.from.agentID = AgentID()
        stripped.orchestratorWork = nil
        let restarted = receiver()
        #expect(engine.inbound.count == FleetDispatch.keptFinished && restarted.inbound.count == FleetDispatch.keptFinished)
        for host in [engine, interrupted, restarted] {
            #expect(host.workerReceipts[first.id] == nil)
            for attempt in [create, otherHost, otherLead, stripped] {
                var refusal: FleetDispatchRefusal?
                host.receiveCreate(attempt, from: attempt.from.hostID) {
                    if case .failure(let error) = $0 { refusal = error }
                }
                #expect(refusal == FleetDispatch.workerOwnershipRefusal)
                #expect(host.inbound[first.id] == nil)
            }
            var fresh = otherLead
            fresh.dispatchID = UUID()
            #expect(host.createFence(fresh) == nil)
        }
        // Migrate the old full JSON file, then admit and retire one more worker.
        let legacy = [first.id] + (1..<65_536).map { _ in UUID() }
        let marker = root.appendingPathComponent(FleetDispatch.retiredFile)
        try JSONEncoder().encode(legacy).write(to: marker)
        let full = receiver()
        var fresh = create
        fresh.dispatchID = UUID()
        #expect(full.createFence(fresh) == nil)
        var completed = first
        completed.id = fresh.dispatchID
        completed.state = .done
        full.inbound[fresh.dispatchID] = .init(record: completed)
        try #require(full.commitLedger())
        let beyond = receiver()
        #expect(beyond.createFence(create) == FleetDispatch.workerOwnershipRefusal)
        #expect(beyond.createFence(fresh) == FleetDispatch.workerOwnershipRefusal)
        fresh.dispatchID = UUID()
        #expect(beyond.createFence(fresh) == nil)
        #expect(try Data(contentsOf: marker).count < 100)
        try FileManager.default.removeItem(at: root.appendingPathComponent(DispatchHistory.file))
        #expect(receiver().createFence(create) == FleetDispatch.workerWriteRefusal)
        try Data("invalid".utf8).write(to: marker)
        let unreadable = receiver()
        #expect(unreadable.createFence(create) == FleetDispatch.workerWriteRefusal)
        #expect(!unreadable.commitLedger())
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
        let space = SpaceID()
        try await desk.change(id) { lead, now in
            for i in 1...64 {
                let draft = OrchestratorWork.Draft(title: "Later", brief: "Settled", spaceID: space)
                let batch = try lead.dispatch([(draft, [])], callID: "settled-\(i)", at: now)
                try lead.settle(batch[0], .done, note: "", at: now)
            }
        }
        _ = try await desk.perform(call, from: id)
        let old = OrchestratorCall.dispatch(work: [.init(title: "Old", brief: "stall", host: b.name)], callID: "settled-1")
        let answerForOld = try await desk.perform(old, from: id)
        #expect(answerForOld.contains("Already dispatched W2.") && a.sent().count == 1)
        try await desk.stop(id)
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
}
