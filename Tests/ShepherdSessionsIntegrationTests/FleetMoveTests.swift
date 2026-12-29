import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestKit
import ShepherdTestSupport

/// A thread moves from one Mac to another (`fleet.move.v1`) between two real scratch hosts that share an origin, each with its own pi home
/// and a stub pi: the conversation and the worktree arrive intact, the thread resumes on the other Mac with its own id, the Mac it left keeps
/// a tombstone nothing resumes, and a move that doesn't finish leaves exactly one live copy.
@Suite("Fleet move", .mainActorExclusive)
@MainActor
struct FleetMoveTests {
    typealias Mac = FleetDispatchTests.Mac
    static let branch = "perf/checkout-ci"

    // MARK: Fixtures

    /// A thread of `mac` working in a worktree on `branch`, with a conversation of `messages` entries in its pi session.
    static func thread(on mac: Mac, branch: String = FleetMoveTests.branch, name: String = "Speed up checkout CI", messages: Int = 4,
                       model: String? = nil) async throws -> (agent: Agent, worktree: URL) {
        let path = try GitWorktree.add(repo: mac.folder.path, branch: branch, from: "HEAD")
        let id = AgentID()
        let pane = LeafPane(cwd: path, agentID: id)
        let tab = ShepherdCore.Tab(spaceID: mac.space.id, order: 0, layout: .leaf(pane))
        var agent = Agent(id: id, name: name, spaceID: mac.space.id, tabID: tab.id, paneID: pane.id, status: .idle, nameIsFinal: true,
                          worktreeBranch: branch, worktreeBase: "origin/main", worktreePath: path)
        agent.model = model
        try await mac.server.addAgent(agent, withTab: tab)
        try converse(id.rawValue, cwd: path, on: mac, messages: messages)
        return (agent, URL(fileURLWithPath: path))
    }

    /// Writes `messages` entries into the session pi would keep for `sessionID` in `cwd`.
    static func converse(_ sessionID: String, cwd: String, on mac: Mac, messages: Int) throws {
        let root = mac.server.pi.sessionsRoot
        PiSessionFile.seedIfMissing(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
        let file = try #require(PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root))
        var text = try String(contentsOf: file, encoding: .utf8)
        var parent = "null"
        for index in 0..<messages {
            let role = index % 2 == 0 ? "user" : "assistant"
            let id = "m\(index)"
            let words = index % 2 == 0 ? "Checkout CI takes 14 minutes, find what is slow (\(index))." : "Two thirds of it is fixtures rebuilt per file (\(index))."
            text += #"{"type":"message","id":"\#(id)","parentId":\#(parent == "null" ? "null" : "\"\(parent)\""),"timestamp":"2026-11-07T10:0\#(index):00.000Z","message":{"role":"\#(role)","content":[{"type":"text","text":"\#(words)"}],"timestamp":\#(1_000 + index)}}"# + "\n"
            parent = id
        }
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    /// The conversation file pi keeps for `sessionID` in `cwd` on `mac`, as lines.
    static func conversation(_ sessionID: String, cwd: String, on mac: Mac) throws -> [String] {
        let file = try #require(PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: mac.server.pi.sessionsRoot), "no session file for \(sessionID) in \(cwd)")
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    /// Changes of every kind in a worktree: an unpushed commit, an edit, an untracked file, an ignored one.
    static func work(in folder: URL) throws {
        try FleetSnapshotTransferTests.write("# The guide\n", to: "docs/guide.md", in: folder)
        try git(["add", "docs/guide.md"], in: folder)
        try git(["commit", "-qm", "guide"], in: folder)
        try FleetSnapshotTransferTests.write("# acme-web\nedited after the commit\n", to: "README.md", in: folder)
        try FleetSnapshotTransferTests.write("take notes\n", to: "NOTES.md", in: folder)
        try FleetSnapshotTransferTests.write("API_KEY=made-up-value\n", to: ".env", in: folder)
    }

    static let ignores = FleetSnapshotTransferTests.ignores

    static func pair(checkoutB: Bool = true) async throws -> (a: Mac, b: Mac, origin: FleetDispatchTests.Origin) {
        try await FleetDispatchTests.pair(originExtra: [".gitignore": ignores], checkoutB: checkoutB, isolatedPi: true)
    }

    /// Asks `mac` to move `agent` to the Mac named `name`; answers the record it made.
    @discardableResult
    static func move(_ agent: AgentID, from mac: Mac, to name: String, when: FleetMoveRequest.When = .now, id: UUID = UUID()) async throws -> FleetDispatchRecord {
        try #require(try await mac.local.fleetAction(.moveThread(FleetMoveRequest(moveID: id, agentID: agent, host: name, when: when))).dispatch)
    }

    static func moves(_ mac: Mac) -> [FleetDispatchRecord] { mac.sent().filter { $0.kind == .move } }
    static func copy(of agent: AgentID, on mac: Mac) -> Agent? { mac.server.state.agents.first { $0.id == agent } }

    /// Waits until the thread runs on `to`, as its record on `from` says.
    static func finish(_ id: UUID? = nil, from: Mac, timeout: Duration = .seconds(90)) async throws {
        func record() -> FleetDispatchRecord? { id.flatMap { id in from.sent().first { $0.id == id } } ?? moves(from).first }
        do {
            try await FleetDispatchTests.wait("the move to finish", timeout: timeout) {
                if record()?.state == .failed { throw WireError("the move failed: \(String(describing: record()?.failure)) \(String(describing: record()?.failureDetail))") }
                return record()?.state == .done && record()?.move?.stage == .moved
            }
        } catch {
            throw WireError("\(error); the record: \(String(describing: record().map { ($0.state, $0.move?.stage, $0.failure, $0.failureDetail, $0.snapshotProgress, $0.snapshotBytes) }))")
        }
    }

    /// Stub pi launches for `agent` in `cwd`.
    static func launches(of agent: AgentID, in cwd: String? = nil) -> [StubPi.Launch] {
        StubPi.launches().filter { $0.env["SHEPHERD_AGENT_ID"] == agent.rawValue && (cwd == nil || URL(fileURLWithPath: $0.cwd).resolvingSymlinksInPath().path == URL(fileURLWithPath: cwd ?? "").resolvingSymlinksInPath().path) }
    }

    // MARK: The headline

    @Test func anIdleThreadMovesWithItsConversationAndItsWorktreeAndResumesOnTheOtherMac() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, worktree) = try await Self.thread(on: a, messages: 6)
        try Self.work(in: worktree)
        let expected = try FleetSnapshotTransferTests.tree(of: worktree)
        let before = try Self.conversation(agent.id.rawValue, cwd: worktree.path, on: a)
        let aID = try await a.hostID()

        let started = try await Self.move(agent.id, from: a, to: "Mac mini")
        #expect(started.kind == .move && started.move?.agentID == agent.id)
        try await Self.finish(started.id, from: a)

        // The same thread, with the same id, name and branch, runs on the Mac mini and says where it came from.
        let moved = try #require(Self.copy(of: agent.id, on: b))
        #expect(moved.name == "Speed up checkout CI" && moved.worktreeBranch == Self.branch && moved.movedTo == nil)
        #expect(moved.movedFrom?.hostID == aID && moved.movedFrom?.hostName == "MacBook Pro" && moved.movedFrom?.uncommittedFiles == 2)
        // Its conversation is kept under its own id, so no session id travels: it is still that conversation pi resumes, and a
        // thread that named no model is not given the Mac mini's default in its place.
        #expect(moved.piSessionID == nil && moved.model == nil && moved.engine == nil)
        let there = URL(fileURLWithPath: try #require(moved.worktreePath))
        // The worktree is the one it was, byte for byte: the commit, the edit, the new file and the ignored one.
        let built = try FleetSnapshotTransferTests.tree(of: there)
        #expect(built == expected, "differs at \(FleetSnapshotTransferTests.difference(built, expected))")
        #expect(try FleetDispatchTests.head(there) == FleetDispatchTests.head(worktree))
        #expect(try FleetSnapshotTransferTests.porcelain(there) == FleetSnapshotTransferTests.porcelain(worktree))
        #expect(try git(["branch", "--show-current"], in: there).trimmingCharacters(in: .whitespacesAndNewlines) == Self.branch)
        // The whole conversation came, in pi's own file for that folder, followed by the line that says where it went.
        let after = try Self.conversation(agent.id.rawValue, cwd: there.path, on: b)
        #expect(Array(after.dropFirst().prefix(before.count - 1)) == Array(before.dropFirst()), "every entry, in order")
        let last = try #require(after.last)
        let note = try #require(try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any])
        let noted = ((note["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        #expect(note["customType"] as? String == "shepherd.move" && note["display"] as? Bool == true && note["parentId"] as? String == "m5")
        #expect(noted.hasPrefix("Moved to Mac mini · ") && noted.hasSuffix(" · branch \(Self.branch), 2 uncommitted files"), "the note: \(noted)")
        // pi resumes that session on the Mac mini.
        try await eventuallyOnMain("pi to resume the conversation there") { !Self.launches(of: agent.id, in: there.path).isEmpty }
        // The Mac it left holds the tombstone, and the record says what became of the move.
        let left = try #require(Self.copy(of: agent.id, on: a))
        #expect(left.movedTo?.hostName == "Mac mini" && left.movedTo?.moveID == started.id)
        #expect(a.server.state.withoutMoved.agents.contains { $0.id == agent.id } == false, "no client is sent it")
        let record = try #require(Self.moves(a).first)
        #expect(record.move?.messages == 6 && (record.move?.transcriptBytes ?? 0) > 0 && record.move?.unpushedCommits == 1)
        #expect(Self.moves(b).isEmpty && b.taken().first?.state == .done)
        // The worktree it left is left alone.
        #expect(try FleetSnapshotTransferTests.tree(of: worktree) == expected)
    }

    // MARK: A turn in the way

    @Test func moveWhenItsDoneWaitsForTheTurnAndGoesWhenItEnds() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        try a.report(agent.id, .working)
        try await FleetDispatchTests.wait("the thread to be working") { Self.copy(of: agent.id, on: a)?.status == .working }

        let started = try await Self.move(agent.id, from: a, to: "Mac mini", when: .whenDone)
        #expect(started.state == .waitingTurn && started.move?.stage == .waitingTurn && started.move?.whenDone == true)
        // Nothing was stopped, sent or tombstoned: the thread is working here, and the other Mac has heard nothing.
        #expect(Self.copy(of: agent.id, on: a)?.movedTo == nil && Self.copy(of: agent.id, on: b) == nil && b.taken().isEmpty)
        #expect(a.sent().first { $0.id == started.id }?.state == .waitingTurn)

        try a.report(agent.id, .done)
        try await Self.finish(started.id, from: a)
        #expect(Self.copy(of: agent.id, on: b) != nil && Self.copy(of: agent.id, on: a)?.movedTo != nil)
    }

    @Test func moveWhenItsDoneStaysWhenTheTurnItWaitedForSentWorkAway() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let parent = try await a.parent("Ship checkout")
        try parent.hello()
        // Its status goes on that same connection: `report` says hello on one of its own, and the host could push the result there.
        try parent.extension.send(.setAgentStatus(agentID: parent.agent.id, status: .working))
        try await FleetDispatchTests.wait("the thread to be working") { Self.copy(of: parent.agent.id, on: a)?.status == .working }
        let started = try await Self.move(parent.agent.id, from: a, to: "Mac mini", when: .whenDone)
        #expect(started.state == .waitingTurn)

        let info = try parent.info(try await parent.dispatch("Fix it.", key: "away", host: "Mac mini"))
        let thread = try await b.runningThread()
        try parent.extension.send(.setAgentStatus(agentID: parent.agent.id, status: .done))
        try await FleetDispatchTests.wait("the move to end") { a.sent().first { $0.id == started.id }?.state == .failed }
        #expect(a.sent().first { $0.id == started.id }?.failure == FleetDispatchCode.hasDispatches)
        #expect(Self.copy(of: parent.agent.id, on: a)?.movedTo == nil && Self.copy(of: parent.agent.id, on: b) == nil)
        // The thread is still here to take the result.
        try b.report(thread.id, .working)
        try await FleetDispatchTests.wait("the Mac mini to see it working") { b.taken().first?.activity == "working" }
        try b.report(thread.id, .done)
        #expect(await parent.nextMessage()?.text.contains("Result from \(info.title)") == true)
    }

    /// Starts `agent`'s pi on `a` and leaves it in a turn that does not end.
    private static func holdTurn(of agent: Agent, on a: Mac) async throws -> SessionInfo {
        let spawned = try #require(try await a.server.respawnAgent(AgentSpawn(agent: agent, cwd: "", settings: AgentLaunchSettings())))
        try await FleetDispatchTests.wait("pi to serve") {
            await a.server.enqueueValue { @Sendable in a.server.rpcThread(forAgent: agent.id)?.isServable == true }
        }
        await a.server.enqueueValue { @Sendable in
            a.server.rpcThread(forAgent: agent.id)?.send(id: UUID(), text: "slow", delivery: .followUp, images: []) { _ in }
        }
        try a.report(agent.id, .working)
        try await FleetDispatchTests.wait("the held turn to start") {
            let running = await a.server.enqueueValue { @Sendable in a.server.rpcThread(forAgent: agent.id)?.running == true }
            return running && copy(of: agent.id, on: a)?.status == .working
        }
        return spawned
    }

    @Test func stopAndMoveStopsARunningTurnAndItsPiAndMovesTheThread() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, worktree) = try await Self.thread(on: a)
        let spawned = try await Self.holdTurn(of: agent, on: a)

        let started = try await Self.move(agent.id, from: a, to: "Mac mini", when: .now)
        try await FleetDispatchTests.wait("the turn to abort before the move grace expires", timeout: .seconds(5)) {
            await a.server.enqueueValue { @Sendable in
                guard let thread = a.server.rpcThread(forAgent: agent.id) else { return false }
                return thread.stopRequested && !thread.running
            }
        }
        try await Self.finish(started.id, from: a)
        // It didn't wait for the turn, its pi on this Mac is gone, and the thread runs on the other.
        let alive = await a.server.sessionInfo(sessionID: spawned.id)?.isAlive
        #expect(alive != true)
        #expect(Self.copy(of: agent.id, on: a)?.movedTo != nil && Self.copy(of: agent.id, on: b)?.status != .working)
        #expect(Self.copy(of: agent.id, on: b)?.worktreePath.map { URL(fileURLWithPath: $0).lastPathComponent } == worktree.lastPathComponent
                || Self.copy(of: agent.id, on: b)?.worktreeBranch == Self.branch)
    }

