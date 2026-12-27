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

    @Test(arguments: [false, true])
    func reviewUsesPublishedHeadWhileDependencyUsesUnpushedBranch(review: Bool) async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let branch = "orchestrator/w1-agent/example"
        try git(["switch", "-c", branch], in: a.folder)
        try git(["commit", "--allow-empty", "-m", "Prerequisite"], in: a.folder)
        let unpublished = try Fleet.head(a.folder)
        let sha = review ? origin.sha : unpublished
        try git(["switch", "-"], in: a.folder)
        try git(["commit", "--allow-empty", "-m", "Unrelated default"], in: a.folder)
        let checkout = try Fleet.head(a.folder)
        #expect(checkout != sha && unpublished != origin.sha)
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id, space = a.space.id, worker = AgentID()
        let binding = try #require(OrchestratorRepository.verified(a.space))
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/web", number: 7)
        var hosting = a.server.headlessPullRequestHosting(closeOnMerge: { false })
        hosting.lookup = { _ in nil }
        var answer = unpublished
        hosting.lookupURL = { _, _ in .init(ref: ref, state: .open, headRefName: branch, headRefOid: answer) }
        _ = a.server.servePullRequestLinks(hosting)
        try await desk.change(id) { lead, now in
            let source = try lead.add(.init(title: "Source", brief: "Change", spaceID: space), at: now)
            _ = lead.claim(source, thread: worker, branch: branch, repository: binding, at: now)
            lead.turnEnded(worker, text: "Committed", pullRequest: .init(number: 7, url: ref.url, merged: false, head: origin.sha), at: now)
            lead.updates.removeAll()
        }
        if review {
            let before = desk.lead(id)
            await #expect(throws: OrchestratorRefusal.self) {
                try await desk.perform(.dispatch(work: [.init(title: "Sibling", brief: "stall"),
                    .init(title: "Stale", brief: "stall", reviews: 1, host: b.name)]), from: id)
            }
            #expect(desk.lead(id) == before && a.sent().isEmpty)
            answer = origin.sha
        }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Verify", brief: "stall", kind: .research,
            after: review ? nil : ["W1"], reviews: review ? 1 : nil, host: b.name)]), from: id)
        try await Fleet.wait("dependent placement") { !a.sent().isEmpty || desk.lead(id)?[2]?.state == .failed }
        let sent = try #require(a.sent().first, "\(String(describing: desk.lead(id)?[2]))")
        #expect(sent.commitSHA == sha)
        let thread = try await b.runningThread(dispatch: sent.id)
        let path = try #require(thread.worktreePath)
        #expect(try Fleet.head(URL(fileURLWithPath: path)) == sha)
        #expect(try Fleet.head(a.folder) == checkout)
        if review {
            #expect(desk.lead(id)?[2]?.reviewingHead == origin.sha)
            #expect(!FleetDispatchGit.hasCommit(unpublished, in: path, fetching: false))
        }
        let key = try #require(a.space.repoKey)
        for bad in ["missing", "bad..name", "HEAD", branch + "^"] {
            #expect(throws: OrchestratorRefusal.self) {
                try OrchestratorRevision(source: 1, branch: bad, repository: binding, review: nil).pin(in: a.folder.path, repoKey: key)
            }
        }
        #expect(throws: OrchestratorRefusal.self) {
            try OrchestratorRevision(source: 1, branch: branch, repository: nil, review: nil).pin(in: binding.path, repoKey: key)
        }
        try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/replacement.git"], in: a.folder)
        #expect(throws: OrchestratorRefusal.self) {
            try OrchestratorRevision(source: 1, branch: branch, repository: binding, review: nil)
                .pin(in: binding.path, repoKey: "github.com/acme/replacement")
        }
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

    @Test func incompleteStoredDeliveryIsRetiredOnceWithoutPublishingItsText() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id, space = a.space.id
        let remote = OrchestratorRemote(dispatchID: UUID(), hostID: try await b.hostID(), name: b.name,
            repoKey: Fleet.repoKey, commit: try Fleet.head(a.folder))
        try await desk.change(owner) { lead, now in
            let number = try lead.add(.init(title: "Verify", brief: "Check", spaceID: space, host: remote.name), at: now)
            _ = lead.claimRemote(number, remote: remote, model: "stub/model-a", thinking: .off, at: now)
        }
        let sender = try await a.hostID()
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            var legacy = FleetDispatchRecord(id: remote.dispatchID, parentAgentID: owner, parentHostID: sender,
                parentHostName: a.name, targetHostID: remote.hostID, state: .delivering, title: "Verify", task: "Check",
                repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/unverified",
                resultText: "unverified success", createdAt: engine.now)
            legacy.orchestratorWork = 1
            engine.outbound[legacy.id] = try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(legacy))
        }
        await desk.workerChanged(owner, remote.dispatchID)
        let message = try #require(await parent.nextMessage())
        #expect(message.text.contains("failed") && !message.text.contains("unverified success"))
        #expect(desk.lead(owner)?[1]?.state == .failed && desk.lead(owner)?[1]?.placement?.remote?.branch == nil)
        let retired = try #require(a.sent().first)
        #expect(retired.state == .failed && retired.resultText == nil && retired.branch == nil)
        await desk.workerChanged(owner, remote.dispatchID)
        let duplicate = await parent.nextMessage(timeout: .milliseconds(200))
        #expect(duplicate == nil && b.dispatched.isEmpty)
    }

    @Test(arguments: ["model", "thinking", "started"])
    func restoredConflictDoesNotBlockANewerResultOrDeliverLegacySuccess(_ mismatch: String) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id, space = a.space.id
        let remote = OrchestratorRemote(dispatchID: UUID(), hostID: try await b.hostID(), name: b.name,
            repoKey: Fleet.repoKey, commit: try Fleet.head(a.folder))
        var base = FleetDispatchRecord(id: remote.dispatchID, parentAgentID: owner, parentHostID: try await a.hostID(),
            parentHostName: a.name, targetHostID: remote.hostID, state: .running, title: "Verify", task: "Check",
            repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/verify", model: Self.model, thinking: "off",
            remoteAgentID: AgentID(), createdAt: 0)
        base.orchestratorWork = 1
        base.workerStarted = true
        base.workerRevision = 4
        let running = base
        try await desk.change(owner) { lead, now in
            let id = try lead.add(.init(title: "Verify", brief: "Check", kind: .research, spaceID: space, host: remote.name), at: now)
            _ = lead.claimRemote(id, remote: remote, model: "stub/model-a", thinking: .off, at: now)
            lead.observeRemote(id, dispatch: remote.dispatchID, record: running, at: now)
        }
        base.state = .delivering
        base.resultText = "v4 conflict"
        base.resultBranchFacts = .init(branch: "fleet/verify", head: remote.commit)
        var different = base
        if mismatch == "model" { different.model = "stub/other" }
        if mismatch == "thinking" { different.thinking = "high" }
        let conflict = try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(different))
        await a.server.queue.run { a.server.fleet?.dispatch.outbound[remote.dispatchID] = conflict }
        await desk.workerChanged(owner, remote.dispatchID)
        #expect(desk.lead(owner)?[1]?.state == .working && desk.lead(owner)?.updates.isEmpty == true)
        #expect(a.sent().first?.state == .running && a.sent().first?.resultText == nil)
        #expect(a.sent().first?.model == Self.model && a.sent().first?.thinking == "off")
        base.workerRevision = 5
        base.resultText = "v5 verified"
        let success = base
        let accepted = await a.server.queue.run { a.server.fleet?.dispatch.changed(success, from: remote.hostID) }
        #expect(accepted == true)
        await desk.workerChanged(owner, remote.dispatchID)
        let message = try #require(await parent.nextMessage())
        #expect(message.text.contains("v5 verified") && !message.text.contains("conflict"))
        try await Fleet.wait("v5 consumed") { a.sent().first?.state == .done && desk.lead(owner)?.updates.isEmpty == true }
        await desk.workerChanged(owner, remote.dispatchID)
        let duplicate = await parent.nextMessage(timeout: .milliseconds(200))
        #expect(duplicate == nil)

        // Recreate an old projection with a receipt for a different launch.
        let kind: OrchestratorWork.Kind = mismatch == "started" ? .review : .change
        try await desk.change(owner) { lead, now in
            var old = OrchestratorLead()
            let id = try old.add(.init(title: "Verify", brief: "Check", kind: kind, spaceID: space, host: remote.name), at: now)
            _ = old.claimRemote(id, remote: remote, model: "stub/model-a", thinking: .off, at: now)
            old.observeRemote(id, dispatch: remote.dispatchID, record: success, at: now)
            var prior = try #require(old[1]?.placement?.remote)
            prior.verifiedLaunch = nil
            old.work[0].placement = .fleet(prior)
            lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(old))
        }
        await a.server.queue.run {
            var invalid = success
            switch mismatch {
            case "model": invalid.model = "stub/other"
            case "thinking": invalid.thinking = "high"
            default: invalid.workerStarted = nil
            }
            a.server.fleet?.dispatch.outbound[remote.dispatchID] = invalid
        }
        desk.tell(owner)
        await desk.workerChanged(owner, remote.dispatchID)
        desk.tell(owner)
        let failure = try #require(await parent.nextMessage())
        #expect(failure.text.contains("failed") && !failure.text.contains("v5 verified"))
        #expect(a.sent().first?.state == .failed && desk.lead(owner)?[1]?.state == .failed)
        let rejected = try #require(desk.lead(owner)?[1])
        #expect(RemoteWorkerPull(rejected) == nil && rejected.pullRequest == nil)
        await desk.workerChanged(owner, remote.dispatchID)
        let repeated = await parent.nextMessage(timeout: .milliseconds(200))
        #expect(repeated == nil && b.dispatched.isEmpty)
    }

    @Test func validatingAQuarantinedMergeTellsAndStartsDependents() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id, space = a.space.id
        let remote = OrchestratorRemote(dispatchID: UUID(), hostID: try await b.hostID(), name: b.name,
            repoKey: Fleet.repoKey, commit: try Fleet.head(a.folder))
        var success = FleetDispatchRecord(id: remote.dispatchID, parentAgentID: owner, parentHostID: try await a.hostID(),
            parentHostName: a.name, targetHostID: remote.hostID, state: .delivering, title: "Verify", task: "Check",
            repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/verify", model: Self.model, thinking: "off",
            remoteAgentID: AgentID(), resultText: "v5 verified", createdAt: 0)
        success.orchestratorWork = 1
        success.workerStarted = true
        success.workerRevision = 5
        success.resultBranchFacts = .init(branch: "fleet/verify", head: remote.commit)
        let receipt = try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(success))
        let mergedPR = OrchestratorPullRequest(number: 8, url: "https://github.com/acme/web/pull/8", merged: true, head: remote.commit)
        let model = Self.model
        try await desk.change(owner) { lead, now in
            var old = OrchestratorLead()
            let id = try old.add(.init(title: "Verify", brief: "Check", kind: .change, spaceID: space, host: remote.name), at: now)
            _ = old.claimRemote(id, remote: remote, model: model, thinking: .off, at: now)
            old.observeRemote(id, dispatch: remote.dispatchID, record: receipt, at: now)
            let projected = try #require(old[id])
            _ = old.observeRemotePull(projected, mergedPR, at: now)
            var prior = try #require(old[1]?.placement?.remote)
            prior.verifiedLaunch = nil
            old.work[0].placement = .fleet(prior)
            lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(old))
        }
        #expect(desk.lead(owner)?[1]?.state == .merged)
        #expect(desk.lead(owner)?[1]?.needsOutcomeValidation == true)
        _ = try await desk.perform(.dispatch(work: [.init(title: "Followup", brief: "Check", kind: .research, after: ["W1"], host: b.name)]), from: owner)
        #expect(desk.lead(owner)?[2]?.state == .waiting)
        await a.server.queue.run { a.server.fleet?.dispatch.outbound[remote.dispatchID] = receipt }
        await desk.workerChanged(owner, remote.dispatchID)
        #expect(desk.lead(owner)?[1]?.needsOutcomeValidation == false)
        // No manual tell: workerChanged itself reports the validated outcome...
        let message = try #require(await parent.nextMessage(timeout: .seconds(10)))
        #expect(message.text.contains("v5 verified"))
        // ...and starts the dependent it unblocked.
        try? await Fleet.wait("dependent placed", timeout: .seconds(15)) { desk.lead(owner)?[2]?.placement?.remote != nil }
        let followup = try #require(desk.lead(owner)?[2])
        #expect(followup.placement?.remote != nil, "W2 stuck: \(followup)")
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
