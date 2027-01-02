import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

extension OrchestratorDeskTests {
    /// Synthetic workload: a slow launch in slot 1 must not head-of-line block newly dispatched
    /// independent assignments when other `maxConcurrentStarts` slots are free.
    @Test func independentWorkStartsPromptlyWhileSlowLaunchIsInFlight() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let slowEntered = Gate()
        let slowRelease = Gate()
        let launches = Locked((inFlight: 0, high: 0, counts: [Int: Int]()))
        let create = try #require(s.h.server.onRemoteCreateAgent)
        s.h.server.onRemoteCreateAgent = { request, completion in
            let workID = request.startedBy?.orchestratorWork ?? 0
            launches.withValue {
                $0.inFlight += 1
                $0.high = max($0.high, $0.inFlight)
                $0.counts[workID, default: 0] += 1
            }
            if workID == 1 {
                Task {
                    slowEntered.open()
                    await slowRelease.wait()
                    create(request) { result in
                        launches.withValue { $0.inFlight -= 1 }
                        completion(result)
                    }
                }
            } else {
                create(request) { result in
                    launches.withValue { $0.inFlight -= 1 }
                    completion(result)
                }
            }
        }

        _ = try await s.desk.perform(.dispatch(work: [.init(title: "Slow One", brief: "stall")]), from: s.lead)
        try await bounded("W1 to enter slow launch", timeout: .seconds(15)) { await slowEntered.wait() }

        // Dispatch three independent items while W1 is still stuck inside creation.
        let dispatchAt = ContinuousClock.now
        _ = try await s.desk.perform(.dispatch(work: [
            .init(title: "Fast Two", brief: "stall"),
            .init(title: "Fast Three", brief: "stall"),
            .init(title: "Fast Four", brief: "stall")
        ]), from: s.lead)

        for work in 2...4 { try await s.runs(work) }
        let elapsed = dispatchAt.duration(to: .now)
        #expect(elapsed < .seconds(20), "independent items started promptly without waiting on W1")
        #expect((2...4).allSatisfy { s.thread($0)?.status == .working })

        // Release W1 and confirm it finishes cleanly with zero duplicate launches.
        slowRelease.open()
        try await s.runs(1)
        let stats = launches.withValue { $0 }
        #expect(stats.high <= OrchestratorDesk.maxConcurrentStarts)
        for work in 1...4 {
            #expect(stats.counts[work] == 1, "W\(work) launched exactly once")
        }
        #expect(s.desk.schedulingMetrics.startedCount == 4)
        #expect(s.desk.schedulingMetrics.maxQueuedToStartSeconds < 20)
    }

    /// Synthetic workload: an `after` dependent unblocks promptly on the exact verified commit
    /// without waiting for the 60-second tick timer, and records internal unblock→start telemetry.
    @Test func dependentUnblocksPromptlyOnExactVerifiedCommit() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(
            .init(title: "Producer", brief: "tools:0 hold-settle"),
            .init(title: "Consumer", brief: "stall", after: ["Producer"])
        )
        try await s.commitFile("feature.txt", "verified\n", in: 1)
        let producerCheckout = try await s.checkout(1)
        let expectedHead = try git(["rev-parse", "HEAD"], in: producerCheckout)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let unblockStart = ContinuousClock.now
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)

        let consumerCheckout = try await s.checkout(2)
        let consumerElapsed = unblockStart.duration(to: .now)
        let consumerHead = try git(["rev-parse", "HEAD"], in: consumerCheckout)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        #expect(s.record[1]?.verifiedCommit == expectedHead)
        #expect(consumerHead == expectedHead, "dependent must start on the exact verified commit")
        #expect(consumerElapsed < .seconds(20), "dependent unblocked promptly without waiting for tick")
        #expect(s.desk.schedulingMetrics.unblockedStartCount >= 1)
        #expect(s.desk.schedulingMetrics.maxUnblockToStartSeconds < 10)
    }

    /// Quiet build/check waits (active running tools) are distinguished from stuck workers (no running
    /// tools, silent past `quietAfter`), and real stalls surface strictly once per working stretch.
    @Test func quietBuildWaitSuppressedWhileRealStallSurfacesOnce() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(
            .init(title: "Quiet Build", brief: "stall"),
            .init(title: "Stuck Worker", brief: "stall")
        )
        try await s.runs(1)
        try await s.runs(2)
        try await eventuallyOnMain("both workers confirmed working", timeout: .seconds(15)) {
            s.record[1]?.state == .working && s.record[1]?.brief == nil
                && s.record[2]?.state == .working && s.record[2]?.brief == nil
        }
        let buildWorker = try #require(s.record[1]?.threadID)
        let stuckWorker = try #require(s.record[2]?.threadID)

        let quietMinutes: TimeInterval = 25 * 60
        let staleDate = Date().addingTimeInterval(-quietMinutes)
        s.desk.lastSeen[buildWorker] = staleDate
        s.desk.lastSeen[stuckWorker] = staleDate

        // Simulate 25 minutes of awake silence on both RPC threads:
        // W1 has an active running tool (quiet build/check wait); W2 has no running tools (real stall).
        let baseAwake = SuspendingClock.now
        await s.h.server.enqueueValue { @Sendable [server = s.h.server] in
            if let t1 = server.rpcThread(forAgent: buildWorker) {
                t1.awakeNow = { baseAwake.advanced(by: .seconds(Int64(quietMinutes))) }
                t1.lastEventAwake = baseAwake
                t1.runningTools.insert("bash-build-1")
            }
            if let t2 = server.rpcThread(forAgent: stuckWorker) {
                t2.awakeNow = { baseAwake.advanced(by: .seconds(Int64(quietMinutes))) }
                t2.lastEventAwake = baseAwake
                t2.runningTools.removeAll()
            }
        }

        await s.desk.tick()
        #expect(s.record[1]?.reminded == false, "quiet build wait must not be flagged as stuck")
        #expect(!s.record.updates.contains { $0.work == 1 && $0.kind == .quiet })
        #expect(s.record[2]?.reminded == true, "real stall must be surfaced")
        #expect(s.record.updates.contains { $0.work == 2 && $0.kind == .quiet })
        #expect(s.desk.schedulingMetrics.activeToolWaitsSuppressed == 1)
        #expect(s.desk.schedulingMetrics.stallsSurfaced == 1)

        // A subsequent tick must not re-surface the same stall.
        await s.desk.tick()
        #expect(s.desk.schedulingMetrics.stallsSurfaced == 1)
        #expect(s.record[1]?.reminded == false)
    }
}
