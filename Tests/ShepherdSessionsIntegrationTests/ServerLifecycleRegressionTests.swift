import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// What a server must let go of when its run ends or an agent goes: each test names the fix it guards.
@Suite("Server lifecycle regressions", .integrationTimeLimit)
struct ServerLifecycleRegressionTests {
    /// #1054: `stopOnQueue` kept `drainingForUpdate`, so a server stopped and started again in the same process answered
    /// every status connection "draining" and parked its agents for an update nobody was installing.
    @Test func aServerRestartedInTheSameProcessIsNotStillDraining() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Fixture.space("acme-web")
        let state = Fixture.workspace([Fixture.agent(in: space, name: "Fix the checkout", status: .working)], space: space)
        try await h.seed(state)
        let agentID = state.agents[0].id
        let drain = await HostDrain(server: h.server, poll: .seconds(60)) {}
        await drain.begin("bundle version 1 is now 2")
        let before = try ExtensionClient(path: h.socketPath)
        try before.send(.setAgentStatus(agentID: agentID, status: .working))
        #expect(try before.readReply() == .drainingForUpdate, "the first run drains")
        before.closeConnection()

        h.server.stop()
        try h.server.start()
        let after = try ExtensionClient(path: h.socketPath)
        defer { after.closeConnection() }
        try after.send(.setAgentStatus(agentID: agentID, status: .working))
        try after.send(.parkForUpdate(id: 1, agentID: agentID, piSessionID: "s1"))
        #expect(try after.readReply() == .ok(id: 1), "the next run neither says it drains nor holds the park")
    }

    /// f27b4e148: where each delivered message came from is written off the server queue, and stopping the server did not
    /// wait for it, so a relaunch soon after could read the session's origins before the last write landed. The store's
    /// queue is held so the write is still pending as the server stops; it is let go only once stop waits on the store.
    @Test func anOriginWrittenJustBeforeStopIsOnDiskWhenStopReturns() async throws {
        let h = try ScratchServer.fresh()
        defer { try? FileManager.default.removeItem(at: h.dir) }
        let store = h.server.originStore
        let gate = DispatchSemaphore(value: 0)
        store.io.async { gate.wait() }
        store.beforeFlush = { gate.signal() }
        store.update(sessionID: "acme-session", change: .origin(id: "u1", edit: { $0.steered = true }), generation: 0) { _ in }

        h.stop(keepFiles: true)
        // What a relaunch reads, from disk, before anything else lets the held write go.
        let relaunched = ThreadOriginStore(directory: store.directory).loadSession(sessionID: "acme-session").entries
        gate.signal()
        #expect(relaunched.map(\.id) == ["u1"] && relaunched.first?.record.steered == true,
                "the origin written before stop is there for the next run")
    }

    /// d2359ed3f: the quit path waited on each child with a blocking `waitpid`, so a child no signal moves (a kill that fails
    /// with EPERM, uninterruptible sleep) froze the app on quit. The child here is real; the server's signals to it are
    /// dropped, so it outlives SIGKILL, and stopping the server must still return, leaving the child to the OS.
    @Test func quitDoesNotWaitForAChildThatOutlivesSIGKILL() async throws {
        let h = try ScratchServer.fresh()
        let child = Locked<pid_t>(0)
        h.server.dropsSignal = { pid, _ in
            child.withValue { $0 = pid }
            return true
        }
        _ = try await h.server.createSession(params: CreateSessionParams(cwd: h.dir.path, command: ["/bin/sleep", "600"], runtime: .rpc))
        let stopped = Locked(false)
        Thread.detachNewThread {
            h.stop()
            stopped.withValue { $0 = true }
        }
        // Kill it ourselves at the end, which also frees a stop stuck waiting on it.
        defer {
            let pid = child.current
            if pid > 0, kill(pid, SIGKILL) == 0 { _ = waitpid(pid, nil, 0) }
        }
        try await eventually("stop to return with the child still running") { stopped.current }
        #expect(child.current > 0 && kill(child.current, 0) == 0, "the child was signalled, ignored it, and is still alive")
    }

    /// 6496847a4: deleting an agent kept its Changes turn records and capture queue in memory until the next launch.
    @Test func aDeletedAgentsTurnRecordsAndCaptureQueueAreForgotten() async throws {
        let t = try await ChangesTurnTests.agentTurn()
        defer { t.host.stop() }
        #expect(!t.turns().isEmpty && t.changes.captureQueueCount > 0)
        try await t.host.server.deleteAgent(t.agent)
        try await eventually("the deleted agent's turns to go") { t.turns().isEmpty && t.changes.turnStore.all(t.agent).isEmpty }
        try await eventually("its capture queue to go") { t.changes.captureQueueCount == 0 }
    }
}
