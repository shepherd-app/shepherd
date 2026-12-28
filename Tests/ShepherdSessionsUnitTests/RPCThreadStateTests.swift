import Testing
@testable import ShepherdSessions

struct RPCThreadStateTests {
    @Test func lateThinkingLevelsApplyOnlyToTheirActiveModel() {
        #expect(RPCThreadState.thinkingLevelsForActiveModel(["off", "high"], reportedFor: "anthropic/opus",
                                                            activeModel: "anthropic/opus") == ["off", "high"])
        #expect(RPCThreadState.thinkingLevelsForActiveModel([], reportedFor: "anthropic/opus",
                                                            activeModel: "anthropic/opus") == [])
        #expect(RPCThreadState.thinkingLevelsForActiveModel(["off"], reportedFor: "anthropic/opus",
                                                            activeModel: "meta/spark") == nil)
        #expect(RPCThreadState.thinkingLevelsForActiveModel(["off"], reportedFor: "anthropic/opus",
                                                            activeModel: nil) == nil)
    }
}
