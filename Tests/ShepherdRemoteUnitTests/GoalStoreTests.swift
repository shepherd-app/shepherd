import Foundation
import Observation
import Testing
import ShepherdProtocol
@testable import ShepherdRemote

@MainActor
@Suite("Goal store controls")
struct GoalStoreTests {
    @Test func restingAndWakingKeepOnlyTheCurrentReplyUnfolded() async throws {
        var build = Fixture.tool("bash", id: "build")
        build.blocks = (0..<4).map { index in
            NativeThreadBlock(kind: .unsupportedImage, text: "", imageID: "build|\(index)|aaaaaaaaaaaaaaaa", mimeType: "image/png")
        }
        let host = FakeHost(Fixture.snapshot(running: true, messages: [
            Fixture.user("Earlier request"), Fixture.tool("read"), Fixture.assistant("Done."),
            Fixture.user("Check the build"), Fixture.assistant("Started the build."), build,
            Fixture.tool("goal_rest"), Fixture.assistant("Waiting for the build."),
        ]))
        host.snapshot.goal = NativeGoal(id: UUID().uuidString, text: "Check the build", state: .working)
        let store = manualStore()
        store.settlePause = { _ in }
        let task = await start(store, host)
        defer { task.cancel() }
        let reply = try #require(store.rows.last)
        #expect(reply.live)
        let items = try #require(reply.presentation?.items)
        #expect(items.contains { if case .images(_, let refs) = $0 { refs.count == 4 } else { false } })
        let height = NativeRowHeight.row(reply)

        host.snapshot.running = false
        host.snapshot.goal?.restingUntil = 2_000_000_000_000
        host.snapshot.revision += 1
        await store.refresh()
        await until { !store.settledRunning }
        #expect(store.liveRow == nil && !store.showsThinking)
        #expect(store.rows[1].presentation?.workFold(live: false) != nil)
        func checkProgress(live: Bool) throws {
            let current = try #require(store.rows.last)
            let presentation = try #require(current.presentation)
            #expect(current.id == reply.id)
            #expect(current.live == live)
            #expect(presentation.items.map(\.id) == items.map(\.id))
            #expect(presentation.workFold(live: current.live) == nil)
            #expect(store.estimatedHeight(lastRows: 1) == height)
        }
        try checkProgress(live: false)
        // Wake now and timer expiry both clear the deadline before the next run can start.
        host.snapshot.goal?.restingUntil = nil
        host.snapshot.revision += 1
        await store.refresh()
        try checkProgress(live: false)
        host.snapshot.running = true
        host.snapshot.revision += 1
        await store.refresh()
        try checkProgress(live: true)

        host.snapshot.running = false
        host.snapshot.revision += 1
        await store.refresh()
        await until { !store.settledRunning }
        #expect(store.rows.last?.presentation?.workFold(live: false) == nil)
        host.snapshot.goal?.state = .met
        host.snapshot.revision += 1
        await store.refresh()
        #expect(store.rows.last?.presentation?.workFold(live: false) != nil)
        #expect(store.estimatedHeight(lastRows: 1) < height)
    }

    @Test func pauseCanRunDuringWorkAndCarriesTheDisplayedGoalFence() async {
        let goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", revision: 4, text: "Tests pass", state: .checking)
        let value = NativeThreadSnapshot(piSessionID: "s", generation: "g", revision: 1, running: true,
                                         supportedActions: ["goal"], dialogsSupported: false, dialogs: [], messages: [],
                                         provisional: [], clipped: false, runtime: "rpc", goal: goal)
        let host = FakeHost(value)
        host.action = { request in
            guard case .goal(_, _, let id, _, _, _, _) = request else { return .failure(code: "invalid", message: "wrong action") }
            host.snapshot.goal?.state = .paused
            return .accepted(operationID: id)
        }
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        #expect(store.goal == goal)
        #expect(await store.goalAction(.pause))
        guard case .goal(let session, let generation, _, let action, let id, let revision, let state) = host.actions.last else {
            Issue.record("No goal command reached the host"); return
        }
        #expect(session == "s" && generation == "g")
        #expect(action == .pause && id == goal.id && revision == 4 && state == .checking)
        #expect(store.goal?.state == .paused)
    }

