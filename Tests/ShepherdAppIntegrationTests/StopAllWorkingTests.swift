import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions
import Testing
@testable import ShepherdApp

/// Stop all working threads against a real host and three running stub pis: the thread whose turn runs stops through
/// its own Stop, an idle one is never asked, one the workspace still lists as working but that has finished is not
/// counted, and the result says so.
@Suite("Stop all working threads in the app", .mainActorExclusive)
@MainActor
struct StopAllWorkingAppTests {
    @Test func stopsTheWorkingThreadAndLeavesTheIdleOneAlone() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let busyLog = app.dir.appendingPathComponent("busy.log"), idleLog = app.dir.appendingPathComponent("idle.log")
        let busy = try await app.liveAgent("busy", in: space, order: 0, log: busyLog)
        let idle = try await app.liveAgent("idle", in: space, order: 1, log: idleLog)
        var finished = try await app.liveAgent("finished", in: space, order: 2)
        // The workspace lists both as working; only the first has a turn running.
        var working = busy
        working.agent.status = .working
        finished.agent.status = .working
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [working, idle, finished]))
        let snapshot = try await app.readyThread(busy.agent.id)
        _ = try await app.readyThread(idle.agent.id)
        _ = try await app.readyThread(finished.agent.id)

        // "slow" holds the turn open until `continue-1` appears, so the thread is working when Stop all runs.
        _ = try await app.server.nativeThread(agentID: busy.agent.id, request: .send(
            expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID(), text: "slow", delivery: .followUp))
        let server = app.server, busyID = busy.agent.id
        try await eventuallyAsync("the busy thread's turn to run") {
            if case .snapshot(let value)? = try? await server.nativeThread(agentID: busyID, request: .snapshot()) { return value.running }
            return false
        }
        #expect(vm.workingThreads.map(\.agent) == [busy.agent.id, finished.agent.id])
        let menu = MenuState()
        menu.apply(MenuState.Snapshot(vm))
        #expect(menu.stopAllTitle == "Stop All Working Threads (2)…" && menu.canStopAll, "the Agent menu's item counts them")

        vm.requestStopAll()
        let asked = try #require(vm.stopAllConfirm)
        #expect(asked.threads.map(\.agent) == [busy.agent.id, finished.agent.id], "the idle thread is not named")
        #expect(asked.withProjects.map(\.agent) == asked.threads.map(\.agent), "no Project threads are working")
        #expect(asked.refusedHosts.isEmpty, "this Mac can always be asked")
        vm.confirmStopAll(asked.threads)

        try await eventuallyOnMain("the result") { vm.actionError != nil }
        #expect(vm.actionError?.title == "Stopped 1 thread")
        #expect(vm.actionError?.message == "1 thread had already finished.")
        let aborts = { (log: URL) in ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0.contains("\"type\":\"abort\"") || $0.contains("\"type\": \"abort\"") }.count }
        #expect(aborts(busyLog) >= 1, "the working thread's pi was told to abort")
        #expect(aborts(idleLog) == 0, "the idle thread's pi was never asked")
    }

    /// Holds a stub pi turn open ("slow" until `continue-1` appears), so the thread is running.
    private func runningTurn(on harness: AppHarness, busy: AgentFixture) async throws {
        let snapshot = try await harness.readyThread(busy.agent.id)
        let server = harness.server, busyID = busy.agent.id
        _ = try await server.nativeThread(agentID: busyID, request: .send(
            expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID(), text: "slow", delivery: .followUp))
        try await eventuallyAsync("the busy thread's turn to run") {
            if case .snapshot(let value)? = try? await server.nativeThread(agentID: busyID, request: .snapshot()) { return value.running }
            return false
        }
    }

    private func abortCount(_ log: URL) -> Int {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n")
            .filter { $0.contains("\"type\":\"abort\"") || $0.contains("\"type\": \"abort\"") }.count
    }

    /// Stop all from this Mac stops a working thread on a connected host too, through that
    /// host (the remote pi is told to abort), and names both hosts' threads in the ask.
    @Test func stopsWorkingThreadsOnThisMacAndAConnectedHost() async throws {
        let local = try AppHarness(), remote = try RemoteHostHarness()
        defer { local.stop(); remote.stop() }
        let localSpace = Fixture.space(path: local.dir.path)
        let remoteSpace = Fixture.space(path: remote.host.dir.path)
        let localLog = local.dir.appendingPathComponent("local.log")
        let remoteLog = remote.host.dir.appendingPathComponent("remote.log")
        let localBusy = try await local.liveAgent("local busy", in: localSpace, order: 0, log: localLog)
        let remoteBusy = try await remote.host.liveAgent("remote busy", in: remoteSpace, order: 0, log: remoteLog)
        var localWorking = localBusy
        localWorking.agent.status = .working
        var remoteWorking = remoteBusy
        remoteWorking.agent.status = .working
        let vm = try await local.start(with: Fixture.state(spaces: [localSpace], agents: [localWorking]))
        _ = try await remote.host.start(with: Fixture.state(spaces: [remoteSpace], agents: [remoteWorking]))
        let connection = try await remote.connect(local.remoteHosts)
        try await runningTurn(on: local, busy: localBusy)
        try await runningTurn(on: remote.host, busy: remoteBusy)
        try await eventuallyOnMain("both hosts' working threads in the fleet set") {
            vm.workingThreads.contains { $0.host == connection.id && $0.agent == remoteBusy.agent.id }
        }

        vm.requestStopAll()
        let asked = try #require(vm.stopAllConfirm)
        #expect(Set(asked.threads.map(\.agent)) == [localBusy.agent.id, remoteBusy.agent.id])
        #expect(asked.threads.contains { $0.host == connection.id }, "the remote host's thread is named")
        #expect(asked.refusedHosts.isEmpty)
        vm.confirmStopAll(asked.threads)

        try await eventuallyOnMain("the result") { vm.actionError != nil }
        #expect(vm.actionError?.title == "Stopped 2 threads")
        #expect(abortCount(localLog) >= 1, "this Mac's pi was told to abort")
        #expect(abortCount(remoteLog) >= 1, "the remote pi was told to abort through its host")
    }

    /// A host too old for native threads is refused by name in the ask, and nothing is sent to
    /// it: no snapshot, no abort — its turn runs on untouched.
    @Test func anOldHostIsRefusedByNameAndNeverAsked() async throws {
        let local = try AppHarness(), remote = try RemoteHostHarness()
        defer { local.stop(); remote.stop() }
        let remoteSpace = Fixture.space(path: remote.host.dir.path)
        let remoteLog = remote.host.dir.appendingPathComponent("remote.log")
        let remoteBusy = try await remote.host.liveAgent("remote busy", in: remoteSpace, log: remoteLog)
        var remoteWorking = remoteBusy
        remoteWorking.agent.status = .working
        let vm = try await local.start()
        _ = try await remote.host.start(with: Fixture.state(spaces: [remoteSpace], agents: [remoteWorking]))
        remote.host.server.advertisedCapabilities.removeAll { $0 == RemoteProtocol.nativeThreadCapability }
        let connection = try await remote.connect(local.remoteHosts)
        #expect(connection.supportsNativeThread == false, "the old host advertises no native threads")
        try await runningTurn(on: remote.host, busy: remoteBusy)
        try await eventuallyOnMain("the old host to be refused") {
            vm.stopAllTargets(includeProjects: false).refusedHosts == ["host"]
        }
        #expect(vm.workingThreads.isEmpty, "the old host's thread is never in the runnable set")

        vm.requestStopAll()
        let asked = try #require(vm.stopAllConfirm, "the refusal is shown, not just beeped")
        #expect(asked.threads.isEmpty)
        #expect(asked.refusedHosts == ["host"])
        vm.confirmStopAll(asked.threads)
        try await eventuallyOnMain("the result") { vm.actionError != nil }
        #expect(vm.actionError?.title == "Nothing was working")
        #expect(abortCount(remoteLog) == 0, "no abort was ever sent to the old host's pi")
        if case .snapshot(let value)? = try? await remote.host.server.nativeThread(agentID: remoteBusy.agent.id, request: .snapshot()) {
            #expect(value.running, "the old host's turn runs on untouched")
        } else {
            Issue.record("the old host's thread did not answer a snapshot")
        }
    }
}
