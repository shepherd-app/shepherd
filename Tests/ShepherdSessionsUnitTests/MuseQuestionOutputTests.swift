import Foundation
import Testing
@testable import ShepherdSessions

/// Muse Code's answered questions read in the words Pi's `ask_user` uses.
@Suite struct MuseQuestionOutputTests {
    @Test(arguments: [
        (#"{"status":"answered","answers":[{"id":"q","selected_label":"No"}]}"#, "The person answered: No"),
        (#"{"status":"answered","answers":[{"id":"q","free_text":"only the old ones"}]}"#, "The person answered: only the old ones"),
        (#"{"status":"answered","answers":[{"id":"q","selected_labels":["A","B"],"note":"both"}]}"#, "The person answered: A, B (both)"),
        (#"{"status":"cancelled","instruction":"Still unanswered: Q.","answers":[]}"#,
         "The person did not answer (the question was dismissed). Do not treat this as an answer."),
        (#"{"status":"timed_out","answers":[]}"#, "The person did not answer (the question timed out). Do not treat this as an answer."),
    ])
    func aQuestionsResultReadsAsAskUsersDoes(raw: String, shown: String) {
        #expect(MuseQuestionOutput.text(raw) == shown)
    }

    @Test func eachOfSeveralAnswersFollowsItsQuestion() {
        let args = #"{"questions":[{"id":"a","question":"First?"},{"id":"b","question":"Second?"}]}"#
        let raw = #"{"status":"answered","answers":[{"id":"a","selected_label":"Yes"},{"id":"b","free_text":"later"}]}"#
        #expect(MuseQuestionOutput.text(raw, args: args) == "First?\nThe person answered: Yes\nSecond?\nThe person answered: later")
        #expect(MuseQuestionOutput.text(#"{"status":"something_new","answers":[]}"#) == nil)
    }

    /// Live, and from a transcript saved while the result was still JSON.
    @Test func theThreadKeepsTheWordsLiveAndOnReread() throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        let raw = #"{"status":"answered","answers":[{"id":"q","selected_label":"No"}]}"#
        var item: MuseFrame = ["kind": "toolCall", "itemId": "tool", "tool": "request_user_input", "callId": "call", "args": "{}"]
        try bridge.event("item/started", ["item": item])
        item["visibleOutput"] = raw
        item["status"] = "completed"
        try bridge.event("item/completed", ["item": item])
        func words(_ message: MuseFrame) -> String? { (message["content"] as? [MuseFrame])?.first?["text"] as? String }
        let live = try #require(fixture.host.last?["message"] as? MuseFrame)
        #expect(words(live) == "The person answered: No")
        #expect(words(try #require((bridge.history.page([:])["messages"] as? [MuseFrame])?.last)) == "The person answered: No")
        let old: MuseFrame = ["role": "toolResult", "toolName": "ask_user", "content": [["type": "text", "text": raw]],
                              MuseShellOutput.read: true]
        #expect(words(MuseShellOutput.readable(old)) == "The person answered: No")
    }
}