    /// A move takes no queue with it: it is refused while messages would stay behind, and one that waits for the turn ends when the
    /// queue is paused under it.
    @Test func aMoveNeverLeavesQueuedMessagesBehind() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        _ = try await Self.holdTurn(of: agent, on: a)
        await a.server.enqueueValue { @Sendable in
            a.server.rpcThread(forAgent: agent.id)?.send(id: UUID(), text: "then the docs", delivery: .followUp, images: []) { _ in }
        }
        try await FleetDispatchTests.wait("the message to queue") {
            await a.server.enqueueValue { @Sendable in a.server.rpcThread(forAgent: agent.id)?.items.count == 1 }
        }
        let problem = "This thread has 1 queued message. Send or delete it before moving it."

        do {
            try await Self.move(agent.id, from: a, to: "Mac mini", when: .now)
            Issue.record("Stop and move would leave the message behind")
        } catch RemoteHostClientError.rejected(_, let message) {
            #expect(message == problem)
        }
        // The queue goes at the turn's end, so a move that waits for it is taken.
        let waiting = try await Self.move(agent.id, from: a, to: "Mac mini", when: .whenDone)
        #expect(waiting.state == .waitingTurn)
        // Work another Mac dispatched into this thread: the move that ends below takes nothing from the result it owes.
        let workID = UUID()
        _ = Self.engineOf(a) { engine -> Void in
            var work = FleetDispatchRecord(id: workID, parentHostID: UUID(), parentHostName: "Mac Studio", state: .running,
                                           title: "Fix it", task: "Fix it.", repoKey: "", createdAt: engine.now)
            work.remoteAgentID = agent.id
            engine.inbound[workID] = FleetDispatch.Inbound(record: work, startedWorking: true)
        }

