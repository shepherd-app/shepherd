import Testing
@testable import ShepherdSessions

struct RPCThreadStateTests {
    @Test func modelReadbackDistinguishesMissingFromClearedEffort() {
        typealias Update = RPCThreadState.ThinkingUpdate
        #expect(Update.reported(nil, levels: nil) == .unchanged)
        #expect(Update.reported("high", levels: nil) == .replace(.high))
        #expect(Update.reported("high", levels: ["low"]) == .replace(nil))
        #expect(Update.reported(nil, levels: ["low"]) == .replace(nil))
        #expect(Update.reported("high", levels: []) == .replace(nil))
        #expect(Update.reported("low", levels: ["low"]) == .replace(.low))
        #expect(Update.reported("off", levels: ["off", "low"]) == .replace(.off))
    }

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
