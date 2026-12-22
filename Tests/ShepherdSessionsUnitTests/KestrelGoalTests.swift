import Testing
@testable import ShepherdSessions

@Suite("Kestrel goal")
struct KestrelGoalTests {
    @Test func onlyAQuestionToThePersonWaitsOnThem() {
        #expect(KestrelGoal.waitsOnUser("ask_user"))
        #expect(!KestrelGoal.waitsOnUser("mcp__docs__ask_question"))
    }
}