    @Test func aRejectedEditKeepsTheDraftOpen() async {
        let value = NativeThreadSnapshot(piSessionID: "s", generation: "g", revision: 1, running: false,
                                         supportedActions: ["goal"], dialogsSupported: false, dialogs: [], messages: [],
                                         provisional: [], clipped: false,
                                         goal: NativeGoal(id: "00000000-0000-0000-0000-000000000001", revision: 1, text: "Tests pass", state: .paused))
        let host = FakeHost(value)
        host.action = { _ in .failure(code: "goal_rejected", message: "Goal changed; refresh it.") }
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel() }
        #expect(!(await store.goalAction(.edit(text: "Tests and lint pass"))))
        #expect(store.goal?.text == "Tests pass")
        #expect(store.notice != nil)
    }

    @Test func goalRecordsAreDividersNotWorkerProse() {
        let message = NativeThreadMessage(entryID: "check", role: "custom", blocks: [.init(kind: .text, text: "Goal check: working. Run tests.")], customType: "shepherd.goal.check")
        let presentation = nativeTurnPresentation([message], live: false)
        guard case .goalRecord(_, let text) = presentation.items.first else { Issue.record("Missing goal divider"); return }
        #expect(text == "Goal check: working. Run tests.")
        #expect(presentation.copyText.isEmpty)
    }

    @Test func displayedStateFencesRejectOldPauseAndResumeWithoutSendingThem() async {
        let displayed = NativeGoal(id: "00000000-0000-0000-0000-000000000001", revision: 4, text: "Tests pass", state: .checking)
        var value = NativeThreadSnapshot(piSessionID: "s", generation: "g", revision: 1, running: true,
                                         supportedActions: ["goal"], dialogsSupported: false, dialogs: [], messages: [],
                                         provisional: [], clipped: false, runtime: "rpc", goal: displayed)
        let host = FakeHost(value); host.acceptAll()
        let store = manualStore(); let task = await start(store, host)
        defer { task.cancel() }
        value.revision += 1; value.goal?.revision = 5; value.goal?.state = .needsYou
        value.goal?.confirmationRequired = true
        host.snapshot = value; await store.refresh()
        #expect(!(await store.goalAction(.pause, displayedGoal: displayed)))
        #expect(!(await store.goalAction(.resume, displayedGoal: displayed)))
        #expect(host.actions.isEmpty)
        #expect(await store.goalAction(.confirm, displayedGoal: value.goal))
        guard case .goal(_, _, _, let action, _, let revision, let state) = host.actions.last else { Issue.record("Missing Confirm"); return }
        #expect(action == .confirm && revision == 5 && state == .needsYou)
    }

    @Test func clockAndTokenUpdatesDoNotInvalidateGoalPresenceObservers() async {
        let goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", text: "Tests pass", state: .working,
                              elapsedSeconds: 20, tokensUsed: 10, runningSince: 1_000_000)
        let value = NativeThreadSnapshot(piSessionID: "s", generation: "g", revision: 1, running: true,
                                         supportedActions: ["goal"], dialogsSupported: false, dialogs: [], messages: [],
                                         provisional: [], clipped: false, runtime: "rpc", goal: goal)
        let host = FakeHost(value)
        let store = manualStore(); let task = await start(store, host)
        defer { task.cancel() }
        #expect(store.hasGoal && store.goalID == goal.id)
        withObservationTracking { _ = store.hasGoal; _ = store.goalID } onChange: {
            Issue.record("Accounting changed dock presence")
        }
        host.snapshot.revision += 1
        host.snapshot.goal?.tokensUsed = 40
        host.snapshot.goal?.elapsedSeconds = 21
        host.snapshot.goal?.runningSince = 1_001_000
        await store.refresh()
        #expect(store.goal?.tokensUsed == 40 && store.hasGoal)
    }

    @Test func oldHostsHideGoalsAndRefuseTheirControls() {
        let request = NativeThreadRequest.goal(expectedSessionID: "s", generation: "g", operationID: UUID(), action: .resume)
        #expect(RemoteHostClient.missingCapability(request, capabilities: []) != nil)
        #expect(RemoteHostClient.missingCapability(request, capabilities: [RemoteProtocol.nativeGoalCapability]) == nil)
        let snapshot = NativeThreadSnapshot(piSessionID: "s", generation: "g", revision: 1, running: false,
                                            supportedActions: ["send", "goal"], dialogsSupported: false, dialogs: [], messages: [],
                                            provisional: [], clipped: false)
        guard case .snapshot(let masked) = RemoteHostClient.incoming(.snapshot(value: snapshot), capabilities: []) else { return }
        #expect(!masked.supportedActions.contains("goal"))
    }
}
