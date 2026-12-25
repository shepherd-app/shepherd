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
        try KestrelGoal.write(saved == "paused" ? goal : nil, engine: "codex",
                              to: KestrelGoal.file(stateDirectory: directory, sessionID: "s"))
        let features = Self.features("codex", directory)
        features.start()
        #expect(features.handoff.sentGoal == KestrelFeatures.goalWithdrawn)
        features.setGoalReminder("Keep working")
        #expect(features.handoff.sentGoal == "Keep working")
        features.setGoalReminder("")
        #expect(features.handoff.sentGoal == KestrelFeatures.goalWithdrawn)
    }

    @Test(arguments: [("codex", nil, false), ("codex", "kestrel", false), ("codex", "codex", true),
                      ("kestrel", nil, true), ("kestrel", "codex", true)] as [(String, String?, Bool)])
    func anAdapterTakesOnlyItsOwnSavedGoal(_ harness: String, _ written: String?, _ restored: Bool) throws {
        let directory = try makeScratchDirectory("kestrel-goal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = KestrelGoal.file(stateDirectory: directory, sessionID: "s")
        let goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", text: "ship it", state: .paused, deadline: 9_000)
        try KestrelGoal.write(goal, engine: written, to: file)
        let features = Self.features(harness, directory)
        features.start()
        #expect(features.goal?.goal?.id == (restored ? goal.id : nil))
        #expect(KestrelGoal.read(file) == goal)
    }

    @Test(arguments: [(nil, true), ("kestrel", true), ("none", true), ("cleared", false)] as [(String?, Bool)])
    func movingToPiClearsItsGoalOnlyForOneClearedOnTheHarnessLeft(_ saved: String?, _ kept: Bool) throws {
        let directory = try makeScratchDirectory("kestrel-goal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = KestrelGoal.file(stateDirectory: directory, sessionID: "s")
        let goal = NativeGoal(id: "00000000-0000-0000-0000-000000000001", text: "ship it", state: .paused, deadline: 9_000)
        try HarnessHistory.appendGoal(goal, sessionID: "s", cwd: directory.path, sessionsRoot: directory)
        switch saved {
        case "none": break
        case "cleared": try KestrelGoal.write(nil, engine: "codex", to: file)
        // Left by a build before adapters kept goals, saying no engine or another's.
        default: try KestrelGoal.write(nil, engine: saved, to: file)
        }
        try SessionServer.carryGoal(from: .codex, to: .pi, file: file, sessionID: "s", cwd: directory.path, sessionsRoot: directory)
        let pi = try #require(PiSessionFile.file(sessionID: "s", cwd: directory.path, sessionsRoot: directory))
        #expect(HarnessHistory.goal(piSession: try Data(contentsOf: pi))?.id == (kept ? goal.id : nil))
    }

    /// The run a goal is set during was not working on it.
    @Test func aPassAlreadyRunningWhenTheGoalIsSetIsNotCharged() throws {
        let directory = try makeScratchDirectory("kestrel-goal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let features = Self.features("codex", directory)
        let goal = try #require(features.goal)
        features.observe(.agentStart)
        #expect(features.intercept(.prompt(message: "/goal ship it"), answer: { _ in }))
        features.observe(.messageStart(message: RPCMessage(role: "assistant", content: [])))
        goal.spend(400_000)
        #expect(goal.goal?.tokensUsed == 0)
    }

    /// A changed reminder loses the prompt cache from there on.
    @Test func anAnsweredQuestionLeavesTheReminderAsItWasAndAnEditChangesIt() throws {
        let directory = try makeScratchDirectory("kestrel-goal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let features = Self.features("kestrel", directory)
        let goal = try #require(features.goal)
        features.observe(.agentStart)
        #expect(features.intercept(.prompt(message: "/goal ship it"), answer: { _ in }))
        let revision = try #require(goal.goal?.revision)
        var seen: Set<String> = [features.handoff.goalReminder]
        #expect(seen.first?.contains("SHEPHERD_GOAL_CURRENT_DATA:") == true)
        for id in ["q1", "q2", "q3"] {
            features.observe(.toolExecutionStart(toolCallId: id, toolName: "ask_user", args: nil))
            features.observe(.toolExecutionEnd(toolCallId: id, toolName: "ask_user", result: nil, isError: false))
            #expect(goal.goal?.state == .working)
            seen.insert(features.handoff.goalReminder)
        }
        let moved = try #require(goal.goal?.revision)
        #expect(moved > revision)
        #expect(seen.count == 1)
        #expect(features.intercept(.prompt(message: #"/shepherd-goal {"action":"edit","text":"ship it well"}"#), answer: { _ in }))
        #expect(!seen.contains(features.handoff.goalReminder))
        #expect(features.handoff.goalReminder.contains("ship it well"))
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
