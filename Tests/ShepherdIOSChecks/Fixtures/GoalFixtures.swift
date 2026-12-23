import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The goal chip centered above the composer (GoalChip board): Ready with no task, Working on the user's message, Resting
// while CI runs, and Needs you at the 24-hour limit. Made up names only.
extension FixtureCatalog {
    static var goal: [FixtureScreen] {
        typealias F = FixtureData
        let task = "Move the ledger service from REST to gRPC, keep every existing test passing, and open a draft PR."
        let now = Date().timeIntervalSince1970 * 1000
        func hosts(_ goal: NativeGoal, running: Bool, reply: String, interactive: Bool = false) -> [FixtureHostData] {
            var messages = [F.user("g1", goal.state == .ready ? "Look at the ledger service first." : task, at: 0)]
            if goal.isResting {
                messages.append(F.assistant("progress", "All five ledger tests passed locally.", at: 1_000))
                messages.append(F.tool("ci", "bash", args: #"{"command":"gh pr checks 482"}"#, output: "Pending", at: 4_000))
            }
            messages.append(F.assistant("g2", reply, at: 5_000))
            var snapshot = ThreadFixtures.rpc(F.snapshot(messages, running: running))
            snapshot.supportedActions.append("goal")
            snapshot.goal = goal
            if interactive { return ThreadFlowHost.hosts(agent: F.preview, base: snapshot, streams: false) }
            return ThreadFixtures.hosts(preview: snapshot)
        }
        let route: [MobileRoute] = [.thread(F.ref(F.preview))]
        let id = "00000000-0000-0000-0000-0000000060a1"
        let working = NativeGoal(id: id, revision: 3, text: task, state: .working, elapsedSeconds: 400, tokensUsed: 71_400,
                                 runningSince: now, deadline: now + 23 * 3600 * 1000)
        var resting = working
        resting.runningSince = nil
        resting.elapsedSeconds = 3960
        resting.tokensUsed = 412_000
        resting.restingUntil = now + 12 * 60 * 1000
        resting.waitingFor = "CI on #482"
        var needsYou = working
        needsYou.state = .needsYou
        needsYou.runningSince = nil
        needsYou.reason = "24h limit reached"
        return [
            FixtureScreen(name: "thread-goal-ready", hosts: hosts(NativeGoal(id: id, text: "", state: .ready), running: false,
                          reply: "It's a REST service in ledger/api with five endpoints and a consumer package."), routes: route),
            FixtureScreen(name: "thread-goal-working", hosts: hosts(working, running: true,
                          reply: "Ported the first three ledger endpoints to gRPC. Running the ledger tests next."), routes: route),
            FixtureScreen(name: "thread-goal-resting", hosts: hosts(resting, running: false,
                          reply: "Ported the five ledger endpoints and pushed. CI is running on #482; resting until it finishes."), routes: route),
            FixtureScreen(name: "flow-goal-wake", hosts: hosts(resting, running: false, reply: "Waiting for CI on #482.", interactive: true), routes: route),
            FixtureScreen(name: "thread-goal-needs-you", hosts: hosts(needsYou, running: false,
                          reply: "Two consumer tests still fail on the settle path. I've reached the 24-hour limit for this run."), routes: route),
        ]
    }
}
