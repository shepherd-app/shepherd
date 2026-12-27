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
        try await Fleet.wait("terminal refusal") { a.sent().first?.state == .failed }
        #expect(b.dispatched.isEmpty)
        if boundary != "launch" { #expect(b.taken().isEmpty) }
        await mac.server.queue.run { mac.server.fleet?.dispatch.writeLedger = FleetStore.write }
    }

    @Test(arguments: ["send", "restart", "write", "preflight", "localStop", "grantedStop"])
    func mobileAssignmentControl(_ boundary: String) async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model],
                                             modelsB: [Self.model], orchestrators: true)
        var restarted: Fleet.Mac?
        defer {
            if let restarted { restarted.stop() } else { a.stop() }
            b.stop()
        }
        try #require(a.space.id == b.space.id && b.space.repoKey == Fleet.repoKey)
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        let other = try await a.parent("Other").agent.id
        try await a.server.setOrchestrator(other, true)
        let (phone, client) = try await FleetDeviceViewTests.phone(port: a.port, local: a.local)
        defer { phone.stop() }
        let device = phone.intro.deviceID
        let target = try await b.hostID()
        let pin = try FleetDispatchGit.pin(cwd: a.folder.path).get()
        let model = Self.model
        let space = a.space
        let agent = parent.agent
        // Crash after persisting a pin but before any create. The old destination is offline.
        let request = try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            var lead = OrchestratorLead()
            let work = try lead.add(.init(title: "Held", brief: "stall", spaceID: space.id), at: Date())
            let item = try #require(lead[work])
            let flight = try #require(try engine.planWorker(item, parent: agent, project: space, pin: pin, model: model,
                                                           thinking: .off, task: "stall", named: target))
            var record = flight.record
            let offline = UUID()
            record.targetHostID = offline
            record.requestedHost = offline.uuidString
            var receipt = OrchestratorRemote(dispatchID: record.id, hostID: offline, name: "Offline", repoKey: record.repoKey, commit: pin.sha)
            receipt.assignmentAttempt = record.assignmentAttempt
            let claimed = lead.claimRemote(work, remote: receipt, model: model, thinking: .off, at: Date())
            try #require(claimed)
            let index = try #require(a.server.store.state.agents.firstIndex { $0.id == owner })
            try a.server.mutateState { $0.agents[index].orchestrator = lead }
            engine.orchestratorReservations[record.id] = nil
            engine.outbound[record.id] = record
            engine.pins[record.id] = pin
            try #require(engine.commitLedger())
            engine.load()
            engine.evaluate()
            return AssignmentControl(lead: owner, work: work, attempt: try #require(record.assignmentAttempt),
                                     dispatch: record.id, action: .retarget(target))
        }
        await desk.workerChanged(owner, request.dispatch)
        #expect(a.sent().first?.state == .heldRestart)
        #expect(b.taken().isEmpty)
        func forbidden(_ control: AssignmentControl) async {
            do { try await client.controlAssignment(control); Issue.record("Accepted without a grant") }
            catch RemoteHostClientError.rejected(let code, _) { #expect(code == FleetProtocol.Code.forbidden) }
            catch { Issue.record("Unexpected refusal: \(error)") }
        }
        #expect(await client.canControlAssignments(lead: owner) == false)
        await #expect(throws: (any Error).self) { try await client.setAssignmentControl(device: device, lead: owner, allowed: true) }
        await forbidden(request)
        let raw = try RawRemote(port: a.port)
        try await raw.hello(token: phone.token, capabilities: RemoteProtocol.clientCapabilities)
        try raw.send(.assignmentGrant(id: 27, request: .init(device: device, lead: owner, allowed: true)))
        // A state or Fleet push can race this reply.
        grantReply: while true {
            switch try await raw.next() {
            case .error(27, let code, _):
                try #require(code == "unsupported")
                break grantReply
            case .ok(27):
                Issue.record("Mobile client granted itself control")
                return
            default: continue
            }
        }
        raw.closeConnection()
        @MainActor func deniedStop(_ operation: @MainActor () async throws -> Void) async {
            do { try await operation(); Issue.record("Read-only device stopped an assignment") }
            catch RemoteHostClientError.rejected(let code, _) { #expect(code == "forbidden") }
            catch { Issue.record("Unexpected stop error: \(error)") }
        }
        await deniedStop { _ = try await client.orchestrators(.stop(owner)) }
        await deniedStop { _ = try await client.nativeThread(agentID: owner, request: .abort(expectedSessionID: "s", generation: "g", operationID: UUID())) }
        await deniedStop { try await client.agentAction(agentID: owner, action: .deleteKeepingWorktree) }
        await deniedStop { _ = try await client.agentQuery(agentID: owner, query: .deleteKeepingWorktree) }
        await deniedStop { try await client.spaceLifecycle(.remove, spaceID: space.id) }
        if boundary == "localStop" {
            try await a.local.orchestrators(.stop(owner))
            #expect(a.sent().first?.state == .cancelled && b.taken().isEmpty)
            return
        }
        try await a.local.setAssignmentControl(device: device, lead: other, allowed: true)
        await forbidden(request)
        #expect(await client.canControlAssignments(lead: other))
        #expect(await client.canControlAssignments(lead: owner) == false)
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        #expect(await client.canControlAssignments(lead: owner))
        if boundary == "grantedStop" {
            try await client.orchestrators(.stop(owner))
            #expect(a.sent().first?.state == .cancelled && b.taken().isEmpty)
            return
        }
        let legacy = RemoteHostClient()
        defer { legacy.disconnect() }
        _ = try await legacy.connect(host: "127.0.0.1", port: a.port, token: phone.token, clientName: "Old", capabilities: [])
        #expect(!legacy.capabilities.contains(RemoteProtocol.assignmentControlCapability))
        await #expect(throws: (any Error).self) { try await legacy.controlAssignment(request) }
        await deniedStop { _ = try await legacy.orchestrators(.stop(owner)) }
        func denied(_ change: (inout AssignmentControl) -> Void) async {
            var forged = request
            change(&forged)
            do { try await client.controlAssignment(forged); Issue.record("Accepted invalid assignment") }
            catch RemoteHostClientError.rejected(let code, _) { #expect(code == "assignment_refused") }
            catch { Issue.record("Unexpected refusal: \(error)") }
        }
        await denied { $0.lead = other }
        await denied { $0.work += 1 }
        await denied { $0.dispatch = UUID() }
        await denied { $0.attempt = UUID() }
        await denied { $0.action = .retarget(UUID()) }
        a.settings.withValue { $0.apply(.fleetThreadsCanSend(false)) }
        a.server.fleetHostSettingsChanged(a.settings.current)
        await denied { _ in }
        a.settings.withValue { $0.apply(.fleetThreadsCanSend(true)) }
        a.server.fleetHostSettingsChanged(a.settings.current)
        await a.server.queue.run { a.server.fleet?.dispatch.outbound[request.dispatch]?.checkingDelivery = true }
        await denied { _ in }
        await a.server.queue.run {
            a.server.fleet?.dispatch.outbound[request.dispatch]?.checkingDelivery = nil
            a.server.fleet?.dispatch.outbound[request.dispatch]?.workerUnsent = nil
        }
        await denied { _ in }
        await denied { $0.action = .send }
        await a.server.queue.run { a.server.fleet?.dispatch.outbound[request.dispatch]?.workerUnsent = true }
        try await client.controlAssignment(request)
        try await client.controlAssignment(request)
        await denied { $0.action = .send }
        var send = request
        send.attempt = try #require(desk.lead(owner)?[request.work]?.placement?.remote?.assignmentAttempt)
        send.action = .send
        #expect(b.taken().isEmpty)
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: false)
        await forbidden(send)
        #expect(await client.canControlAssignments(lead: owner) == false)
        await deniedStop { _ = try await client.orchestrators(.stop(owner)) }
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        await a.server.queue.run { a.server.fleet?.dispatch.capabilityOverride = { _ in [] } }
        await #expect(throws: (any Error).self) { try await client.controlAssignment(send) }
        await a.server.queue.run { a.server.fleet?.dispatch.capabilityOverride = nil }
        @MainActor func waitForWorker(_ sender: Fleet.Mac) async throws {
            do {
                try await Fleet.wait("one running worker") {
                    if let record = sender.sent().first, !record.state.isLive {
                        throw WireError("Worker ended: \(record.state) \(record.failure ?? "") \(record.failureDetail ?? "")")
                    }
                    return sender.sent().first?.state == .running
                }
            } catch {
                let sent = sender.sent().first, taken = b.taken().first
                throw WireError("\(error); sender \(String(describing: sent?.state)) checking=\(sent?.checkingDelivery == true), receiver \(String(describing: taken?.state)) \(taken?.failureDetail ?? ""), keys \(b.server.state.spaces.map { $0.repoKey ?? "nil" })")
            }
        }
        if boundary == "restart" {
            // Interrupt a Send after the ledger write, before replacing the lead receipt.
            let oldAttempt = send.attempt, next = UUID()
            try await a.server.queue.runThrowing {
                let engine = try #require(a.server.fleet?.dispatch)
                engine.outbound[request.dispatch]?.assignmentAttempt = next
                engine.outbound[request.dispatch]?.pendingAssignment = .init(attempt: oldAttempt, host: target, send: true)
                try #require(engine.commitLedger())
            }
            a.stop(keepFiles: true)
            let fresh = try await Fleet.Mac(a.name, origin: origin, dir: a.host.dir, port: a.port, isolatedPi: true,
                                            loopbackOnly: true, models: [Self.model], orchestrators: true)
            restarted = fresh
            try await Fleet.waitForReports(fresh, b)
            let reconnected = RemoteHostClient()
            defer { reconnected.disconnect() }
            _ = try await reconnected.connect(host: "127.0.0.1", port: fresh.port, token: phone.token, clientName: "Restart")
            #expect(await reconnected.canControlAssignments(lead: owner) == false)
            await #expect(throws: (any Error).self) { try await reconnected.controlAssignment(send) }
            let recovered = fresh.server.state.agents.first { $0.id == owner }?.orchestrator?[request.work]?.placement?.remote
            #expect(recovered?.assignmentAttempt == next && recovered?.heldUnsent == true)
            try await fresh.local.setAssignmentControl(device: device, lead: owner, allowed: true)
            try await reconnected.controlAssignment(send)
            #expect(fresh.sent().first?.state == .heldRestart && b.taken().isEmpty)
            send.attempt = next
            try await reconnected.controlAssignment(send)
            try await waitForWorker(fresh)
            #expect(b.taken().count == 1)
            return
        }
        if boundary == "preflight" {
            await a.server.queue.run {
                let engine = a.server.fleet?.dispatch
                engine?.capabilityOverride = { _ in [] }
                engine?.sendCreate(request.dispatch, completion: nil)
            }
        } else if boundary == "write" {
            let failed = Locked(false)
            await a.server.queue.run {
                a.server.fleet?.dispatch.writeLedger = { data, url in
                    if url.lastPathComponent == FleetDispatch.outboundFile,
                       let saved = try? JSONDecoder().decode([FleetDispatchRecord].self, from: data),
                       saved.first?.state == .preparing, saved.first?.workerUnsent == nil {
                        failed.withValue { $0 = true }
                        return false
                    }
                    return FleetStore.write(data, to: url)
                }
            }
            await #expect(throws: (any Error).self) { try await client.controlAssignment(send) }
            #expect(failed.current)
        }
        if boundary != "send" {
            let stopped = try #require(a.sent().first)
            #expect(stopped.state == .cancelled && stopped.workerUnsent == true && stopped.cancelPending != true)
            #expect(b.taken().isEmpty)
            return
        }
        try await client.controlAssignment(send)
        client.disconnect()
        let again = RemoteHostClient()
        defer { again.disconnect() }
        _ = try await again.connect(host: "127.0.0.1", port: a.port, token: phone.token, clientName: "Reconnected")
        try await again.controlAssignment(send)
        try await waitForWorker(a)
        #expect(b.taken().count == 1 && a.sent().count == 1)
        var cancel = send
        cancel.attempt = try #require(a.sent().first?.assignmentAttempt)
        cancel.action = .retarget(UUID())
        await #expect(throws: (any Error).self) { try await again.controlAssignment(cancel) }
        // Rewind only the sender acknowledgement; the actual receiver still owns the one worker.
        await a.server.queue.run {
            let engine = a.server.fleet?.dispatch
            engine?.outbound[request.dispatch]?.state = .preparing
            engine?.creating.insert(request.dispatch)
        }
        await #expect(throws: (any Error).self) { try await again.controlAssignment(cancel) }
        await a.server.queue.run {
            a.server.fleet?.dispatch.created(request.dispatch, .failure(RemoteHostClientError.disconnected), completion: nil)
        }
        await #expect(throws: (any Error).self) { try await again.controlAssignment(cancel) }
        cancel.action = .cancel
        try await again.controlAssignment(cancel)
        try await again.controlAssignment(cancel)
        try await Fleet.wait("confirmed stop") { b.taken().first?.state == .cancelled }
        _ = try await a.local.fleetAction(.revokeDevice(device))
        await #expect(throws: (any Error).self) { try await again.controlAssignment(cancel) }
        await #expect(throws: (any Error).self) { try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true) }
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
            #expect(answer() == FleetDispatch.workerWriteRefusal.code)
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
