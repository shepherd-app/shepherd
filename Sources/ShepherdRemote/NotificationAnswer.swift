import CryptoKit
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
        /// The id of the push that asked it (`eventID`).
        case push(UUID)
        /// A push from an older host, whose id names no question: the alert's words, and the options its
        /// buttons offered, when it had them.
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

    /// The id of a question's push, made from the question, so the phone finds the one it asked. `generation` is the
    /// agent process's, new with each launch and session. Version 8 (RFC 9562, made by a rule) tells it from an older host's
    /// random id.
    public static func eventID(generation: String, dialog: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("\(generation)\n\(dialog)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x80
        bytes[8] = bytes[8] & 0x3F | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    /// Whether a push's id names its question (`eventID(generation:dialog:)`).
    public static func namesQuestion(_ event: UUID) -> Bool { event.uuid.6 >> 4 == 8 }

    /// The request that answers the question `asked` in `thread`. Throws `Refusal`.
    public static func request(_ given: Given, to asked: Asked, in thread: NativeThreadSnapshot,
                               operationID: UUID = UUID()) throws -> NativeThreadRequest {
        let prompt = try question(asked, in: thread)
        try checkConsent(dialog: prompt.id, in: thread)
        guard prompt.blocked == nil, prompt.multiple == nil, let answer = prompt.answer(given).flatMap(prompt.dialogAnswer) else { throw Refusal.unanswerable }
        return .answer(expectedSessionID: thread.piSessionID, generation: thread.generation, operationID: operationID,
                       dialogID: prompt.id, answer: answer)
    }

    /// Throws for a hook's consent: nothing outside its thread shows the whole command, so agreeing to one is done there. A widget or
    /// Live Activity drawn by an earlier version can still offer it. A question the snapshot doesn't carry is refused too: the host
    /// leaves out what doesn't fit, so this can't tell what it asks.
    public static func checkConsent(dialog id: String, in thread: NativeThreadSnapshot) throws {
        guard let dialog = thread.dialogs.first(where: { $0.id == id }), !NativeHookPrompt.isConsent(dialog) else { throw Refusal.unanswerable }
    }

    private static func question(_ asked: Asked, in thread: NativeThreadSnapshot) throws -> NativeQuestionPrompt {
        let dialogs = thread.dialogs
        guard !dialogs.isEmpty else { throw Refusal.answered }
        switch asked {
        case .dialog(let id):
            guard let dialog = dialogs.first(where: { $0.id == id }) else { throw Refusal.answered }
            return NativeQuestionPrompt(dialog: dialog)
        case .push(let id):
            guard let dialog = dialogs.first(where: { eventID(generation: thread.generation, dialog: $0.id) == id }) else { throw Refusal.answered }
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
    /// The answer `given` makes; nil for no words, an option the question doesn't have, or words two options share.
    func answer(_ given: NotificationAnswer.Given) -> NativeQuestionAnswer? {
        switch given {
        case .option(let number):
            return options.first { $0.number == number }.map { .option($0) }
        case .words(let typed):
            let words = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { return nil }
            let exact = options.filter { $0.title == words }
            let named = exact.isEmpty ? options.filter { $0.title.caseInsensitiveCompare(words) == .orderedSame } : exact
            guard named.count < 2 else { return nil }
            if let option = named.first { return .option(option) }
            // An editor's answer is the text as typed.
            return .words(reply == .editor ? typed : words)
        }
    }
}
