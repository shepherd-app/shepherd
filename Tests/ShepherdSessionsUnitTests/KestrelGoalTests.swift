import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
@testable import ShepherdSessions

@Suite("Kestrel goal")
struct KestrelGoalTests {
    @Test func onlyAQuestionToThePersonWaitsOnThem() {
        #expect(KestrelGoal.waitsOnUser("ask_user"))
        #expect(!KestrelGoal.waitsOnUser("mcp__docs__ask_question"))
    }

    static func features(_ harness: String, _ directory: URL) -> KestrelFeatures {
        KestrelFeatures(agentID: AgentID(), sessionID: "s", cwd: "/fixture", environment: [
            "SHEPHERD_HARNESS_ENGINE": harness, GoalExtension.environmentKey: "1", "SHEPHERD_GOALS_ENABLED": "1",
        ], userHome: "/fixture", stateDirectory: directory, queue: DispatchQueue(label: "fixture"))
    }

    /// An adapter's harness keeps what it was sent, so a goal that stops is withdrawn in words.
    @Test(arguments: ["paused", "cleared"])
    func aGoalThatNoLongerRunsIsWithdrawnFromAnAdapter(_ saved: String) throws {
        let directory = try makeScratchDirectory("kestrel-goal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", text: "ship it", state: .paused, deadline: 9_000)
        try KestrelGoal.write(saved == "paused" ? goal : nil, to: KestrelGoal.file(stateDirectory: directory, sessionID: "s"))
        let features = Self.features("codex", directory)
        features.start()
        #expect(features.handoff.sentGoal == KestrelFeatures.goalWithdrawn)
        features.setGoalReminder("Keep working")
        #expect(features.handoff.sentGoal == "Keep working")
        features.setGoalReminder("")
        #expect(features.handoff.sentGoal == KestrelFeatures.goalWithdrawn)
    }

    @Test func aThreadThatNeverHadAGoalSaysNothingOfOne() throws {
        let directory = try makeScratchDirectory("kestrel-goal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let features = Self.features("codex", directory)
        features.start()
        #expect(features.handoff.sentGoal == nil)
    }

    @Test func theGoalsFileGivesBackWhatWasWritten() throws {
        let directory = try makeScratchDirectory("kestrel-goal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = KestrelGoal.file(stateDirectory: directory, sessionID: "s")
        let goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", text: "ship it", state: .paused, deadline: 9_000)
        try KestrelGoal.write(goal, to: file)
        #expect(KestrelGoal.read(file) == goal)
        try KestrelGoal.write(nil, to: file)
        #expect(KestrelGoal.read(file) == nil)
    }
}