        await a.server.enqueueValue { @Sendable in a.server.rpcThread(forAgent: agent.id)?.stop { _ in } }
        try await FleetDispatchTests.wait("the queue to pause") {
            await a.server.enqueueValue { @Sendable in a.server.rpcThread(forAgent: agent.id)?.paused == true }
        }
        try a.report(agent.id, .done)
        try await FleetDispatchTests.wait("the waiting move to end") { a.sent().first { $0.id == waiting.id }?.state == .failed }
        #expect(a.sent().first { $0.id == waiting.id }?.failureDetail == problem)
        #expect(Self.copy(of: agent.id, on: a)?.movedTo == nil && Self.copy(of: agent.id, on: b) == nil)
        try await FleetDispatchTests.wait("the turn's result to be sent") {
            Self.engineOf(a) { [.delivering, .failed].contains($0.inbound[workID]?.record.state) } == true
        }
    }

    /// A message sent to a sleeping thread waits in this Mac's memory for a pi, and a move would neither start one nor carry it.
    @Test func aMoveIsRefusedWhileAMessageWaitsForThePiToStart() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        let item = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: UUID(), text: "then the docs", sentAt: 0), images: [])
        await a.server.enqueueValue { @Sendable in a.server.waitingForPi[agent.id] = [item] }

        for when in [FleetMoveRequest.When.now, .whenDone] {
            do {
                try await Self.move(agent.id, from: a, to: "Mac mini", when: when)
                Issue.record("The move (\(when)) would leave the message behind")
            } catch RemoteHostClientError.rejected(_, let message) {
                #expect(message == "This thread has 1 queued message. Send or delete it before moving it.")
            }
        }
        #expect(Self.copy(of: agent.id, on: a)?.movedTo == nil && Self.copy(of: agent.id, on: b) == nil)
        let waiting = await a.server.enqueueValue { @Sendable in a.server.waitingForPi[agent.id] }
        #expect(waiting == [item])
    }

    @Test func aSendToASleepingThreadThatIsMovingIsRefused() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        _ = Self.engineOf(a) { $0.holdCommit = true }
        let started = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await FleetDispatchTests.wait("the worktree to wait on the Mac mini") { b.taken().first?.move?.stage == .staged }

        func expectRefused() async throws {
            let send = NativeThreadRequest.send(expectedSessionID: "", generation: "", operationID: UUID(), text: "then the docs", delivery: .followUp)
            do {
                let result = try await a.server.nativeThread(agentID: agent.id, request: send)
                Issue.record("The send was taken: \(result)")
            } catch RemoteHostClientError.rejected(let code, _) {
                #expect(code == "thread_moving")
            }
            let waiting = await a.server.enqueueValue { @Sendable in a.server.waitingForPi[agent.id] }
            #expect(waiting == nil)
        }
        try await expectRefused()

        _ = Self.engineOf(a) { $0.holdCommit = false }
        _ = Self.engineOf(a) { $0.linkChanged() }
        try await Self.finish(started.id, from: a)
        // A client that hasn't dropped the thread yet sends to the tombstone.
        try await expectRefused()
    }

    // MARK: This Mac updates in place

    /// A take-over carries the running turn, so the move waiting for it goes on; a restart still ends it.
    @Test func aMoveThatWaitsForTheTurnSurvivesATakeOverAndNotARestart() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        try a.report(agent.id, .working)
        try await FleetDispatchTests.wait("the thread to be working") { Self.copy(of: agent.id, on: a)?.status == .working }
        let started = try await Self.move(agent.id, from: a, to: "Mac mini", when: .whenDone)
        #expect(Self.engineOf(a) { $0.holdsHandoff } == false, "a move that only waits doesn't hold an update")

        _ = Self.engineOf(a) { (engine: FleetDispatch) -> Void in engine.tookOver = true; engine.load() }
        #expect(Self.engineOf(a) { $0.record(started.id)?.state == .waitingTurn } == true)
        try a.report(agent.id, .done)
        try await Self.finish(started.id, from: a)

        let (second, _) = try await Self.thread(on: a, branch: "perf/fixtures", name: "Cache the fixtures")
        try a.report(second.id, .working)
        try await FleetDispatchTests.wait("the second thread to be working") { Self.copy(of: second.id, on: a)?.status == .working }
        let dropped = try await Self.move(second.id, from: a, to: "Mac mini", when: .whenDone)
        _ = Self.engineOf(a) { (engine: FleetDispatch) -> Void in engine.tookOver = false; engine.load() }
        #expect(Self.engineOf(a) { $0.record(dropped.id)?.state == .failed } == true)
    }

    /// Past the turn, the move has stopped it: an update waits until the move ends.
    @Test func anUpdateWaitsForAMoveUnderWay() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        _ = Self.engineOf(a) { $0.holdCommit = true }
        let started = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await FleetDispatchTests.wait("the update to wait for the move") {
            await a.server.enqueueValue { @Sendable in a.server.handoffBlocker == "moving a thread" }
        }
        _ = Self.engineOf(a) { $0.cancelMove(started.id) }
        #expect(Self.engineOf(a) { $0.holdsHandoff } == false)
    }

    /// A restart that cuts a move short leaves a dispatched thread owing the result it still owed.
    @Test func aRestartThatCutsAMoveShortLeavesADispatchedThreadOwingItsResult() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let agent = AgentID(), moveID = UUID(), workID = UUID()
        let owes = Self.engineOf(a) { engine -> Bool in
            var work = FleetDispatchRecord(id: workID, parentHostID: UUID(), parentHostName: "Mac Studio", state: .running,
                                           title: "Fix it", task: "Fix it.", repoKey: "", createdAt: engine.now)
            work.remoteAgentID = agent
            engine.inbound[workID] = FleetDispatch.Inbound(record: work, expectsResult: false)
            engine.outbound[moveID] = FleetDispatchRecord(
                id: moveID, kind: .move, parentHostID: engine.hostID, parentHostName: "MacBook Pro", state: .preparing, title: "Fix it", task: "",
                repoKey: "", move: FleetMoveInfo(agentID: agent, stage: .stopping, sessionID: agent.rawValue), createdAt: engine.now)
            engine.settleMovesAfterRestart()
            let owes = engine.inbound[workID]?.expectsResult == true
            engine.inbound[workID] = nil
            engine.outbound[moveID] = nil
            engine.save()
            return owes
        }
        #expect(owes == true)
    }

    // MARK: The other Mac has no checkout

    @Test func aMacWithoutTheRepositoryClonesItAndTheThreadStillMovesWithItsBranch() async throws {
        let (a, b, _) = try await Self.pair(checkoutB: false)
        defer { a.stop(); b.stop() }
        try FileManager.default.createDirectory(at: b.developer, withIntermediateDirectories: true)
        let (agent, worktree) = try await Self.thread(on: a)
        try Self.work(in: worktree)
        let expected = try FleetSnapshotTransferTests.tree(of: worktree)
        let started = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await Self.finish(started.id, from: a)
        let moved = try #require(Self.copy(of: agent.id, on: b))
        let there = URL(fileURLWithPath: try #require(moved.worktreePath))
        // The Mac cloned the repository first (into its own Developer folder), then built the worktree on the thread's branch.
        let cloned = (try? FileManager.default.contentsOfDirectory(atPath: b.developer.path)) ?? []
        #expect(cloned.count == 1, "the clone: \(cloned)")
        #expect(try FleetSnapshotTransferTests.tree(of: there) == expected)
        #expect(moved.worktreeBranch == Self.branch && moved.movedFrom?.hostName == "MacBook Pro")
        #expect(b.server.state.spaces.contains { $0.repoKey == FleetDispatchTests.repoKey && URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path.hasPrefix(b.developer.resolvingSymlinksInPath().path) })
    }

    // MARK: Exactly one live copy

    @Test func aSourceThatDiesBeforeItHandsOverLeavesItsCopyLiveAndTheOtherMacDropsWhatItBuilt() async throws {
        let (a, b, origin) = try await Self.pair()
        defer { b.stop() }
        let (agent, worktree) = try await Self.thread(on: a)
        try Self.work(in: worktree)
        // The worktree is built on the other Mac and waits there; this Mac is held at the point it would hand over.
        _ = Self.engineOf(a) { $0.holdCommit = true }
        let started = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await FleetDispatchTests.wait("the worktree to wait on the Mac mini") { b.taken().first?.move?.stage == .staged }
        #expect(Self.copy(of: agent.id, on: b) == nil, "no thread exists there until this Mac hands over")
        #expect(try git(["worktree", "list", "--porcelain"], in: b.folder).contains("perf/checkout-ci") || (try git(["branch", "--list", Self.branch], in: b.folder)).contains(Self.branch))
        let (dir, port) = (a.host.dir, a.port)
        a.stop(keepFiles: true)

        let restarted = try await Mac("MacBook Pro", origin: origin, dir: dir, port: port, isolatedPi: true)
        defer { restarted.stop() }
        // The restarted Mac's copy is the thread, as it was; the move ended and said so to the other Mac, which dropped what it held.
        let kept = try #require(Self.copy(of: agent.id, on: restarted))
        #expect(kept.movedTo == nil)
        let ended = try #require(restarted.sent().first { $0.id == started.id })
        #expect(ended.state == .failed && ended.failure == FleetDispatchCode.restarted)
        try await FleetDispatchTests.wait("the other Mac to drop the move") {
            b.taken().first { $0.id == started.id }?.state == .cancelled
        }
        #expect(Self.copy(of: agent.id, on: b) == nil)
        try await FleetDispatchTests.wait("the other Mac's worktree and branch to go") {
            try git(["branch", "--list", Self.branch], in: b.folder).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && git(["worktree", "list", "--porcelain"], in: b.folder).components(separatedBy: "worktree ").count == 2
        }
        // One live copy in the fleet: this one.
        let live = [restarted, b].filter { mac in mac.server.state.agents.contains { $0.id == agent.id && $0.movedTo == nil } }
        #expect(live.count == 1 && live.first === restarted)
        // And its pi may start again: nothing fences it.
        #expect(try await restarted.server.respawnAgent(AgentSpawn(agent: kept, cwd: "", settings: AgentLaunchSettings())) != nil)
    }

    @Test(arguments: [false, true]) func lostMoveReceiptKeepsOneOwner(reload: Bool) async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        let sender = try await a.hostID()
        _ = Self.engineOf(a) { $0.holdHandover = true }
        let id = try await Self.move(agent.id, from: a, to: "Mac mini").id
        try await FleetDispatchTests.wait("source tombstone") { Self.copy(of: agent.id, on: a)?.movedTo != nil }
        _ = Self.engineOf(b) { engine in
            engine.writeLedger = { data, url in
                if url.lastPathComponent == FleetDispatch.inboundFile,
                   let entries = try? JSONDecoder().decode([FleetDispatch.Inbound].self, from: data),
                   entries.contains(where: { $0.record.id == id && $0.record.move?.stage == .moved }) { return false }
                return FleetStore.write(data, to: url)
            }
        }
        func commit() async -> Result<FleetDispatchRecord, FleetDispatchRefusal> {
            await withCheckedContinuation { continuation in
                _ = Self.engineOf(b) { engine in
                    engine.control(id, .commit, from: sender) { @Sendable result in continuation.resume(returning: result) }
                }
            }
        }
        let lost = await commit()
        #expect((try? lost.get())?.state != .done)
        #expect(Self.copy(of: agent.id, on: b)?.movedFrom?.moveID == id)
        #expect(Self.engineOf(b) { $0.savedInbound[id]?.record.move?.stage == .starting } == true)
        let duplicate = await commit()
        #expect(try duplicate.get().move?.stage == .starting)
        _ = Self.engineOf(a) { engine in
            // Older peers can reject a retry while their inbound ledger is dirty.
            engine.committed(id, .failure(RemoteHostClientError.rejected(code: FleetDispatchCode.hostNotReady, message: "Write failed")))
            if case .success(let pending) = duplicate { engine.committed(id, .success(pending)) }
        }
        #expect(Self.copy(of: agent.id, on: a)?.movedTo?.moveID == id)
        #expect(Self.moves(a).first?.state == .preparing)
        _ = Self.engineOf(b) { engine in
            if reload { engine.load() }
            engine.writeLedger = FleetStore.write
            engine.host.createThread = { _ in
                Issue.record("Replayed a completed adoption")
                return .failure(FleetStartFailure(message: "Already adopted"))
            }
        }
        let recovered = try await commit().get()
        #expect(recovered.move?.stage == .moved)
        #expect(Self.engineOf(b) { $0.savedInbound[id]?.record == recovered } == true)
        _ = Self.engineOf(a) { $0.committed(id, .success(recovered)) }
        #expect(Self.moves(a).first?.state == .done)
        #expect(Self.copy(of: agent.id, on: a)?.movedTo?.moveID == id)
        #expect(b.server.state.agents.filter { $0.id == agent.id && $0.movedTo == nil }.count == 1)
    }

    @Test func moveRechecksGrant() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        let request = FleetMoveRequest(moveID: UUID(), agentID: agent.id, host: "Mac mini")
        let queue = a.server.queue
        do {
            try await SessionServer.$assignmentContext.withValue(.init(check: {
                dispatchPrecondition(condition: .onQueue(queue))
                throw ProjectFileError("forbidden", "Grant revoked")
            })) { try await a.server.moveThreadToMac(request) }
            Issue.record("Revoked grant allowed a move")
            return
        } catch is ProjectFileError {}
        #expect(Self.moves(a).isEmpty)
    }

    @Test func moveWaitsForStopReceipt() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        let request = FleetMoveRequest(moveID: UUID(), agentID: agent.id, host: "Mac mini")
        let queue = a.server.queue
        let work = UUID()
        _ = Self.engineOf(a) { engine in
            var record = FleetDispatchRecord(id: work, parentHostID: engine.hostID, parentHostName: "A",
                                             state: .cancelled, title: "Stop", task: "Stop", repoKey: "repo", createdAt: 1)
            record.parentAgentID = agent.id
            record.orchestratorWork = 1
            record.cancelPending = true
            engine.outbound[work] = record
        }
        do {
            try await a.server.moveThreadToMac(request)
            Issue.record("Moved before Stop acknowledgement")
            return
        } catch let refusal as FleetMoveRefused {
            #expect(refusal.code == FleetDispatchCode.hasDispatches)
        }
        #expect(Self.moves(a).isEmpty && Self.copy(of: agent.id, on: a)?.movedTo == nil)
        #expect(Self.copy(of: agent.id, on: b) == nil)
        _ = Self.engineOf(a) { $0.outbound[work]?.cancelPending = nil }
        try await SessionServer.$assignmentContext.withValue(.init(check: {
            dispatchPrecondition(condition: .onQueue(queue))
        })) { try await a.server.moveThreadToMac(request) }
        try await Self.finish(request.moveID, from: a)
    }

    @Test func aSourceThatDiesAfterItHandedOverRepeatsTheHandOverAndTheThreadStartsOnTheOtherMacOnce() async throws {
        let (a, b, origin) = try await Self.pair()
        defer { b.stop() }
        let (agent, worktree) = try await Self.thread(on: a)
        try Self.work(in: worktree)
        let expected = try FleetSnapshotTransferTests.tree(of: worktree)
        // This Mac wrote its tombstone and has not told the other yet when it goes down.
        _ = Self.engineOf(a) { $0.holdHandover = true }
        let started = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await FleetDispatchTests.wait("the tombstone to be written") { Self.copy(of: agent.id, on: a)?.movedTo != nil }
        #expect(Self.copy(of: agent.id, on: b) == nil, "the other Mac has nothing to start from yet")
        let (dir, port) = (a.host.dir, a.port)
        a.stop(keepFiles: true)

        let restarted = try await Mac("MacBook Pro", origin: origin, dir: dir, port: port, isolatedPi: true)
        defer { restarted.stop() }
        // The tombstone survived, the move is still going, and repeating the hand over starts the thread there.
        #expect(Self.copy(of: agent.id, on: restarted)?.movedTo?.moveID == started.id)
        try await Self.finish(started.id, from: restarted)
        let moved = try #require(Self.copy(of: agent.id, on: b))
        #expect(moved.movedTo == nil && b.server.state.agents.filter { $0.id == agent.id }.count == 1)
        #expect(try FleetSnapshotTransferTests.tree(of: URL(fileURLWithPath: try #require(moved.worktreePath))) == expected)
        let live = [restarted, b].filter { mac in mac.server.state.agents.contains { $0.id == agent.id && $0.movedTo == nil } }
        #expect(live.count == 1 && live.first === b)
    }

    @Test func aMacThatRestartsWhileItHoldsTheWorktreeStillStartsTheThreadWhenTheSourceHandsOver() async throws {
        let (a, b, origin) = try await Self.pair()
        defer { a.stop() }
        let (agent, worktree) = try await Self.thread(on: a)
        try Self.work(in: worktree)
        let expected = try FleetSnapshotTransferTests.tree(of: worktree)
        _ = Self.engineOf(a) { $0.holdCommit = true }
        let started = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await FleetDispatchTests.wait("the worktree to wait on the Mac mini") { b.taken().first?.move?.stage == .staged }
        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)

        let restarted = try await Mac("Mac mini", origin: origin, dir: dir, port: port, isolatedPi: true)
        defer { restarted.stop() }
        // It kept what it built, and made no thread of it by itself.
        #expect(restarted.taken().first { $0.id == started.id }?.move?.stage == .staged && Self.copy(of: agent.id, on: restarted) == nil)
        _ = Self.engineOf(a) { $0.holdCommit = false }
        try await FleetDispatchTests.waitForReports(a, restarted)
        _ = Self.engineOf(a) { $0.linkChanged() }
        try await Self.finish(started.id, from: a)
        let moved = try #require(Self.copy(of: agent.id, on: restarted))
        #expect(try FleetSnapshotTransferTests.tree(of: URL(fileURLWithPath: try #require(moved.worktreePath))) == expected)
        #expect(Self.copy(of: agent.id, on: a)?.movedTo != nil)
    }

    @Test func aMoveThatLosesItsLinkMidTransferLeavesTheThreadWhereItWasAndTheOtherMacHoldingNothing() async throws {
        let (a, b, origin) = try await Self.pair()
        defer { b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        // The first content waits on the wire, so the move is part way when this Mac goes down.
        let gate = FleetTestGate()
        await gate.close()
        _ = Self.engineOf(a) { engine in engine.wire = { chunk in await gate.pass(); return chunk } }
        let started = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await FleetDispatchTests.wait("the conversation to be on its way") { await gate.waiting > 0 }
        let (dir, port) = (a.host.dir, a.port)
        a.stop(keepFiles: true)
        await gate.open()

        let restarted = try await Mac("MacBook Pro", origin: origin, dir: dir, port: port, isolatedPi: true)
        defer { restarted.stop() }
        #expect(Self.copy(of: agent.id, on: restarted)?.movedTo == nil)
        #expect(restarted.sent().first { $0.id == started.id }?.state == .failed)
        try await FleetDispatchTests.wait("the other Mac to drop the move") { b.taken().first { $0.id == started.id }?.state != .preparing }
        #expect(Self.copy(of: agent.id, on: b) == nil)
        #expect(try git(["branch", "--list", Self.branch], in: b.folder).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test func aMoveOfASentThreadThatLosesItsLinkStillOwesItsSenderTheResult() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let parent = try await a.parent()
        try parent.hello()
        _ = try parent.info(try await parent.dispatch("Fix it.", key: "owed", host: "Mac mini"))
        let thread = try await b.runningThread()
        try FleetSnapshotTransferTests.write("notes\n", to: "NOTES.md", in: URL(fileURLWithPath: try #require(thread.worktreePath)))
        _ = Self.engineOf(b) { engine in engine.wire = { _ in throw RemoteHostClientError.disconnected } }
        let started = try await Self.move(thread.id, from: b, to: "MacBook Pro")
        try await FleetDispatchTests.wait("the move to end") { b.sent().first { $0.id == started.id }?.state == .failed }
        #expect(b.server.queue.sync { b.server.fleet?.dispatch.inbound.values.first?.expectsResult } == true)
        #expect(Self.copy(of: thread.id, on: b)?.movedTo == nil)
    }

    @Test func neitherHostResurrectsTheCopyThatMovedAfterARestart() async throws {
        let (a, b, origin) = try await Self.pair()
        defer { b.stop() }
        let (agent, worktree) = try await Self.thread(on: a)
        let started = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await Self.finish(started.id, from: a)
        let before = Self.launches(of: agent.id, in: worktree.path).count
        let (dir, port) = (a.host.dir, a.port)
        a.stop(keepFiles: true)

        // The Mac it left restarts: the tombstone is in its saved workspace, and nothing starts the thread there.
        let restarted = try await Mac("MacBook Pro", origin: origin, dir: dir, port: port, isolatedPi: true)
        defer { restarted.stop() }
        let saved = try restarted.host.persisted()
        #expect(saved.agents.first { $0.id == agent.id }?.movedTo?.moveID == started.id)
        let tombstone = try #require(Self.copy(of: agent.id, on: restarted))
        await #expect(throws: (any Error).self) {
            _ = try await restarted.server.respawnAgent(AgentSpawn(agent: tombstone, cwd: "", settings: AgentLaunchSettings()))
        }
        restarted.server.queue.sync { restarted.server.onNativeThreadDemand?(agent.id) }
        #expect(Self.launches(of: agent.id, in: worktree.path).count == before, "no pi started for the copy that moved")
        #expect(restarted.server.state.withoutMoved.agents.contains { $0.id == agent.id } == false)

        // The Mac it went to restarts too: its copy is the only live one, and it has no tombstone.
        let (bDir, bPort) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        let again = try await Mac("Mac mini", origin: origin, dir: bDir, port: bPort, isolatedPi: true)
        defer { again.stop() }
        let live = [restarted, again].filter { mac in mac.server.state.agents.contains { $0.id == agent.id && $0.movedTo == nil } }
        #expect(live.count == 1 && live.first === again)
    }

    // MARK: Back again

    @Test func aThreadMovesBackTheSameWayAndTakesItsOldPlaceAgain() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, worktree) = try await Self.thread(on: a, messages: 4)
        let tab = try #require(Self.copy(of: agent.id, on: a)).tabID
        let out = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await Self.finish(out.id, from: a)
        // It had no reasoning level, and takes none from the Mac mini's default. The copy it left is given a stale one.
        #expect(try #require(Self.copy(of: agent.id, on: b)).thinkingLevel == nil)
        var stale = try #require(Self.copy(of: agent.id, on: a))
        stale.thinkingLevel = .high
        stale.engine = .kestrel
        stale.model = "ghost/stale"
        try await a.server.updateAgent(stale)
        // The Mac mini works on it: an edit and a commit there.
        let there = URL(fileURLWithPath: try #require(Self.copy(of: agent.id, on: b)?.worktreePath))
        try FleetSnapshotTransferTests.write("# worked on the Mac mini\n", to: "docs/mini.md", in: there)
        try git(["add", "docs/mini.md"], in: there)
        try git(["commit", "-qm", "mini"], in: there)
        try FleetSnapshotTransferTests.write("scratch\n", to: "NOTES.md", in: there)
        let expected = try FleetSnapshotTransferTests.tree(of: there)

        let back = try await Self.move(agent.id, from: b, to: "MacBook Pro")
        try await Self.finish(back.id, from: b)
        // Alive again on the Mac it first left: the same agent and tab, no tombstone; the other Mac holds the tombstone now.
        let home = try #require(Self.copy(of: agent.id, on: a))
        #expect(home.movedTo == nil && home.tabID == tab && home.movedFrom?.hostName == "Mac mini")
        #expect(home.thinkingLevel == nil, "the level its old copy had is not revived")
        #expect(home.model == nil && home.engine == nil)
        #expect(Self.copy(of: agent.id, on: b)?.movedTo?.hostName == "MacBook Pro")
        // The worktree it comes back in is what it was on the Mac mini, on a branch of the same name (the old worktree still holds the name,
        // which is left as it is, so the branch carries a short suffix).
        let here = URL(fileURLWithPath: try #require(home.worktreePath))
        #expect(here.path != worktree.path)
        #expect(try FleetSnapshotTransferTests.tree(of: here) == expected)
        #expect(try #require(home.worktreeBranch).hasPrefix(Self.branch))
        // The conversation carries both notes, and pi resumes it here.
        let lines = try Self.conversation(agent.id.rawValue, cwd: here.path, on: a)
        #expect(lines.filter { $0.contains("shepherd.move") }.count == 2)
        try await eventuallyOnMain("pi to resume the conversation back here") { !Self.launches(of: agent.id, in: here.path).isEmpty }
    }

    // MARK: A thread that was sent work

    @Test(arguments: [false, true])
    func renamingAMovedDispatchDependsOnWhetherItFinishedBeforeMoving(finishedBeforeMove: Bool) async throws {
        let (a, b, origin) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let c = try await Mac("Mac Studio", origin: origin, isolatedPi: true)
        defer { c.stop() }
        try await c.pair(with: a)
        try await c.pair(with: b)
        try await FleetDispatchTests.waitForReports(a, c)
        try await FleetDispatchTests.waitForReports(b, c)
        let parent = try await a.parent("Ship checkout")
        try parent.hello()
        let info = try parent.info(try await parent.dispatch("Fix the flaky payment test.", key: "move-1", title: "Fix flaky payment test", host: "Mac mini"))
        try await FleetDispatchTests.wait("the Mac mini to run the dispatched thread") { !b.dispatched.isEmpty }
        let thread = try #require(b.dispatched.first)
        try await FleetDispatchTests.wait("the sender to follow it") { a.sent().first?.state == .running && a.sent().first?.remoteAgentID == thread.id }

        if finishedBeforeMove {
            try b.report(thread.id, .working)
            try await FleetDispatchTests.wait("the Mac mini to see it working") { b.taken().first?.activity == "working" }
            try b.report(thread.id, .done)
            _ = try #require(await parent.nextMessage())
            try await FleetDispatchTests.wait("the dispatch to finish before moving") { a.sent().first?.state == .done && b.taken().first?.state == .done }
        }

        // The Mac mini moves it to the Mac Studio.
        let started = try await Self.move(thread.id, from: b, to: "Mac Studio")
        try await Self.finish(started.id, from: b)
        let moved = try #require(Self.copy(of: thread.id, on: c))
        #expect(moved.dispatchedFrom?.agentID == parent.agent.id && moved.dispatchedFrom?.hostName == "MacBook Pro", "it still says who sent it, so it nests under its sender")
        let name = "Payment test follow-up"
        if finishedBeforeMove {
            let reply = try await parent.call { .fleetDispatchRename(id: $0, agentID: parent.agent.id, dispatchID: info.dispatchID, name: name) }
            guard case .error(_, "not_running", let reason) = reply else { throw WireError("expected a moved-thread refusal: \(reply)") }
            #expect(reason.contains("moved to another Mac"))
            #expect(Self.copy(of: thread.id, on: c)?.name == moved.name)
            return
        }

        // The sender follows it there and can rename it there.
        try await FleetDispatchTests.wait("the sender to follow the thread to the Mac Studio") { a.sent().first?.targetHostName == "Mac Studio" }
        try await FleetDispatchTests.wait("Pi to serve on the Mac Studio") {
            await c.server.enqueueValue { @Sendable in c.server.rpcThread(forAgent: thread.id)?.isServable == true }
        }
        let renamed = try parent.info(try await parent.call { .fleetDispatchRename(id: $0, agentID: parent.agent.id, dispatchID: info.dispatchID, name: name) })
        #expect(renamed.title == name && renamed.state == "running")
        #expect(Self.copy(of: thread.id, on: c)?.name == name)
        // It works there and settles: its result goes to the parent that sent it, from the Mac Studio.
        try c.report(thread.id, .working)
        try await FleetDispatchTests.wait("the Mac Studio to see it working") { c.server.queue.sync { c.server.fleet?.dispatch.inbound.values.first { $0.record.remoteAgentID == thread.id && $0.record.kind != .move }?.startedWorking } == true }
        try c.report(thread.id, .done)
        let result = try #require(await parent.nextMessage())
        #expect(result.delivery == .task && result.text.hasPrefix("[from: \(name) on Mac Studio, an agent, not the user."))
        try await FleetDispatchTests.wait("the sender's record to finish") { a.sent().first?.state == .done }
    }

    // MARK: Refusals

    @Test func aMoveIsRefusedWhereItWouldBreakSomethingAndLeavesTheThreadAlone() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        func refusal(_ host: String, _ id: AgentID) async -> String? {
            do { _ = try await Self.move(id, from: a, to: host); return nil }
            catch RemoteHostClientError.rejected(let code, _) { return code }
            catch { return "\(error)" }
        }
        #expect(await refusal("No Such Mac", agent.id) == FleetDispatchCode.noSuchHost)
        #expect(await refusal("MacBook Pro", agent.id) == FleetDispatchCode.moveRefused, "it is already here")
        #expect(await refusal("Mac mini", AgentID()) == FleetDispatchCode.moveRefused, "no such thread")
        // A Mac on an older Shepherd (it doesn't list fleet.move.v1) is never sent a move.
        _ = Self.engineOf(a) { engine in engine.capabilityOverride = { _ in [RemoteProtocol.fleetCapability, RemoteProtocol.fleetDispatchCapability] } }
        #expect(await refusal("Mac mini", agent.id) == FleetDispatchCode.targetOld)
        _ = Self.engineOf(a) { $0.capabilityOverride = nil }
        // Work this thread sent to other Macs would lose its parent.
        let parent = try await a.parent("Ship checkout")
        try parent.hello()
        _ = try parent.info(try await parent.dispatch("Fix it.", key: "away", host: "Mac mini"))
        #expect(await refusal("Mac mini", parent.agent.id) == FleetDispatchCode.hasDispatches)
        // Nothing was stopped, tombstoned or sent.
        #expect(Self.copy(of: agent.id, on: a)?.movedTo == nil && Self.moves(a).isEmpty)
    }

    /// A thread on a harness with its own files never leaves its Mac, and the move says so before it stops anything.
    @Test(arguments: [(AgentEngine.muse, "Muse Code"), (.claude, "Claude Code"), (.codex, "Codex"), (.antigravity, "Antigravity")])
    func aThreadBoundToItsMacIsRefusedBeforeItIsStopped(engine: AgentEngine, name: String) throws {
        let spaceID = SpaceID()
        let pane = LeafPane(cwd: "/tmp/acme-web")
        var agent = Agent(id: AgentID(), name: "Bound thread", spaceID: spaceID, tabID: TabID(), paneID: pane.id, status: .working)
        agent.engine = engine
        #expect(FleetDispatch.moveProblem(for: agent, in: ShepherdState(), unattended: [])
                == "Switch this \(name) thread to Pi before moving it to another Mac.")
    }

    @Test(arguments: ["image", "imageRef", "legacy", "priorMove", "tool", "thinking", "opaqueThinking"])
    func movedRuntimeHistorySurvivesTheDividerAndReopen(_ shape: String) async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let named = shape == "legacy" ? "stub/model-b" : nil
        let (agent, folder) = try await Self.thread(on: a, messages: 0, model: named)
        var saved = agent
        saved.thinkingLevel = .high
        try await a.server.updateAgent(saved)
        let source = try #require(PiSessionFile.file(sessionID: agent.id.rawValue, cwd: folder.path, sessionsRoot: a.server.pi.sessionsRoot))
        let history: String
        switch shape {
        case "image":
            history = #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="}]}}"#
        case "imageRef":
            history = #"{"type":"message","id":"m","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/png","sha256":"2c26b46b68ffc68ff99b453c1d30413413422d706483bfa0f98a5e886266e7ae","byteCount":68,"width":1,"height":1}]}}"#
        case "legacy":
            history = #"{"type":"message","id":"m","message":{"role":"user","content":"the original request"}}"# + "\n"
                + #"{"type":"thinking_level_change","id":"level","thinkingLevel":"high"}"#
        case "priorMove":
            history = #"{"type":"message","id":"m","message":{"role":"user","content":"the original request"}}"# + "\n"
                + #"{"type":"thinking_level_change","id":"level","thinkingLevel":"high"}"# + "\n"
                + #"{"type":"custom_message","id":"mv1","parentId":"level","customType":"shepherd.move","content":[{"type":"text","text":"Moved earlier"}],"display":true}"#
        case "tool":
            history = #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"toolCall","id":"a","name":"read","arguments":{}}]}}"#
        case "opaqueThinking":
            history = #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[],\"encrypted_content\":\"gAAAAB\"}"}]}}"#
        default:
            history = #"{"type":"message","id":"m","parentId":null,"message":{"role":"assistant","content":[{"type":"thinking","thinking":"consider alternatives"}]}}"#
        }
        try (Data(contentsOf: source) + Data((history + "\n").utf8)).write(to: source)
        let out = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await Self.finish(out.id, from: a)
        let moved = try #require(Self.copy(of: agent.id, on: b))
        #expect(moved.model == named && moved.thinkingLevel == .high)
        let cwd = try #require(moved.worktreePath)
        let file = try #require(PiSessionFile.file(sessionID: moved.effectivePiSessionID, cwd: cwd, sessionsRoot: b.server.pi.sessionsRoot))
        let path = PiSessionPreview.walk(try Data(contentsOf: file).split(separator: 10)).path
        #expect(path.first?.id == "m" && path.last?.customType == "shepherd.move")
        if shape == "legacy" || shape == "priorMove" {
            #expect(path.map(\.id).prefix(2) == ["m", "level"])
            #expect(PiSessionFile.transcript(file: file, sessionID: moved.effectivePiSessionID, origins: nil) == "user: the original request")
        }
        for launch in try await Self.moveLaunchesAndReopen(moved, on: b) {
            #expect(!launch.argv.contains("--model") && !launch.argv.contains("--thinking"))
        }
    }

    private static func moveLaunchesAndReopen(_ moved: Agent, on b: Mac) async throws -> [StubPi.Launch] {
        let cwd = try #require(moved.worktreePath)
        try await FleetDispatchTests.wait("the moved thread to serve") {
            await b.server.enqueueValue { @Sendable in b.server.rpcThread(forAgent: moved.id)?.isServable == true }
        }
        await b.server.stopPiForMove(moved.id)
        #expect(try await b.server.respawnAgent(AgentSpawn(agent: moved, cwd: cwd, settings: AgentLaunchSettings())) != nil)
        try await eventuallyOnMain("the moved thread to reopen") { Self.launches(of: moved.id, in: cwd).count == 2 }
        let launches = Self.launches(of: moved.id, in: cwd)
        #expect(launches.count == 2)
        for launch in launches { #expect(launch.argv.contains(moved.effectivePiSessionID)) }
        return launches
    }

    nonisolated private static let nonHistory: [String] = [
        "missing", "", "  ", "{bad", #"{"type":"future","id":"x"}"#,
        #"{"type":"message","id":"x","message":{"role":"user","content":"  "}}"#,
        #"{"type":"message","id":"x","message":{"role":"user","content":[{"type":"image","mimeType":"image/png"}]}}"#,
        #"{"type":"message","id":"x","message":{"role":"user","content":[{"type":"image","data":"YQ=="}]}}"#,
        #"{"type":"message","id":"x","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"invalid!"}]}}"#,
        #"{"type":"message","id":"x","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"YQ=="}]}}"#,
        #"{"type":"message","id":"x","message":{"role":"user","content":[{"type":"image","mimeType":"image/jpeg","data":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="}]}}"#,
        #"{"type":"message","id":"x","message":{"role":"assistant","content":[{"type":"thinking","thinking":"  "}]}}"#,
        #"{"type":"message","id":"x","message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"reasoning_content"}]}}"#,
        #"{"type":"message","id":"x","message":{"role":"assistant","content":[{"type":"thinking","thinking":"","thinkingSignature":"{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[]}"}]}}"#,
        #"{"type":"message","id":"x","message":{"role":"assistant","content":[{"type":"thinking","thinking":"[Reasoning redacted]","redacted":true}]}}"#,
        #"{"type":"message","id":"x","message":{"role":"assistant","content":[{"type":"toolCall","id":"a","name":"read"}]}}"#,
        #"{"type":"message","id":"x","message":{"role":"assistant","content":[{"type":"unknown","text":"not text"}]}}"#,
        #"{"type":"custom_message","id":"x","customType":"shepherd.move","content":"moved"}"#,
        #"{"type":"model_change","id":"root","parentId":null}"# + "\n"
            + #"{"type":"message","id":"hidden","parentId":"root","message":{"role":"user","content":"not on this branch"}}"# + "\n"
            + #"{"type":"thinking_level_change","id":"leaf","parentId":"root","thinkingLevel":"high"}"#,
        #"{"type":"message","id":"hidden","parentId":null,"message":{"role":"user","content":"another root"}}"# + "\n"
            + #"{"type":"thinking_level_change","id":"leaf","parentId":null,"thinkingLevel":"high"}"#,
        #"{"type":"message","id":"hidden","parentId":null,"message":{"role":"user","content":"another root"}}"# + "\n"
            + #"{"type":"thinking_level_change","id":"leaf","parentId":null,"thinkingLevel":"high"}"# + "\n"
            + #"{"type":"custom_message","id":"mv1","parentId":null,"customType":"shepherd.move","content":[{"type":"text","text":"Moved"}],"display":true}"#
    ]

    @Test(arguments: nonHistory)
    func aDividerCannotTurnAnEmptySessionIntoAResume(_ body: String) async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, folder) = try await Self.thread(on: a, messages: 0)
        let file = try #require(PiSessionFile.file(sessionID: agent.id.rawValue, cwd: folder.path, sessionsRoot: a.server.pi.sessionsRoot))
        if body == "missing" {
            try FileManager.default.removeItem(at: file)
        } else if !body.isEmpty {
            let header = try Data(contentsOf: file)
            try (header + Data((body + "\n").utf8)).write(to: file)
        }
        let out = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await Self.finish(out.id, from: a)
        let moved = try #require(Self.copy(of: agent.id, on: b))
        #expect(moved.model == "stub/model-a" && moved.engine == nil)
        for launch in try await Self.moveLaunchesAndReopen(moved, on: b) {
            #expect(launch.argv.contains("--model") && launch.argv.contains("stub/model-a"))
        }
    }

    @Test func aReturningThreadMustPassAdmissionBeforeItsTombstoneIsRevived() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        let out = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await Self.finish(out.id, from: a)
        var away = try #require(Self.copy(of: agent.id, on: b))
        away.model = "ghost/gone"
        try await b.server.updateAgent(away)
        await a.server.enqueueValue { @Sendable in a.server.fleet?.dispatch.host.admit = { _, _ in nil } }
        let back = try await Self.move(agent.id, from: b, to: "MacBook Pro")
        try await FleetDispatchTests.wait("return refused") { Self.moves(b).contains { $0.id == back.id && $0.failure == FleetDispatchCode.modelMissing } }
        #expect(Self.copy(of: agent.id, on: a)?.movedTo != nil)
        #expect(try #require(Self.copy(of: agent.id, on: b)).movedTo == nil)
    }

    /// A revived thread whose pi exits before it serves is kept like any thread whose pi died: the move is done, the
    /// thread is live with its stop problem recorded and its failure marked (the mark lands after the stop), and the
    /// Mac that sent it holds only its tombstone. Exactly one live copy; a silent stop refuses nothing.
    @Test func aRevivedThreadWhosePiExitsIsKeptWithItsStopProblem() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        let out = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await Self.finish(out.id, from: a)
        // Control: a clean return lands, the tombstone revived.
        let home = try await Self.move(agent.id, from: b, to: "MacBook Pro")
        try await Self.finish(home.id, from: b)
        #expect(Self.copy(of: agent.id, on: a)?.movedTo == nil, "control: the clean return landed")
        let away = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await Self.finish(away.id, from: a)
        let held = try #require(Self.copy(of: agent.id, on: b))
        // Poison: the worktree carries a startup config that makes the revived pi exit at once.
        let heldWorktree = try #require(held.worktreePath)
        try Data(#"{"exit":1,"stderr":"Error: poisoned startup"}"#.utf8)
            .write(to: URL(fileURLWithPath: heldWorktree).appendingPathComponent("stub-pi-startup.json"))
        let back = try await Self.move(agent.id, from: b, to: "MacBook Pro")
        try await Self.finish(back.id, from: b)
        let ended = try #require(Self.moves(b).first { $0.id == back.id })
        #expect(ended.state == .done, "the move went; a silent stop refuses nothing")
        try await FleetDispatchTests.wait("the revived pi's failure marked") {
            Self.copy(of: agent.id, on: a)?.lastFailure != nil
        }
        let kept = try #require(Self.copy(of: agent.id, on: a))
        let servable = await a.server.enqueueValue { @Sendable in a.server.rpcThread(forAgent: agent.id)?.isServable }
        let stopProblem = await a.server.enqueueValue { @Sendable in a.server.fleet?.dispatch.host.threadFacts(agent.id)?.stopProblem != nil }
        #expect(kept.movedTo == nil && servable != true && stopProblem, "live here, its pi dead, its stop recorded")
        #expect(Self.copy(of: agent.id, on: b)?.movedTo != nil, "the sender holds only its tombstone")
    }

    @Test func fleetCannotConsumeFastApprovalFromAnotherHost() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let id = AgentID()
        var request = RemoteCreateAgentRequest(spaceID: a.space.id, cwd: a.folder.path, model: "pi:stub/model-a",
                                               thinking: .off, initialPrompt: nil)
        request.serviceTier = .fast
        request.agentID = id
        let from = MovedFrom(hostID: try await b.hostID(), hostName: "Mac mini", at: 1, moveID: UUID(),
                             branch: Self.branch, uncommittedFiles: 0)
        let moved = RemoteCreateAgentRequest.Moved(transcript: nil, from: from, nameIsFinal: true)
        request.moved = moved
        request.worktreePath = a.folder.appendingPathComponent("never-created").path
        request.worktreeBranch = Self.branch
        guard case .failure(let failure) = await a.server.startFleetThread(request) else {
            Issue.record("Fleet accepted remote Fast approval")
            return
        }
        #expect(failure.message.contains("Fast"))
        let hosting = try #require(a.server.fleetThreadHosting)
        do {
            _ = try await a.server.adoptMovedThread(request, moved, hosting: hosting)
            Issue.record("Adoption accepted remote Fast approval")
        } catch let error as RemoteCreateAgentError {
            #expect(error.message.contains("authorization"))
        }
        var config = NewAgentConfig(spaceID: a.space.id, workingDirectory: a.folder.path, model: request.model,
                                    thinking: .off, initialPrompt: nil, serviceTier: .fast)
        config.movedFrom = from
        do {
            _ = try await a.server.launchAdmission(config, id: id)
            Issue.record("Launch admission accepted remote Fast approval")
        } catch let error as AgentStartFailure {
            #expect(error.message.contains("Fast"))
        }
        #expect(Self.copy(of: id, on: a) == nil)
    }

    @Test func lateRefusalRestoresTheTombstoneEvenWithAStaleFailure() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        let out = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await Self.finish(out.id, from: a)
        var tombstone = try #require(Self.copy(of: agent.id, on: a))
        tombstone.lastFailure = "old failure"
        try await a.server.updateAgent(tombstone)
        let attempted = Locked(false)
        a.server.fleetThreadHosting?.mcp = { _, current, _, _, _ in
            guard current.id == agent.id else { return nil }
            attempted.withValue { $0 = true }
            throw RemoteCreateAgentError("late refusal")
        }
        let home = try await Self.move(agent.id, from: b, to: "MacBook Pro")
        try await FleetDispatchTests.wait("the late refusal to reach the sender") {
            Self.moves(b).contains { $0.id == home.id && $0.state == .failed }
        }
        #expect(attempted.current)
        let rolled = try #require(Self.copy(of: agent.id, on: a))
        #expect(rolled.movedTo != nil && rolled.movedFrom == nil)
        #expect(rolled.status == tombstone.status && rolled.lastFailure == tombstone.lastFailure)
        #expect(rolled.model == tombstone.model && rolled.worktreePath == tombstone.worktreePath)
        let rolledCwd = a.server.state.tabs.first { $0.id == rolled.tabID }?.layout.leaf(withID: rolled.paneID ?? PaneID())?.cwd
        #expect(rolledCwd == tombstone.worktreePath)
        let owner = try #require(Self.copy(of: agent.id, on: b))
        #expect(owner.movedTo == nil)
        let stillAlive = await a.server.enqueueValue { @Sendable in a.server.rpcThread(forAgent: agent.id)?.session.isAlive == true }
        #expect(!stillAlive)
    }

    // MARK: A model the other Mac can't start

    /// What the moved thread and both Macs hold once a move ended without the thread going: the thread whole where it was, with no
    /// tombstone, and nothing of it on the other Mac.
    static func expectStayed(_ agent: Agent, worktree: URL, a: Mac, b: Mac) async throws {
        #expect(copy(of: agent.id, on: a)?.movedTo == nil, "this Mac's copy is the thread")
        #expect(copy(of: agent.id, on: a)?.model == agent.model, "on the model it had")
        #expect(copy(of: agent.id, on: b) == nil, "the other Mac started nothing, on any model")
        #expect(try conversation(agent.id.rawValue, cwd: worktree.path, on: a).count == 5)
        #expect(FileManager.default.fileExists(atPath: worktree.appendingPathComponent("NOTES.md").path), "its uncommitted work is where it was")
        try await FleetDispatchTests.wait("the other Mac to drop what it built") {
            try git(["branch", "--list", branch], in: b.folder).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// The other Mac says nothing of its models (as an older build), so this Mac can't know. That Mac checks before it builds anything
    /// for the move: it refuses the create while the thread is still its sender's, which never writes a tombstone, and keeps nothing.
    @Test func aMacThatCannotStartTheThreadsModelRefusesBeforeTheHandOverAndTheThreadStays() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, worktree) = try await Self.thread(on: a, model: "ghost/model-x")
        try Self.work(in: worktree)
        try await Self.move(agent.id, from: a, to: "Mac mini")
        try await FleetDispatchTests.wait("the move to be refused") { Self.moves(a).first?.state == .failed }
        let ended = try #require(Self.moves(a).first)
        #expect(ended.failure == FleetDispatchCode.modelMissing)
        #expect(ended.move?.committed != true && ended.move?.stage != .moved)
        #expect(b.taken().isEmpty, "nothing was staged for a hand over")
        try await Self.expectStayed(agent, worktree: worktree, a: a, b: b)
    }

    /// The other Mac's check passed and the model went away before the hand over (a sign-out in between). This Mac has written its
    /// tombstone by then: the other Mac answers the hand over with the refusal and no thread, and this Mac's copy is the thread again.
    @Test func aMacThatLosesTheModelAfterTheHandOverBeganRefusesItAndTheThreadIsLiveAgainWhereItWas() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        await b.server.enqueueValue { @Sendable in b.server.fleet?.dispatch.host.admit = { _, _ in nil } }
        let (agent, worktree) = try await Self.thread(on: a, model: "ghost/model-x")
        try Self.work(in: worktree)
        try await Self.move(agent.id, from: a, to: "Mac mini")
        try await FleetDispatchTests.wait("the move to be refused") { Self.moves(a).first?.state == .failed }
        let ended = try #require(Self.moves(a).first)
        #expect(ended.failure == FleetDispatchCode.modelMissing && ended.failureDetail == "ghost/model-x")
        #expect(b.taken().first?.state == .failed && b.taken().first?.remoteAgentID == nil)
        // Lose the reply and ask again, including after reloading the terminal .starting record.
        let sender = try await a.hostID()
        _ = Self.engineOf(b) { engine in
            for reload in [false, true] {
                if reload { engine.load() }
                var refusal: FleetDispatchRefusal?
                engine.commitInbound(ended.id, from: sender) { if case .failure(let error) = $0 { refusal = error } }
                #expect(refusal?.code == ended.failure && refusal?.message == ended.failureDetail)
                #expect(engine.commitWaiters[ended.id] == nil)
            }
        }
        try await Self.expectStayed(agent, worktree: worktree, a: a, b: b)
    }

    /// A moved pi thread keeps pi: the other Mac is asked for its model on pi, by name, and starts it on nothing else.
    @Test func aMovedThreadStartsOnItsOwnHarnessAndModelOnTheOtherMac() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let asked = Locked<[String]>([])
        await b.server.enqueueValue { @Sendable in
            guard let dispatch = b.server.fleet?.dispatch else { return }
            let admit = dispatch.host.admit
            dispatch.host.admit = { model, thinking in
                asked.withValue { $0.append(model) }
                return await admit(model, thinking)
            }
        }
        let (agent, _) = try await Self.thread(on: a, model: "stub/model-b")
        try await Self.move(agent.id, from: a, to: "Mac mini")
        try await Self.finish(from: a)
        #expect(asked.current == ["pi:stub/model-b", "pi:stub/model-b"], "at receive, and again when the move is built")
        let moved = try #require(Self.copy(of: agent.id, on: b))
        #expect(moved.engine == nil && moved.model == "stub/model-b")
    }

    @Test func aMoveIdIsOneMoveWhicheverWayItIsRepeated() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        let id = UUID()
        let first = try await Self.move(agent.id, from: a, to: "Mac mini", id: id)
        let again = try await Self.move(agent.id, from: a, to: "Mac mini", id: id)
        #expect(first.id == again.id)
        try await Self.finish(id, from: a)
        let settled = try await Self.move(agent.id, from: a, to: "Mac mini", id: id)
        #expect(settled.id == id && settled.state == .done)
        #expect(Self.moves(a).count == 1 && b.taken().count == 1)
        #expect(b.server.state.agents.filter { $0.id == agent.id }.count == 1)
    }

    // MARK: Cancelled

    @Test func aCancelThatCouldNotGoAtOnceIsSentAgainUntilTheOtherMacDropsTheMove() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        let gate = FleetTestGate()
        await gate.close()
        _ = Self.engineOf(a) { engine in engine.wire = { chunk in await gate.pass(); return chunk } }
        let started = try await Self.move(agent.id, from: a, to: "Mac mini")
        try await FleetDispatchTests.wait("the conversation to be on its way") { await gate.waiting > 0 }
        // The create still holds the move, as far as the cancel can tell.
        _ = Self.engineOf(a) { engine in
            engine.sending.insert(started.id)
            engine.cancelMove(started.id)
        }
        #expect(b.taken().first?.state == .preparing)
        _ = Self.engineOf(a) { engine in
            engine.sending.remove(started.id)
            engine.evaluate()
        }
        try await FleetDispatchTests.wait("the other Mac to drop the move") {
            b.taken().first?.state == .cancelled && Self.engineOf(a) { $0.record(started.id)?.move?.cancelPending == false } == true
        }
        #expect(try git(["branch", "--list", Self.branch], in: b.folder).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        await gate.open()
    }

    @Test func aMoveThatOwesTheOtherMacNothingIsSettledAtOnce() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop() }
        let (agent, _) = try await Self.thread(on: a)
        try a.report(agent.id, .working)
        try await FleetDispatchTests.wait("the thread to be working") { Self.copy(of: agent.id, on: a)?.status == .working }
        let started = try await Self.move(agent.id, from: a, to: "Mac mini", when: .whenDone)
        b.stop()
        _ = Self.engineOf(a) { $0.cancelMove(started.id) }
        #expect(Self.engineOf(a) { $0.record(started.id)?.move?.cancelPending } == false, "it only waited for the turn")

        // One that failed towards a Mac that has since left the fleet has nobody to tell.
        let owed = Self.engineOf(a) { engine -> Bool? in
            let id = UUID()
            engine.outbound[id] = FleetDispatchRecord(
                id: id, kind: .move, parentHostID: engine.hostID, parentHostName: "MacBook Pro", targetHostID: UUID(), state: .failed,
                title: "Fix it", task: "", repoKey: "",
                move: FleetMoveInfo(agentID: AgentID(), stage: .worktree, sessionID: "s", cancelPending: true), createdAt: engine.now)
            engine.sendMoveCancel(id)
            return engine.outbound[id]?.move?.cancelPending
        }
        #expect(owed == .some(.some(false)))
    }

    // MARK: From a move-view client

    // Synthetic: no shipping client lists the move-view capability (W454: iOS has no move card). The fixture stands in
    // for one that does; the older build stands in for one that doesn't.
    @Test func aSyntheticMoveViewClientMovesAThreadAndReadsItsProgressOnlyIfItListsTheCapability() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let (agent, _) = try await Self.thread(on: a)
        let phone = FleetDevicesIntegrationTests.Device("Move Client"), old = FleetDevicesIntegrationTests.Device("Old Client")
        defer { phone.stop(); old.stop() }
        for device in [phone, old] {
            let code = try #require(try await a.local.fleetAction(.startDeviceCode).deviceCode).code
            _ = try await RemoteHostClient.fleetPairDevice(host: "127.0.0.1", port: a.port, code: code, device: device.intro)
        }
        // The default hello list doesn't claim move views (the capability's doc): the synthetic client lists it, the older build doesn't.
        _ = try await phone.client.connect(host: "127.0.0.1", port: a.port, token: phone.token, clientName: phone.intro.name,
                                           capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.fleetMoveViewCapability])
        _ = try await old.client.connect(host: "127.0.0.1", port: a.port, token: old.token, clientName: old.intro.name,
                                         capabilities: RemoteProtocol.clientCapabilities.filter { $0 != RemoteProtocol.fleetMoveViewCapability })
        #expect(phone.client.capabilities.contains(RemoteProtocol.fleetMoveViewCapability))

        // The client asks the thread's host to move it, by the Mac's fleet id.
        let miniID = try #require(try await b.local.fleetRead().snapshot.hostID)
        let id = UUID()
        try await phone.client.agentAction(agentID: agent.id, action: .moveToMac(FleetMoveRequest(moveID: id, agentID: agent.id, host: miniID.uuidString)))
        try await Self.finish(id, from: a)
        #expect(Self.copy(of: agent.id, on: b) != nil && Self.copy(of: agent.id, on: a)?.movedTo != nil)
        // The tombstone is the host's own: no client is shown the thread there.
        let later = RemoteHostClient()
        defer { later.disconnect() }
        let state = try await later.connect(host: "127.0.0.1", port: a.port, token: phone.token, clientName: phone.intro.name, capabilities: RemoteProtocol.clientCapabilities)
        #expect(state.agents.contains { $0.id == agent.id } == false)

        // It reads the move's record, and nothing else a Mac sent; a client of an older build is sent no dispatches at all.
        let view = try await phone.client.fleetRead().snapshot
        #expect(view.dispatches.map(\.id) == [id] && view.dispatches.allSatisfy { $0.kind == .move })
        #expect(view.peers.first { $0.hostID == miniID }?.takesThreads == true)
        #expect(try await old.client.fleetRead().snapshot.dispatches.isEmpty)

        // A refusal is the host's own sentence.
        do {
            try await phone.client.agentAction(agentID: agent.id, action: .moveToMac(FleetMoveRequest(agentID: agent.id, host: "Mac mini")))
            Issue.record("the thread had moved already")
        } catch RemoteHostClientError.rejected(_, let message) {
            #expect(!message.isEmpty)
        }
    }

    static func engineOf<T>(_ mac: Mac, _ body: (FleetDispatch) -> T) -> T? { FleetSnapshotTransferTests.engine(mac, body) }
}
