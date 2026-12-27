import Foundation
import ShepherdProtocol

// The question dock's presentation (QuestionAsk, QuestionPick, QuestionStates), shared by the
// Mac and the touch clients: pi's own question (an extension's select, confirm, input or editor)
// shaped by the answer it needs, what it can take (Honest affordances), the answer a person's
// picks make, and what the dock's keys do. A subagent never asks the user, so no question here is
// its: it asks its parent. Pure, so every rule is a unit test.

/// The dock's shape, from the answer the asker needs (QuestionStates › Kinds of question).
public enum NativeQuestionKind: Equatable, Sendable {
    /// Numbered options: pick one, then Answer.
    case choice
    /// Two short options side by side that answer on click.
    case yesNo
    /// No options: a field, then Answer.
    case open
}

/// One question as the dock draws it.
public struct NativeQuestionPrompt: Equatable, Sendable {
    /// What the asker takes back.
    public enum Reply: Equatable, Sendable {
        /// pi's select: one of the options exactly as offered.
        case select
        /// pi's confirm: yes or no.
        case confirm
        /// pi's input (one line) or editor (several): the text.
        case input
        case editor
    }

    /// Identity: a new id is a new question, which arrives with nothing picked.
    public var id: String
    public var reply: Reply
    /// The local work and thread link for a worker question. Skip sends .cancel, not Stop.
    public var consultation: WorkerConsultation.Dock?
    private var pendingQuestionCount: Int?

    public func questionCount(visible: Int) -> Int {
        max(visible, pendingQuestionCount ?? 0)
    }

    public var leadDecision: WorkerConsultation.Dock? {
        consultation?.surface == .leadDecision ? consultation : nil
    }
    /// The question where it folds to one line — the hidden dock and the picture closer's title —
    /// where no source row carries the work: a lead decision keeps its `W<n> · ` prefix there.
    public var foldedQuestion: String {
        guard let dock = leadDecision else { return question }
        let prefix = "W\(dock.address.work) · "
        return question.hasPrefix(prefix) ? question : prefix + question
    }
    /// The title's first paragraph, on one line: the headline.
    public var question: String
    /// The rest of the title after its first blank line, folded under the question as Details;
    /// nil when there is none.
    public var details: String?
    /// The asker's longer message (a confirm's), drawn under the question.
    public var message: String?
    public var kind: NativeQuestionKind
    public var options: [NativeQuestionOption]
    /// An open question's field: its placeholder, its first text, and whether it takes lines.
    public var placeholder: String
    public var prefill: String
    public var multiline: Bool
    /// pi stops waiting for the answer when its timeout passes.
    public var mayTimeOut: Bool
    /// Why it cannot be answered here, when it cannot.
    public var blocked: String?
    /// An input that offers choices (`project_question`): its options are buttons and a last field
    /// takes the person's own words. Both answer the input with a string.
    public var allowsText = false
    /// Set when several options can be picked: rows toggle, and words go beside the picks.
    public var multiple: NativeQuestionSelection?

    /// Options at most this long, two of them with nothing under their titles, sit side by side.
    public static let shortOption = 24

    /// pi's question: select, confirm, input or editor.
    public init(dialog: NativeThreadDialog) {
        id = dialog.id
        consultation = dialog.consultation
        pendingQuestionCount = dialog.pendingQuestionCount
        (question, details) = Self.split(dialog.title)
        // Older clients need the W number in the title. Here the source row carries it.
        if let dock = dialog.consultation, dock.surface == .leadDecision {
            let prefix = "W\(dock.address.work) · "
            if question.hasPrefix(prefix) { question.removeFirst(prefix.count) }
        }
        message = dialog.message.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        // A hook's consent prompt, where no card draws it: a human title and everything trusted, unfolded.
        if let hook = NativeHookPrompt(dialog)?.readable { question = hook.question; message = hook.message; details = nil }
        placeholder = dialog.placeholder ?? "Type your answer…"
        prefill = dialog.prefill ?? ""
        mayTimeOut = (dialog.timeout ?? 0) > 0
        blocked = dialog.unavailable.map(Self.blockedText)
        // pi's select returns one of its options and nothing else, confirm a yes or a no, and
        // input and editor a string: none takes a note, and only the fields take words.
        switch dialog.kind {
        case .select:
            reply = .select
            // A proposal's "Added in Settings" is the Mac's answer after Edit…, never a choice.
            options = NativeQuestionOption.options((dialog.options ?? []).filter { $0 != NativeHookProposal.addedInSettings })
            kind = Self.kind(options)
        case .confirm:
            reply = .confirm
            options = NativeQuestionOption.options([NativeConfirmAnswers.yes, NativeConfirmAnswers.no])
            kind = .yesNo
        case .input:
            reply = .input
            // An input's offered choices are hints, not limits: buttons over its field.
            options = NativeQuestionOption.options(dialog)
            // ask_user's pictures (AskPics): each on its option, which the dock then draws as a card.
            for picture in dialog.pictures ?? [] where options.indices.contains(picture.option - 1) {
                options[picture.option - 1].picture = picture
            }
            // An agent writes "Name: they appear…": its description reads as a sentence on the card.
            if dialog.pictures?.isEmpty == false {
                for index in options.indices { options[index].detail = options[index].detail.map(NativeQuestionOption.displayed) }
            }
            allowsText = !options.isEmpty
            kind = allowsText ? .choice : .open
            let hints = (dialog.options ?? []).enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
            if allowsText, dialog.message == hints { message = nil } // Hide only the older clients' duplicate hints.
        case .editor:
            reply = .editor
            options = []
            kind = .open
        }
        if let several = dialog.multiple, !options.isEmpty, dialog.kind == .select || dialog.kind == .input {
            multiple = several
            kind = .choice
            allowsText = dialog.kind == .input && several.allowsText == true
        }
        multiline = reply == .editor
    }

