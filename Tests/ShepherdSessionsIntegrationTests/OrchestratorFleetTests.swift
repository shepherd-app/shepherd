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

    func lead(on mac: Fleet.Mac, running: Bool = false) async throws -> (Fleet.Parent, OrchestratorDesk) {
        let parent: Fleet.Parent
        if running {
            let id = try await mac.local.startThread(.init(spaceID: mac.space.id, name: "Lead"))
            let agent = try #require(mac.server.state.agents.first { $0.id == id })
            parent = Fleet.Parent(agent: agent, extension: try ExtensionClient(path: mac.host.socketPath), mac: mac)
            try await Fleet.wait("lead to serve") {
                mac.server.queue.sync { mac.server.rpcThread(forAgent: id)?.isServable == true }
            }
        } else {
            parent = try await mac.parent()
        }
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
        let finished = try #require(b.taken().first)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            // Replayed result and a create answer arriving after completion must both be inert.
            #expect(engine.changed(finished, from: target))
            #expect(!engine.result(record.id, text: "second", facts: nil, from: target))
            engine.created(record.id, .failure(RemoteHostClientError.disconnected), completion: nil)
            #expect(engine.record(record.id)?.state == .done && engine.record(record.id)?.resultText != "second")
        }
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

    @Test(arguments: [false, true])
    func scopedFollowUpRunsOnceOrHoldsAcrossRestart(interrupt: Bool) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "Inspect", kind: .research, host: b.name)]), from: owner)
        let thread = try await b.runningThread()
        try await Fleet.wait("initial native turn") {
            b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.actualTurnSettled == true }
        }
        try b.report(thread.id, .working)
        try await Fleet.wait("initial work") { b.taken().first?.workerStarted == true }
        try b.report(thread.id, .done)
        _ = try #require(await parent.nextMessage())
        try await Fleet.wait("initial result") { a.sent().first?.state == .done && b.taken().first?.state == .done }
        let first = try #require(a.sent().first)
        let target = try #require(first.targetHostID)
        let call = OrchestratorCall.send(work: 1, text: "Follow up", callID: "follow-1")
        a.settings.withValue { $0.fleetThreadsCanSend = false }
        a.server.fleetHostSettingsChanged(a.settings.current)
        await #expect(throws: OrchestratorRefusal.self) { try await desk.perform(call, from: owner) }
        a.settings.withValue { $0.fleetThreadsCanSend = true }
        a.server.fleetHostSettingsChanged(a.settings.current)
        await a.server.queue.run { a.server.fleet?.dispatch.capabilityOverride = { _ in [] } }
        await #expect(throws: OrchestratorRefusal.self) { try await desk.perform(call, from: owner) }
        await a.server.queue.run { a.server.fleet?.dispatch.capabilityOverride = nil }
        #expect(a.sent().first == first)

        let prompts = Locked<[String]>([])
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            let send = engine.host.sendWorkerTurn
            engine.host.sendWorkerTurn = { turn, text, authorized, reply in
                prompts.withValue { $0.append(text) }
                if interrupt { reply(true) } else { send(turn, text, authorized, reply) }
            }
        }
        let one = Task { @MainActor in try? await desk.perform(call, from: owner) }
        let two = Task { @MainActor in try? await desk.perform(.send(work: 1, text: "Competing", callID: "follow-2"), from: owner) }
        let results = await [one.value, two.value]
        #expect(results.compactMap { $0 }.count == 1)
        try await Fleet.wait("one scoped prompt") { prompts.current.count == 1 }
        #expect(prompts.current[0].contains("an agent, not the user"))
        let operation = try #require(a.sent().first?.workerTurn)
        let replay = FleetWorkerTurn(operation: operation, previous: nil, revision: try #require(first.workerRevision),
                                     parent: owner, work: 1, thread: thread.id, text: results[0] == nil ? "Competing" : "Follow up")
        if interrupt {
            // Forget the answer on A and reload both ledgers at the uncertain boundary.
            try await a.server.queue.runThrowing {
                let engine = try #require(a.server.fleet?.dispatch)
                engine.outbound[first.id]?.workerRevision = first.workerRevision
                engine.outbound[first.id]?.workerReceiptHash = nil
                engine.outbound[first.id]?.checkingDelivery = true
                try #require(engine.commitLedger())
                engine.outbound.removeAll()
                engine.load()
                engine.reconcile()
            }
            try await b.server.queue.runThrowing {
                let engine = try #require(b.server.fleet?.dispatch)
                engine.inbound.removeAll()
                engine.load()
                engine.pushPending()
            }
            try await Fleet.wait("held follow-up") {
                a.sent().first?.state == .heldRestart && desk.lead(owner)?[1]?.placement?.remote?.uncertain == true
            }
            #expect(desk.lead(owner)?[1]?.placement?.remote?.result == nil)
        } else {
            try await Fleet.wait("scoped result") { a.sent().first?.state == .done && b.taken().first?.state == .done }
            #expect(desk.lead(owner)?[1]?.placement?.remote?.turn == operation)
            #expect(desk.lead(owner)?[1]?.placement?.remote?.result?.contains("Hello") == true)
        }
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            var answer: FleetDispatchRecord?
            engine.control(first.id, .workerTurn(replay), from: first.parentHostID) { answer = try? $0.get() }
            #expect(answer?.workerTurn == operation)
            var denied = false
            engine.control(first.id, .message(text: "bypass", delivery: .followUp), from: first.parentHostID) {
                if case .failure = $0 { denied = true }
            }
            #expect(denied)
            let peers = engine.peers
            engine.peers = { [] }
            defer { engine.peers = peers }
            var revoked = false
            engine.control(first.id, .workerTurn(replay), from: first.parentHostID) {
                if case .failure = $0 { revoked = true }
            }
            #expect(revoked)
        }
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            var stale = first
            stale.workerRevision = 9999
            #expect(!engine.changed(stale, from: target))
            #expect(engine.record(first.id)?.workerTurn == operation)
        }
        await #expect(throws: OrchestratorRefusal.self) {
            try await desk.perform(.send(work: 1, text: replay.text, callID: results[0] == nil ? "follow-2" : "follow-1"), from: owner)
        }
        #expect(prompts.current.count == 1 && b.dispatched.count == 1)
        if interrupt {
            try await desk.stop(owner)
            try await Fleet.wait("stop of held turn") { b.taken().first?.state == .cancelled }
            #expect(desk.lead(owner)?[1]?.state == .stopped)
        }
    }

    @Test(arguments: ["lost", "lost-stop", "native-stop", "retire", "write"])
    func followUpFaults(_ fault: String) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "Inspect", kind: .research, host: b.name)]), from: owner)
        let thread = try await b.runningThread()
        try await Fleet.wait("initial native turn") {
            b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.actualTurnSettled == true }
        }
        try b.report(thread.id, .working)
        try await Fleet.wait("initial work") { b.taken().first?.workerStarted == true }
        try b.report(thread.id, .done)
        _ = try #require(await parent.nextMessage())
        try await Fleet.wait("initial result") { a.sent().first?.state == .done && b.taken().first?.state == .done }
        let first = try #require(a.sent().first)
        let lost = fault.hasPrefix("lost")
        if fault == "write" {
            // A's worker send must depend only on the requested outbound claim.
            await a.server.queue.run {
                a.server.fleet?.dispatch.writeLedger = { data, url in
                    url.lastPathComponent != FleetDispatch.inboundFile && FleetStore.write(data, to: url)
                }
            }
        }
        let sends = Locked(0)
        let reached = Locked(false)
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            if lost {
                // The request reaches the other end of a broken link before admission.
                engine.capabilityOverride = { _ in reached.withValue { $0 = true }; return [] }
            }
            if fault == "write" {
                // Outbound failure on B cannot undo B's durable inbound claim.
                engine.writeLedger = { data, url in
                    url.lastPathComponent != FleetDispatch.outboundFile && FleetStore.write(data, to: url)
                }
            }
            engine.host.sendWorkerTurn = { [weak engine] turn, _, _, reply in
                sends.withValue { $0 += 1 }
                if fault == "write" {
                    engine?.writeLedger = { data, url in
                        url.lastPathComponent != FleetDispatch.inboundFile && FleetStore.write(data, to: url)
                    }
                    engine?.workerConsumed(turn.thread, operation: turn.operation)
                    engine?.workerTurnStopped(turn.thread)
                }
                reply(true)
            }
        }
        _ = try await desk.perform(.send(work: 1, text: "Again", callID: "fault"), from: owner)
        let operation = try #require(a.sent().first?.workerTurn)
        let command = FleetDispatchControl.workerTurn(.init(operation: operation, previous: nil,
            revision: try #require(first.workerRevision), parent: owner, work: 1, thread: thread.id, text: "Again"))
        if lost {
            try await Fleet.wait("no acceptance") {
                reached.current && a.server.queue.sync { a.server.fleet?.dispatch.sending.contains(first.id) == false }
            }
            #expect(a.sent().first?.checkingDelivery == true && b.taken().first?.workerTurn == nil)
            await b.server.queue.run { b.server.fleet?.dispatch.capabilityOverride = nil }
            if fault == "lost-stop" { try await desk.stop(owner) }
            try await a.server.queue.runThrowing {
                let engine = try #require(a.server.fleet?.dispatch)
                engine.outbound.removeAll()
                engine.load()
                engine.linkChanged()
            }
            let expected: FleetDispatchState = fault == "lost" ? .failed : .cancelled
            try await Fleet.wait("durable negative fence") {
                a.sent().first?.state == expected && a.sent().first?.cancelPending != true && b.taken().first?.state == expected
            }
            try await b.server.queue.runThrowing {
                let engine = try #require(b.server.fleet?.dispatch)
                engine.load()
                var receipt: FleetDispatchRecord?
                engine.control(first.id, command, from: first.parentHostID) { receipt = try? $0.get() }
                #expect(receipt?.workerTurn == operation && receipt?.state == expected)
            }
            #expect(sends.current == 0)
        } else {
            try await Fleet.wait("direct follow-up acknowledgement") {
                sends.current == 1 && a.server.queue.sync { a.server.fleet?.dispatch.sending.contains(first.id) == false }
            }
            let acknowledged = try #require(a.sent().first)
            #expect(acknowledged.state == .running && acknowledged.workerReceiptHash != nil)
            try await b.server.queue.runThrowing {
                let engine = try #require(b.server.fleet?.dispatch)
                let native = try #require(b.server.rpcThread(forAgent: thread.id))
                switch fault {
                case "native-stop":
                    engine.workerConsumed(thread.id, operation: operation)
                    native.stop(explicit: true) { _ in }
                    engine.workerSettled(thread.id, assistant: native.lastTurnAssistant)
                case "retire":
                    native.onUnconsumedDispatchRetired?(UUID())
                    #expect(engine.inbound[first.id]?.record.state == .running)
                    native.onUnconsumedDispatchRetired?(operation)
                default:
                    let durable = try #require(engine.savedInbound[first.id]?.record)
                    #expect(durable.workerTurn == operation && durable.state == .running && durable.workerStarted == false)
                    #expect(acknowledged.workerReceiptHash == FleetDispatch.receiptHash(durable))
                    #expect(acknowledged.workerRevision == durable.workerRevision)
                    #expect(engine.inbound[first.id]?.record.state == .cancelled)
                    engine.pushPending()
                    #expect(!engine.pushing.contains(first.id))
                    #expect(engine.savedInbound[first.id]?.record == durable)
                    for control in [FleetDispatchControl.status, command] {
                        var receipt: FleetDispatchRecord?
                        engine.control(first.id, control, from: first.parentHostID) { receipt = try? $0.get() }
                        #expect(receipt == durable)
                    }
                    engine.writeLedger = FleetStore.write
                    engine.pushPending()
                    #expect(engine.savedInbound[first.id]?.record.state == .cancelled)
                }
            }
            let expected: FleetDispatchState = fault == "retire" ? .heldRestart : .cancelled
            try await Fleet.wait("terminal without result") { a.sent().first?.state == expected }
            #expect(sends.current == 1)
        }
        #expect(a.sent().first?.resultText == nil && desk.lead(owner)?[1]?.placement?.remote?.result == nil)
    }

    @Test func followUpSubmitFailureRollsBackForRetry() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "Inspect", kind: .research, host: b.name)]), from: owner)
        let thread = try await b.runningThread()
        try await Fleet.wait("initial native turn") {
            b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.actualTurnSettled == true }
        }
        try b.report(thread.id, .working)
        try await Fleet.wait("initial work") { b.taken().first?.workerStarted == true }
        try b.report(thread.id, .done)
        _ = try #require(await parent.nextMessage())
        try await Fleet.wait("initial result") { a.sent().first?.state == .done && b.taken().first?.state == .done }
        let prior = try #require(desk.lead(owner)?[1]?.placement?.remote)
        let failed = Locked(false)
        await a.server.queue.run {
            a.server.fleet?.dispatch.writeLedger = { data, url in
                if url.lastPathComponent == FleetDispatch.outboundFile, data.count > 2 {
                    failed.withValue { $0 = true }
                    return false
                }
                return FleetStore.write(data, to: url)
            }
        }
        // The claim lands but the ledger submit fails: the desk must come back
        // settled so the same call can be retried.
        await #expect(throws: FleetDispatchRefusal.self) {
            try await desk.perform(.send(work: 1, text: "Again", callID: "retry-me"), from: owner)
        }
        #expect(failed.current)
        #expect(desk.lead(owner)?[1]?.placement?.remote == prior && desk.lead(owner)?[1]?.state == .done)
        #expect(a.sent().first?.workerTurn == nil)
        await a.server.queue.run { a.server.fleet?.dispatch.writeLedger = FleetStore.write }
        let answer = try await desk.perform(.send(work: 1, text: "Again", callID: "retry-me"), from: owner)
        #expect(answer.contains("Submitted follow-up"))
        let operation = try #require(desk.lead(owner)?[1]?.placement?.remote?.turn)
        #expect(a.sent().first?.workerTurn == operation)
        try await Fleet.wait("retried result") { a.sent().first?.state == .done && b.taken().first?.state == .done }
        #expect(desk.lead(owner)?[1]?.placement?.remote?.result != nil)
    }

    @Test func followUpRetryRescuesClaimThatNeverReachedTheLedger() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "Inspect", kind: .research, host: b.name)]), from: owner)
        let thread = try await b.runningThread()
        try await Fleet.wait("initial native turn") {
            b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.actualTurnSettled == true }
        }
        try b.report(thread.id, .working)
        try await Fleet.wait("initial work") { b.taken().first?.workerStarted == true }
        try b.report(thread.id, .done)
        _ = try #require(await parent.nextMessage())
        try await Fleet.wait("initial result") { a.sent().first?.state == .done && b.taken().first?.state == .done }
        // A crash between the desk claim and the ledger submit: the operation is
        // claimed on the desk but the ledger still holds the settlement.
        let prior = try #require(desk.lead(owner)?[1]?.placement?.remote)
        let stuckOperation = UUID()
        try await desk.change(owner) { lead, now in
            try lead.claimFollowUp(1, after: prior, callID: "crash-1", operation: stuckOperation, at: now)
        }
        #expect(a.sent().first?.workerTurn == nil)
        let answer = try await desk.perform(.send(work: 1, text: "Retry", callID: "retry-1"), from: owner)
        #expect(answer.contains("Submitted follow-up"))
        let current = try #require(desk.lead(owner)?[1]?.placement?.remote)
        #expect(current.turn != stuckOperation && current.turn != nil)
        #expect(current.followUpCalls?["crash-1"] == stuckOperation)
        #expect(a.sent().first?.workerTurn == current.turn)
        try await Fleet.wait("rescued result") { a.sent().first?.state == .done && b.taken().first?.state == .done }
        #expect(desk.lead(owner)?[1]?.placement?.remote?.result != nil)
    }

    @Test func stoppedFollowUpClaimCannotBeRescued() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "Inspect", kind: .research, host: b.name)]), from: owner)
        let thread = try await b.runningThread()
        try await Fleet.wait("initial native turn") {
            b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.actualTurnSettled == true }
        }
        try b.report(thread.id, .working)
        try await Fleet.wait("initial work") { b.taken().first?.workerStarted == true }
        try b.report(thread.id, .done)
        _ = try #require(await parent.nextMessage())
        try await Fleet.wait("initial result") { a.sent().first?.state == .done && b.taken().first?.state == .done }
        let prior = try #require(desk.lead(owner)?[1]?.placement?.remote)
        let stuckOperation = UUID()
        try await desk.change(owner) { lead, now in
            try lead.claimFollowUp(1, after: prior, callID: "crash-2", operation: stuckOperation, at: now)
        }
        try await desk.change(owner) { lead, now in
            try lead.settle(1, .stopped, note: "Stop", at: now)
        }
        // The ledger still holds the settlement, but the Stop wins: no rescue,
        // no resurrection.
        await #expect(throws: OrchestratorRefusal.self) {
            try await desk.perform(.send(work: 1, text: "Retry", callID: "retry-2"), from: owner)
        }
        let remote = try #require(desk.lead(owner)?[1]?.placement?.remote)
        #expect(desk.lead(owner)?[1]?.state == .stopped)
        #expect(remote.turn == stuckOperation && remote.result == nil && remote.stopRequested == true)
    }

    @Test func workerRetirementRequiresSafeCheckoutAndReplaysOnlyItsOwnReceipt() async throws {
        try #require(ShepherdPaths.supportDirectory().path == TestProcess.supportDirectory.path)
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a, running: true)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "Read the README", kind: .research, host: b.name)]), from: owner)
        let thread = try await b.runningThread()
        let path = try #require(thread.worktreePath)
        let tree = URL(fileURLWithPath: path)
        try #require(tree.resolvingSymlinksInPath().path.hasPrefix(TestProcess.supportDirectory.resolvingSymlinksInPath().path + "/"))
        let sender = try await a.hostID()
        // The receiver offers ordinary close but not scoped retirement.
        a.server.queue.sync { a.server.fleet?.dispatch.capabilityOverride = { _ in [RemoteProtocol.fleetDispatchCloseCapability] } }
        // The extension status must not outrun the stub's real opening prompt.
        try await Fleet.wait("opening turn settled") {
            b.server.queue.sync {
                guard let rpc = b.server.rpcThread(forAgent: thread.id) else { return false }
                return rpc.lastTurnAssistant != nil && rpc.canMoveSpace
            }
        }
        try b.report(thread.id, .working)
        try await Fleet.wait("worker started") { b.server.queue.sync { b.server.fleet?.dispatch.inbound.values.first?.startedWorking } == true }
        try b.report(thread.id, .done)
        guard case .message(let delivery, _, .task) = try await parent.read() else {
            throw WireError("expected lead notification")
        }
        try await Fleet.wait("socket enqueue, not consumption") {
            desk.lead(owner)?.updates.isEmpty == true && a.sent().first?.state == .done
        }
        let offered = try #require(a.sent().first)
        #expect(desk.lead(owner)?.canRetire(offered) == false)
        try parent.extension.send(.peerMessageReceived(agentID: owner, deliveryID: delivery))
        try await Fleet.wait("delivered result") {
            guard let record = a.sent().first else { return false }
            return desk.lead(owner)?.canRetire(record) == true && b.taken().first?.state == .done
        }
        let sent = try #require(a.sent().first)
        let key = try #require(FleetWorkerClose(sent))
        let id = sent.id
        func control(_ command: FleetDispatchControl, from peer: UUID) async -> FleetDispatchRecord? {
            await withCheckedContinuation { continuation in
                b.server.queue.async {
                    guard let engine = b.server.fleet?.dispatch else { return continuation.resume(returning: nil) }
                    engine.control(id, command, from: peer) { result in continuation.resume(returning: try? result.get()) }
                }
            }
        }
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            let entry = try #require(engine.inbound[id])
            let current = try #require(engine.host.state().agents.first { $0.id == thread.id })
            try #require(engine.mayRetire(entry, agent: current), "\(entry), \(current.status), \(String(describing: current.completedAt))")
            var held = entry
            held.workerRetained = true
            #expect(!engine.mayRetire(held, agent: current))
            held = entry
            held.expectsResult = true
            #expect(!engine.mayRetire(held, agent: current))
            held = entry
            held.unsent = true
            #expect(!engine.mayRetire(held, agent: current))
        }
        let close = FleetDispatchControl.closeWorker(key)
        #expect(await control(.close, from: sender) == nil)
        #expect(await control(close, from: UUID()) == nil)
        var forged = sent
        forged.parentAgentID = AgentID()
        let wrong = try #require(FleetWorkerClose(forged))
        #expect(await control(.closeWorker(wrong), from: sender) == nil)
        forged = sent
        forged.workerResultRevision = 1
        let stale = try #require(FleetWorkerClose(forged))
        #expect(await control(.closeWorker(stale), from: sender) == nil)

        let file = tree.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: file)
        try git(["config", "status.showUntrackedFiles", "no"], in: tree)
        #expect(await control(close, from: sender) == nil)
        try git(["add", "keep.txt"], in: tree)
        #expect(await control(close, from: sender) == nil)
        try git(["commit", "-qm", "Unique"], in: tree)
        let head = try Fleet.head(tree)
        #expect(await control(close, from: sender) == nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "keep")
        #expect(b.dispatched.map(\.id) == [thread.id] && b.taken().first?.closeReport == nil)
        // Publish only to the test's own bare repository. No URL lookup or external push.
        try git(["push", origin.url.path, "HEAD:refs/heads/safe"], in: tree)
        try git(["fetch", origin.url.path, "refs/heads/safe:refs/remotes/origin/safe"], in: tree)
        try FleetDispatch.checkWorkerCheckout(path, repo: b.folder.path, repoKey: key.repo, branch: key.branch)
        // In-progress Git ops and repo identity mismatch must fail preflight even on a clean tree.
        let gitDir = try #require(FleetDispatchGit.run(["rev-parse", "--path-format=absolute", "--git-dir"], in: path)?.output)
        let mergeHead = URL(fileURLWithPath: gitDir).appendingPathComponent("MERGE_HEAD")
        try Data((head + "\n").utf8).write(to: mergeHead)
        #expect(throws: FleetDispatchRefusal.self) {
            try FleetDispatch.checkWorkerCheckout(path, repo: b.folder.path, repoKey: key.repo, branch: key.branch)
        }
        try FileManager.default.removeItem(at: mergeHead)
        #expect(throws: FleetDispatchRefusal.self) {
            try FleetDispatch.checkWorkerCheckout(path, repo: b.folder.path, repoKey: "github.com/acme/other", branch: key.branch)
        }
        // Automatic retirement is OFF by default even when settled, consumed, clean, and pushed.
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            #expect(engine.automaticWorkerRetirement == false)
            engine.capabilityOverride = nil
            engine.retireWorkers()
            engine.linkChanged()
            #expect(engine.requestingRetirement.isEmpty && engine.record(id)?.closeReport == nil)
        }
        #expect(b.dispatched.map(\.id) == [thread.id])
        // Pause after receiver Git preflight. A new dependency and a reopen
        // must win over the stale request, including after a ledger reload.
        let gate = FleetTestGate()
        await gate.close()
        defer { Task { await gate.open() } }
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            engine.automaticWorkerRetirement = true
            engine.capabilityOverride = { _ in [RemoteProtocol.fleetDispatchCloseCapability] }
            engine.retireWorkers()
            #expect(engine.requestingRetirement.isEmpty)
            engine.capabilityOverride = nil
            let link = engine.client
            engine.client = { _ in nil }
            engine.outbound.removeAll()
            engine.load()
            engine.linkChanged()
            #expect(engine.requestingRetirement.isEmpty && engine.record(id)?.closeReport == nil)
            let authorize = engine.host.authorizeRetirement
            engine.host.authorizeRetirement = { request in
                await gate.pass()
                return try await authorize(request)
            }
            engine.client = link
            engine.linkChanged()
        }
        try await Fleet.wait("Git preflight") { await gate.waiting == 1 }
        let space = a.space.id
        try await desk.change(owner) { lead, now in
            try lead.settle(1, .needsYou, note: "Reopened", at: now)
            try lead.add(.init(title: "Depends", brief: "Pending", spaceID: space, after: [1]), at: now)
        }
        await gate.open()
        try await Fleet.wait("stale request refused") {
            a.server.queue.sync { a.server.fleet?.dispatch.retirementRetry[id] != nil }
        }
        #expect(b.dispatched.map(\.id) == [thread.id] && b.taken().first?.closeReport == nil)
        try await desk.change(owner) { lead, now in
            try lead.settle(2, .done, note: "", at: now)
            try lead.settle(1, .done, note: "", at: now)
        }
        // Refusing the intent write must leave the worker intact even on a clean checkout.
        let refused = Locked(false)
        b.server.queue.sync {
            b.server.fleet?.dispatch.writeLedger = { data, url in
                if url.lastPathComponent == FleetDispatch.inboundFile,
                   String(decoding: data, as: UTF8.self).contains("\"retiringWorker\":") {
                    refused.withValue { $0 = true }
                    return false
                }
                return FleetStore.write(data, to: url)
            }
        }
        a.clock.advance(10)
        a.server.queue.sync { a.server.fleet?.dispatch.linkChanged() }
        try await Fleet.wait("intent write refusal") {
            refused.current && a.server.queue.sync { a.server.fleet?.dispatch.requestingRetirement.isEmpty == true }
        }
        try #require(b.dispatched.map(\.id) == [thread.id])
        let sealed = try #require(desk.lead(owner))
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(sealed))
        #expect(throws: OrchestratorRefusal.self) { try restored.settle(1, .needsYou, note: "", at: Date()) }
        #expect(throws: OrchestratorRefusal.self) {
            try restored.add(.init(title: "Late", brief: "Race", spaceID: space, after: [1]), at: Date())
        }
        b.server.queue.sync {
            b.server.fleet?.dispatch.writeLedger = FleetStore.write
            b.server.fleet?.dispatch.inbound.removeAll()
            b.server.fleet?.dispatch.load()
        }
        a.clock.advance(20)
        a.server.queue.sync { a.server.fleet?.dispatch.linkChanged() }
        try await Fleet.wait("reconnected worker retirement") { a.sent().first?.closeReport != nil }
        let ack = try #require(b.taken().first)
        #expect(b.dispatched.isEmpty && ack.closeReport == a.sent().first?.closeReport)
        #expect(try Fleet.head(tree) == head)
        #expect(try String(contentsOf: file, encoding: .utf8) == "keep")
        b.server.queue.sync {
            b.server.fleet?.dispatch.inbound.removeAll()
            b.server.fleet?.dispatch.load()
        }
        #expect(await control(close, from: sender) == ack)
        #expect(await control(.closeWorker(stale), from: sender) == nil)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            engine.outbound.removeAll()
            engine.load()
            #expect(engine.record(id)?.closeReport == ack.closeReport)
            #expect(engine.acceptRetirement(ack, for: key))
            var changed = ack
            changed.title = "Not the acknowledged receipt"
            #expect(!engine.acceptRetirement(changed, for: key))
            engine.outbound[id] = sent
            var bad = ack
            bad.workerRevision = sent.workerRevision
            #expect(!engine.acceptRetirement(bad, for: key))
            bad = ack
            bad.title = "Tampered title at newer revision"
            #expect(!engine.acceptRetirement(bad, for: key))
            bad = ack
            bad.activity = "still busy"
            #expect(!engine.acceptRetirement(bad, for: key))
            bad = ack
            bad.remoteAgentID = AgentID()
            #expect(!engine.acceptRetirement(bad, for: key))
            #expect(engine.outbound[id]?.closeReport == nil)
            engine.writeLedger = { _, _ in false }
            #expect(!engine.acceptRetirement(ack, for: key))
            #expect(engine.outbound[id]?.closeReport == nil)
            engine.writeLedger = FleetStore.write
            #expect(engine.acceptRetirement(ack, for: key))
        }
    }

    @Test func workerRetirementCrashFenceRecoveryAndReceiverSafetyChecks() async throws {
        try #require(ShepherdPaths.supportDirectory().path == TestProcess.supportDirectory.path)
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a, running: true)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Guard", brief: "Read", kind: .research, host: b.name)]), from: owner)
        let thread = try await b.runningThread()
        try await Fleet.wait("opening turn settled") {
            b.server.queue.sync {
                guard let rpc = b.server.rpcThread(forAgent: thread.id) else { return false }
                return rpc.lastTurnAssistant != nil && rpc.canMoveSpace
            }
        }
        try b.report(thread.id, .working)
        try await Fleet.wait("worker started") { b.server.queue.sync { b.server.fleet?.dispatch.inbound.values.first?.startedWorking } == true }
        try b.report(thread.id, .done)
        guard case .message(let delivery, _, .task) = try await parent.read() else { throw WireError("expected lead notification") }
        try parent.extension.send(.peerMessageReceived(agentID: owner, deliveryID: delivery))
        try await Fleet.wait("delivered result") {
            guard let record = a.sent().first else { return false }
            return desk.lead(owner)?.canRetire(record) == true && b.taken().first?.state == .done
        }
        let sender = try await a.hostID()
        let sent = try #require(a.sent().first)
        let key = try #require(FleetWorkerClose(sent))
        let id = sent.id

        // 1. Receipt validation rejects premature/mutated workerResultRevision and closeReport.
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            var running = sent
            running.state = .running
            running.resultText = nil
            running.resultBranchFacts = nil
            running.workerResultRevision = nil
            running.workerRevision = 3
            var bad = running
            bad.workerRevision = 4
            bad.workerResultRevision = 4
            #expect(engine.workerReceipt(bad, running) == .reject)
            bad = running
            bad.workerRevision = 4
            bad.closeReport = "premature"
            #expect(engine.workerReceipt(bad, running) == .reject)
            var badDelivering = sent
            badDelivering.workerReceiptHash = nil
            badDelivering.state = .delivering
            badDelivering.workerRevision = 4
            badDelivering.workerResultRevision = 5
            #expect(engine.workerReceipt(badDelivering, running) == .reject)
            var prematureClose = sent
            prematureClose.workerReceiptHash = nil
            prematureClose.workerRevision = (sent.workerRevision ?? 0) + 1
            prematureClose.closeReport = "early"
            #expect(engine.workerReceipt(prematureClose, running) == .reject)
            var alteredResultRev = sent
            alteredResultRev.workerReceiptHash = nil
            alteredResultRev.workerRevision = (sent.workerRevision ?? 0) + 1
            alteredResultRev.workerResultRevision = (sent.workerResultRevision ?? 0) + 1
            #expect(engine.workerReceipt(alteredResultRev, sent) == .reject)
        }

        // 2. Receiver rejects retirement when worker has a user terminal pane, side chat, or recovery checkpoint.
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            let entry = try #require(engine.inbound[id])
            let current = try #require(engine.host.state().agents.first { $0.id == thread.id })
            try #require(engine.mayRetire(entry, agent: current))
            // Saved recovery checkpoint blocks retirement (even if harness is sleeping).
            let recoveryFile = b.host.dir.appendingPathComponent("agent-recovery")
                .appendingPathComponent(Data(thread.id.rawValue.utf8).map { String(format: "%02x", $0) }.joined() + ".json")
            try FileManager.default.createDirectory(at: recoveryFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{corrupt".utf8).write(to: recoveryFile)
            #expect(!engine.mayRetire(entry, agent: current), "corrupt recovery checkpoint must block retirement")
            #expect(FileManager.default.fileExists(atPath: recoveryFile.path), "peek must not quarantine/mutate file")
            try FileManager.default.removeItem(at: recoveryFile)
            #expect(engine.mayRetire(entry, agent: current))
            // Extra terminal pane in the worker's tab blocks retirement.
            let originalTabs = b.server.store.state.tabs
            let tabIndex = try #require(b.server.store.state.tabs.firstIndex(where: { $0.id == current.tabID }))
            try b.server.mutateState { state in
                state.tabs[tabIndex].layout = .split(axis: .horizontal, ratio: 0.5,
                    first: state.tabs[tabIndex].layout, second: .leaf(LeafPane(cwd: b.folder.path)))
            }
            #expect(!engine.mayRetire(entry, agent: current))
            try b.server.mutateState { $0.tabs = originalTabs }
            // Side chat attached to the worker blocks retirement.
            let sideChat = Agent(id: AgentID(), name: "Side", spaceID: current.spaceID, tabID: current.tabID, status: .idle)
            var attached = sideChat
            attached.sideChatOf = current.id
            try b.server.mutateState { $0.agents.append(attached) }
            #expect(!engine.mayRetire(entry, agent: current))
            try b.server.mutateState { $0.agents.removeAll { $0.id == sideChat.id } }
            #expect(engine.mayRetire(entry, agent: current))
        }

        // 2b. Owner rejects retirement when lead has a failed turn (lastFailure != nil).
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            engine.automaticWorkerRetirement = true
            try a.server.mutateState { state in
                guard let idx = state.agents.firstIndex(where: { $0.id == owner }) else { return }
                state.agents[idx].lastFailure = "Provider error"
            }
            engine.retireWorkers(of: owner)
            #expect(engine.requestingRetirement.isEmpty, "lead turn failure must block retirement")
            try a.server.mutateState { state in
                guard let idx = state.agents.firstIndex(where: { $0.id == owner }) else { return }
                state.agents[idx].lastFailure = nil
            }
            engine.automaticWorkerRetirement = false
        }

        // 3. Crash BEFORE mutateState (retiringWorker written while agent still exists):
        //    load() must clear the uncommitted fence so a later manual deletion cannot fabricate a receipt.
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            engine.inbound[id]?.retiringWorker = key
            try #require(engine.commitLedger())
            engine.inbound.removeAll()
            engine.load()
            #expect(engine.inbound[id]?.retiringWorker == nil, "startup must clear uncommitted fence when agent still exists")
        }

        // 4. Manual deletion without a fence must never fabricate a close receipt;
        //    crash AFTER mutateState (retiringWorker written AND agent already removed) recovers it,
        //    and rolls back cleanly if commitLedger fails.
        try await b.server.deleteAgent(thread.id)
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            let unfenced = Locked<FleetDispatchRecord?>(nil)
            engine.control(id, .closeWorker(key), from: sender) { result in unfenced.withValue { $0 = try? result.get() } }
            #expect(unfenced.current == nil, "manual deletion without fence must refuse closeWorker")
            engine.inbound[id]?.retiringWorker = key
            engine.clearRetirementFence(id)
            #expect(engine.inbound[id]?.retiringWorker == nil)
            engine.inbound[id]?.retiringWorker = key
            try #require(engine.commitLedger())
            engine.inbound.removeAll()
            engine.load()
            #expect(engine.inbound[id]?.retiringWorker == key)
            engine.writeLedger = { _, _ in false }
            let failed = Locked(false)
            engine.control(id, .closeWorker(key), from: sender) { result in
                if case .failure(let refusal) = result, refusal == FleetDispatch.writeRefusal {
                    failed.withValue { $0 = true }
                }
            }
            #expect(failed.current)
            #expect(engine.inbound[id]?.record.closeReport == nil, "failed commit must roll back closeReport")
            engine.writeLedger = FleetStore.write
            let recovered = Locked<FleetDispatchRecord?>(nil)
            engine.control(id, .closeWorker(key), from: sender) { result in recovered.withValue { $0 = try? result.get() } }
            let receipt = try #require(recovered.current)
            #expect(receipt.closeReport?.contains("Thread removed before restart") == true)
            #expect((receipt.workerRevision ?? 0) > (sent.workerRevision ?? 0))
            _ = origin
        }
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

    @Test func workerDeletionBeforeAckPreservesDeliveryAcrossReloadAndReplay() async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true)
        defer { a.stop(); b.stop() }
        let sender = try await a.hostID(), target = try await b.hostID()
        let agent = AgentID(), id = UUID()
        let pending = try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            var record = FleetDispatchRecord(id: id, parentAgentID: AgentID(), parentHostID: sender,
                parentHostName: a.name, targetHostID: target, state: .delivering, title: "Read", task: "Read",
                repoKey: Fleet.repoKey, commitSHA: origin.sha, branch: "fleet/read", remoteAgentID: agent,
                resultText: "Finished", resultBranchFacts: .init(branch: "fleet/read"), createdAt: 1)
            record.orchestratorWork = 1
            // Hold the push until after deletion; no timer or socket race can acknowledge it.
            engine.pushing.insert(id)
            engine.inbound[id] = .init(record: record, expectsResult: false, startedWorking: true, unsent: true)
            try #require(engine.commitLedger())
            let saved = try #require(engine.inbound[id])
            engine.agentRemoved(agent)
            try #require(engine.inbound[id] == saved)
            engine.inbound[id] = nil
            engine.load()
            try #require(engine.inbound[id] == saved)
            return saved.record
        }
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            var running = pending
            running.state = .running
            running.workerRevision = nil
            running.workerResultRevision = nil
            running.resultText = nil
            running.resultBranchFacts = nil
            engine.outbound[id] = running
            // Simulate a lost acknowledgement after the sender committed delivery.
            try #require(engine.changed(pending, from: target))
            try #require(engine.record(id)?.state == .delivering)
        }
        await b.server.queue.run {
            b.server.fleet?.dispatch.pushing.remove(id)
            b.server.fleet?.dispatch.pushPending()
        }
        try await Fleet.wait("the exact replay to be acknowledged") { b.taken().first?.state == .done }
        let final = try #require(b.taken().first)
        #expect(final.resultText == pending.resultText && final.resultBranchFacts == pending.resultBranchFacts)
        #expect(final.failure == nil && final.closeReport == nil)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            let accepted = try #require(engine.record(id))
            #expect(accepted.state == .delivering && accepted.resultText == pending.resultText)
            #expect(accepted.resultBranchFacts == pending.resultBranchFacts)
            #expect(engine.changed(pending, from: target))
            #expect(engine.record(id) == accepted)
        }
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
            #expect(engine.workerReceipt(delayed, preparing) == .stale)
            engine.noteWorkerProbe(.success(delayed), for: preparing)
            #expect(engine.workerRetries[id]?.ready(at: engine.now) == false)
            engine.noteWorkerProbe(.success(receipt), for: preparing)
            #expect(engine.workerRetries[id] == nil)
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
            let unknown = RemoteHostClientError.rejected(code: FleetDispatchProtocol.Code.unknownDispatch, message: "Unknown")
            engine.reconciled(id, .failure(unknown), from: peer)
            engine.outbound[id] = nil
            engine.load()
            #expect(engine.record(id)?.state == .running && engine.record(id)?.checkingDelivery == true)
            engine.reconciled(id, .success(receipt), from: peer)
            #expect(engine.record(id) == restored)
            var unrelated = receipt
            unrelated.parentAgentID = AgentID()
            engine.reconciled(id, .success(unrelated), from: peer)
            #expect(engine.record(id)?.state == .running && engine.record(id)?.checkingDelivery == true)
            var stopping = restored
            stopping.id = UUID()
            stopping.state = .cancelled
            stopping.cancelPending = true
            engine.outbound[stopping.id] = stopping
            engine.workerCancelAnswered(stopping.id, on: peer, .failure(unknown))
            #expect(engine.outbound[stopping.id] == stopping)
            engine.outbound[stopping.id] = nil

            // The newer result below must still cross the uncertainty barrier.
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

    @Test func failedInboundReadCannotConfirmAbsenceOrReplaceTheLedger() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true)
        defer { a.stop(); b.stop() }
        let owner = try await a.hostID()
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            let file = engine.directory.appendingPathComponent(FleetDispatch.inboundFile)
            let missing = UUID()
            func answer() -> String? {
                let code = Locked<String?>(nil)
                engine.control(missing, .cancel, from: owner) { result in
                    if case .failure(let refusal) = result { code.withValue { $0 = refusal.code } }
                }
                return code.current
            }
            try #require(engine.commitLedger())
            let saved = try Data(contentsOf: file)
            #expect(answer() == FleetDispatchProtocol.Code.cancelAbsent)
            let damaged = Data("[".utf8)
            try damaged.write(to: file, options: .atomic)
            engine.load()
            #expect(answer() == FleetDispatch.writeRefusal.code)
            #expect(!engine.commitLedger())
            #expect(try Data(contentsOf: file) == damaged)
            try saved.write(to: file, options: .atomic)
            engine.load()
            #expect(answer() == FleetDispatchProtocol.Code.cancelAbsent)
        }
    }

    @Test func stopBeforeLedgerWriteRequiresDurableAdvancedReceiptAndSurvivesPruning() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Crash", brief: "stall", host: b.name)]), from: owner)
        try await Fleet.wait("running worker") { a.sent().first?.state == .running }
        let sent = try #require(a.sent().first)
        let target = try #require(sent.targetHostID)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            engine.capabilityOverride = { _ in [RemoteProtocol.fleetDispatchOrchestratorCapability] }
            var bad = sent
            bad.workerReceiptHash = nil
            bad.repoKey = "other"
            engine.noteWorkerProbe(.success(bad), for: sent)
            #expect(engine.workerRetries[sent.id]?.ready(at: engine.now) == false)
            bad = sent
            bad.workerReceiptHash = nil
            bad.workerRevision = 0
            engine.noteWorkerProbe(.success(bad), for: sent)
            #expect(engine.workerRetries[sent.id]?.delay == 6)
        }
        // Crash boundary: the W has committed the person's decision; no call to cancel yet.
        try await desk.change(owner) { lead, now in try lead.settle(1, .done, note: "Enough", at: now) }
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            engine.load()
            let pending = try #require(engine.record(sent.id))
            try #require(pending.cancelPending == true)
            #expect(engine.cancelling.isEmpty)
            var answer = pending
            answer.workerReceiptHash = nil
            answer.cancelPending = nil
            answer.workerRevision = (pending.workerRevision ?? 0) + 1
            try #require(engine.workerReceipt(answer, pending) == .accept)
            engine.workerCancelAnswered(sent.id, on: target, .success(answer))
            #expect(engine.record(sent.id) == pending, "v1 cannot confirm Stop")
            let absent = RemoteHostClientError.rejected(code: FleetDispatchProtocol.Code.cancelAbsent, message: "Absent")
            engine.workerCancelAnswered(sent.id, on: target, .failure(absent))
            #expect(engine.record(sent.id) == pending, "v1 cannot confirm absence")
            engine.capabilityOverride = nil
            try #require(engine.supportsWorkerReceipts(target))
            var incomplete = answer
            incomplete.state = .done
            incomplete.workerStarted = true
            incomplete.resultText = "Finished"
            incomplete.resultBranchFacts = nil
            try #require(engine.workerReceipt(incomplete, pending) == .missingBranchFacts)
            engine.workerCancelAnswered(sent.id, on: target, .success(incomplete))
            #expect(engine.record(sent.id) == pending, "an incomplete outcome cannot confirm Stop")
            var bare = answer
            bare.workerRevision = nil
            engine.workerCancelAnswered(sent.id, on: target, .success(bare))
            #expect(engine.record(sent.id) == pending, "bare state is not a receipt")
            for state in [FleetDispatchState.cancelled, .failed] {
                var stale = answer
                stale.state = state
                stale.workerRevision = pending.workerRevision
                #expect(engine.workerReceipt(stale, pending) == .reject)
                #expect(!engine.changed(stale, from: target))
                engine.workerCancelAnswered(sent.id, on: target, .success(stale))
                #expect(engine.record(sent.id)?.cancelPending == true)
            }
            engine.workerCancelAnswered(sent.id, on: target, .failure(RemoteHostClientError.rejected(
                code: FleetDispatchProtocol.Code.unknownDispatch, message: "Unknown")))
            #expect(engine.record(sent.id)?.cancelPending == true)
            var swapped = answer
            swapped.task = "other"
            engine.workerCancelAnswered(sent.id, on: target, .success(swapped))
            #expect(engine.record(sent.id) == pending)
            engine.writeLedger = { _, _ in false }
            engine.workerCancelAnswered(sent.id, on: target, .failure(absent))
            #expect(engine.record(sent.id) == pending, "v2 absence must persist before clearing Stop")
            engine.workerCancelAnswered(sent.id, on: target, .success(answer))
            #expect(engine.record(sent.id) == pending)
            engine.writeLedger = FleetStore.write
            engine.load()
            #expect(engine.record(sent.id)?.cancelPending == true)
            engine.workerRetries[sent.id] = nil
            engine.evaluate()
        }
        try await Fleet.wait("receiver and desk confirmed") {
            b.taken().first?.state == .cancelled && desk.lead(owner)?[1]?.awaitsRemoteStop == false
        }
        let stopped = try #require(b.taken().first)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            engine.load()
            let settled = try #require(engine.record(sent.id))
            #expect(settled.workerReceiptHash == FleetDispatch.receiptHash(stopped))
            #expect(engine.workerReceipt(stopped, settled) == .accept)
            var conflict = stopped
            conflict.state = .failed
            #expect(!engine.changed(conflict, from: target))
            #expect(engine.record(sent.id) == settled)
            for n in 1...FleetDispatch.keptFinished {
                let later = FleetDispatchRecord(parentHostID: sent.parentHostID, parentHostName: a.name, state: .done,
                    title: "Later", task: "Done", repoKey: sent.repoKey, createdAt: engine.now + Double(n))
                engine.outbound[later.id] = later
            }
            try #require(engine.commitLedger())
            engine.load()
            #expect(engine.record(sent.id) == nil)
        }
        let status = try await desk.perform(.status(work: 1), from: owner)
        #expect(!status.contains("Cancellation pending"))
    }

    @Test func offlineStopSurvivesMembershipLossAndLedgerReloadUntilReceiverConfirms() async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop() }
        var sleeping = false
        defer { if !sleeping { b.stop() } }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Sleep", brief: "stall", host: b.name)]), from: id)
        let thread = try await b.runningThread()
        try await Fleet.wait("sender sees the worker") { a.sent().first?.state == .running }
        let sent = try #require(a.sent().first)
        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        sleeping = true
        try await Fleet.wait("receiver asleep") { try await a.local.fleetRead().snapshot.peers.first?.link != .connected }
        // The receiver accepted the original dispatch but the sender lost its answer.
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            engine.outbound[sent.id]?.state = .preparing
            // Keep any progress receipt the desk already observed; never roll its revision back.
            engine.created(sent.id, .failure(RemoteHostClientError.disconnected), completion: nil)
            engine.load()
            engine.linkChanged()
            #expect(engine.record(sent.id)?.checkingDelivery == true)
        }
        let offline = try await desk.perform(.status(work: 1), from: id)
        #expect(offline.contains("offline") && offline.contains("Checking"))
        try await desk.stop(id)
        try #require(a.sent().first?.cancelPending == true)
        let removedLink = Locked(true)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            let saved = engine.peers
            engine.peers = { removedLink.current ? [] : saved() }
            engine.evaluate()
            engine.outbound.removeAll()
            engine.load()
            engine.evaluate()
        }
        let removed = try await desk.perform(.status(work: 1), from: id)
        #expect(removed.contains("link removed") && removed.contains("Cancellation pending"))
        #expect(a.sent().first?.cancelPending == true)
        removedLink.withValue { $0 = false }
        let receiver = try await Fleet.Mac(b.name, origin: origin, dir: dir, port: port,
                                           isolatedPi: true, loopbackOnly: true, models: [Self.model])
        defer { receiver.stop() }
        try await Fleet.wait("confirmed cancellation", timeout: .seconds(30)) {
            receiver.taken().first?.state == .cancelled && a.sent().first?.cancelPending == nil
        }
        #expect(receiver.dispatched.map(\.id) == [thread.id])
        #expect(a.sent().map(\.id) == [sent.id])
        #expect(desk.lead(id)?[1]?.state == .stopped && desk.lead(id)?.updates.isEmpty == true)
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
