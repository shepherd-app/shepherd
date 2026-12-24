import Testing
@testable import ShepherdSessions

/// Muse Code's own reviewer works alongside the card, so an approval can end, or be spoken of again, at any time.
@Suite struct MuseSettledApprovalTests {
    private let approval: MuseFrame = [
        "approvalId": "a", "toolName": "bash", "rawArgs": "{}",
        "currentRequirementId": ["approvalId": "a", "sourceIndex": 0] as MuseFrame,
        "availableChoices": [["choiceId": "once", "scope": "once", "decision": "approved"],
                             ["choiceId": "no", "scope": "once", "decision": "abort"]] as [MuseFrame]]

    private func asked() throws -> (MuseAdapterTests.Fixture, MuseBridge, card: String) {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t"])
        try bridge.event("approval/requested", approval)
        let card = try #require(fixture.host.last { $0["type"] as? String == "extension_ui_request" }?["id"] as? String)
        return (fixture, bridge, card)
    }

    private func count(_ type: String, in frames: [MuseFrame]) -> Int { frames.filter { $0["type"] as? String == type }.count }

    @Test func aReviewFinishedAfterTheAnswerAsksNothing() throws {
        let (fixture, bridge, card) = try asked()
        try bridge.receiveHost(["type": "extension_ui_response", "id": card, "value": "Allow once"])
        try bridge.event("approval/resolved", ["approvalId": "a"])
        var late = approval
        late["change"] = ["kind": "reviewCompleted"]
        try bridge.event("approval/updated", late)
        #expect(count("extension_ui_request", in: fixture.host) == 1)
        // The card was answered, so there is none to take back.
        #expect(count("extension_ui_withdraw", in: fixture.host) == 0)
    }

    /// A background subagent's approval is under its own turn, which the parent's end says nothing about.
    @Test(arguments: ["completed", "cancelled"])
    func aSubagentsCardOutlivesTheParentsTurn(terminal: String) throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t"])
        var child = approval
        child["turnId"] = "child"
        try bridge.event("approval/requested", child)
        let card = try #require(fixture.host.last?["id"] as? String)
        try bridge.event("turn/completed", ["turnId": "t", "terminal": terminal])
        #expect(count("extension_ui_withdraw", in: fixture.host) == 0)
        try bridge.receiveHost(["type": "extension_ui_response", "id": card, "value": "Allow once"])
        #expect(try fixture.params("approval/decide")["choiceId"] as? String == "once")
    }

    @Test func aNewSessionTakesBackACardTheOldOneStillHad() throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        var child = approval
        child["turnId"] = "child"
        try bridge.event("approval/requested", child)
        let card = try #require(fixture.host.last?["id"] as? String)
        try bridge.receiveHost(["type": "new_session", "id": "new"])
        let id = try #require(fixture.server.last { $0["method"] as? String == "session/start" }?["id"] as? Int)
        try bridge.receiveServer(["id": id, "result": ["session": ["sessionId": "next", "modelId": "spark"] as MuseFrame]])
        #expect(fixture.host.filter { $0["type"] as? String == "extension_ui_withdraw" }.compactMap { $0["id"] as? String } == [card])
    }

    @Test(arguments: ["approval/resolved", "turn/completed"])
    func anOpenCardGoesWithWhatItAskedAbout(end: String) throws {
        let (fixture, bridge, card) = try asked()
        try bridge.event(end, ["approvalId": "a", "turnId": "t", "terminal": "cancelled"])
        #expect(fixture.host.filter { $0["type"] as? String == "extension_ui_withdraw" }.compactMap { $0["id"] as? String } == [card])
        try bridge.receiveHost(["type": "extension_ui_response", "id": card, "value": "Allow once"])
        #expect(!fixture.server.contains { $0["method"] as? String == "approval/decide" })
    }
}