    /// The line that says several can be picked, within the asker's bounds; nil for one answer.
    public var selectionHint: String? {
        guard let multiple else { return nil }
        let least = max(multiple.minimum ?? 1, 1), most = min(multiple.maximum ?? options.count, options.count)
        if least > 1, least == most { return "Pick \(least)" }
        if least > 1 { return most < options.count ? "Pick \(least) to \(most)" : "Pick at least \(least)" }
        return most < options.count ? "Pick up to \(most)" : "You can pick several"
    }

    public static let timeoutNotice = "The agent may stop waiting for this answer"

    /// The card's one line: why it cannot be answered here, that it may time out, or how many can be picked.
    public var notice: String? {
        blocked ?? (mayTimeOut ? Self.timeoutNotice : selectionHint)
    }

    /// Agents write paragraphs: the first is the question, the rest its details.
    static func split(_ title: String) -> (question: String, details: String?) {
        let parts = title.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: #/\n[ \t]*\n/#, maxSplits: 1, omittingEmptySubsequences: false)
        let question = (parts.first ?? "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        let details = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (question, details.isEmpty ? nil : details)
    }

    /// Two short options with nothing under them are a yes or a no; none is an open question.
    static func kind(_ options: [NativeQuestionOption]) -> NativeQuestionKind {
        if options.isEmpty { return .open }
        if options.count == 2, options.allSatisfy({ $0.detail == nil && $0.title.count <= shortOption }) { return .yesNo }
        return .choice
    }

    static func blockedText(_ reason: String) -> String {
        reason == "external-editor" ? "An external editor is open · finish it before answering here" : "This question is too large to show here"
    }

    /// Some option has a picture: the dock draws its options as cards side by side (AskPics).
    public var hasPictures: Bool {
        options.contains { $0.picture != nil }
    }

    /// Answer is drawn: for a choice or an open question. A yes or a no answers on click.
    public var showsAnswer: Bool {
        kind != .yesNo
    }
}

/// What the person has chosen or typed so far.
public struct NativeQuestionPicks: Equatable, Sendable {
    /// Where a field sits beside the options, one replaces the other: typing words drops the pick,
    /// and picking an option empties the field.
    public static func exclusive(_ old: NativeQuestionPicks, _ new: NativeQuestionPicks) -> NativeQuestionPicks {
        var next = new
        if new.picked != nil, new.picked != old.picked { next.text = "" }
        else if new.text != old.text, !new.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { next.picked = nil }
        return next
    }

    /// An option's number.
    public var picked: Int?
    /// The options' numbers, where several can be picked.
    public var several: Set<Int>
    /// An open question's text.
    public var text: String

    public init(picked: Int? = nil, text: String = "", several: Set<Int> = []) {
        self.several = several
        self.picked = picked
        self.text = text
    }

    /// Nothing picked, the open question's field holding what the asker put there; a question with pictures
    /// arrives with its recommended option picked (AskPics, AskPicsPhone), so Answer takes it at once.
    public init(_ prompt: NativeQuestionPrompt) {
        self.init(picked: prompt.hasPictures ? prompt.options.first(where: \.recommended)?.number : nil, text: prompt.prefill)
    }
}

extension NativeQuestionPicks {
    /// The picks once `prompt` arrives again, `preselected` being the recommended option a question with pictures opened
    /// with while the person hasn't picked themselves: if every picture failed and it is now an ordinary list, that
    /// pick goes (a list is never preselected). Anything the person chose stays.
    public static func settling(_ picks: NativeQuestionPicks, preselected: Int?, prompt: NativeQuestionPrompt) -> NativeQuestionPicks {
        guard !prompt.hasPictures, let preselected, picks.picked == preselected else { return picks }
        var next = picks
        next.picked = nil
        return next
    }
}

extension NativeQuestionPrompt {
    /// `picks` with `number` picked or unpicked: a pick past the asker's maximum does nothing.
    public func toggled(_ number: Int, in picks: NativeQuestionPicks) -> NativeQuestionPicks {
        var next = picks
        if next.several.remove(number) == nil, next.several.count < (multiple?.maximum ?? options.count) {
            next.several.insert(number)
        }
        return next
    }
}

/// What is half chosen for one question: kept outside the panel, so hiding it or building the screen again keeps it.
public struct NativeQuestionDraft: Equatable, Sendable {
    public var picks: NativeQuestionPicks
    /// The recommended option a picture question opened with, until the person picks (`NativeQuestionPicks.settling`).
    public var preselected: Int?

