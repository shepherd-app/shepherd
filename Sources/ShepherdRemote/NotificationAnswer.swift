import Foundation
import ShepherdCore
import ShepherdProtocol

/// An answer given from a notification (a Mac's banner, a push on a phone), matched to the question the
/// notification asked. The thread may have moved on since: an answer goes to that question or nowhere.
public enum NotificationAnswer {
    /// Which question the notification asked.
    public enum Asked: Equatable, Sendable {
        /// pi's dialog id.
        case dialog(String)
        /// A push without the id (an older host, or a relay that refuses it): the alert's words, and the
        /// options its buttons offered, when it had them.
        case words(String, options: [String]? = nil)
    }

    /// What the person did.
    public enum Given: Equatable, Sendable {
        /// One of the options, by its number.
        case option(Int)
        /// Typed words. Words that name an option pick it.
        case words(String)
    }

    /// Why nothing was sent.
    public enum Refusal: Error, Equatable, Sendable {
        /// The question is gone: answered elsewhere, dismissed or timed out.
        case answered
        /// The push named no question, and its words don't single one out.
        case unsure
        /// The question doesn't take this answer.
        case unanswerable

        public var message: String {
            switch self {
            case .answered: "That question was already answered."
            case .unsure: "Shepherd can’t tell which question this was. Open the thread to answer it."
            case .unanswerable: "Open Shepherd to answer this one."
            }
        }
    }

    /// The longest question a push's alert carries, in Unicode scalars; the host cuts the rest.
    public static let wordsLimit = 240

    /// The request that answers the question `asked` in `thread`. Throws `Refusal`.
    public static func request(_ given: Given, to asked: Asked, in thread: NativeThreadSnapshot,
                               operationID: UUID = UUID()) throws -> NativeThreadRequest {
        let prompt = try question(asked, in: thread.dialogs)
        guard prompt.blocked == nil, let answer = prompt.answer(given).flatMap(prompt.dialogAnswer) else { throw Refusal.unanswerable }
        return .answer(expectedSessionID: thread.piSessionID, generation: thread.generation, operationID: operationID,
                       dialogID: prompt.id, answer: answer)
    }

    private static func question(_ asked: Asked, in dialogs: [NativeThreadDialog]) throws -> NativeQuestionPrompt {
        guard !dialogs.isEmpty else { throw Refusal.answered }
        switch asked {
        case .dialog(let id):
            guard let dialog = dialogs.first(where: { $0.id == id }) else { throw Refusal.answered }
            return NativeQuestionPrompt(dialog: dialog)
        case .words(let words, let options):
            let named = dialogs.filter { alert($0.title) == words }
            guard !words.isEmpty, named.count == 1, let dialog = named.first else { throw Refusal.unsure }
            let prompt = NativeQuestionPrompt(dialog: dialog)
            // The alert never showed a confirm's message, so two that differ only there read the same.
            guard prompt.message == nil, options == nil || options == prompt.options.map(\.title) else { throw Refusal.unsure }
            return prompt
        }
    }

    /// A question's title as its push's alert shows it. One the host redacted reads differently, so it matches nothing.
    private static func alert(_ title: String) -> String {
        let line = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(String.UnicodeScalarView(line.unicodeScalars.prefix(wordsLimit))).trimmingCharacters(in: .whitespaces)
    }
}

extension NativeQuestionPrompt {
    /// The answer `given` makes; nil for no words, or an option the question doesn't have.
    func answer(_ given: NotificationAnswer.Given) -> NativeQuestionAnswer? {
        switch given {
        case .option(let number):
            return options.first { $0.number == number }.map { .option($0) }
        case .words(let typed):
            let words = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { return nil }
            if let option = options.first(where: { $0.title == words })
                ?? options.first(where: { $0.title.caseInsensitiveCompare(words) == .orderedSame }) {
                return .option(option)
            }
            // An editor's answer is the text as typed.
            return .words(reply == .editor ? typed : words)
        }
    }
}
