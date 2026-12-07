import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdRemote

/// A coordinator decision on the worker question card: the card's pick sends the option's exact label (never the drawn
/// "(Recommended)" value), and words only where the decision takes them.
@Suite("Project decision prompt")
struct ProjectDecisionPromptTests {
    @Test func aPickSendsTheOptionsOwnLabelAndWordsOnlyWhereTaken() throws {
        var decision = ProjectDecision(id: UUID(), question: "Which store?",
                                       options: [.init(label: "SQLite", tradeoff: "One file"), .init(label: "Files")], recommended: "SQLite")
        let prompt = decision.prompt
        #expect(prompt.options.map(\.title) == ["SQLite", "Files"] && prompt.options.map(\.recommended) == [true, false])
        #expect(prompt.options.first?.detail == "One file" && prompt.blocked == nil && !prompt.allowsText)
        guard case .answerDecision(_, let id, let option, let text)? = decision.request(.option(prompt.options[0])) else {
            Issue.record("a pick answers the decision"); return
        }
        #expect(id == decision.id && option == "SQLite" && text == nil)
        #expect(decision.request(.words("Either")) == nil && decision.request(.skip) == nil)
        decision.allowsText = true
        #expect(decision.prompt.allowsText)
        guard case .answerDecision(_, _, nil, "Either")? = decision.request(.words("Either")) else { Issue.record("words answer it"); return }
    }
}
