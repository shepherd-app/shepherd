import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// "subagent-tray-ticks": a running thread whose worker changes its words at every poll, as a
/// subagent does with each tool call. The thread's subagents are in its details card (TDPhoneB), whose
/// folded pill says only what they are doing ("1 running"); the rows follow the call inside the card.
/// Neither the composer nor the pill may run their bodies for a call that leaves those words alone
/// (`NativeThreadStore.hasTray` and `traySummary`, which change only when they do).
///
/// The fixture serves `ticks` snapshots, each with the worker on another call, and after each waits
/// until the store has it. It then checks the composer's body and the pill each ran at most
/// `composerLimit` times over all of them, where a view that reads the whole tray runs once per tick.
enum SubagentTrayTicks {
    static let ticks = 20
    /// Runs of the composer's body the ticks may cost together: a layout pass for something else.
    static let composerLimit = 2
    /// Seconds a poll may take to reach the tray: a busy machine answers slowly.
    static let patience = 60.0

    /// The step the host serves.
    private final class Stage: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        private var finished = false
        private let base = SubagentFixtures.liveThread()

        func reset() { lock.withLock { value = 0; finished = false } }
        func advance() { lock.withLock { value += 1 } }
        /// Every run has finished and the next message was sent: the tray goes.
        func finish() { lock.withLock { finished = true } }
        var snapshot: NativeThreadSnapshot {
            let (step, finished) = lock.withLock { (value, finished) }
            return finished ? done() : thread(step: step)
        }

        /// The base thread after the runs ended and the user wrote again.
        func done() -> NativeThreadSnapshot {
            var snapshot = base
            snapshot.revision = UInt64(SubagentTrayTicks.ticks + 3)
            snapshot.messages.append(FixtureData.user("n1", "Thanks. Now tidy the changelog.", at: SubagentFixtures.now - FixtureData.start + 1_000))
            snapshot.subagents = base.subagents?.map { run in
                var run = run
                run.state = "complete"
                run.needsAttention = false
                run.endedAt = (run.startedAt ?? SubagentFixtures.now) + 60_000
                return run
            }
            return snapshot
        }

        /// The base thread with the worker on its `step`th call; the other runs do not move.
        func thread(step: Int) -> NativeThreadSnapshot {
            var snapshot = base
            snapshot.revision = UInt64(step + 2)
            snapshot.subagents = base.subagents?.map { run in
                guard run.runID == SubagentFixtures.worker else { return run }
                var run = run
                run.toolCalls = (run.toolCalls ?? 0) + step
                run.lastActivity = ChildActivity(tool: step.isMultiple(of: 2) ? "read" : "edit", preview: "Sources/Tick\(step).swift",
                                                 at: SubagentFixtures.now + Double(step))
                return run
            }
            return snapshot
        }
    }

    private static let stage = Stage()

    static func hosts() -> [FixtureHostData] {
        var hosts = SubagentFixtures.hosts()
        guard let index = hosts.firstIndex(where: { $0.id == FixtureData.studio }) else { return hosts }
        let fallback = hosts[index].reply
        hosts[index].reply = { request in
            guard case .nativeThread(let id, SubagentFixtures.restyle, .snapshot(_, _, let after)) = request else { return fallback?(request) }
            let snapshot = stage.snapshot
            if after == snapshot.revision {
                return .nativeThread(id: id, result: .unchanged(piSessionID: snapshot.piSessionID, generation: snapshot.generation,
                                                                revision: snapshot.revision))
            }
            return .nativeThread(id: id, result: .snapshot(value: snapshot))
        }
        return hosts
    }

    /// What the worker's tray row says at each step, as the store derives it from the snapshot.
    private static func lines() -> [NativeTrayRow.Line?] {
        (0...ticks).map { step in
            stage.thread(step: step).subagents?.first { $0.runID == SubagentFixtures.worker }.map { run in
                let now = nativeRunNow(run)
                return .working(verb: now.verb, subject: now.subject, live: now.live)
            }
        }
    }

    @MainActor static func run(_ app: MobileApp) async {
        let store = app.threads.store(for: FixtureData.ref(SubagentFixtures.restyle))
        func worker() -> NativeTrayRow.Line? { store.tray?.rows.first { $0.runID == SubagentFixtures.worker }?.line }
        stage.reset()
        let expected = lines()
        SHRenderProbe.start()
        await FixtureWindows.wait("the subagents to show", seconds: patience) { worker() != nil }
        await settle()
        SHRenderProbe.start()
        for tick in 1...ticks {
            stage.advance()
            await FixtureWindows.wait("tick \(tick) to reach the store", seconds: patience) { worker() == expected[tick] }
        }
        await settle()
        let counts = SHRenderProbe.stop()
        let composer = counts["composer.body", default: 0]
        let pill = counts["details.pill", default: 0]
        let measured = "over \(ticks) subagent ticks the composer's body ran \(composer) times and the details pill \(pill) (each at most \(composerLimit))"
        if composer > composerLimit { FixtureCheck.report("FIXTURE CHECK FAILED: \(measured): the composer reads the tray's rows") }
        if pill > composerLimit { FixtureCheck.report("FIXTURE CHECK FAILED: \(measured): the pill reads the tray's rows") }
        FixtureCheck.report("FIXTURE CHECK ok: \(measured)")
    }

    /// Waits until the composer and the pill draw nothing for 500 ms, at most 5 s.
    @MainActor private static func settle() async {
        func drawn() -> Int { SHRenderProbe.count("composer.body") + SHRenderProbe.count("details.pill") }
        let clock = ContinuousClock()
        let started = clock.now
        var last = drawn()
        var quietSince = started
        while clock.now - started < .seconds(5), clock.now - quietSince < .milliseconds(500) {
            try? await Task.sleep(for: .milliseconds(50))
            if drawn() != last {
                last = drawn()
                quietSince = clock.now
            }
        }
    }
}
