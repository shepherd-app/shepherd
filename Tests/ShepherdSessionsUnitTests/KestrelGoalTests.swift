import Foundation
import Testing
import ShepherdProtocol
import ShepherdTestKit
@testable import ShepherdSessions

@Suite("Kestrel goal")
struct KestrelGoalTests {
    @Test func onlyAQuestionToThePersonWaitsOnThem() {
        #expect(KestrelGoal.waitsOnUser("ask_user"))
        #expect(!KestrelGoal.waitsOnUser("mcp__docs__ask_question"))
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
