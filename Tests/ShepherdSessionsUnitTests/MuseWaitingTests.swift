import Foundation
import Testing
@testable import ShepherdSessions

/// Muse Code 1.5.5 gives an untouched question up after 5 minutes, or the 1 to 4 minutes a question the model asked for;
/// `userInput/engaged` starts that wait again.
@Suite("Muse Code waiting cards")
struct MuseWaitingTests {
    private func ask(_ bridge: MuseBridge) throws {
        let question: MuseFrame = ["id": "q", "question": "Delete them?", "options": [["label": "Yes"], ["label": "No"]]]
        try bridge.event("userInput/requested", ["userInputId": "ask", "autoResolutionMs": 60_000, "questions": [question]])
    }

    private func engaged(_ fixture: MuseAdapterTests.Fixture) -> [MuseFrame] {
        fixture.server.filter { $0["method"] as? String == "userInput/engaged" }
    }

    @Test func aQuestionOnACardIsHeldOpenUntilItIsAnswered() throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        #expect(bridge.deadline == nil)
        try ask(bridge)
        let dialog = try #require(fixture.host.last?["id"] as? String)
        #expect(engaged(fixture).count == 1)
        #expect((engaged(fixture).first?["params"] as? MuseFrame)?["userInputId"] as? String == "ask")
        // A notification: Muse Code answers nothing to it.
        #expect(engaged(fixture).first?["id"] == nil)
        let next = try #require(bridge.deadline)
        #expect(next.timeIntervalSinceNow < 60)
        try bridge.tick(now: next)
        #expect(engaged(fixture).count == 2)
        #expect(!fixture.server.contains { $0["method"] as? String == "userInput/answer" })
        try bridge.receiveHost(["type": "extension_ui_response", "id": dialog, "value": "No"])
        #expect(bridge.deadline == nil)
        try bridge.tick(now: next.addingTimeInterval(3_600))
        #expect(engaged(fixture).count == 2)
    }

    @Test(arguments: [("userInput/settled", "outcome", "timedOut", "The question"), ("userInput/settled", "outcome", "cancelled", nil),
                      ("approval/resolved", "decision", "timedOut", "The approval"), ("approval/resolved", "decision", "abort", nil)])
    func aCardMuseIsDoneWithGoes(method: String, key: String, value: String, note: String?) throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        if method == "userInput/settled" {
            try ask(bridge)
        } else {
            try bridge.event("approval/requested", ["approvalId": "ask", "currentRequirementId": ["approvalId": "ask"],
                                                    "availableChoices": [["choiceId": "no", "decision": "abort"]]])
        }
        let dialog = try #require(fixture.host.last { $0["type"] as? String == "extension_ui_request" }?["id"] as? String)
        try bridge.event(method, ["userInputId": "ask", "approvalId": "ask", key: value])
        #expect(fixture.host.contains { $0["type"] as? String == "extension_ui_withdraw" && $0["id"] as? String == dialog })
        let said = fixture.host.compactMap { ($0["message"] as? MuseFrame)?["content"] as? String }
        #expect(said == (note.map { ["\($0) timed out before it was answered."] } ?? []))
        #expect(bridge.deadline == nil)
    }

    @Test func nobodyIsAskedWhileTheReviewerLooks() throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        var approval: MuseFrame = ["approvalId": "a", "currentRequirementId": ["approvalId": "a"],
                                   "availableChoices": [["choiceId": "no", "decision": "abort"]],
                                   "change": ["kind": "reviewStarted"]]
        try bridge.event("approval/updated", approval)
        #expect(!fixture.host.contains { $0["type"] as? String == "extension_ui_request" })
        approval["change"] = nil
        try bridge.event("approval/requested", approval)
        #expect(fixture.host.last?["type"] as? String == "extension_ui_request")
    }

    @Test func theEndOfATurnTakesItsCardsBack() throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        try bridge.event("turn/started", ["turnId": "t"])
        try ask(bridge)
        let dialog = try #require(fixture.host.last?["id"] as? String)
        try bridge.event("turn/completed", ["turnId": "t", "terminal": "cancelled"])
        #expect(fixture.host.contains { $0["type"] as? String == "extension_ui_withdraw" && $0["id"] as? String == dialog })
    }
}
