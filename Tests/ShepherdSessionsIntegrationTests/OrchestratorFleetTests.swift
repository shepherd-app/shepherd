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
                await mac.server.queue.testHop { mac.server.rpcThread(forAgent: id)?.isServable == true }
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

    /// The stub has no extension loop. Acknowledge the actual offer on the
    /// lead's socket so the host can persist its receipt before a later dispatch.
    private func receiveNews(_ parent: Fleet.Parent) async throws -> String {
        while true {
            if case .message(let delivery, let text, _) = try await parent.read() {
                try parent.extension.send(.peerMessageReceived(agentID: parent.agent.id, deliveryID: delivery))
                return text
            }
        }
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
        // The worker's "stall" turn starts lazily and runs forever; a done reported across it is held. End any run until the held report applies.
        try await Fleet.wait("worker done recorded") {
            await b.server.queue.run {
                let worker = b.server.rpcThread(forAgent: thread.id)
                if worker?.running == true { worker?.abortRunKeepingQueue {} }
            }
            return b.taken().first?.state == .done
        }
        let message = try await receiveNews(parent)
        #expect(message.contains("W1") && message.contains("finished a turn"))
        try await Fleet.wait("acknowledgement") { work()?.state == .done && a.sent().first?.state == .done }
        await desk.workerChanged(id, receipt.dispatchID)
        let repeated = await parent.nextMessage(timeout: .milliseconds(200))
        #expect(repeated == nil)
        #expect(b.dispatched.count == 1 && a.sent().count == 1)
    }

    @Test(arguments: [false, true])
    func reviewUsesPublishedHeadWhileDependencyUsesUnpushedBranch(review: Bool) async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model], orchestrators: true)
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
        let otherRef = ForgeItemRef(kind: .pullRequest, repo: "acme/web", number: 8)
        var hosting = a.server.headlessPullRequestHosting(closeOnMerge: { false })
        hosting.lookup = { _ in nil }
        var answer = unpublished
        var lookupState: PullRequestState = .open
        var lookupRef = ref
        var lookupBranch = branch
        var lookupFails = false
        var lookupCount = 0
        var holdLookup: CheckedContinuation<Void, Never>?
        var lookupStarted: CheckedContinuation<Void, Never>?
        var shouldHoldLookup = false
        var lookupEntered = false
        hosting.lookupURL = { _, _ in
            lookupCount += 1
            if shouldHoldLookup {
                shouldHoldLookup = false
                lookupEntered = true
                lookupStarted?.resume()
                lookupStarted = nil
                await withCheckedContinuation { holdLookup = $0 }
            }
            if lookupFails { throw PullRequestLookupFailure(status: 1, said: "offline") }
            return .init(ref: lookupRef, state: lookupState, headRefName: lookupBranch, headRefOid: answer)
        }
        _ = a.server.servePullRequestLinks(hosting)
        try await desk.change(id) { lead, now in
            let source = try lead.add(.init(title: "Source", brief: "Change", spaceID: space), at: now)
            _ = lead.claim(source, thread: worker, branch: branch, repository: binding, at: now)
            lead.commitVerified(worker, commit: unpublished)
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
            let pinnedPR = OrchestratorPullRequest(number: 7, url: ref.url, merged: false, head: origin.sha)
            #expect(desk.lead(id)?[2]?.reviewingHead == origin.sha)
            #expect(desk.lead(id)?[2]?.reviewingPullRequest == pinnedPR)
            #expect(!FleetDispatchGit.hasCommit(unpublished, in: path, fetching: false))
            try b.report(thread.id, .working)
            try await Fleet.wait("live pinned reviewer") {
                let row = desk.lead(id)?[2]
                return row?.state == .working && row?.placement?.remote?.revision == b.taken().first?.workerRevision
                    && b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.running == true }
            }
            nonisolated(unsafe) let tool = try ExtensionClient(path: b.host.socketPath)
            defer { tool.closeConnection() }
            let ask = OrchestratorCall.consult(question: "review.target", details: nil, options: nil, pictures: nil)
            func expectInternalBlocker(_ reqID: Int, _ reason: String) async throws {
                try tool.send(.orchestrator(id: reqID, agent: thread.id, request: ask))
                guard case .error(reqID, "assignment_unavailable", let message) = try await tool.reply(),
                      message.contains("review target"), message.contains("lead") else {
                    Issue.record("\(reason) received guidance")
                    return
                }
            }
            // A checks refresh on the same PR must leave the pinned guidance usable.
            try await desk.change(id) { lead, now in
                var refreshed = pinnedPR
                refreshed.checks = .passed
                lead.pullRequestSeen(worker, refreshed, at: now)
            }
            #expect(desk.lead(id)?[1]?.pullRequest?.checks == .passed)
            #expect(desk.lead(id)?.pendingReviewer(for: 1)?.id == 2)
            let beforeFresh = lookupCount
            try tool.send(.orchestrator(id: 700, agent: thread.id, request: ask))
            guard case .orchestrator(700, let text) = try await tool.reply() else {
                Issue.record("Pinned reviewer did not receive assignment guidance")
                return
            }
            #expect(lookupCount == beforeFresh + 1, "review.target must perform a fresh PR lookup")
            #expect(text.contains("assigned review target is W1") && text.contains("without editing"))
            #expect(!text.contains(ref.url) && !text.contains(branch))
            // Fresh open status checks: closed, merged, moved head, lookup error, wrong PR/branch all fail closed
            // even while the cached board still records the original open PR and head.
            lookupState = .closed
            try await expectInternalBlocker(701, "Closed PR")
            lookupState = .merged
            try await expectInternalBlocker(702, "Merged PR")
            lookupState = .open
            answer = unpublished
            try await expectInternalBlocker(703, "Moved PR head on forge")
            answer = origin.sha
            lookupFails = true
            try await expectInternalBlocker(704, "Failed PR lookup")
            lookupFails = false
            lookupRef = otherRef
            try await expectInternalBlocker(705, "Redirected PR ref at same head")
            lookupRef = ref
            lookupBranch = "other-branch"
            try await expectInternalBlocker(706, "Changed PR branch at same head")
            lookupBranch = branch
            // Replacing the producer's PR identity with another PR at the exact same commit SHA fails closed before lookup.
            try await desk.change(id) { lead, now in
                lead.pullRequestSeen(worker, .init(number: 8, url: otherRef.url, merged: false, head: origin.sha), at: now)
            }
            let beforeReplaced = lookupCount
            try await expectInternalBlocker(707, "Replaced source PR identity at same commit")
            #expect(lookupCount == beforeReplaced)
            // Restore original PR, then mutate source PR identity while the fresh lookup is in flight.
            try await desk.change(id) { lead, now in
                lead.pullRequestSeen(worker, pinnedPR, at: now)
            }
            lookupEntered = false
            shouldHoldLookup = true
            try tool.send(.orchestrator(id: 708, agent: thread.id, request: ask))
            let inFlight = Task { try await tool.reply() }
            if !lookupEntered {
                await withCheckedContinuation { lookupStarted = $0 }
            }
            try await desk.change(id) { lead, now in
                lead.pullRequestSeen(worker, .init(number: 8, url: otherRef.url, merged: false, head: origin.sha), at: now)
            }
            holdLookup?.resume()
            holdLookup = nil
            guard case .error(708, "assignment_unavailable", _) = try await inFlight.value else {
                Issue.record("In-flight source PR swap received guidance")
                return
            }
            // Stale recorded head also fails closed.
            try await desk.change(id) { lead, now in
                lead.pullRequestSeen(worker, .init(number: 7, url: ref.url, merged: false, head: unpublished), at: now)
            }
            try await expectInternalBlocker(709, "Stale review")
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
            guard case .remote(let flight) = try engine.planWorker(item, parent: agent, project: space, pin: pin,
                    dependency: nil, model: model, thinking: .off, task: "stall", named: target) else {
                throw OrchestratorRefusal("Expected a remote placement")
            }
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

    @Test func readOnlyPairedDeviceCannotInterruptWorkerOrLead() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model],
                                             modelsB: [Self.model], orchestrators: true)
        defer { a.stop(); b.stop() }
        try #require(a.space.id == b.space.id && b.space.repoKey == Fleet.repoKey)
        // Add a second space on Mac A so we can verify removing the space holding remote work is
        // refused even when the lead itself lives in a different space.
        let homeFolder = a.host.dir.appendingPathComponent("lead-home")
        try FileManager.default.createDirectory(at: homeFolder, withIntermediateDirectories: true)
        let homeSpace = Space(name: "lead-home", path: homeFolder.path)
        try await a.server.addSpace(homeSpace)
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        try await a.server.mutateStateOffQueue { state in
            if let i = state.agents.firstIndex(where: { $0.id == owner }) { state.agents[i].spaceID = homeSpace.id }
            if let t = state.tabs.firstIndex(where: { $0.id == parent.agent.tabID }) { state.tabs[t].spaceID = homeSpace.id }
        }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Protected", brief: "stall", project: a.space.name, host: b.name)]), from: owner)
        try await Fleet.wait("running remote worker") { a.sent().first?.state == .running }
        let workerRecord = try #require(a.sent().first)
        let worker = try await b.runningThread(dispatch: workerRecord.id)

        // Pair one mobile device; device sync replicates it to receiver Mac B as well.
        let (phone, clientA) = try await FleetDeviceViewTests.phone(port: a.port, local: a.local)
        defer { phone.stop() }
        try await Fleet.wait("device synced to receiver") { b.server.queue.sync { b.server.fleet?.isDeviceActive(phone.intro.deviceID) == true } }
        let clientB = RemoteHostClient()
        defer { clientB.disconnect() }
        _ = try await clientB.connect(host: "127.0.0.1", port: b.port, token: phone.token, clientName: "Phone on B")

        @MainActor func expectForbidden(_ label: String, _ operation: @MainActor () async throws -> Void) async {
            do {
                try await operation()
                Issue.record("Read-only device was allowed to \(label)")
            } catch RemoteHostClientError.rejected(let code, _) {
                #expect(code == FleetProtocol.Code.forbidden, "\(label): expected forbidden, got \(code)")
            } catch {
                Issue.record("\(label): unexpected error \(error)")
            }
        }

        @MainActor func waitSnapshot(_ client: RemoteHostClient, agentID: AgentID) async throws -> NativeThreadSnapshot {
            var found: NativeThreadSnapshot?
            try await Fleet.wait("servable snapshot for \(agentID)") {
                do {
                    if case .snapshot(let snap) = try await client.nativeThread(agentID: agentID, request: .snapshot()) {
                        found = snap
                        return true
                    }
                } catch RemoteHostClientError.rejected(let code, _) where code == NativeThreadCode.starting {
                    return false
                }
                return false
            }
            return try #require(found)
        }

        // Receiver Mac B: local app sees full actions, while the paired device's snapshot strips
        // all mutating actions, keeping mobile controls disabled.
        let localWorkerSnap = try await waitSnapshot(b.local, agentID: worker.id)
        #expect(localWorkerSnap.supportedActions.contains("abort") && localWorkerSnap.supportedActions.contains("send"))
        let wSnap = try await waitSnapshot(clientB, agentID: worker.id)
        #expect(!wSnap.supportedActions.contains("abort"))
        #expect(!wSnap.supportedActions.contains("send"))
        #expect(!wSnap.supportedActions.contains("setModel"))
        #expect(!wSnap.supportedActions.contains("queue"))
        #expect(!wSnap.dialogsSupported)

        // Every mutating surface targeting the inbound worker on Mac B must be refused forbidden.
        await expectForbidden("worker abort") { _ = try await clientB.nativeThread(agentID: worker.id, request: .abort(expectedSessionID: wSnap.piSessionID, generation: wSnap.generation, operationID: UUID())) }
        await expectForbidden("worker interrupt send") { _ = try await clientB.nativeThread(agentID: worker.id, request: .send(expectedSessionID: wSnap.piSessionID, generation: wSnap.generation, operationID: UUID(), text: "stop now", delivery: .interrupt)) }
        await expectForbidden("worker steer send") { _ = try await clientB.nativeThread(agentID: worker.id, request: .send(expectedSessionID: wSnap.piSessionID, generation: wSnap.generation, operationID: UUID(), text: "steer", delivery: .steer)) }
        await expectForbidden("worker followUp send") { _ = try await clientB.nativeThread(agentID: worker.id, request: .send(expectedSessionID: wSnap.piSessionID, generation: wSnap.generation, operationID: UUID(), text: "hi", delivery: .followUp)) }
        await expectForbidden("worker setModel") { _ = try await clientB.nativeThread(agentID: worker.id, request: .setModel(expectedSessionID: wSnap.piSessionID, generation: wSnap.generation, operationID: UUID(), model: Self.model)) }
        await expectForbidden("worker setThinking") { _ = try await clientB.nativeThread(agentID: worker.id, request: .setThinking(expectedSessionID: wSnap.piSessionID, generation: wSnap.generation, operationID: UUID(), level: "low")) }
        await expectForbidden("worker queue interrupt") { _ = try await clientB.nativeThread(agentID: worker.id, request: .queue(expectedSessionID: wSnap.piSessionID, generation: wSnap.generation, operationID: UUID(), action: .interrupt(ids: [UUID()]))) }
        await expectForbidden("worker compact") { _ = try await clientB.nativeThread(agentID: worker.id, request: .compact(expectedSessionID: wSnap.piSessionID, generation: wSnap.generation, operationID: UUID())) }
        await expectForbidden("worker delete action") { try await clientB.agentAction(agentID: worker.id, action: .deleteKeepingWorktree) }
        await expectForbidden("worker move action") { try await clientB.agentAction(agentID: worker.id, action: .move(spaceID: b.space.id)) }
        await expectForbidden("worker restartPi") { try await clientB.agentAction(agentID: worker.id, action: .restartPi(newConversation: false)) }
        await expectForbidden("worker rename") { try await clientB.agentAction(agentID: worker.id, action: .rename(name: "Hijacked")) }
        await expectForbidden("worker mutePushes") { try await clientB.agentAction(agentID: worker.id, action: .mutePushes(true)) }
        await expectForbidden("worker markSeen") { try await clientB.agentAction(agentID: worker.id, action: .markSeen(upTo: 1)) }
        #expect(b.server.state.agents.first { $0.id == worker.id }?.pushMuted != true)
        await expectForbidden("worker moveToCheckout") { _ = try await clientB.agentQuery(agentID: worker.id, query: .moveToCheckout(path: b.folder.path, branch: "main")) }
        await expectForbidden("worker fileWrite") { _ = try await clientB.agentQuery(agentID: worker.id, query: .fileWrite(path: "README.md", text: "x", expected: "")) }
        await expectForbidden("worker fileCreate") { _ = try await clientB.agentQuery(agentID: worker.id, query: .fileCreate(path: "x.txt", text: "x")) }
        await expectForbidden("worker branchUpdate") { _ = try await clientB.agentQuery(agentID: worker.id, query: .branchUpdate(base: "main", rebase: false)) }
        await expectForbidden("worker openPane") { _ = try await clientB.openPane(agentID: worker.id, relativeTo: worker.paneID ?? PaneID(), axis: .horizontal) }
        await expectForbidden("worker space remove") { try await clientB.spaceLifecycle(.remove, spaceID: b.space.id) }
        #expect(b.taken().first?.state == .running)

        // Sender Mac A: read-only device snapshot of lead also strips mutating actions until granted.
        let lSnap = try await waitSnapshot(clientA, agentID: owner)
        #expect(!lSnap.supportedActions.contains("abort"))
        #expect(!lSnap.supportedActions.contains("send"))
        #expect(!lSnap.dialogsSupported)

        await expectForbidden("lead stop") { _ = try await clientA.orchestrators(.stop(owner)) }
        await expectForbidden("lead resume") { _ = try await clientA.orchestrators(.resume(owner)) }
        await expectForbidden("lead interrupt send") { _ = try await clientA.nativeThread(agentID: owner, request: .send(expectedSessionID: lSnap.piSessionID, generation: lSnap.generation, operationID: UUID(), text: "cancel W1", delivery: .interrupt)) }
        await expectForbidden("lead followUp send") { _ = try await clientA.nativeThread(agentID: owner, request: .send(expectedSessionID: lSnap.piSessionID, generation: lSnap.generation, operationID: UUID(), text: "cancel W1", delivery: .followUp)) }
        await expectForbidden("lead setModel") { _ = try await clientA.nativeThread(agentID: owner, request: .setModel(expectedSessionID: lSnap.piSessionID, generation: lSnap.generation, operationID: UUID(), model: Self.model)) }
        await expectForbidden("lead move") { try await clientA.agentAction(agentID: owner, action: .move(spaceID: a.space.id)) }
        await expectForbidden("lead mutePushes") { try await clientA.agentAction(agentID: owner, action: .mutePushes(true)) }
        await expectForbidden("lead markSeen") { try await clientA.agentAction(agentID: owner, action: .markSeen(upTo: 1)) }
        #expect(a.server.state.agents.first { $0.id == owner }?.pushMuted != true)
        await expectForbidden("lead restartPi") { try await clientA.agentAction(agentID: owner, action: .restartPi(newConversation: false)) }
        await expectForbidden("lead openPane") { _ = try await clientA.openPane(agentID: owner, relativeTo: parent.agent.paneID ?? PaneID(), axis: .horizontal) }
        // Removing a.space (where W1's work lives) must be refused even though the lead lives in homeSpace.
        await expectForbidden("work space remove") { try await clientA.spaceLifecycle(.remove, spaceID: a.space.id) }
        #expect(a.server.state.spaces.contains { $0.id == a.space.id })
        #expect(b.taken().first?.state == .running)

        // Granting restores lead supportedActions; revoking removes them again.
        try await a.local.setAssignmentControl(device: phone.intro.deviceID, lead: owner, allowed: true)
        let grantedSnap = try await waitSnapshot(clientA, agentID: owner)
        #expect(grantedSnap.supportedActions.contains("abort") && grantedSnap.supportedActions.contains("send"))
        try await a.local.setAssignmentControl(device: phone.intro.deviceID, lead: owner, allowed: false)
        let revokedSnap = try await waitSnapshot(clientA, agentID: owner)
        #expect(!revokedSnap.supportedActions.contains("abort") && !revokedSnap.supportedActions.contains("send"))
    }

    @Test func revokedControlsCannotBypassAsyncCommitOrExperimentToggle() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model],
                                             modelsB: [Self.model], orchestrators: true)
        defer { a.stop(); b.stop() }
        try #require(a.space.id == b.space.id && b.space.repoKey == Fleet.repoKey)
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "RevokeCheck", brief: "stall", host: b.name)]), from: owner)
        try await Fleet.wait("running worker") { a.sent().first?.state == .running }

        let (phone, client) = try await FleetDeviceViewTests.phone(port: a.port, local: a.local)
        defer { phone.stop() }
        let device = phone.intro.deviceID

        // Wire hostSettings so we can toggle orchestratorsEnabled off and back on.
        let experimentState = Locked(true)
        a.server.onRemoteHostSettings = { request, completion in
            if case .change(.orchestratorsEnabled(let on)) = request { experimentState.withValue { $0 = on } }
            completion(.success(HostSettings(orchestratorsEnabled: experimentState.current)))
        }

        // 1. Turning Orchestrators off clears grants; turning it back on does not revive them.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        #expect(await client.canControlAssignments(lead: owner))
        _ = try await a.local.hostSettings(.change(.orchestratorsEnabled(false)))
        // Settings replies and the phone's capability announcements travel on separate connections.
        try await Fleet.wait("phone to observe the experiment change") {
            client.supports(.orchestrators) == false && client.supports(.assignmentControl) == false
        }
        #expect(await client.canControlAssignments(lead: owner) == false)
        _ = try await a.local.hostSettings(.change(.orchestratorsEnabled(true)))
        // Settings replies and the phone's capability announcements travel on separate connections.
        try await Fleet.wait("phone to observe the experiment change") {
            client.supports(.orchestrators) == true && client.supports(.assignmentControl) == true
        }
        #expect(await client.canControlAssignments(lead: owner) == false)
        do {
            _ = try await client.orchestrators(.stop(owner))
            Issue.record("Grant survived Orchestrators toggle off/on")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }

        // 2. Async TOCTOU: grant is live when agentAction(.deleteKeepingWorktree) passes authorize,
        // then revoked before the MainActor handler commits deleteAgent on the server queue.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        let originalActionHandler = a.server.onRemoteAgentAction
        let entered = Locked<CheckedContinuation<Void, Never>?>(nil)
        let release = Locked<CheckedContinuation<Void, Never>?>(nil)
        let sawAction = Locked(false)
        a.server.onRemoteAgentAction = { agentID, action, completion in
            if agentID == owner, case .deleteKeepingWorktree = action {
                Task { @MainActor in
                    sawAction.withValue { $0 = true }
                    entered.withValue { let c = $0; $0 = nil; return c }?.resume()
                    await withCheckedContinuation { cont in release.withValue { $0 = cont } }
                    originalActionHandler?(agentID, action, completion)
                }
            } else {
                originalActionHandler?(agentID, action, completion)
            }
        }
        let deleteTask = Task { try await client.agentAction(agentID: owner, action: .deleteKeepingWorktree) }
        if !sawAction.current {
            await withCheckedContinuation { cont in
                if sawAction.current { cont.resume() } else { entered.withValue { $0 = cont } }
            }
        }
        // Revoke the grant while the async delete is paused before server-queue commit.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: false)
        release.withValue { let c = $0; $0 = nil; return c }?.resume()
        do {
            try await deleteTask.value
            Issue.record("Revoked async deleteKeepingWorktree succeeded")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }
        a.server.onRemoteAgentAction = originalActionHandler
        #expect(a.server.state.agents.contains { $0.id == owner })
        #expect(b.taken().first?.state == .running)

        // Revoke after the phone's move passed authorization, before the host submits it.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        let move = FleetMoveRequest(moveID: UUID(), agentID: owner, host: b.name)
        let moveClient = RemoteHostClient()
        defer { moveClient.disconnect() }
        _ = try await moveClient.connect(host: "127.0.0.1", port: a.port, token: phone.token, clientName: phone.intro.name,
                                         capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.fleetMoveViewCapability])
        let reachedMove = Locked(false)
        a.server.onRemoteAgentAction = { agentID, action, completion in
            Task { @MainActor in
                if agentID == owner, case .moveToMac = action {
                    reachedMove.withValue { $0 = true }
                    do { try await a.local.setAssignmentControl(device: device, lead: owner, allowed: false) }
                    catch { Issue.record("Failed to revoke phone grant: \(error)") }
                }
                originalActionHandler?(agentID, action, completion)
            }
        }
        do {
            try await moveClient.agentAction(agentID: owner, action: .moveToMac(move))
            Issue.record("Revoked phone moved a lead")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }
        a.server.onRemoteAgentAction = originalActionHandler
        #expect(reachedMove.current)
        #expect(!a.sent().contains { $0.id == move.moveID })
        #expect(b.taken().first?.state == .running)

        // 3. Stopped lead: revoking the grant blocks both orchestrators(.resume) and nativeThread(.send)
        // so a revoked device cannot un-stop the lead or re-dispatch work.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        try await client.orchestrators(.stop(owner))
        try await Fleet.wait("confirmed stop") { b.taken().first?.state == .cancelled }
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: false)
        do {
            _ = try await client.orchestrators(.resume(owner))
            Issue.record("Revoked device resumed stopped lead")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }
        do {
            _ = try await client.nativeThread(agentID: owner, request: .send(expectedSessionID: "s", generation: "g", operationID: UUID(), text: "resume anyway", delivery: .followUp))
            Issue.record("Revoked device sent message to stopped lead")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }
        #expect(a.server.state.agents.first { $0.id == owner }?.orchestrator?.stopped == true)
    }

    @Test func revocationBlocksSetWorktreeRelocateHeldSendsAndBrowserClaims() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model],
                                             modelsB: [Self.model], orchestrators: true)
        defer { a.stop(); b.stop() }
        try #require(a.space.id == b.space.id && b.space.repoKey == Fleet.repoKey)
        let destFolder = a.host.dir.appendingPathComponent("move-dest")
        try FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)
        let destSpace = Space(name: "move-dest", path: destFolder.path)
        try await a.server.addSpace(destSpace)
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Fenced", brief: "stall", host: b.name)]), from: owner)
        try await Fleet.wait("running worker") { a.sent().first?.state == .running }

        let (phone, client) = try await FleetDeviceViewTests.phone(port: a.port, local: a.local)
        defer { phone.stop() }
        let device = phone.intro.deviceID

        // F1: setWorktree revoked between preparation and commit aborts fail-closed without mutating branch/base.
        try await a.server.mutateStateOffQueue { state in
            if let i = state.agents.firstIndex(where: { $0.id == owner }) {
                state.agents[i].worktreeBranch = "original-branch"
                state.agents[i].worktreeBase = "main"
            }
        }
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        let revokedAtStage = Locked(false)
        await a.server.queue.run {
            a.server.stateWritePrepared = { [weak server = a.server] in
                guard !revokedAtStage.current else { return }
                revokedAtStage.withValue { $0 = true }
                server?.assignmentGrants[device]?.remove(owner)
            }
        }
        do {
            _ = try await client.agentQuery(agentID: owner, query: .setWorktree(branch: "hijacked", base: "other"))
            Issue.record("Revoked setWorktree succeeded")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }
        await a.server.queue.run { a.server.stateWritePrepared = nil }
        #expect(revokedAtStage.current)
        #expect(a.server.state.agents.first { $0.id == owner }?.worktreeBranch == "original-branch")
        // Clear synthetic worktreeBranch so moveThread can run for F2.
        try await a.server.mutateStateOffQueue { state in
            if let i = state.agents.firstIndex(where: { $0.id == owner }) {
                state.agents[i].worktreeBranch = nil
                state.agents[i].worktreeBase = nil
            }
        }

        // F3: Held remote send (waitingForPi) revoked before pi binds is dropped, while a local held send still delivers.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        let revokedOp = UUID()
        let heldRemote = try await client.nativeThread(agentID: owner, request: .send(
            expectedSessionID: "s", generation: "g", operationID: revokedOp, text: "revoked held prompt", delivery: .followUp))
        if case .accepted(let opID) = heldRemote { #expect(opID == revokedOp) } else { Issue.record("Expected held send acceptance") }
        let localOp = UUID()
        let heldLocal = try await a.local.nativeThread(agentID: owner, request: .send(
            expectedSessionID: "s", generation: "g", operationID: localOp, text: "local held prompt", delivery: .followUp))
        if case .accepted(let opID) = heldLocal { #expect(opID == localOp) } else { Issue.record("Expected local held send acceptance") }
        // Revoke the device's grant before pi starts/serves.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: false)
        // Wait for lead's StubPi to serve and check which prompts reached the thread.
        var servedSnap: NativeThreadSnapshot?
        try await Fleet.wait("lead serves and processes local held send") {
            do {
                if case .snapshot(let snap) = try await a.local.nativeThread(agentID: owner, request: .snapshot()) {
                    servedSnap = snap
                    return snap.messages.contains { $0.blocks.contains { $0.text.contains("local held prompt") } }
                }
            } catch RemoteHostClientError.rejected(let code, _) where code == NativeThreadCode.starting {
                return false
            }
            return false
        }
        let messagesText = (servedSnap?.messages ?? []).flatMap(\.blocks).map(\.text).joined(separator: "\n")
        #expect(messagesText.contains("local held prompt"))
        #expect(!messagesText.contains("revoked held prompt"))

        // Also verify RPCThreadState.holdSend drops a revoked held send when pi is alive but not yet servable.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        let holdSessionID = try #require(a.server.state.tabs.first { $0.id == parent.agent.tabID }?.layout.leaf(withID: parent.agent.paneID ?? PaneID())?.sessionID)
        let holdRevokedOp = UUID()
        a.server.pauseServableForTest(owner)
        let heldInThread = try await client.nativeThread(agentID: owner, request: .send(
            expectedSessionID: "s", generation: "g", operationID: holdRevokedOp, text: "revoked in-thread held prompt", delivery: .followUp))
        if case .accepted(let opID) = heldInThread { #expect(opID == holdRevokedOp) } else { Issue.record("Expected in-thread held send acceptance") }
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: false)
        a.server.resumeServableForTest(owner)
        try await Task.sleep(for: .milliseconds(150))
        if case .snapshot(let afterHold) = try await a.local.nativeThread(agentID: owner, request: .snapshot()) {
            let afterText = afterHold.messages.flatMap(\.blocks).map(\.text).joined(separator: "\n")
            #expect(!afterText.contains("revoked in-thread held prompt"))
        }

        // Wait until lead is idle so relocateThread reaches the pre-stop revocation barrier.
        try await Fleet.wait("lead idle") {
            if case .snapshot(let snap) = try await a.local.nativeThread(agentID: owner, request: .snapshot()) {
                return !snap.running
            }
            return false
        }

        // F2: relocateThread revoked right before stopping pi aborts without killing pi or changing spaceID.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        // The move's preflight needs the thread's conversation file; StubPi writes none, so seed one.
        let moveLeaf = try #require(a.server.state.tabs.first { $0.id == parent.agent.tabID }?.layout.leaf(withID: parent.agent.paneID ?? PaneID()))
        let movePiSessionID = try #require(a.server.state.agents.first { $0.id == owner }?.effectivePiSessionID)
        let moveSessions = a.server.pi.sessionsRoot.appendingPathComponent(PiSessionFolder.name(forCwd: moveLeaf.cwd))
        try FileManager.default.createDirectory(at: moveSessions, withIntermediateDirectories: true)
        let moveHeader: [String: Any] = ["type": "session", "id": movePiSessionID, "version": 3, "cwd": moveLeaf.cwd]
        try (JSONSerialization.data(withJSONObject: moveHeader) + Data("\n".utf8))
            .write(to: moveSessions.appendingPathComponent("test_\(movePiSessionID).jsonl"))
        let hitRelocateBarrier = Locked(false)
        a.server.beforeRelocateStop = { [local = a.local] in
            hitRelocateBarrier.withValue { $0 = true }
            try? await local.setAssignmentControl(device: device, lead: owner, allowed: false)
        }
        do {
            try await client.agentAction(agentID: owner, action: .move(spaceID: destSpace.id))
            Issue.record("Revoked relocateThread succeeded")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }
        a.server.beforeRelocateStop = nil
        #expect(hitRelocateBarrier.current)
        #expect(a.server.state.agents.first { $0.id == owner }?.spaceID == a.space.id)
        #expect(await a.server.sessionInfo(sessionID: holdSessionID)?.isAlive == true)

        // F4: Browser claim is dropped and ended with "forbidden" on grant revocation, and re-claim is refused.
        // The host relays page URLs to its app; answer directly so claims complete in this test.
        a.server.onBrowserPageURL = { _, answer in answer(nil) }
        let endedReason = Locked<String?>(nil)
        client.onBrowserDrive = { push in
            if case .ended(let agentID, let reason) = push, agentID == owner {
                endedReason.withValue { $0 = reason }
            }
        }
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        _ = try await client.browserClaim(agentID: owner)
        #expect(a.server.browserOwnerFD(of: owner) != nil)
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: false)
        #expect(a.server.browserOwnerFD(of: owner) == nil)
        try await Fleet.wait("browser claim ended push") { endedReason.current == "forbidden" }
        do {
            _ = try await client.browserClaim(agentID: owner)
            Issue.record("Revoked device re-claimed browser")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }

        // F4 async window: revoking between the claim and the page-URL answer refuses the claim.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        let heldAnswer = Locked<((String?) -> Void)?>(nil)
        a.server.onBrowserPageURL = { _, answer in heldAnswer.withValue { $0 = answer } }
        let pendingClaim = Task { try await client.browserClaim(agentID: owner) }
        try await Fleet.wait("claim recorded before page URL answers") { a.server.browserOwnerFD(of: owner) != nil }
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: false)
        let answer = try #require(heldAnswer.current)
        heldAnswer.withValue { $0 = nil }
        answer(nil)
        do {
            _ = try await pendingClaim.value
            Issue.record("Claim answered after revocation succeeded")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }
        #expect(a.server.browserOwnerFD(of: owner) == nil)
    }

    @Test func renameRechecksGrantBetweenPreparationAndCommit() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model],
                                             modelsB: [Self.model], orchestrators: true)
        defer { a.stop(); b.stop() }
        let (parent, desk) = try await lead(on: a, running: true)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "stall", brief: "stall", host: b.name)]), from: owner)
        try await Fleet.wait("running worker") { a.sent().first?.state == .running }
        let (phone, client) = try await FleetDeviceViewTests.phone(port: a.port, local: a.local)
        defer { phone.stop() }
        let device = phone.intro.deviceID
        let before = try #require(a.server.state.agents.first { $0.id == owner }?.name)
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)

        // Revoke after the rename's preparation captured its candidate, before it commits.
        let revokedAtStage = Locked(false)
        await a.server.queue.run {
            a.server.stateWritePrepared = { [weak server = a.server] in
                guard !revokedAtStage.current else { return }
                revokedAtStage.withValue { $0 = true }
                server?.assignmentGrants[device]?.remove(owner)
            }
        }
        do {
            try await client.agentAction(agentID: owner, action: .rename(name: "revoked title"))
            Issue.record("Revoked rename committed")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }
        await a.server.queue.run { a.server.stateWritePrepared = nil }
        #expect(revokedAtStage.current)
        #expect(a.server.state.agents.first { $0.id == owner }?.name == before)

        // Without a grant the automatic rename is refused before it can name anything.
        do {
            try await client.agentAction(agentID: owner, action: .autoRename)
            Issue.record("Revoked autoRename ran")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == FleetProtocol.Code.forbidden)
        }
        #expect(a.server.state.agents.first { $0.id == owner }?.name == before)

        // Granted again, the rename goes through.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        try await client.agentAction(agentID: owner, action: .rename(name: "granted title"))
        #expect(a.server.state.agents.first { $0.id == owner }?.name == "granted title")
    }

    @Test func grantChangesReachDeviceWithoutOpenThread() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model],
                                             modelsB: [Self.model], orchestrators: true)
        defer { a.stop(); b.stop() }
        let (parent, desk) = try await lead(on: a, running: true)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "stall", brief: "stall", host: b.name)]), from: owner)
        try await Fleet.wait("running worker") { a.sent().first?.state == .running }
        let (phone, client) = try await FleetDeviceViewTests.phone(port: a.port, local: a.local)
        defer { phone.stop() }
        let device = phone.intro.deviceID
        // The phone never opens the thread, so nothing here is watched.
        let pushes = Locked(0)
        client.onNativeThreadChanged = { agentID in
            if agentID == owner { pushes.withValue { $0 += 1 } }
        }
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        try await Fleet.wait("grant reaches unwatched device") { pushes.current == 1 }
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: false)
        try await Fleet.wait("revocation reaches unwatched device") { pushes.current == 2 }
    }

    @Test func retiringHeldCopiesPreservesOtherInputAndFencesWriters() throws {
        let root = try makeScratchDirectory("retire-held")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AgentRecoveryStore(directory: root)
        let agent = AgentID()
        func input(_ text: String) -> RPCThreadState.QueueItem {
            .init(entry: .init(id: UUID(), text: text, sentAt: 1), images: [], remoteHeld: true)
        }
        let revoked = input("revoked"), authorized = input("authorized")
        var review = input("review"), queued = input("queued")
        review.reviewFingerprint = RPCThreadState.heldSendFingerprint(review)
        queued.remoteHeld = nil
        let pending = [revoked, authorized, review]
        let saved = AgentRecoveryStore.Checkpoint(sessionID: "conversation", active: false, items: [queued],
            pending: pending, paused: true, mode: .oneAtATime, unreadOpenings: pending.map(\.entry.id))
        try store.save(saved, for: agent)
        func plan() throws -> AgentRecoveryStore.OpeningRetirement {
            try #require(try store.retiring([revoked], for: agent, conversation: saved.sessionID, launch: saved))
        }
        let version = store.revision(for: agent)
        let stale = try AgentRecoveryStore.stage(saved, at: store.file(for: agent))
        let retirement = try plan()
        let missing = try #require(try retirement.stage())
        try FileManager.default.removeItem(at: missing.url)
        #expect(throws: POSIXError.self) { try store.commit(retirement, staged: missing) }
        #expect(try AgentRecoveryStore(directory: root).checkpoint(for: agent) == saved)
        #expect(store.revision(for: agent) == version)
        let replacement = try retirement.stage()
        try store.save(saved, for: agent, force: true)
        #expect(throws: CancellationError.self) { try store.commit(retirement, staged: replacement) }
        var conflict = revoked
        conflict.entry.text = "another payload"
        #expect(throws: CancellationError.self) {
            _ = try store.retiring([conflict], for: agent, conversation: saved.sessionID, launch: saved)
        }
        let latest = try plan()
        try store.commit(latest, staged: latest.stage())
        #expect(!store.permitsRebase(for: agent, from: latest.version))
        #expect(store.permitsRebase(for: agent, from: store.revision(for: agent)))
        #expect(throws: CancellationError.self) { try store.commit(stale, for: agent, version: latest.version) }
        let disk = try AgentRecoveryStore(directory: root).checkpoint(for: agent)
        #expect(disk?.items == [queued])
        #expect(disk?.pending == [authorized, review])
        #expect(disk?.unreadOpenings == [authorized.entry.id, review.entry.id])
    }

    @Test func revokedHeldSendStaysDroppedAcrossPiRestart() async throws {
        try await retryHeldSends(keepLocal: true)
    }

    @Test func revokedHeldSendStaysDroppedAcrossPiRestartWithoutSurvivors() async throws {
        try await retryHeldSends(keepLocal: false)
    }

    enum BindingFailure: Sendable { case rename, stop }

    @Test(arguments: [BindingFailure.rename, .stop])
    func failedRetryCannotClearTheOwnersCheckpoint(_ failure: BindingFailure) async throws {
        try await retryHeldSends(keepLocal: true, failure: failure)
    }

    private func retryHeldSends(keepLocal: Bool, failure: BindingFailure? = nil) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model],
                                             modelsB: [Self.model], orchestrators: true)
        defer { a.stop(); b.stop() }
        let (parent, desk) = try await lead(on: a, running: true)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "stall", brief: "stall", host: b.name)]), from: owner)
        try await Fleet.wait("running worker") { a.sent().first?.state == .running }
        let (phone, client) = try await FleetDeviceViewTests.phone(port: a.port, local: a.local)
        defer { phone.stop() }
        let device = phone.intro.deviceID
        func paneSession() -> SessionID? {
            a.server.state.tabs.first { $0.id == parent.agent.tabID }?.layout.leaf(withID: parent.agent.paneID ?? PaneID())?.sessionID
        }
        func messages(containing text: String, in snap: NativeThreadSnapshot?) -> Bool {
            (snap?.messages ?? []).flatMap(\.blocks).map(\.text).joined(separator: "\n").contains(text)
        }
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)

        // Hold one remote and optionally a local send, then kill pi before either serves.
        let firstSession = try #require(paneSession())
        a.server.pauseServableForTest(owner)
        let revokedOp = UUID()
        let heldRemote = try await client.nativeThread(agentID: owner, request: .send(
            expectedSessionID: "s", generation: "g", operationID: revokedOp, text: "g1 revoked held", delivery: .followUp))
        if case .accepted(let opID) = heldRemote { #expect(opID == revokedOp) } else { Issue.record("Expected held send acceptance") }
        let localOp = UUID()
        if keepLocal {
            let heldLocal = try await a.local.nativeThread(agentID: owner, request: .send(
                expectedSessionID: "s", generation: "g", operationID: localOp, text: "g1 local held", delivery: .followUp))
            if case .accepted(let opID) = heldLocal { #expect(opID == localOp) } else { Issue.record("Expected local held send acceptance") }
        }
        a.server.killSession(firstSession)
        try await Fleet.wait("stopped pi keeps the held sends") { a.server.keptOpeningPromptCount(firstSession) == (keepLocal ? 2 : 1) }
        // Revoke while the remote worker is still active, then Retry: the kept remote send
        // must stay dropped while the kept local send delivers.
        #expect(a.sent().first?.state == .running)
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: false)
        let gate = a.host.dir.appendingPathComponent("retry-boot")
        let hosting = ThreadHosting(defaults: {
            .init(model: Self.model, thinking: .off, serviceTier: .standard,
                  worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: {
            var launch = AgentLaunchSettings()
            launch.childEnvironment = ["STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#,
                                       "STUB_PI_REPORTED_THINKING": parent.agent.thinkingLevel?.rawValue ?? "off"]
            launch.childEnvironment["STUB_PI_STARTUP_GATE"] = gate.path
            return launch
        }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        func retry(_ session: SessionID, reviewing operations: [UUID]) async throws {
            let identity = await a.server.enqueueValue { @Sendable [server = a.server] in server.heldIdentity(session) }
            let held = try #require(identity)
            #expect(held.operations == operations)
            try await a.server.perform(.restartPi(newConversation: false, model: Self.model, retry: held),
                                       on: owner, hosting: hosting)
        }
        let server = a.server
        let previous = try #require(server.queue.sync { server.rpcThread(forAgent: owner) })
        let directory = a.host.dir.appendingPathComponent("agent-recovery")
        func coldRead() throws -> AgentRecoveryStore.Checkpoint? {
            try AgentRecoveryStore(directory: directory).checkpoint(for: owner)
        }
        if let failure {
            let reviewed = try #require(server.queue.sync { server.heldIdentity(firstSession) })
            let admission = try await server.authorizeAndBeginRetry(reviewed, sessionID: firstSession, agentID: owner, model: Self.model)
            let route = try #require(admission.retry)
            let workspace = a.host.dir.appendingPathComponent("state.json")
            let backup = a.host.dir.appendingPathComponent("before-bind")
            let newer = UUID()
            let prepared = Locked(false)
            await server.queue.run {
                server.stateWritePrepared = {
                    server.stateWritePrepared = nil
                    prepared.withValue { $0 = true }
                    switch failure {
                    case .rename:
                        // The staged workspace cannot replace a directory.
                        do {
                            try FileManager.default.moveItem(at: workspace, to: backup)
                            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
                        } catch { Issue.record(error) }
                    case .stop:
                        // The pane owner stops with a newer queue while the
                        // replacement's retirement still names the old revision.
                        guard let previous = server.rpcThread(forAgent: owner) else { Issue.record("Owner missing"); return }
                        previous.openingPrompts.removeAll { $0.entry.id == revokedOp }
                        previous.items.append(.init(entry: .init(id: newer, text: "newer queued", sentAt: 1), images: []))
                        server.killSessionOnQueue(firstSession)
                    }
                }
            }
            let result = try await server.startBoundThread(owner, hosting: hosting, checksResume: false, retry: route)
            try #require(prepared.current)
            try #require(result == nil)
            try #require(paneSession() == firstSession)
            try await Fleet.wait("unbound replacement has exited") {
                await server.listSessions().allSatisfy { !$0.isAlive }
            }
            if failure == .rename {
                try FileManager.default.removeItem(at: workspace)
                try FileManager.default.moveItem(at: backup, to: workspace)
            }
            let saved = try coldRead()
            server.queue.sync {
                #expect(server.checkpointAgentRecovery(sessionID: firstSession, thread: previous, force: true))
            }
            #expect(try coldRead() == saved)
            #expect(saved?.pending.map(\.entry.id) == [localOp])
            #expect(saved?.unreadOpenings == [localOp])
            #expect(saved?.items.map(\.entry.id) == (failure == .stop ? [newer] : []))
            return
        }
        let survivors = keepLocal ? [localOp] : []
        try await retry(firstSession, reviewing: survivors)
        let bound = try #require(paneSession())
        try #require(bound != firstSession)
        try #require(server.queue.sync {
            guard let thread = server.rpcThread(forAgent: owner) else { return false }
            return thread.session.id == bound && !thread.awaitingStartupBinding && !thread.isServable
        })

        // A dead pre-service RPC still holds its launch ID. Force the same
        // save as host handoff, then exercise a late recovery callback.
        let atBind = try coldRead()
        server.queue.sync {
            #expect(server.checkpointAgentRecovery(sessionID: firstSession, thread: previous, force: true))
            _ = previous.onRecoveryChanged?()
        }
        #expect(try coldRead() == atBind)
        let staleSave = await withCheckedContinuation { continuation in
            server.queue.sync {
                guard let prepare = previous.onPrepareRecovery else { continuation.resume(returning: true); return }
                prepare(nil, Progress(totalUnitCount: 1), { true }) { continuation.resume(returning: $0) }
            }
        }
        #expect(!staleSave)
        #expect(try coldRead() == atBind)
        server.queue.sync { server.checkpointHandoffSessions() }
        #expect(try coldRead() == atBind)

        // Snapshot only durable files at bind. A clean shutdown would rewrite the
        // checkpoint and hide a resurrection between binding and bootstrap.
        let copy = try makeScratchDirectory("held-bind")
        for name in ["state.json", "agent-recovery"] {
            try FileManager.default.copyItem(at: a.host.dir.appendingPathComponent(name), to: copy.appendingPathComponent(name))
        }
        let disk = AgentRecoveryStore(directory: copy.appendingPathComponent("agent-recovery"))
        let saved = try disk.checkpoint(for: owner)
        #expect((saved?.pending.map(\.entry.id) ?? []) == survivors)
        #expect(saved?.items.isEmpty != false)
        if !keepLocal { #expect(saved == nil) }
        let setup = PiSetup(engine: PiSetup.app.engine, home: copy.appendingPathComponent("pi"), userHome: copy.path)
        let cold = try ScratchServer(dir: copy, orchestrators: true, pi: setup)
        defer { cold.stop() }
        let pane = try #require(parent.agent.paneID)
        let coldSession = cold.server.state.tabs.first { $0.id == parent.agent.tabID }?.layout.leaf(withID: pane)?.sessionID
        let restored = cold.server.queue.sync { coldSession.flatMap { cold.server.heldIdentity($0) } }
        #expect(restored?.operations == (keepLocal ? survivors : nil))
        if let coldSession { #expect(cold.server.keptOpeningPromptCount(coldSession) == survivors.count) }

        if !keepLocal {
            let launched = try await cold.server.startBoundThread(owner, hosting: hosting, checksResume: false, strict: true)
            try #require(launched != nil)
            let fresh = UUID()
            let accepted = await withCheckedContinuation { continuation in
                cold.server.queue.async {
                    guard let thread = cold.server.rpcThread(forAgent: owner) else {
                        continuation.resume(returning: NativeThreadResult.failure(code: "missing", message: "no thread"))
                        return
                    }
                    thread.handle(.send(expectedSessionID: "", generation: "", operationID: fresh,
                                        text: "tools:0 cold authorized", delivery: .followUp),
                                  holdsSendsWhileStarting: true, transportAuthorization: { true }, remoteHeld: true) {
                        continuation.resume(returning: $0)
                    }
                }
            }
            try #require(accepted == .accepted(operationID: fresh))
        }
        try Data().write(to: gate)
        if !keepLocal {
            try await Fleet.wait("cold host delivers only the newly authorized send") {
                do {
                    if case .snapshot(let snap) = try await cold.server.nativeThread(agentID: owner, request: .snapshot()),
                       messages(containing: "cold authorized", in: snap), !snap.running {
                        #expect(!messages(containing: "g1 revoked held", in: snap))
                        #expect(snap.queue?.items.contains { $0.id == revokedOp } != true)
                        return true
                    }
                } catch RemoteHostClientError.rejected(let code, _) where code == NativeThreadCode.starting {
                    return false
                }
                return false
            }
        }
        var rebound: NativeThreadSnapshot?
        try await Fleet.wait("rebound pi delivers kept local send") {
            do {
                if case .snapshot(let snap) = try await a.local.nativeThread(agentID: owner, request: .snapshot()) {
                    rebound = snap
                    return (!keepLocal || messages(containing: "g1 local held", in: snap)) && !snap.running
                }
            } catch RemoteHostClientError.rejected(let code, _) where code == NativeThreadCode.starting {
                return false
            }
            return false
        }
        #expect(messages(containing: "g1 local held", in: rebound) == keepLocal)
        #expect(!messages(containing: "g1 revoked held", in: rebound))

        if !keepLocal {
            // An empty reviewed set has no opening whose turn could finish startup.
            // Require real handoff eligibility before accepting any new input.
            try await Fleet.wait("bound owner can hand off") {
                server.queue.sync {
                    guard server.makeHandoff() != nil else { return false }
                    server.abandonHandoff()
                    return true
                }
            }
            #expect(server.queue.sync {
                guard let thread = server.rpcThread(forAgent: owner) else { return false }
                return thread.session.id == bound && thread.isServable && thread.startup == nil
            })
        }
        server.queue.sync { server.checkpointHandoffSessions() }
        #expect(try coldRead()?.pending.contains { $0.entry.id == revokedOp } != true)
        // An omitted operation must not return through recovery as a queued
        // local review row, which would also block the next durable opening.
        #expect(rebound?.queue?.items.contains { $0.id == revokedOp } != true)
        #expect(server.queue.sync {
            let checkpoint = server.handOffCheckpoint(for: owner)
            return checkpoint?.items.contains { $0.entry.id == revokedOp } != true &&
                checkpoint?.pending.contains { $0.entry.id == revokedOp } != true
        })

        // Still-authorized control: a held remote send kept across a restart delivers.
        try await a.local.setAssignmentControl(device: device, lead: owner, allowed: true)
        let secondSession = try #require(paneSession())
        a.server.pauseServableForTest(owner)
        let authorizedOp = UUID()
        let heldAuthorized = try await client.nativeThread(agentID: owner, request: .send(
            expectedSessionID: "s", generation: "g", operationID: authorizedOp, text: "g1 authorized held", delivery: .followUp))
        try #require(heldAuthorized == .accepted(operationID: authorizedOp))
        a.server.killSession(secondSession)
        try await Fleet.wait("stopped pi keeps authorized held send") { a.server.keptOpeningPromptCount(secondSession) == 1 }
        try await retry(secondSession, reviewing: [authorizedOp])
        var reboundAgain: NativeThreadSnapshot?
        try await Fleet.wait("rebound pi delivers kept authorized send") {
            do {
                if case .snapshot(let snap) = try await a.local.nativeThread(agentID: owner, request: .snapshot()) {
                    reboundAgain = snap
                    return messages(containing: "g1 authorized held", in: snap)
                }
            } catch RemoteHostClientError.rejected(let code, _) where code == NativeThreadCode.starting {
                return false
            }
            return false
        }
        #expect(messages(containing: "g1 authorized held", in: reboundAgain))
        #expect(!messages(containing: "g1 revoked held", in: reboundAgain))
    }

    @Test func anotherPublishedBranchFailsWorkerInsteadOfStrandingTheLead() async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Produce", brief: "stall", host: b.name)]), from: owner)
        let thread = try await b.runningThread()
        let folder = URL(fileURLWithPath: try #require(thread.worktreePath))
        try await Fleet.wait("assigned checkout") { (try? Fleet.head(folder)) == origin.sha }
        let assigned = try #require(b.taken().first?.branch)
        try b.report(thread.id, .working)
        try await Fleet.wait("actual execution") { desk.lead(owner)?[1]?.state == .working }
        try git(["switch", "-c", "other-published"], in: folder)
        try git(["commit", "--allow-empty", "-m", "Wrong branch"], in: folder)
        // Never push via the configured identity URL; only to the scratch bare repo.
        try git(["push", origin.url.path, "refs/heads/other-published"], in: folder)
        let ordinary = FleetDispatchGit.branchFacts(worktree: folder.path, branch: assigned, start: origin.sha)
        #expect(ordinary.branch == "other-published" && ordinary.pushed)
        // The stall stub intentionally never settles. Drive the receiver's
        // settled-turn callback, not an extension .done that pi holds while running.
        await b.server.queue.run {
            b.server.fleet?.dispatch.agentStatusChanged(thread.id, .done)
        }
        try await Fleet.wait("explicit receiver refusal") { b.taken().first?.state == .failed }
        try await Fleet.wait("failure reaches lead") { a.sent().first?.state == .failed && desk.lead(owner)?[1]?.state == .failed }
        for record in [try #require(b.taken().first), try #require(a.sent().first)] {
            #expect(record.failure == FleetDispatchCode.turnFailed && record.failureDetail?.contains("assigned branch") == true)
            #expect(record.branch == assigned && record.resultBranchFacts == nil && record.resultText == nil)
        }
        #expect(desk.lead(owner)?[1]?.placement?.remote?.head == nil)
    }

    @Test(arguments: ["missing", "wrong-repo", "repointed"])
    func invalidSettledEdgeRejectsReviewAndSiblingsAtomically(_ problem: String) async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id, space = a.space.id
        let binding = try #require(OrchestratorRepository.verified(a.space))
        let reviewBranch = "orchestrator/review"
        let sourceBranch = "orchestrator/dependency"
        try git(["branch", reviewBranch], in: a.folder)
        if problem != "missing" { try git(["branch", sourceBranch], in: a.folder) }
        let original = OrchestratorRepository(key: problem == "wrong-repo" ? "github.com/acme/other" : binding.key,
            path: problem == "repointed" ? binding.path + "-old" : binding.path)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/web", number: 7)
        var hosting = a.server.headlessPullRequestHosting(closeOnMerge: { false })
        hosting.lookup = { _ in nil }
        let sha = origin.sha
        hosting.lookupURL = { _, _ in .init(ref: ref, state: .open, headRefName: reviewBranch, headRefOid: sha) }
        _ = a.server.servePullRequestLinks(hosting)
        let sources = [(reviewBranch, binding, AgentID()), (sourceBranch, original, AgentID())]
        try await desk.change(owner) { lead, now in
            for (branch, repo, thread) in sources {
                let number = try lead.add(.init(title: branch, brief: "Change", spaceID: space), at: now)
                _ = lead.claim(number, thread: thread, branch: branch, repository: repo, at: now)
                lead.turnEnded(thread, text: "Committed", pullRequest: branch == reviewBranch
                    ? .init(number: 7, url: ref.url, merged: false, head: sha) : nil, at: now)
            }
            lead.updates.removeAll()
        }
        let before = desk.lead(owner)
        await #expect(throws: OrchestratorRefusal.self) {
            try await desk.perform(.dispatch(work: [
                .init(title: "Review", brief: "stall", reviews: 1, host: b.name),
                .init(title: "Pending", brief: "stall", kind: .research),
                .init(title: "Dependent", brief: "stall", after: ["Pending", "W2"], host: b.name)
            ]), from: owner)
        }
        #expect(desk.lead(owner) == before && desk.lead(owner)?[1]?.reviewRounds == 0)
        #expect(a.sent().isEmpty && b.taken().isEmpty)
    }

    @Test(arguments: ["after", "review", "moved", "old", "restart"])
    func remoteResultStaysOnItsOriginalMac(_ mode: String) async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model], orchestrators: mode == "review" || mode == "restart")
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Produce", brief: "tools:1 hold-settle", host: b.name)]), from: owner)
        let producer = try await b.runningThread()
        let folder = URL(fileURLWithPath: try #require(producer.worktreePath))
        try await Fleet.wait("source checkout") { (try? Fleet.head(folder)) == origin.sha }
        // Gate the worker turn while the source-side commit and edit land: the stub holds before
        // its end until the settle file appears, so nothing below races turn timing.
        try await Fleet.wait("worker turn running") {
            b.server.queue.sync { b.server.rpcThread(forAgent: producer.id)?.running == true }
        }
        try b.report(producer.id, .working)
        try await Fleet.wait("source working") { desk.lead(owner)?[1]?.state == .working }
        try git(["commit", "--allow-empty", "-m", "Only on B"], in: folder)
        let sha = try Fleet.head(folder)
        try "private edit".write(to: folder.appendingPathComponent("private.txt"), atomically: true, encoding: .utf8)
        // Release the held turn to a real end and report done only once it settles: a synthetic
        // report mid-turn would be held for pi instead of completing the receipt. The tool call
        // gate comes first, then the settle hold; each expires on its own, so a slow host only
        // shortens the hold, never hangs the turn.
        try Data().write(to: folder.appendingPathComponent("tool-1"))
        try Data().write(to: folder.appendingPathComponent("settle"))
        try await Fleet.wait("worker settled") {
            b.server.queue.sync { b.server.rpcThread(forAgent: producer.id)?.running == false }
        }
        try b.report(producer.id, .done)
        // On a stuck receipt, capture the worker and both ledger sides so a
        // synthetic .done held during Pi reads differently from a lost ack. Same wait, no relaxation.
        func receiptStuckDetail() -> String {
            let worker = b.server.queue.sync { () -> (running: Bool, held: Bool, busy: Bool) in
                let thread = b.server.rpcThread(forAgent: producer.id)
                return (thread?.running ?? false, thread?.doneHeld ?? false, thread?.piBusy ?? false)
            }
            let (running, held, busy) = (worker.running, worker.held, worker.busy)
            let taken = b.taken().first
            let sent = a.sent().first
            let head = desk.lead(owner)?[1]?.placement?.remote?.head ?? "nil"
            let verdict: String
            if running {
                verdict = "worker still running"
            } else if held {
                verdict = "synthetic .done held during Pi (piBusy=\(busy))"
            } else if taken?.state == .done && sent?.state != .done {
                verdict = "B ledger done but A unacked (lost ack?)"
            } else if taken?.state != .done {
                verdict = "B ledger never reached done"
            } else {
                verdict = "ledgers done but head mismatch"
            }
            return "\(verdict); running=\(running) doneHeld=\(held) piBusy=\(busy) head=\(head) want=\(sha) " +
                "taken=\(taken?.state.rawValue ?? "nil")/rev\(taken?.workerRevision.map(String.init) ?? "nil")\(taken?.failure.map { "/\($0)" } ?? "") " +
                "sent=\(sent?.state.rawValue ?? "nil")/rev\(sent?.workerRevision.map(String.init) ?? "nil")\(sent?.failure.map { "/\($0)" } ?? "")"
        }
        do {
            try await Fleet.wait("source receipt") {
                desk.lead(owner)?[1]?.placement?.remote?.head == sha && b.taken().first?.state == .done && a.sent().first?.state == .done
            }
        } catch {
            throw WireError("timed out waiting for source receipt (\(mode)): \(receiptStuckDetail())")
        }
        let remote = try #require(desk.lead(owner)?[1]?.placement?.remote)
        let dependency = try #require(FleetWorkerDependency(work: 1, remote: remote))
        let sender = try await a.hostID()
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            func accepts(_ receipt: FleetWorkerDependency, _ agent: AgentID) -> Bool {
                engine.acceptsDependency(receipt, sender: sender, owner: agent, key: remote.repoKey)
            }
            #expect(accepts(dependency, owner))
            #expect(!accepts(dependency, AgentID()))
            engine.load()
            let restored = try #require(engine.inbound[remote.dispatchID])
            #expect(accepts(dependency, owner))
            engine.inbound[remote.dispatchID]?.startedWorking = false
            #expect(!accepts(dependency, owner))
            engine.inbound[remote.dispatchID] = restored
            engine.inbound[remote.dispatchID]?.record.workerStarted = nil
            #expect(!accepts(dependency, owner))
            engine.inbound[remote.dispatchID] = restored
            engine.inbound[remote.dispatchID]?.record.resultBranchFacts = nil
            #expect(!accepts(dependency, owner))
            engine.inbound[remote.dispatchID] = restored
            let original = engine.inbound[remote.dispatchID]?.workerProjectPath
            engine.inbound[remote.dispatchID]?.workerProjectPath = "/changed"
            #expect(!accepts(dependency, owner))
            engine.inbound[remote.dispatchID]?.workerProjectPath = original
            var other = remote
            other.branch = "fleet/not-assigned"
            let replacement = try #require(FleetWorkerDependency(work: 1, remote: other))
            #expect(!accepts(replacement, owner))
            var stale = remote
            stale.revision = dependency.revision - 1
            let old = try #require(FleetWorkerDependency(work: 1, remote: stale))
            #expect(!accepts(old, owner))
            let members = engine.peers
            engine.peers = { [] }
            #expect(!accepts(dependency, owner))
            engine.peers = members
        }
        let news = try await receiveNews(parent)
        #expect(news.contains("W1"))
        try await Fleet.wait("result news acknowledged") { desk.lead(owner)?.updates.isEmpty == true }
        var remoteReviewState: PullRequestState = .open
        var remoteReviewHead = origin.sha
        var remoteReviewFails = false
        var remoteReviewLookups = 0
        if mode == "review" {
            var hosting = a.server.headlessPullRequestHosting(closeOnMerge: { false })
            hosting.lookup = { _ in nil }
            let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/web", number: 8)
            hosting.lookupURL = { selector, _ in
                remoteReviewLookups += 1
                if remoteReviewFails { throw PullRequestLookupFailure(status: 1, said: "offline") }
                guard selector == dependency.branch || selector == ref.url else { return nil }
                return .init(ref: ref, state: remoteReviewState, headRefName: dependency.branch, headRefOid: remoteReviewHead)
            }
            _ = a.server.servePullRequestLinks(hosting)
            let before = desk.lead(owner)
            await #expect(throws: OrchestratorRefusal.self) {
                try await desk.perform(.dispatch(work: [.init(title: "Stale PR", brief: "stall", reviews: 1)]), from: owner)
            }
            #expect(desk.lead(owner) == before && a.sent().count == 1)
            remoteReviewHead = sha
        }
        if mode == "moved" { try git(["commit", "--allow-empty", "-m", "Moved"], in: folder) }
        if mode == "old" {
            a.server.queue.sync {
                a.server.fleet?.dispatch.capabilityOverride = { _ in [RemoteProtocol.fleetDispatchOrchestratorCapability] }
            }
            let before = desk.lead(owner)
            await #expect(throws: OrchestratorRefusal.self) {
                try await desk.perform(.dispatch(work: [.init(title: "Sibling", brief: "stall"),
                    .init(title: "Verify", brief: "stall", after: ["W1"])]), from: owner)
            }
            #expect(desk.lead(owner) == before && a.sent().count == 1 && b.dispatched.count == 1)
            #expect(!FleetDispatchGit.hasCommit(sha, in: a.folder.path, fetching: false))
            #expect(try Fleet.head(a.folder) == origin.sha)
            return
        }
        if mode == "restart" {
            let (phone, client) = try await FleetDeviceViewTests.phone(port: a.port, local: a.local)
            defer { phone.stop() }
            try await a.local.setAssignmentControl(device: phone.intro.deviceID, lead: owner, allowed: true)
            let project = a.space, agent = parent.agent
            let request = try await a.server.queue.runThrowing {
                let engine = try #require(a.server.fleet?.dispatch)
                let index = try #require(a.server.store.state.agents.firstIndex { $0.id == owner })
                var lead = try #require(a.server.store.state.agents[index].orchestrator)
                let work = try lead.add(.init(title: "Verify", brief: "stall", kind: .research,
                                             spaceID: project.id, after: [1]), at: Date())
                let item = try #require(lead[work])
                guard case .remote(let flight) = try engine.planWorker(item, parent: agent, project: project, pin: nil,
                        dependency: dependency, model: Self.model, thinking: .off, task: "stall", named: remote.hostID) else {
                    throw OrchestratorRefusal("Expected remote dependency")
                }
                let repository = try #require(lead[1]?.repository)
                let claimed = lead.claimRemote(work, remote: flight.remote, model: Self.model, thinking: .off,
                                               repository: repository, at: Date())
                try #require(claimed)
                try a.server.mutateState { $0.agents[index].orchestrator = lead }
                let id = flight.record.id
                engine.orchestratorReservations[id] = nil
                engine.outbound[id] = flight.record
                try #require(engine.commitLedger(.outbound(id)))
                engine.load()
                try #require(engine.outbound[id]?.state == .heldRestart && engine.pins[id] == nil)
                return AssignmentControl(lead: owner, work: work, attempt: try #require(flight.record.assignmentAttempt),
                                         dispatch: id, action: .send)
            }
            await desk.workerChanged(owner, request.dispatch)
            var move = request
            move.action = .retarget(UUID())
            await #expect(throws: (any Error).self) { try await client.controlAssignment(move) }
            let source = try #require(a.sent().first { $0.id == dependency.dispatchID })
            for stale in ["revision", "owner", "target", "uncertain"] {
                await a.server.queue.run {
                    let engine = a.server.fleet?.dispatch
                    engine?.outbound[source.id] = source
                    switch stale {
                    case "revision": engine?.outbound[source.id]?.workerRevision = dependency.revision + 1
                    case "owner": engine?.outbound[source.id]?.parentAgentID = AgentID()
                    case "target": engine?.outbound[source.id]?.targetHostID = UUID()
                    default: engine?.outbound[request.dispatch]?.checkingDelivery = true
                    }
                }
                await #expect(throws: (any Error).self) { try await client.controlAssignment(request) }
                #expect(a.sent().first { $0.id == request.dispatch }?.assignmentAttempt == request.attempt)
                #expect(b.dispatched.count == 1)
            }
            await a.server.queue.run {
                a.server.fleet?.dispatch.outbound[source.id] = source
                a.server.fleet?.dispatch.outbound[request.dispatch]?.checkingDelivery = nil
            }
            try await client.controlAssignment(request)
            try await client.controlAssignment(request)
        } else {
            // Background observation can still be acknowledging the result; the dispatch refuses if the lead changes under it, so retry as it asks.
            var attempts = 0
            while true {
                do {
                    _ = try await desk.perform(.dispatch(work: [.init(title: "Verify", brief: "stall", kind: .research,
                        after: mode == "review" ? nil : ["W1"], reviews: mode == "review" ? 1 : nil)]), from: owner)
                    break
                } catch let refusal as OrchestratorRefusal where refusal.description.contains("Refresh and retry") && attempts < 4 {
                    attempts += 1
                }
            }
        }
        try await Fleet.wait("dependent worker") {
            desk.lead(owner)?[2]?.state == .failed || b.taken().contains { $0.orchestratorWork == 2 && $0.state == .running }
        }
        if mode == "moved" {
            #expect(desk.lead(owner)?[2]?.state == .failed)
            #expect(b.dispatched.count == 1)
        } else {
            let child = try #require(a.sent().first { $0.orchestratorWork == 2 }, "\(String(describing: desk.lead(owner)?[2]))")
            if mode == "review" {
                #expect(desk.lead(owner)?[2]?.reviewingHead == sha)
                #expect(desk.lead(owner)?[2]?.remoteReview?.number == 8)
                #expect(desk.lead(owner)?[2]?.reviewingPullRequest?.number == 8)
                #expect(desk.lead(owner)?.pendingReviewer(for: 1)?.id == 2)
                do {
                    _ = try await desk.perform(.dispatch(work: [.init(title: "Second opinion", brief: "stall", kind: .research, reviews: 1)]), from: owner)
                    Issue.record("a duplicate review of W1 was admitted")
                } catch let refusal as OrchestratorRefusal {
                    #expect(refusal.description.contains("already being reviewed"))
                }
            }
            #expect(child.workerDependency == dependency && child.commitSHA == sha && child.snapshotBytes == nil)
            let consumer = try await b.runningThread(dispatch: child.id)
            let checkout = URL(fileURLWithPath: try #require(consumer.worktreePath))
            try await Fleet.wait("unpushed result checkout") { (try? Fleet.head(checkout)) == sha }
            #expect(!FileManager.default.fileExists(atPath: checkout.appendingPathComponent("private.txt").path))
            #expect(checkout != folder)
            if mode == "review" {
                try b.report(consumer.id, .working)
                try await Fleet.wait("live remote reviewer") {
                    let row = desk.lead(owner)?[2]
                    return row?.state == .working
                        && row?.placement?.remote?.revision == b.taken().first(where: { $0.id == child.id })?.workerRevision
                        && b.server.queue.sync { b.server.rpcThread(forAgent: consumer.id)?.running == true }
                }
                nonisolated(unsafe) let tool = try ExtensionClient(path: b.host.socketPath)
                defer { tool.closeConnection() }
                let ask = OrchestratorCall.consult(question: "review.target", details: nil, options: nil, pictures: nil)
                let beforeLookups = remoteReviewLookups
                try tool.send(.orchestrator(id: 750, agent: consumer.id, request: ask))
                guard case .orchestrator(750, let text) = try await tool.reply() else {
                    Issue.record("Remote producer reviewer did not receive guidance")
                    return
                }
                #expect(remoteReviewLookups == beforeLookups + 1)
                #expect(text.contains("assigned review target is W1") && text.contains("without editing"))
                remoteReviewState = .closed
                try tool.send(.orchestrator(id: 751, agent: consumer.id, request: ask))
                guard case .error(751, "assignment_unavailable", _) = try await tool.reply() else {
                    Issue.record("Closed remote PR received guidance")
                    return
                }
                remoteReviewState = .open
                remoteReviewHead = origin.sha
                try tool.send(.orchestrator(id: 752, agent: consumer.id, request: ask))
                guard case .error(752, "assignment_unavailable", _) = try await tool.reply() else {
                    Issue.record("Moved remote PR head received guidance")
                    return
                }
                remoteReviewHead = sha
                remoteReviewFails = true
                try tool.send(.orchestrator(id: 753, agent: consumer.id, request: ask))
                guard case .error(753, "assignment_unavailable", _) = try await tool.reply() else {
                    Issue.record("Failed remote PR lookup received guidance")
                    return
                }
            }
            try await b.server.queue.runThrowing {
                let engine = try #require(b.server.fleet?.dispatch)
                var replay = FleetDispatchCreate(dispatchID: child.id, task: child.task, title: child.title, repoKey: child.repoKey,
                    model: child.model, thinking: child.thinking, from: .init(hostID: sender, hostName: "Lead", agentID: owner, agentTitle: "Lead"))
                replay.orchestratorWork = 2
                replay.workerDependency = dependency
                // A replayed create on a live receiver echoes the running worker. After a ledger
                // reload the restart guard refuses it until the stop is confirmed; neither spawns.
                let echoed = Locked<AgentID?>(nil)
                engine.receiveCreate(replay, from: sender) { result in
                    if case .success(let record) = result { echoed.withValue { $0 = record.remoteAgentID } }
                }
                #expect(echoed.current == consumer.id)
                engine.load()
                let refused = Locked<FleetDispatchRefusal?>(nil)
                engine.receiveCreate(replay, from: sender) { result in
                    if case .failure(let refusal) = result { refused.withValue { $0 = refusal } }
                }
                #expect(refused.current == FleetDispatch.workerStopPending)
            }
            #expect(b.dispatched.count == 2)
        }
        #expect(desk.lead(owner)?[1]?.branch == nil)
        #expect(!FleetDispatchGit.hasCommit(sha, in: a.folder.path, fetching: false))
        #expect(try Fleet.head(a.folder) == origin.sha)
    }

    @Test(arguments: ["pin", "sender", "preCreate", "receiver", "launch"])
    func ledgerWriteFailuresNeverLaunch(_ boundary: String) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let senderWrite = boundary == "sender" || boundary == "preCreate"
        let mac = senderWrite || boundary == "pin" ? a : b
        let failed = Locked(false)
        let attempts = Locked(0)
        await mac.server.queue.run {
            mac.server.fleet?.dispatch.writeLedger = { data, url in
                let name = boundary == "pin" ? FleetDispatch.pinsFile : senderWrite ? FleetDispatch.outboundFile : FleetDispatch.inboundFile
                if url.lastPathComponent == name, data.count > 2,
                   boundary != "launch" || String(decoding: data, as: UTF8.self).contains("\"branch\":") {
                    attempts.withValue { $0 += 1 }
                    if boundary == "preCreate", attempts.current == 1 { return FleetStore.write(data, to: url) }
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
        if senderWrite {
            let owner = parent.agent.id
            try await Fleet.wait("claiming desk saved the pre-send failure") { desk.lead(owner)?[1]?.state == .failed }
            let lead = try #require(desk.lead(owner))
            let dispatch = try #require(lead[1]?.placement?.remote?.dispatchID)
            let published = a.server.queue.sync { a.server.fleet?.dispatch.record(dispatch) }
            #expect(published?.state == (boundary == "preCreate" ? .preparing : nil))
            #expect(attempts.current >= (boundary == "preCreate" ? 3 : 2))
            #expect(lead[1]?.detail.contains("Nothing was sent") == true)
            await desk.workerChanged(owner, dispatch)
            var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
            restored.observeRemote(1, dispatch: dispatch, record: published, at: Date())
            #expect(restored == lead && restored.startable.isEmpty)
            #expect(desk.lead(owner)?[1]?.state == .failed && a.sent().count == 1)
        }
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
        let message = try await receiveNews(parent)
        #expect(message.contains("failed") && !message.contains("unverified success"))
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
        let message = try await receiveNews(parent)
        #expect(message.contains("v5 verified") && !message.contains("conflict"))
        try await Fleet.wait("v5 consumed") { a.sent().first?.state == .done && desk.lead(owner)?.updates.isEmpty == true }
        // A lost acknowledgement leaves the receiver retrying the same delivering
        // revision after the sender consumed it. Only that exact receipt can converge.
        let settled = desk.lead(owner)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            let before = engine.outbound[remote.dispatchID]
            let repeated = engine.changed(success, from: remote.hostID)
            #expect(repeated)
            var stale = success
            stale.workerRevision = 4
            let acceptedStale = engine.changed(stale, from: remote.hostID)
            #expect(!acceptedStale)
            var forged = success
            forged.resultText = "different result"
            let acceptedConflict = engine.changed(forged, from: remote.hostID)
            #expect(!acceptedConflict)
            #expect(engine.outbound[remote.dispatchID] == before)
        }
        await desk.workerChanged(owner, remote.dispatchID)
        #expect(desk.lead(owner) == settled)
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
        let failure = try await receiveNews(parent)
        #expect(failure.contains("failed") && !failure.contains("v5 verified"))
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
        let message = try await receiveNews(parent)
        #expect(message.contains("v5 verified"))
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
        let target = try await b.hostID()
        let (sample, readiness) = try await b.server.queue.runThrowing {
            let pressure = try #require(b.server.fleet?.pressure)
            return (try #require(pressure.local?.sample), try #require(pressure.localReadiness))
        }
        let model = Self.model
        let clock = FleetPressureIntegrationTests.TestClock()
        let retryPressure = FleetPressure(queue: a.server.queue, clock: { clock.now },
                                          probe: { _ in FleetProbeResult() }, hardware: { ("Scratch", "M4") }, models: { [model] })
        let droppedChunks = Locked(0)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            engine.pressure = retryPressure
            retryPressure.received(sample, from: target)
            retryPressure.received(readiness, from: target)
            let current = try #require(engine.outbound[sent.id])
            #expect(engine.acceptsWorker(current))
            engine.wire = { _ in droppedChunks.withValue { $0 += 1 }; throw RemoteHostClientError.disconnected }
            engine.releaseSnapshot(id: sent.id)
            engine.resumeWorkerBundle(current)
            // The build callback returns to this queue after the freshness window has elapsed.
            clock.advance(91)
        }
        try await Fleet.wait("stale rebuild to cache without transfer") {
            await a.server.queue.run {
                guard let engine = a.server.fleet?.dispatch else { return false }
                return !engine.sending.contains(sent.id) && engine.snapshots[sent.id] != nil
            }
        }
        await a.server.queue.run {
            guard let engine = a.server.fleet?.dispatch else { return }
            #expect(!engine.acceptsWorker(engine.outbound[sent.id]!))
            #expect(!engine.transferring.contains(sent.id))
            engine.reconcile()
        }
        try await Fleet.wait("stale status check to settle") {
            await a.server.queue.run {
                guard let engine = a.server.fleet?.dispatch else { return false }
                return engine.outbound[sent.id]?.checkingDelivery != true && !engine.deliveryProbes.contains(sent.id) &&
                    !engine.sending.contains(sent.id) && !engine.transferring.contains(sent.id)
            }
        }
        #expect(droppedChunks.current == 0, "cached data stays blocked while pressure is stale")
        #expect(b.dispatched.isEmpty, "stale pressure does not launch a worker")

        await a.server.queue.run {
            guard let engine = a.server.fleet?.dispatch else { return }
            retryPressure.received(sample, from: target)
            retryPressure.received(readiness, from: target)
            engine.wire = nil
            engine.reconcile()
        }
        let thread = try await b.runningThread(dispatch: sent.id)
        let checkout = URL(fileURLWithPath: try #require(thread.worktreePath))
        try await Fleet.wait("same commit") { (try? Fleet.head(checkout)) == commit }
        #expect(a.sent().first?.workerBundle == digest)
        #expect(!FileManager.default.fileExists(atPath: checkout.appendingPathComponent("dirty").path))
        #expect(b.dispatched.count == 1 && b.taken().count == 1, "recovery transfers the admitted snapshot without a second create")
    }

    @Test func remoteFactsRequireLiveAssignmentAndNegotiatedMemberLink() async throws {
        try StubPi.installAsEngine()
        let origin = try Fleet.makeOrigin()
        let a = try await Fleet.Mac("Lead Mac", origin: origin, isolatedPi: true, loopbackOnly: true, models: [Self.model], orchestrators: true)
        defer { a.stop() }
        let b = try await Fleet.Mac("Worker Mac", origin: origin, isolatedPi: true, loopbackOnly: true, models: [Self.model])
        defer { b.stop() }
        try await a.pair(with: b)
        try await Fleet.waitForReports(a, b)
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let leadID = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "stall", kind: .research, host: b.name)]), from: leadID)
        let thread = try await b.runningThread()
        try b.report(thread.id, .working)
        try await Fleet.wait("current live assignment") {
            let work = a.server.state.agents.first { $0.id == leadID }?.orchestrator?[1]
            return work?.state == .working && work?.placement?.remote?.revision == b.taken().first?.workerRevision
                && b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.running == true }
        }
        let record = try #require(b.taken().first)
        let sha = try #require(record.commitSHA)
        let tool = try ExtensionClient(path: b.host.socketPath)
        defer { tool.closeConnection() }
        func ask(_ key: String, details: String? = nil, expected: String) throws {
            try tool.send(.orchestrator(id: 800, agent: thread.id, request: .consult(question: key, details: details, options: nil, pictures: nil)))
            switch try tool.readReply() {
            case .orchestrator(800, let text):
                #expect(text.contains(leadID.rawValue) && text.contains(expected) && text.contains("NOT the person"))
            case .error(800, let code, let message):
                #expect(code == expected && !message.contains("synthetic"))
            default: Issue.record("Unexpected assignment reply")
            }
        }
        // This Mac has an app connected, but it did not negotiate an answer surface.
        for (key, advice) in [("report.format", "Use bullets"), ("report.order", "findings first"),
                              ("report.format", "Use bullets")] {
            try tool.send(.orchestrator(id: 799, agent: thread.id, request: .consult(question: key, details: nil, options: nil, pictures: nil)))
            guard case .orchestrator(799, let text) = try tool.readReply() else {
                Issue.record("Report advice required a viewer"); return
            }
            #expect(text.contains(advice) && text.contains("NOT the person or permission"))
            #expect(b.server.queue.sync {
                b.server.fleet?.dispatch.consultations.isEmpty == true &&
                    b.server.rpcThread(forAgent: thread.id)?.dialogs.isEmpty == true &&
                    b.server.rpcThread(forAgent: thread.id)?.questions.isEmpty == true
            })
        }
        #expect(b.taken().first?.activity == "working")
        #expect(a.server.queue.sync { a.server.rpcThread(forAgent: leadID) == nil })
        try ask("Which layout?", expected: "consultation_unavailable")
        try ask("report.order", details: "Which layout?", expected: "consultation_unavailable")
        try ask("viewer.ready", expected: "consultation_unavailable")
        #expect(b.server.queue.sync { b.server.fleet?.dispatch.consultations.isEmpty == true })
        try ask("work.base", expected: sha)
        try ask("tests.scope", expected: "Research assignment")
        try ask("build.contention", expected: "desk: 0")
        try ask("review.target", expected: "No review target applies")
        try ask("review.target", expected: "Continue your assigned work")
        try ask("tests.scope", details: "accessToken=synthetic", expected: "consultation_unavailable")
        #expect(b.taken().first?.workerRevision == record.workerRevision)
        #expect(a.server.queue.sync { a.server.fleet?.dispatch.workerTickets.isEmpty == true })
        let member = try await a.connectAsPeer(b)
        defer { member.disconnect() }
        let query = WorkerRequest(lead: AgentID(), work: 1, dispatchID: record.id, worker: thread.id)
        let pin = try #require(FleetWorkerCall(query, record: record))
        let forged = FleetFactRequest(pin: pin, address: .init(work: 1, questionID: UUID(), attempt: UUID()), intent: .scope)
        #expect((try? await member.fleetFact(forged)) == nil)
        b.server.queue.sync { b.server.fleet?.dispatch.capabilityOverride = { _ in [RemoteProtocol.fleetWorkerCapability] } }
        try ask("tests.scope", expected: "assignment_unavailable")
        b.server.queue.sync { b.server.fleet?.dispatch.capabilityOverride = nil }
        let peer = try await b.hostID()
        _ = try await a.local.fleetAction(.remove(hostID: peer))
        try ask("tests.scope", expected: "assignment_unavailable")

        // A previous host may have persisted a preference hint, never a live ticket.
        try b.server.queue.sync {
            let engine = try #require(b.server.fleet?.dispatch)
            engine.inbound[record.id]?.record.activity = "consulting"
            try #require(engine.commitLedger())
            engine.load(tookOver: true)
            let restored = try #require(engine.inbound[record.id])
            #expect(restored.record.activity != "consulting" && restored.unsent)
            #expect(engine.consultations.isEmpty)
        }
    }

    @Test(arguments: ["accept", "revoke", "lostAck", "cancel", "paired"])
    func workerViewOnlyRoutesTheCurrentQuestionOfOwnedWork(_ mode: String) async throws {
        try StubPi.installAsEngine()
        let origin = try Fleet.makeOrigin()
        let a = try await Fleet.Mac("Lead Mac", origin: origin, isolatedPi: true, loopbackOnly: true, models: [Self.model], orchestrators: true, workerViewer: true)
        defer { a.stop() }
        let b = try await Fleet.Mac("Worker Mac", origin: origin, isolatedPi: true, loopbackOnly: true, models: [Self.model])
        defer { b.stop() }
        try await a.pair(with: b)
        try await Fleet.waitForReports(a, b)
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "stall", kind: .research, host: b.name)]), from: id)
        let thread = try await b.runningThread()
        let dispatch = try #require(thread.dispatchedFrom?.dispatchID)
        try b.report(thread.id, .working)
        try await Fleet.wait("live attempt and worker receipt") {
            b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.running == true }
                && a.server.state.agents.first { $0.id == id }?.orchestrator?[1]?.state == .working
        }
        let read = WorkerRequest(lead: id, work: 1, dispatchID: dispatch, worker: thread.id)
        let sent = Locked<[FleetWorkerCall]>([])
        a.server.queue.sync {
            a.server.fleet?.dispatch.workerTransport = { link, call in
                sent.withValue { $0.append(call) }
                let result = try await link.fleetWorker(call)
                if mode == "lostAck", case .answer = call.query.action { throw RemoteHostClientError.disconnected }
                return result
            }
        }
        func answer(_ address: WorkerConsultation.Address, _ option: Int = 0) -> WorkerRequest {
            .init(lead: id, work: 1, dispatchID: dispatch, worker: thread.id, action: .answer(address: address, option: option))
        }
        func refusedLocally(_ query: WorkerRequest, on client: RemoteHostClient) async {
            let count = sent.current.count
            let result = try? await client.workerView(query)
            #expect(result == nil)
            #expect(sent.current.count == count, "Not even an answer frame should leave the lead")
        }

        // Every adapter converges here. No method, title, ID or choice shape establishes authority.
        let dialogs = [
            #"{"type":"extension_ui_request","id":"codex","method":"select","title":"Codex: bash","message":"private-command","options":["Reject","Allow once"]}"#,
            #"{"type":"extension_ui_request","id":"claude","method":"confirm","title":"Grant access?"}"#,
            #"{"type":"extension_ui_request","id":"muse","method":"select","title":"Run command","message":"private-command","options":["Reject","Allow once"]}"#,
            #"{"type":"extension_ui_request","id":"input","method":"input","title":"Password","prefill":"secret"}"#,
            #"{"type":"extension_ui_request","id":"antigravity","method":"editor","title":"Token"}"#,
            #"{"type":"extension_ui_request","id":"pi","method":"select","title":"Layout?","options":["One","Two"]}"#
        ]
        for json in dialogs {
            let event = try JSONDecoder().decode(RPCEvent.self, from: Data(json.utf8))
            b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.handle(event) }
        }
        try await Fleet.wait("native prompts stay on the worker") { a.sent().first?.activity == "waiting on you" }
        let hidden = try await a.local.workerView(read)
        #expect(hidden.question == nil)
        let encoded = String(decoding: try JSONEncoder().encode(hidden), as: UTF8.self)
        #expect(!encoded.contains("Password") && !encoded.contains("secret") && !encoded.contains("private-command"))
        let fake = WorkerConsultation.Address(work: 1, questionID: UUID(), attempt: UUID())
        await refusedLocally(answer(fake), on: a.local)
        let member = try await b.connectAsPeer(a)
        defer { member.disconnect() }
        let nativeRecord = try #require(a.sent().first)
        let nativePin = try #require(FleetWorkerCall(answer(fake), record: nativeRecord))
        #expect((try? await member.fleetWorker(nativePin)) == nil)
        #expect(b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.dialogs.count } == dialogs.count)
        b.server.queue.sync {
            guard let rpc = b.server.rpcThread(forAgent: thread.id) else { return }
            for dialog in rpc.dialogs { rpc.withdrawDialog(id: dialog.id) }
        }
        // Admission requires both ledgers and the desk projection. A push updates
        // the sender ledger before the main-actor desk can publish its revision.
        func readyForPreference() -> Bool {
            guard let record = a.sent().first, record.activity == "working",
                  let revision = record.workerRevision, b.taken().first?.workerRevision == revision else { return false }
            return desk.lead(id)?[1]?.placement?.remote?.revision == revision
        }
        try await Fleet.wait("native prompts cleared and projected") { readyForPreference() }
        // A current worker never publishes a preference, even with an answer viewer.
        let tool = try ExtensionClient(path: b.host.socketPath)
        defer { tool.closeConnection() }
        try tool.send(.orchestrator(id: 898, agent: thread.id, request: .consult(question: "report.order", details: nil,
                                                                                options: nil, pictures: nil)))
        guard case .orchestrator(898, let advice) = try tool.readReply() else {
            Issue.record("Missing direct advice"); return
        }
        #expect(advice.contains("findings first") && readyForPreference())
        #expect(try await a.local.workerView(read).question == nil)
        #expect(a.server.queue.sync { a.server.fleet?.dispatch.workerTickets.isEmpty == true })

        // Seed the state an older worker host published to exercise mixed-version
        // viewer authorization, disconnect, cancellation and lost-ack fences.
        let peer = try #require(thread.dispatchedFrom?.hostID)
        let response = Locked<String?>(nil)
        func legacyPreference(_ caller: UUID, request: Int) throws {
            try b.server.queue.sync {
                let engine = try #require(b.server.fleet?.dispatch)
                let rpc = try #require(b.server.rpcThread(forAgent: thread.id))
                let pending = FleetDispatch.PendingConsultation(caller: caller, request: request, lead: id,
                    worker: thread.id, peer: peer, thread: rpc,
                    address: .init(work: 1, questionID: UUID(), attempt: rpc.fleetAttempt),
                    intent: .preference(.format)) { @Sendable text in response.withValue { $0 = text } }
                pending.published = true
                pending.expires = .now.advanced(by: .seconds(60))
                engine.consultations[dispatch] = pending
                engine.inbound[dispatch]?.record.activity = "consulting"
                engine.inbound[dispatch]?.unsent = true
                try #require(engine.commitLedger())
                engine.pushPending()
            }
        }
        let first = UUID()
        try legacyPreference(first, request: 899)
        try await Fleet.wait("first consultation") { a.sent().first?.activity == "consulting" }
        let superseded = try #require(try await a.local.workerView(read).question)
        b.server.queue.sync { b.server.fleet?.dispatch.workerDisconnected(first) }
        try await Fleet.wait("caller disconnected and projected") { readyForPreference() }
        try tool.send(.orchestrator(id: 900, agent: thread.id, request: .consult(question: "Layout?", details: "password=not-a-real-key",
                                                                                options: ["One", "Two"], pictures: nil)))
        guard case .error(900, "consultation_unavailable", _) = try tool.readReply() else {
            Issue.record("A secret-bearing request entered the broker")
            return
        }
        let secret = "clientSecret=synthetic"
        let refused: [OrchestratorCall] = [
            .consult(question: secret, details: nil, options: nil, pictures: nil),
            .consult(question: "report.format", details: "dbPassword: synthetic", options: nil, pictures: nil),
            .consult(question: "report.format", details: nil, options: ["accessToken=synthetic"], pictures: nil),
            .consult(question: "report.format", details: nil, options: nil, pictures: [secret]),
            .consult(question: "Grant access?", details: nil, options: ["Yes", "No"], pictures: nil)
        ]
        for (offset, call) in refused.enumerated() {
            let request = 910 + offset
            try tool.send(.orchestrator(id: request, agent: thread.id, request: call))
            guard case .error(let response, "consultation_unavailable", let message) = try tool.readReply() else {
                Issue.record("Non-catalog request entered the broker")
                return
            }
            #expect(response == request && !message.contains("synthetic"))
        }
        let caller = UUID()
        try legacyPreference(caller, request: 901)
        try await Fleet.wait("typed consultation, no raw question on receipt") {
            a.server.state.agents.first { $0.id == id }?.orchestrator?[1]?.placement?.remote?.waitingForAnswer == true
        }
        try await Fleet.wait("new receipt on lead") { a.sent().first?.activity == "consulting" }
        await refusedLocally(answer(superseded.address), on: a.local)
        let view = try await a.local.workerView(read)
        let question = try #require(view.question)
        #expect(question.routine == .format)
        #expect(thread.dispatchedFrom?.agentID == id)
        let impersonation = WorkerRequest(lead: AgentID(), work: 1, dispatchID: dispatch, worker: thread.id)
        await refusedLocally(impersonation, on: a.local)
        #expect(view.assistantMessages == 1)
        #expect(a.sent().first?.activity == "consulting")
        let record = try #require(a.sent().first)
        let wrong = WorkerRequest(lead: id, work: 2, dispatchID: dispatch, worker: thread.id)
        await refusedLocally(wrong, on: a.local)
        let forgedLead = try #require(FleetWorkerCall(impersonation, record: record))
        #expect((try? await member.fleetWorker(forgedLead)) == nil)
        let wrongWork = try #require(FleetWorkerCall(wrong, record: record))
        #expect((try? await member.fleetWorker(wrongWork)) == nil)
        var forged = record
        forged.model = "wrong-model"
        let wrongPin = try #require(FleetWorkerCall(read, record: forged))
        #expect((try? await member.fleetWorker(wrongPin)) == nil)
        var stale = record
        stale.workerRevision = try #require(record.workerRevision) - 1
        let staleCall = try #require(FleetWorkerCall(read, record: stale))
        #expect((try? await member.fleetWorker(staleCall)) == nil)
        let other = try await a.connectAsPeer(b)
        defer { other.disconnect() }
        await refusedLocally(read, on: other)
        a.server.queue.sync { a.server.fleet?.dispatch.capabilityOverride = { _ in [] } }
        await refusedLocally(answer(question.address), on: a.local)
        a.server.queue.sync { a.server.fleet?.dispatch.capabilityOverride = nil }
        let second = RemoteHostClient(localSocket: a.host.dir.appendingPathComponent("h.sock").path)
        _ = try await second.connect(host: "", port: 0, token: a.token, clientName: "Other viewer", capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.workerViewCapability])
        defer { second.disconnect() }
        await refusedLocally(answer(question.address), on: second)
        let secondCard = try #require(try await second.workerView(read).question)
        #expect(question.address != secondCard.address)
        second.disconnect()
        try await Fleet.wait("disconnect retires ticket") {
            a.server.queue.sync { a.server.fleet?.dispatch.workerTickets[secondCard.address.questionID] == nil }
        }
        await refusedLocally(answer(secondCard.address), on: a.local)
        await refusedLocally(answer(question.address, -1), on: a.local)
        await refusedLocally(answer(.init(work: 1, questionID: question.address.questionID, attempt: UUID())), on: a.local)
        let changedTarget = try #require(try await a.local.workerView(read).question)
        a.server.queue.sync { a.server.fleet?.dispatch.outbound[dispatch]?.targetHostID = UUID() }
        await refusedLocally(answer(changedTarget.address), on: a.local)
        a.server.queue.sync { a.server.fleet?.dispatch.outbound[dispatch] = record }
        await refusedLocally(answer(changedTarget.address), on: a.local)
        let expiring = try #require(try await a.local.workerView(read).question)
        a.clock.advance(61)
        await refusedLocally(answer(expiring.address), on: a.local)
        let current = try #require(try await a.local.workerView(read).question)
        let replacement = try #require(try await a.local.workerView(read).question)
        await refusedLocally(answer(current.address), on: a.local)
        let pinned = try #require(FleetWorkerCall(read, record: record))
        let direct = try #require(try await member.fleetWorker(pinned).question)
        #expect(direct.address != replacement.address)
        await refusedLocally(answer(direct.address), on: a.local)
        let directAnswer = try #require(FleetWorkerCall(answer(direct.address), record: record))
        do {
            _ = try await member.fleetDispatchControl(dispatch, .worker(directAnswer))
            Issue.record("Generic control sent a worker answer")
        } catch RemoteHostClientError.rejected(let code, _) { #expect(code == "unsupported") }
        #expect(b.server.queue.sync { b.server.fleet?.dispatch.consultations[dispatch] != nil })
        do {
            _ = try await a.local.orchestrators(.worker(answer(replacement.address)))
            Issue.record("Generic orchestrators sent a worker answer")
        } catch RemoteHostClientError.rejected(let code, _) { #expect(code == "unsupported") }
        #expect(sent.current.allSatisfy { $0.query.action == .inspect })
        if mode == "cancel" {
            b.server.queue.sync { b.server.fleet?.dispatch.cancelConsultation(caller: caller, worker: thread.id, request: 901) }
            try await Fleet.wait("cancel retires pending advice") {
                b.server.queue.sync { b.server.fleet?.dispatch.consultations[dispatch] == nil }
            }
            #expect((try? await member.fleetWorker(directAnswer)) == nil)
            try await Fleet.wait("cancel reaches lead") { a.sent().first?.activity != "consulting" }
            await refusedLocally(answer(replacement.address), on: a.local)
            return
        }
        if mode == "revoke" {
            let target = try await b.hostID()
            _ = try await a.local.fleetAction(.remove(hostID: target))
            await refusedLocally(read, on: a.local)
            await refusedLocally(answer(replacement.address), on: a.local)
            return
        }
        if mode == "paired" {
            let (phone, initial) = try await FleetDeviceViewTests.phone(port: a.port, local: a.local)
            defer { phone.stop() }
            initial.disconnect()
            let viewer = RemoteHostClient()
            defer { viewer.disconnect() }
            _ = try await viewer.connect(host: "127.0.0.1", port: a.port, token: phone.token, clientName: "Viewer",
                                         capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.workerViewCapability])
            let first = try #require(try await viewer.workerView(read).question)
            await refusedLocally(answer(first.address), on: viewer)
            try await a.local.setAssignmentControl(device: phone.intro.deviceID, lead: id, allowed: true)
            let ticket = try #require(try await viewer.workerView(read).question)
            try await a.local.setAssignmentControl(device: phone.intro.deviceID, lead: id, allowed: false)
            await refusedLocally(answer(ticket.address), on: viewer)
            let visible = try #require(try await viewer.workerView(read).question)
            try await a.local.setAssignmentControl(device: phone.intro.deviceID, lead: id, allowed: true)
            #expect(try await viewer.workerView(answer(visible.address)).accepted)
            await refusedLocally(answer(visible.address), on: viewer)
        } else {
            do {
                let result = try await a.local.workerView(answer(replacement.address))
                #expect(mode == "accept" && result.accepted)
            } catch RemoteHostClientError.outcomeUnknown {
                #expect(mode == "lostAck")
            }
        }
        let text = try #require(response.current)
        #expect(text.contains("option 1") && text.contains("Not permission"))
        #expect(text.contains(id.rawValue) && text.contains("Bullets"))
        await refusedLocally(answer(replacement.address), on: a.local)
        #expect((try? await member.fleetWorker(directAnswer)) == nil)
        #expect(sent.current.filter { if case .answer = $0.query.action { return true }; return false }.count == 1)
    }

    @Test func namedWorkerChecksDestinationAndDoesNotFallBack() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: a.folder)
        // B still advertises the key but its checkout doesn't have that identity.
        let (parent, desk) = try await lead(on: a)
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "stall", host: b.name)]), from: parent.agent.id)
        let message = try await receiveNews(parent)
        #expect(message.contains("W1") && message.contains("failed"))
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

    @Test func retiredWorkerRejectsCreateAcrossRestart() async throws {
        let root = try makeScratchDirectory("retired")
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DispatchQueue(label: "retired-worker")
        let sender = UUID(), destination = UUID(), parent = AgentID()
        func receiver() async -> FleetDispatch {
            await queue.run {
                let clock: @Sendable () -> Date = { Date(timeIntervalSince1970: 1) }
                let engine = FleetDispatch(queue: queue, directory: root, hostID: destination,
                                           pressure: FleetPressure(queue: queue, clock: clock), clock: clock)
                engine.load()
                return engine
            }
        }
        func sendCreate(_ engine: FleetDispatch, _ create: FleetDispatchCreate) async -> Result<FleetDispatchRecord, FleetDispatchRefusal> {
            await withCheckedContinuation { done in
                queue.async {
                    engine.receiveCreate(create, from: create.from.hostID) { done.resume(returning: $0) }
                }
            }
        }
        let first: FleetDispatchRecord = {
            var r = FleetDispatchRecord(parentAgentID: parent, parentHostID: sender, parentHostName: "sender",
                targetHostID: destination, state: .running, title: "Old title", task: "Private payload", repoKey: "repo",
                commitSHA: String(repeating: "a", count: 40), createdAt: 0)
            r.orchestratorWork = 1
            return r
        }()
        // Legacy array, no retirement file. Stop through the actual receiver control.
        let file = root.appendingPathComponent(FleetDispatch.inboundFile)
        try JSONEncoder().encode([FleetDispatch.Inbound(record: first)]).write(to: file)
        let engine = await receiver()
        let stopped: FleetDispatchState? = await withCheckedContinuation { done in
            queue.async { engine.control(first.id, .cancel, from: sender) { done.resume(returning: try? $0.get().state) } }
        }
        try #require(stopped == .cancelled)
        await queue.run {
            for i in 0...FleetDispatch.keptFinished {
                let later = FleetDispatchRecord(parentHostID: sender, parentHostName: "sender", state: .done,
                    title: "Later", task: "Later", repoKey: "repo", createdAt: 2000 + Double(i))
                engine.inbound[later.id] = .init(record: later)
            }
        }
        let write = engine.writeLedger
        let savedWhenMarkerFailed = await queue.run {
            engine.writeLedger = { data, url in url.lastPathComponent != FleetDispatch.retiredFile && write(data, url) }
            return engine.commitLedger()
        }
        await engine.drainHistory()
        // Retirement failure retains the unarchived worker row without blocking unrelated ledger saves.
        #expect(savedWhenMarkerFailed)
        #expect(await queue.run { engine.inbound[first.id]?.cancelledBySender } == true)
        let afterMarkerFail = await receiver()
        #expect(await queue.run { afterMarkerFail.inbound[first.id] == nil }, "The SQLite transaction committed before the failed marker write")
        // Crash after publishing the fence but before retiring the display row.
        let savedWhenInboundFailed = await queue.run {
            engine.writeLedger = { data, url in url.lastPathComponent != FleetDispatch.inboundFile && write(data, url) }
            return engine.commitLedger(.inboundLedger)
        }
        await engine.drainHistory()
        #expect(!savedWhenInboundFailed)
        let interrupted = await receiver()
        #expect(await queue.run { interrupted.inbound[first.id] == nil })
        let committed = await queue.run {
            engine.writeLedger = write
            return engine.commitLedger()
        }
        await engine.drainHistory()
        try #require(committed)
        let retired = try Data(contentsOf: root.appendingPathComponent(FleetDispatch.retiredFile))
        #expect(try JSONDecoder().decode(UUID.self, from: retired) == first.id)
        #expect(try !String(contentsOf: file, encoding: .utf8).contains(first.task))

        let create: FleetDispatchCreate = {
            var c = FleetDispatchCreate(dispatchID: first.id, task: first.task, title: first.title, repoKey: first.repoKey,
                commitSHA: first.commitSHA, from: .init(hostID: sender, hostName: "sender", agentID: parent, agentTitle: "lead"))
            c.orchestratorWork = 1
            return c
        }()
        let otherHost: FleetDispatchCreate = { var c = create; c.from.hostID = UUID(); return c }()
        let otherLead: FleetDispatchCreate = { var c = create; c.from.agentID = AgentID(); return c }()
        let stripped: FleetDispatchCreate = { var c = create; c.orchestratorWork = nil; return c }()
        let restarted = await receiver()
        #expect(await queue.run { engine.inbound.count == FleetDispatch.keptFinished && restarted.inbound.count == FleetDispatch.keptFinished })
        for host in [engine, interrupted, restarted] {
            #expect(await queue.run { host.workerReceipts[first.id] == nil })
            for attempt in [create, otherHost, otherLead, stripped] {
                let result = await sendCreate(host, attempt)
                var refusal: FleetDispatchRefusal?
                if case .failure(let error) = result { refusal = error }
                #expect(refusal == FleetDispatch.workerOwnershipRefusal)
                #expect(await queue.run { host.inbound[first.id] == nil })
            }
            let freshAttempt: FleetDispatchCreate = { var c = otherLead; c.dispatchID = UUID(); return c }()
            #expect(await queue.run { host.createFence(freshAttempt) == nil })
        }
        // Migrate the old full JSON file, then admit and retire one more worker.
        let legacy = [first.id] + (1..<65_536).map { _ in UUID() }
        let marker = root.appendingPathComponent(FleetDispatch.retiredFile)
        try JSONEncoder().encode(legacy).write(to: marker)
        let full = await receiver()
        let fresh1: FleetDispatchCreate = { var c = create; c.dispatchID = UUID(); return c }()
        #expect(await queue.run { full.createFence(fresh1) == nil })
        let completed: FleetDispatchRecord = { var r = first; r.id = fresh1.dispatchID; r.state = .done; return r }()
        let savedFull = await queue.run {
            full.inbound[fresh1.dispatchID] = .init(record: completed)
            return full.commitLedger()
        }
        await full.drainHistory()
        try #require(savedFull)
        let beyond = await receiver()
        #expect(await queue.run { beyond.createFence(create) == FleetDispatch.workerOwnershipRefusal })
        #expect(await queue.run { beyond.createFence(fresh1) == FleetDispatch.workerOwnershipRefusal })
        let fresh2: FleetDispatchCreate = { var c = fresh1; c.dispatchID = UUID(); return c }()
        #expect(await queue.run { beyond.createFence(fresh2) == nil })
        #expect(try Data(contentsOf: marker).count < 100)
        try FileManager.default.removeItem(at: root.appendingPathComponent(DispatchHistory.file))
        let missingDB = await receiver()
        #expect(await queue.run { missingDB.createFence(create) == FleetDispatch.workerWriteRefusal })
        try Data("invalid".utf8).write(to: marker)
        let unreadable = await receiver()
        #expect(await queue.run { unreadable.createFence(create) == FleetDispatch.workerWriteRefusal })
        // Unreadable retirement index does not block unrelated outbound or live inbound saves.
        #expect(await queue.run { unreadable.commitLedger(.outboundLedger) })
        #expect(await queue.run { unreadable.commitLedger(.inboundLedger) })
    }

    @Test func missingInitializedInboundAndInterruptedBootstrapDistinguishedFromDamage() async throws {
        let root = try makeScratchDirectory("bootstrap-vs-damage")
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DispatchQueue(label: "bootstrap-vs-damage")
        let sender = UUID(), destination = UUID(), parent = AgentID()
        let inboundURL = root.appendingPathComponent(FleetDispatch.inboundFile)
        let retiredURL = root.appendingPathComponent(FleetDispatch.retiredFile)
        let dbURL = root.appendingPathComponent(DispatchHistory.file)

        func makeEngine(withDispatchedAgent: Bool = false) async -> FleetDispatch {
            await queue.run {
                let clock: @Sendable () -> Date = { Date(timeIntervalSince1970: 1) }
                let engine = FleetDispatch(queue: queue, directory: root, hostID: destination,
                                           pressure: FleetPressure(queue: queue, clock: clock), clock: clock)
                if withDispatchedAgent {
                    let snapshot: ShepherdState = {
                        var state = ShepherdState()
                        var agent = Agent(name: "Worker", spaceID: SpaceID(), tabID: TabID(), paneID: PaneID())
                        agent.dispatchedFrom = DispatchedFrom(hostID: sender, hostName: "sender", agentID: parent,
                                                              agentTitle: "lead", dispatchID: UUID(), at: 1)
                        state.agents = [agent]
                        return state
                    }()
                    engine.host.state = { snapshot }
                }
                engine.load()
                return engine
            }
        }

        // 1. Interrupted bootstrap: valid inbound + empty 0-row schema DB + no witness file -> readable.
        let live: FleetDispatchRecord = {
            var r = FleetDispatchRecord(parentAgentID: parent, parentHostID: sender, parentHostName: "sender",
                targetHostID: destination, state: .running, title: "Live", task: "Run", repoKey: "repo",
                commitSHA: String(repeating: "a", count: 40), createdAt: 10)
            r.orchestratorWork = 1
            return r
        }()
        try JSONEncoder().encode([FleetDispatch.Inbound(record: live)]).write(to: inboundURL)
        _ = try DispatchHistory(in: root, create: true)
        let bootstrapped = await makeEngine()
        #expect(await queue.run { bootstrapped.inboundReadable && bootstrapped.retiredIndexReadable && bootstrapped.inbound[live.id] != nil })

        // 2. Damaged established index: witness file present + empty 0-row DB -> fails closed on index, keeps live inbound.
        try JSONEncoder().encode(UUID()).write(to: retiredURL)
        let damagedEstablished = await makeEngine()
        #expect(await queue.run { damagedEstablished.inboundReadable && !damagedEstablished.retiredIndexReadable && damagedEstablished.inbound[live.id] != nil })

        // 3. Corrupt/0-byte DB without witness file -> fails closed on index, keeps live inbound.
        try FileManager.default.removeItem(at: retiredURL)
        try Data().write(to: dbURL)
        let zeroByteDB = await makeEngine()
        #expect(await queue.run { zeroByteDB.inboundReadable && !zeroByteDB.retiredIndexReadable && zeroByteDB.inbound[live.id] != nil })

        // 4. Missing initialized inbound when DB exists -> inboundReadable == false, never overwrites inbound, outbound still saves.
        try FileManager.default.removeItem(at: inboundURL)
        let missingWithDB = await makeEngine()
        #expect(await queue.run { !missingWithDB.inboundReadable })
        #expect(await queue.run { !missingWithDB.commitLedger(.inboundLedger) })
        #expect(await queue.run { missingWithDB.commitLedger(.outboundLedger) })
        #expect(!FileManager.default.fileExists(atPath: inboundURL.path))

        // 5. Missing initialized inbound when only retired witness exists -> inboundReadable == false.
        try FileManager.default.removeItem(at: dbURL)
        try JSONEncoder().encode(UUID()).write(to: retiredURL)
        let missingWithWitness = await makeEngine()
        #expect(await queue.run { !missingWithWitness.inboundReadable })

        // 6. Missing initialized inbound when workspace has a dispatched agent -> inboundReadable == false.
        try FileManager.default.removeItem(at: retiredURL)
        let missingWithAgent = await makeEngine(withDispatchedAgent: true)
        #expect(await queue.run { !missingWithAgent.inboundReadable })
        let controlRefusal: FleetDispatchRefusal? = await withCheckedContinuation { done in
            queue.async {
                missingWithAgent.control(UUID(), .cancel, from: sender) {
                    if case .failure(let error) = $0 { done.resume(returning: error) } else { done.resume(returning: nil) }
                }
            }
        }
        #expect(controlRefusal == FleetDispatch.workerWriteRefusal)
    }

    @Test func unreadableRetirementIndexPreservesLiveInboundAndNeverProducesAffirmativeAbsence() async throws {
        let root = try makeScratchDirectory("unreadable-index-live")
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DispatchQueue(label: "unreadable-index-live")
        let sender = UUID(), destination = UUID(), parent = AgentID()
        let remoteAgent = AgentID()
        let retiredID = UUID()
        let terminated = Locked<[AgentID]>([])

        let live: FleetDispatchRecord = {
            var r = FleetDispatchRecord(parentAgentID: parent, parentHostID: sender, parentHostName: "sender",
                targetHostID: destination, state: .running, title: "Live worker", task: "Run", repoKey: "repo",
                commitSHA: String(repeating: "a", count: 40), createdAt: 10)
            r.orchestratorWork = 2
            r.remoteAgentID = remoteAgent
            return r
        }()

        try JSONEncoder().encode([FleetDispatch.Inbound(record: live)]).write(to: root.appendingPathComponent(FleetDispatch.inboundFile))
        try JSONEncoder().encode(retiredID).write(to: root.appendingPathComponent(FleetDispatch.retiredFile))
        // Established witness file exists, but dispatch-history.sqlite is missing.
        let engine = await queue.run { () -> FleetDispatch in
            let clock: @Sendable () -> Date = { Date(timeIntervalSince1970: 10) }
            let e = FleetDispatch(queue: queue, directory: root, hostID: destination,
                                  pressure: FleetPressure(queue: queue, clock: clock), clock: clock)
            e.host.terminateThread = { id in terminated.withValue { $0.append(id) } }
            e.load()
            return e
        }
        #expect(await queue.run { engine.inboundReadable && !engine.retiredIndexReadable })
        #expect(await queue.run { engine.inbound[live.id]?.record.state == .running })

        // Unknown / retired controls MUST fail closed (host_not_ready), NEVER unknownDispatch.
        for command: FleetDispatchControl in [.status, .cancel] {
            let refusal: FleetDispatchRefusal? = await withCheckedContinuation { done in
                queue.async {
                    engine.control(retiredID, command, from: sender) {
                        if case .failure(let error) = $0 { done.resume(returning: error) } else { done.resume(returning: nil) }
                    }
                }
            }
            #expect(refusal == FleetDispatch.workerWriteRefusal)
            #expect(refusal?.code != FleetDispatchProtocol.Code.unknownDispatch)
        }

        // New create fails closed.
        let fresh: FleetDispatchCreate = {
            var c = FleetDispatchCreate(dispatchID: UUID(), task: "Run", title: "Fresh", repoKey: "repo",
                commitSHA: String(repeating: "a", count: 40),
                from: .init(hostID: sender, hostName: "sender", agentID: parent, agentTitle: "lead"))
            c.orchestratorWork = 3
            return c
        }()
        let createRefusal: FleetDispatchRefusal? = await withCheckedContinuation { done in
            queue.async {
                engine.receiveCreate(fresh, from: sender) {
                    if case .failure(let error) = $0 { done.resume(returning: error) } else { done.resume(returning: nil) }
                }
            }
        }
        #expect(createRefusal == FleetDispatch.workerWriteRefusal)

        // Live worker remains observable AND cancellable, terminating its thread and saving to inboundFile.
        let status: FleetDispatchState? = await withCheckedContinuation { done in
            queue.async { engine.control(live.id, .status, from: sender) { done.resume(returning: try? $0.get().state) } }
        }
        #expect(status == .running)
        let cancelled: FleetDispatchRecord? = await withCheckedContinuation { done in
            queue.async { engine.control(live.id, .cancel, from: sender) { done.resume(returning: try? $0.get()) } }
        }
        #expect(cancelled?.state == .cancelled && cancelled?.workerRevision == 1)
        #expect(terminated.current == [remoteAgent])

        // Paired link check: host_not_ready from receiver MUST NOT settle sender's cancelPending.
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (leadParent, desk) = try await lead(on: a)
        _ = try await desk.perform(.dispatch(work: [.init(title: "Cancel hold", brief: "stall", host: b.name)]), from: leadParent.agent.id)
        try await Fleet.wait("running worker") { a.sent().first?.state == .running }
        let sent = try #require(a.sent().first)
        // Corrupt B's inbound write so B refuses durable cancel with host_not_ready.
        let origWrite = await b.server.queue.run { b.server.fleet?.dispatch.writeLedger ?? FleetStore.write }
        await b.server.queue.run {
            b.server.fleet?.dispatch.writeLedger = { data, url in
                url.lastPathComponent != FleetDispatch.inboundFile && origWrite(data, url)
            }
        }
        try await desk.stop(leadParent.agent.id)
        try await Fleet.wait("B received cancel attempt") {
            b.server.queue.sync {
                b.server.fleet?.dispatch.inbound[sent.id]?.workerStop == .cancel
                    || b.server.fleet?.dispatch.inbound[sent.id]?.record.state == .cancelled
            }
        }
        // Give the failed cancel response a turn to settle on A, and verify cancelPending stays true.
        try await Task.sleep(for: .milliseconds(250))
        #expect(await a.server.queue.run { a.server.fleet?.dispatch.record(sent.id)?.cancelPending } == true)
        // Restore B's storage and drive retry: sender now settles cancelPending cleanly.
        await b.server.queue.run {
            b.server.fleet?.dispatch.writeLedger = origWrite
            b.server.fleet?.dispatch.drainWorkerStops()
        }
        await a.server.queue.run { a.server.fleet?.dispatch.evaluate() }
        try await Fleet.wait("cancel settled after storage recovery") {
            a.server.queue.sync { a.server.fleet?.dispatch.record(sent.id)?.cancelPending == nil }
                && b.taken().first?.state == .cancelled
        }
    }

    @Test func pendingAdmissionFencesRacingCancelAndStatusOffServerQueue() async throws {
        let root = try makeScratchDirectory("pending-admission")
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DispatchQueue(label: "pending-admission")
        let sender = UUID(), destination = UUID(), parent = AgentID()
        let retiredID = UUID()
        try DispatchHistory.archiveWorkersBootstrap(in: root, ids: [retiredID])
        try JSONEncoder().encode(retiredID).write(to: root.appendingPathComponent(FleetDispatch.retiredFile))
        try JSONEncoder().encode([FleetDispatch.Inbound]()).write(to: root.appendingPathComponent(FleetDispatch.inboundFile))

        let launched = Locked(0)
        let (enteredStream, enteredContinuation) = AsyncStream.makeStream(of: Void.self)
        var enteredIterator = enteredStream.makeAsyncIterator()
        let releaseLookup = DispatchSemaphore(value: 0)
        let engine = await queue.run { () -> FleetDispatch in
            let clock: @Sendable () -> Date = { Date(timeIntervalSince1970: 5) }
            let e = FleetDispatch(queue: queue, directory: root, hostID: destination,
                                  pressure: FleetPressure(queue: queue, clock: clock), clock: clock)
            e.host.createThread = { _ in
                launched.withValue { $0 += 1 }
                return .success(.init(agentID: AgentID()))
            }
            e.load()
            e.beforeHistoryStep = { step in
                guard step == "lookup" else { return }
                enteredContinuation.yield()
                releaseLookup.wait()
            }
            return e
        }

        let create: FleetDispatchCreate = {
            var c = FleetDispatchCreate(dispatchID: UUID(), task: "Run", title: "Racing", repoKey: "repo",
                commitSHA: String(repeating: "a", count: 40),
                from: .init(hostID: sender, hostName: "sender", agentID: parent, agentTitle: "lead"))
            c.orchestratorWork = 7
            return c
        }()
        let createReply = Locked<Result<FleetDispatchRecord, FleetDispatchRefusal>?>(nil)
        let dupReply = Locked<Result<FleetDispatchRecord, FleetDispatchRefusal>?>(nil)
        let statusReply = Locked<Result<FleetDispatchRecord, FleetDispatchRefusal>?>(nil)
        let cancelReply = Locked<Result<FleetDispatchRecord, FleetDispatchRefusal>?>(nil)

        // Dispatch create on server queue: returns immediately while lookup runs off-queue on historyQueue.
        await queue.run {
            engine.receiveCreate(create, from: sender) { result in createReply.withValue { $0 = result } }
        }
        // Wait until historyQueue is actively inside the SQLite lookup.
        try #require(await enteredIterator.next() != nil)

        // While SQLite lookup is paused off-queue, server queue stays responsive and fences racing controls.
        let pendingState = await queue.run { () -> (Bool, Bool) in
            engine.control(create.dispatchID, .status, from: sender) { result in statusReply.withValue { $0 = result } }
            engine.control(create.dispatchID, .cancel, from: sender) { result in cancelReply.withValue { $0 = result } }
            engine.receiveCreate(create, from: sender) { result in dupReply.withValue { $0 = result } }
            return (engine.pendingCreates[create.dispatchID] != nil, engine.handoffBlocker != nil)
        }
        #expect(pendingState.0 && pendingState.1)
        #expect(statusReply.current == nil && cancelReply.current == nil && createReply.current == nil)

        // Release SQLite lookup and verify cancel won durably without launching or producing unknownDispatch.
        releaseLookup.signal()
        await engine.drainHistory()
        try #require(try createReply.current?.get().state == .cancelled)
        try #require(try cancelReply.current?.get().state == .cancelled)
        try #require(try statusReply.current?.get().state == .cancelled)
        try #require(try dupReply.current?.get().state == .cancelled)
        #expect(launched.current == 0)

        // Restart and replay: persisted cancelled receipt continues to block launch.
        let restarted = await queue.run { () -> FleetDispatch in
            let clock: @Sendable () -> Date = { Date(timeIntervalSince1970: 6) }
            let e = FleetDispatch(queue: queue, directory: root, hostID: destination,
                                  pressure: FleetPressure(queue: queue, clock: clock), clock: clock)
            e.host.createThread = { _ in
                launched.withValue { $0 += 1 }
                return .success(.init(agentID: AgentID()))
            }
            e.load()
            return e
        }
        let replayResult: Result<FleetDispatchRecord, FleetDispatchRefusal> = await withCheckedContinuation { done in
            queue.async { restarted.receiveCreate(create, from: sender) { done.resume(returning: $0) } }
        }
        #expect((try? replayResult.get().state) == .cancelled)
        #expect(launched.current == 0)

        // Now corrupt the index while a new lookup is paused and send a racing cancel: must fail closed, never unknownDispatch.
        let second: FleetDispatchCreate = { var c = create; c.dispatchID = UUID(); return c }()
        let (entered2Stream, entered2Continuation) = AsyncStream.makeStream(of: Void.self)
        var entered2Iterator = entered2Stream.makeAsyncIterator()
        let secondRelease = DispatchSemaphore(value: 0)
        let secondCreateReply = Locked<Result<FleetDispatchRecord, FleetDispatchRefusal>?>(nil)
        let secondCancelReply = Locked<Result<FleetDispatchRecord, FleetDispatchRefusal>?>(nil)
        await queue.run {
            restarted.beforeHistoryStep = { step in
                guard step == "lookup" else { return }
                entered2Continuation.yield()
                secondRelease.wait()
            }
            restarted.receiveCreate(second, from: sender) { result in secondCreateReply.withValue { $0 = result } }
        }
        try #require(await entered2Iterator.next() != nil)
        try FileManager.default.removeItem(at: root.appendingPathComponent(DispatchHistory.file))
        await queue.run {
            restarted.control(second.dispatchID, .cancel, from: sender) { result in secondCancelReply.withValue { $0 = result } }
        }
        secondRelease.signal()
        await restarted.drainHistory()
        if case .failure(let err)? = secondCreateReply.current { #expect(err == FleetDispatch.workerWriteRefusal) } else { Issue.record("Expected create refusal") }
        if case .failure(let err)? = secondCancelReply.current { #expect(err == FleetDispatch.workerWriteRefusal) } else { Issue.record("Expected cancel refusal") }
    }

    @Test func retirementFailureRetainsUnarchivedRowsWithoutBlockingUnrelatedSaves() async throws {
        let root = try makeScratchDirectory("retire-retain")
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = DispatchQueue(label: "retire-retain")
        let sender = UUID(), destination = UUID(), parent = AgentID()
        let engine = await queue.run { () -> FleetDispatch in
            let clock: @Sendable () -> Date = { Date(timeIntervalSince1970: 100) }
            let e = FleetDispatch(queue: queue, directory: root, hostID: destination,
                                  pressure: FleetPressure(queue: queue, clock: clock), clock: clock)
            e.load()
            return e
        }
        let oldWorker: FleetDispatchRecord = {
            var r = FleetDispatchRecord(parentAgentID: parent, parentHostID: sender, parentHostName: "sender",
                targetHostID: destination, state: .cancelled, title: "Old worker", task: "Do not replay", repoKey: "repo",
                commitSHA: String(repeating: "a", count: 40), createdAt: 1)
            r.orchestratorWork = 1
            return r
        }()
        let oldEntry: FleetDispatch.Inbound = {
            var entry = FleetDispatch.Inbound(record: oldWorker, expectsResult: false, acceptedAt: 1)
            entry.cancelledBySender = true
            return entry
        }()
        let unrelatedOutbound = FleetDispatchRecord(parentAgentID: parent, parentHostID: destination, parentHostName: "here",
            targetHostID: sender, state: .running, title: "Unrelated outbound", task: "Work", repoKey: "repo",
            commitSHA: String(repeating: "b", count: 40), createdAt: 5000)

        // Pre-place an invalid (non-SQLite) dispatch-history.sqlite so SQLite archival itself fails during retirement.
        try Data("not sqlite".utf8).write(to: root.appendingPathComponent(DispatchHistory.file))
        let persisted = await queue.run { () -> (Bool, Bool) in
            engine.inbound[oldWorker.id] = oldEntry
            for i in 0...FleetDispatch.keptFinished {
                let done = FleetDispatchRecord(parentHostID: sender, parentHostName: "sender", state: .done,
                    title: "Later \(i)", task: "Later", repoKey: "repo", createdAt: 2000 + Double(i))
                engine.inbound[done.id] = .init(record: done)
            }
            engine.outbound[unrelatedOutbound.id] = unrelatedOutbound
            return (engine.commitLedger(.outboundLedger), engine.commitLedger(.inboundLedger))
        }
        await engine.drainHistory()
        #expect(persisted.0 && persisted.1)
        // Old worker MUST stay in memory and on disk in dispatches-inbound.json.
        #expect(await queue.run { engine.inbound[oldWorker.id]?.cancelledBySender } == true)
        let savedInbound = try JSONDecoder().decode([FleetDispatch.Inbound].self,
                                                    from: Data(contentsOf: root.appendingPathComponent(FleetDispatch.inboundFile)))
        #expect(savedInbound.contains { $0.record.id == oldWorker.id && $0.cancelledBySender })
        let savedOutbound = try JSONDecoder().decode([FleetDispatchRecord].self,
                                                     from: Data(contentsOf: root.appendingPathComponent(FleetDispatch.outboundFile)))
        #expect(savedOutbound.contains { $0.id == unrelatedOutbound.id })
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
        } else {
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

    /// Exercise the effective inbound links and their keep-alives, not a prebuilt history.
    /// Extra peers can witness a drop but don't advertise this model or repo.
    @Test(arguments: [1, 2, 3], [UInt64(50), UInt64(90)])
    func workerHistoryTipsOnlyWitnessedCloseAutoPlacements(peerCount: Int, busy: UInt64) async throws {
        let dir = try makeScratchDirectory("worker-availability")
        defer { try? FileManager.default.removeItem(at: dir) }
        let peers = (0..<peerCount).map { _ in UUID() }
        let target = peers[0], model = Self.model
        try FleetPeers(peers: peers.map {
            FleetPeerRecord(hostID: $0, name: $0.uuidString, addresses: [.init(host: "127.0.0.1", port: 1)],
                            myToken: "fixture", pairedAt: 0)
        }).save(to: dir)
        let clock = FleetPressureIntegrationTests.TestClock()
        let queue = DispatchQueue(label: "scratch.worker-availability")
        let meter = FleetPressureIntegrationTests.Meter(busy: busy)
        let pressure = FleetPressure(queue: queue, clock: { clock.now }, sampler: .init(sources: meter.sources),
                                     probe: { _ in FleetProbeResult() }, hardware: { ("Scratch", "") }, models: { [model] })
        let service = try FleetService(queue: queue, directory: dir, name: "Sender", build: nil,
                                       advertises: false, clock: { clock.now }, pressure: pressure, network: .silent)
        defer { queue.sync { service.stop() } }
        let project = Space(name: "Project", path: dir.path, repoKey: Fleet.repoKey)
        var lead = OrchestratorLead()
        let number = try lead.add(.init(title: "Check", brief: "Read", spaceID: project.id, host: "Auto"), at: clock.now)
        let item = try #require(lead[number])
        var parent = Fixture.agent(in: project)
        parent.agent.orchestrator = lead
        let state = Fixture.workspace([parent], space: project), agent = parent.agent
        let pin = FleetDispatchGit.Pin(sha: String(repeating: "a", count: 40), root: dir.path, unpushed: false)
        let engine = service.dispatch
        let caps: Set<String> = [RemoteProtocol.fleetLinkCapability]
        let remote = await FleetPressureSampler(sources: FleetPressureIntegrationTests.Meter(busy: 20).sources).sample(activeAgents: 0)
        func plan(_ named: UUID? = nil) throws -> OrchestratorFlight.Plan {
            defer { engine.orchestratorReservations.removeAll() }
            pressure.received(remote, from: target)
            pressure.received(FleetReadinessReport(repoKeys: [Fleet.repoKey], models: [model]), from: target)
            return try engine.planWorker(item, parent: agent, project: project, pin: pin, dependency: nil,
                                         model: model, thinking: .off, task: "Read", named: named)
        }

        _ = await pressure.sampleNow()
        try queue.sync {
            service.dialer = { _, _, _, _, _ in throw CancellationError() }
            engine.host.state = { state }
            engine.host.settings = { HostSettings(fleetThreadsCanSend: true) }
            engine.host.asksBeforeDispatch = { _, _ in false }
            engine.capabilityOverride = { _ in [RemoteProtocol.fleetDispatchOrchestratorCapability] }
            service.start()
            #expect(engine.workerHistory().observations.isEmpty)
            for (i, peer) in peers.enumerated() {
                service.peerConnected(peer, connection: Int32(10 + i), capabilities: caps)
            }
            guard case .remote(let baseline) = try plan() else { Issue.record("Expected neutral initial choice"); return }
            #expect(baseline.record.targetHostID == target)
            service.connectionClosed(10)
            for _ in 0..<(8 * 120) {
                clock.advance(30)
                if peerCount > 1 {
                    let caller = FleetCaller(connection: 11, isLocal: false, authenticated: true, peerHostID: peers[1])
                    service.serve(.fleetIdentify(id: 1), from: caller) { _ in }
                }
            }
            service.peerConnected(target, connection: 20, capabilities: caps)
        }
        _ = await pressure.sampleNow()
        try queue.sync {
            let standing = engine.workerHistory().standing(of: target, now: clock.now)
            #expect(standing.unreachable == (peerCount == 1 ? 0 : 28_800))
            let tipped = peerCount > 1 && busy == 50
            switch try plan() {
            case .local(let detail): #expect(tipped && detail.contains("Observed availability"))
            case .remote(let flight): #expect(!tipped && flight.record.targetHostID == target)
            }
            guard case .remote(let explicit) = try plan(target) else { Issue.record("Named Mac changed"); return }
            #expect(explicit.record.reasonCodes == [.init(.named)])
        }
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
