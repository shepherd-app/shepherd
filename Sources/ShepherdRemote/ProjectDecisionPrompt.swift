import Foundation
import ShepherdCore
import ShepherdProtocol

/// A coordinator's decision drawn by the worker question card (Mac `SHLeadQuestionCard`, touch `QuestionPanel`): the same
/// presentation a worker's native question gets, built from the decision's own typed fields, never from the model's prose.
public extension ProjectDecision {
    /// The card's question. An option reads "Label (Recommended)" over its tradeoff, the way a native question marks its
    /// recommendation. A closed decision says why it can't be answered; an answered one, what the person chose.
    var prompt: NativeQuestionPrompt {
        let values = options.map { option in
            option.label + (option.label == recommended ? " (Recommended)" : "") + (option.tradeoff.map { "\n" + $0 } ?? "")
        }
        let dialog = NativeThreadDialog(id: id.uuidString.lowercased(), kind: allowsText == true ? .input : .select, title: question,
                                        options: values, placeholder: allowsText == true ? "Or answer in your own words…" : nil)
        var prompt = NativeQuestionPrompt(dialog: dialog)
        prompt.blocked = state
        return prompt
    }

    /// Why the card takes no answer, in words: nil while it is open.
    var state: String? {
        switch phase {
        case .open: return nil
        case .answered: return "Answered · " + (chosenOption ?? answerText ?? "")
        case .closed:
            let reason = closure == .withdrawn ? "Withdrawn" : "Superseded"
            return "Closed · " + reason + (closeNote.map { ": " + $0 } ?? "")
        }
    }

    /// What the person's answer on the card sends: an offered option's label, or their own words. nil for a skip or an answer the
    /// card can't take.
    func request(_ answer: NativeQuestionAnswer) -> ProjectRuntimeRequest? {
        switch answer {
        // A coordinator's decision has one answer.
        case .options: return nil
        case .option(let option):
            guard options.indices.contains(option.number - 1) else { return nil }
            return .answerDecision(operationID: UUID(), decisionID: id, option: options[option.number - 1].label)
        case .words(let text):
            guard allowsText == true, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .answerDecision(operationID: UUID(), decisionID: id, text: text)
        case .skip: return nil
        }
    }
}

public extension Project {
    /// The decisions a card is drawn for: every open one, and one the coordinator closed since the person last wrote, so its card
    /// says it closed and why instead of vanishing; their next message (or card answer) clears it. An answered one leaves, as a
    /// worker's answered question does: the person's answer is their message in the conversation. The owner never retires the
    /// newest human message, so this holds across restarts and devices.
    var decisionCards: [ProjectDecision] {
        let newest = messages.last { $0.humanSubmitted == true }?.id
        return decisions.filter { $0.phase == .open || ($0.phase == .closed && $0.closedAfter == newest) }
    }
}
