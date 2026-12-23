import ShepherdProtocol
import Testing
import ShepherdRemote

/// What is half chosen for a question is a value kept outside its panel.
@Suite("Question drafts")
struct QuestionDraftTests {
    @Test func aDraftStartsAsTheQuestionOpensAndKeepsWhatIsTyped() {
        let prompt = NativeQuestionPrompt(dialog: NativeThreadDialog(id: "tag", kind: .input, title: "Which tag?"))
        var draft = NativeQuestionDraft(prompt)
        #expect(draft.picks == NativeQuestionPicks(prompt))
        #expect(draft.preselected == nil)
        draft.picks.text = "v1.4"
        #expect(prompt.answer(draft.picks) == .words("v1.4"))
    }
}
