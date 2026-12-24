import Foundation
import ShepherdProtocol
import ShepherdRemote

extension RPCMessage {
    /// Its text blocks, in order.
    var texts: [String] { content.compactMap { if case .text(let text) = $0 { text } else { nil } } }
}

/// The record of pi's questions (QuestionAnswered): once a question ends (answered, dismissed,
/// or its timeout passed), the thread keeps it where pi asked, as a row of role "question". pi's
/// session holds no UI dialogs, so the host keeps them per pi session beside the origins
/// (`ThreadOriginStore`) and places them into pi's history on every refresh.
extension RPCThreadState {
    /// Records how `dialog` ended: `answer` is what the user sent, nil when its timeout passed.
    /// A question that could not be shown here (over the size limit), or one asked in the session
    /// before this one, is not recorded.
    func recordQuestion(_ dialog: NativeThreadDialog, answer: NativeDialogAnswer?) {
        // Asked before the session changed (`/new`, `/resume`), it belongs to the one it left.
        guard let asked = askedAt.removeValue(forKey: dialog.id), dialog.unavailable == nil else { return }
        let now = Date().timeIntervalSince1970 * 1000
        var record = NativeQuestionRecord(kind: dialog.kind, question: Self.clippedText(dialog.title), outcome: .expired,
                                          askedAt: asked)
        switch answer {
        case .select(let value), .editor(let value):
            record.outcome = .answered
            record.answer = Self.clippedText(value)
        case .input(let value):
            // A picked option shows as its name, never the text the dock offered it as.
            record.outcome = .answered
            record.answer = Self.clippedText(NativeQuestionOption.recorded(value, for: dialog))
        case .confirm(let value):
            record.outcome = .answered
            record.confirmed = value
        case .choices(let values, let text):
            // Each picked option by its name, as one pick shows, then the person's words.
            record.outcome = .answered
            let names = NativeQuestionOption.options(values).map(\.title) + [text].compactMap { $0 }
            record.answer = Self.clippedText(names.joined(separator: ", "))
        case .cancel:
            record.outcome = .dismissed
        case nil:
            record.outcome = .expired
        }
        // A timeout ended it when pi gave up, which is where pi carried on.
        let ended = answer == nil ? dialog.timeout.map { record.askedAt + $0 } ?? now : now
        let question = ThreadOriginStore.Question(id: dialog.id, record: record, endedAt: min(ended, now))
        keepOriginChange(.question(question))
        live.removeAll { $0.kind == .question(dialog.id) }
        live.append(LiveItem(kind: .question(dialog.id), value: Self.message(question), raw: nil, ended: true))
    }

    /// A question's row: "q:<dialog id>", stamped when it ended.
    static func message(_ question: ThreadOriginStore.Question) -> NativeThreadMessage {
        NativeThreadMessage(entryID: "q:\(question.id)", role: "question", blocks: [], timestamp: question.endedAt,
                            question: question.record)
    }

    /// pi's history with the session's questions placed where pi asked them: each before the
    /// first message that started once the question ended (a tool call counts from its
    /// start), so it lands after the call that asked it and before pi's next reply, where the
    /// live thread showed it. A question from before a compaction's kept messages went with
    /// what was summarized.
    static func interleave(_ questions: [ThreadOriginStore.Question], into history: [NativeThreadMessage]) -> [NativeThreadMessage] {
        interleave(questions.map { (at: $0.endedAt, row: message($0)) }, into: history)
    }

    /// The same placement for any rows the host keeps beside pi's history: each `row` goes
    /// where the thread showed it at `at` (ms). `afterEarlierRows`: `history` continues rows that
    /// came before it, so a record ahead of its first row is not one a compaction left behind.
    static func interleave(_ rows: [(at: Double, row: NativeThreadMessage)], into history: [NativeThreadMessage],
                           afterEarlierRows: Bool = false) -> [NativeThreadMessage] {
        guard !rows.isEmpty else { return history }
        let ordered = rows.sorted { $0.at < $1.at }
        let compacted = history.contains { $0.role == "compactionSummary" }
        var result: [NativeThreadMessage] = []
        result.reserveCapacity(history.count + ordered.count)
        var next = 0
        var placedAny = afterEarlierRows
        for row in history {
            if let start = rowStart(row) {
                while next < ordered.count, ordered[next].at <= start {
                    if placedAny || !compacted { result.append(ordered[next].row) }
                    next += 1
                }
            }
            result.append(row)
            placedAny = true
        }
        while next < ordered.count {
            result.append(ordered[next].row)
            next += 1
        }
        return result
    }

    /// Text a record keeps: up to the thread's per-message limit (or `limit` bytes), without
    /// copying the discarded tail or splitting a UTF-8 scalar.
    static func clippedText(_ text: String, limit: Int = textLimit) -> String {
        let raw = text.utf8
        guard raw.count > limit else { return text }
        var end = raw.index(raw.startIndex, offsetBy: limit)
        while end > raw.startIndex, raw[end] & 0xC0 == 0x80 { end = raw.index(before: end) }
        return String(decoding: raw[..<end], as: UTF8.self)
    }

    /// The last `limit` bytes of a text, without splitting a UTF-8 scalar.
    static func clippedTail(_ text: String, limit: Int) -> String {
        let raw = text.utf8
        guard raw.count > limit else { return text }
        var start = raw.index(raw.endIndex, offsetBy: -limit)
        while start < raw.endIndex, raw[start] & 0xC0 == 0x80 { start = raw.index(after: start) }
        return String(decoding: raw[start...], as: UTF8.self)
    }

    /// A text's start and end within `limit` bytes, with a line between them saying how much was left out. Most of the room
    /// goes to the end; a limit too small for both keeps the end alone.
    static func clippedMiddle(_ text: String, limit: Int) -> String {
        let total = text.utf8.count
        guard total > limit else { return text }
        func note(_ bytes: Int) -> String { "\n[... \((bytes + 1023) / 1024) KB left out ...]\n" }
        // No later note is longer than one that counts the whole text.
        let room = limit - note(total).utf8.count
        guard room > 0 else { return clippedTail(text, limit: limit) }
        let head = clippedText(text, limit: min(shellHeadBytes, room / 4))
        let tail = clippedTail(text, limit: room - head.utf8.count)
        return head + note(total - head.utf8.count - tail.utf8.count) + tail
    }

    /// The most of a shell result's start a clipped row keeps.
    static let shellHeadBytes = 4 * 1024
    /// The most output a running command's row carries.
    static let runningOutputBytes = 4 * 1024
}