    public init(_ prompt: NativeQuestionPrompt) {
        picks = NativeQuestionPicks(prompt)
        preselected = picks.picked
    }
}

/// An answer the picks make.
public enum NativeQuestionAnswer: Equatable, Sendable {
    /// An option, exactly as offered.
    case option(NativeQuestionOption)
    /// The person's own words, in an open question's field.
    case words(String)
    /// Several options exactly as offered, and the person's words beside them where the asker takes them.
    case options([NativeQuestionOption], words: String?)
    /// No answer: the asker hears the person didn't answer (pi's dialog, cancelled).
    case skip
}

extension NativeQuestionPrompt {
    /// The answer `picks` make, nil while there is none: nothing picked, an open question still
    /// empty, or a question that cannot be answered here.
    public func answer(_ picks: NativeQuestionPicks) -> NativeQuestionAnswer? {
        guard blocked == nil else { return nil }
        if let multiple {
            let text = allowsText ? picks.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let chosen = options.filter { picks.several.contains($0.number) }
            if chosen.isEmpty { return text.isEmpty ? nil : .words(text) }
            return multiple.takes(chosen.count) ? .options(chosen, words: text.isEmpty ? nil : text) : nil
        }
        // Typed words win over a pick (the field clears the pick as it is typed in).
        if allowsText {
            let text = picks.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return .words(text) }
        }
        if kind == .open {
            // An editor's answer is the text as typed; an input's, trimmed.
            let text = picks.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : .words(reply == .editor ? picks.text : text)
        }
        guard let picked = picks.picked, let option = options.first(where: { $0.number == picked }) else { return nil }
        return .option(option)
    }

    /// What pi's dialog gets for `answer`; nil for an answer the dialog cannot take.
    public func dialogAnswer(_ answer: NativeQuestionAnswer) -> NativeDialogAnswer? {
        switch (reply, answer) {
        case (_, .skip): return .cancel
        case (.select, .option(let option)): return .select(value: option.value)
        case (.confirm, .option(let option)): return .confirm(value: option.number == 1)
        case (.input, .words(let text)): return .input(value: text)
        case (.input, .option(let option)) where allowsText: return .input(value: option.value)
        case (.editor, .words(let text)): return .editor(value: text)
        case (.select, .options(let chosen, let text)), (.input, .options(let chosen, let text)):
            return multiple == nil ? nil : .choices(values: chosen.map(\.value), text: text)
        default: return nil
        }
    }
}

// MARK: Keys

/// A key the dock answers (QuestionStates › Keyboard): 1–9 pick (the number after a choice's
/// options goes to its field), ↩ answers, Esc hides or shows.
public enum NativeQuestionKey: Equatable, Sendable {
    case number(Int)
    case answer
    case escape
}

/// What a key does to the dock.
public enum NativeQuestionKeyAction: Equatable, Sendable {
    /// Pick that option (moving the pick).
    case pick(Int)
    /// Pick or unpick that option, where several can be picked.
    case toggle(Int)
    /// Pick and answer at once: a yes or a no.
    case pickAndAnswer(Int)
    /// The number after the options, where the asker takes words: its field takes the keyboard.
    case type
    case answer
    case hide
    case show
    /// Not the dock's: the key goes on (typing in a field, a number with no option).
    case pass
}

extension NativeQuestionPrompt {
    /// What `key` does. `hidden`: the dock is folded to its line. `editing`: one of the dock's
    /// fields has the keyboard, so numbers type. `enabled`: the host takes answers.
    public func action(for key: NativeQuestionKey, picks: NativeQuestionPicks, hidden: Bool, editing: Bool,
                       enabled: Bool = true) -> NativeQuestionKeyAction {
        switch key {
        case .escape:
            return hidden ? .show : .hide
        case _ where hidden:
            return .pass
        case .answer:
            return enabled && answer(picks) != nil ? .answer : .pass
        case .number(let number):
            guard !editing, enabled, blocked == nil else { return .pass }
            if options.contains(where: { $0.number == number }) {
                return multiple != nil ? .toggle(number) : kind == .yesNo ? .pickAndAnswer(number) : .pick(number)
            }
            return allowsText && number == options.count + 1 ? .type : .pass
        }
    }
}
