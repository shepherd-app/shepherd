import Foundation
import ShepherdProtocol

// Pure derivations shared by the desktop and iOS native views. Nothing here
// touches the store, the protocol, or the extension: it only reads a snapshot's
// messages and turns them into row and duration text.

/// Where a tool call stands.
public enum NativeToolRow {
    public enum State: Equatable, Sendable { case running, done, failed }
}

public struct NativeDiffStat: Equatable, Sendable {
    public var added: Int
    public var removed: Int
    public var blocks: Int
    public init(added: Int, removed: Int, blocks: Int) {
        self.added = added; self.removed = removed; self.blocks = blocks
    }

    /// Line counts per edit as a multiset difference: lines that only disappear
    /// count as removed, lines that only appear count as added. Moved lines cancel.
    public init(edits: [(old: String, new: String)]) {
        var added = 0, removed = 0
        for edit in edits {
            var counts: [Substring: Int] = [:]
            func lines(_ text: String) -> [Substring] { text.isEmpty ? [] : text.split(separator: "\n", omittingEmptySubsequences: false) }
            for line in lines(edit.old) { counts[line, default: 0] += 1 }
            for line in lines(edit.new) { counts[line, default: 0] -= 1 }
            for value in counts.values { if value > 0 { removed += value } else { added -= value } }
        }
        self.init(added: added, removed: removed, blocks: edits.count)
    }
}

/// Files the agent's current turn has edited or written (as the tool calls named them), for
/// the review pane's "being edited" dots. Empty when the agent is not running.
public func nativeTouchedPaths(_ messages: [NativeThreadMessage], running: Bool) -> Set<String> {
    guard running else { return [] }
    // A steer is part of the turn it steered.
    let turn = messages.lastIndex { $0.role == "user" && $0.origin != .steered }.map { messages.index(after: $0) } ?? messages.startIndex
    var paths: Set<String> = []
    for message in messages[turn...] where message.toolName == "edit" || message.toolName == "write" {
        guard let data = message.argumentsText?.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = args["path"] as? String, !path.isEmpty else { continue }
        paths.insert(path)
    }
    return paths
}

/// "+58 −41" with a true minus sign: the one spelling of a DiffStat as text.
public func nativeDiffText(added: Int, removed: Int) -> String {
    "+\(added) \u{2212}\(removed)"
}

/// "10.2s" under a minute (integers while live), then "1m 04s", then "1h 02m".
public func nativeDurationText(_ seconds: Double, live: Bool = false) -> String {
    let seconds = max(0, seconds)
    if seconds < 60 {
        if live { return "\(Int(seconds))s" }
        let text = String(format: "%.1f", seconds)
        return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + "s"
    }
    let whole = Int(reportedCount: seconds) ?? 0
    if whole < 3600 { return String(format: "%dm %02ds", whole / 60, whole % 60) }
    return String(format: "%ldh %02ldm", whole / 3600, (whole % 3600) / 60)
}

/// Consecutive non-user messages form one agent turn. A user message pi read mid-run (a steer)
/// stays inside the agent turn it steered (`nativeTurns`).
public struct NativeTurn: Identifiable, Equatable, Sendable {
    public var id: String
    public var isUser: Bool
    public var messages: [NativeThreadMessage]

    public init(id: String, isUser: Bool, messages: [NativeThreadMessage]) {
        self.id = id
        self.isUser = isUser
        self.messages = messages
    }

    /// A user turn from the queue: how many queued messages it carries ("From the queue · 2").
    /// nil for a message the user sent straight to pi.
    public var fromQueue: Int? {
        guard isUser else { return nil }
        let counts = messages.compactMap { $0.origin?.parts?.count }
        return counts.isEmpty ? nil : counts.reduce(0, +)
    }

    /// A user turn's bubbles: one per message, or one per part of a message the queue
    /// delivered (each with the time it was sent).
    public var bubbles: [NativeUserBubble] {
        guard isUser else { return [] }
        return messages.flatMap(nativeUserBubbles)
    }

    /// A user turn's blocks: its bubbles with adjacent agent messages as one card each.
    public var blocks: [NativeUserBlock] {
        guard isUser else { return [] }
        return nativeUserBlocks(bubbles)
    }
}

/// One bubble of a user turn: a message, or one queued message inside a delivered one.
public struct NativeUserBubble: Equatable, Identifiable, Sendable {
    public var id: String
    public var text: String
    /// When it was sent (ms): a queued part's own time, else pi's timestamp.
    public var sentAt: Double?
    public var images: Int
    /// A send pi has not read yet (the host's pending row, or a client echo).
    public var pending: Bool
    /// The design references the user sent with it here (`NativeThreadMessage.designReferences`):
    /// a client that draws them as chips takes `DesignReferenceFence.humanLine` off `text`; one
    /// that doesn't shows the line.
    public var references: [DesignReferenceRecord] = []
    /// The page elements it carries (`NativeThreadMessage.browserElements`). No board draws them
    /// as a chip on a sent bubble (the user's decision, 2026-09-29), so `text` keeps
    /// `BrowserElementFence.humanLine` in full, as if no client drew a chip for them.
    public var elements: [BrowserElement] = []
    /// The images it carries, when the host names every one of them (`images` is how many it carried either way): a client
    /// that can draw them fetches each (`NativeThreadImages`), and any other keeps the "Image" chips.
    public var imageRefs: [NativeImageRef] = []
    /// The skill or prompt template it was sent as: `text` is then only the words the user typed
    /// after the command, and the command's own text is behind its line (SentCommandsA).
    public var command: NativeSentCommand?
    /// The store captured this send and the host has not answered it yet (`NativeThreadMessage.sendingStatus`):
    /// a client says so under it (`NativeThreadSubmission.sendingNote`). Also `pending`.
    public var sending = false
    /// A screen capture's message (its text starts with `[capture `), read once here: clients draw
    /// it as a capture card with the note under it instead of the block.
    public var capture: NativeCaptureCard?
    /// Nonempty replaces this bubble's text with ordered worker cards. The bubble ID is
    /// the batch UUID; text remains the full prompt for clients without a card renderer.
    public var workReports: [NativeWorkReport] = []
    /// Set replaces this bubble's text with another agent's card. Text remains the full
    /// delivered message for clients without a card renderer.
    public var agentMessage: NativeAgentMessageContent? = nil
}

/// One block of a user turn as the thread draws it: a bubble, or a card of the adjacent
/// agent messages the turn carries.
public enum NativeUserBlock: Equatable, Sendable, Identifiable {
    case bubble(NativeUserBubble)
    case agents(id: String, messages: [NativeAgentMessageItem], sentAt: Double?)

    public var id: String {
        switch self {
        case .bubble(let bubble): bubble.id
        case .agents(let id, _, _): id
        }
    }
}

/// Bubbles in order, with each run of adjacent agent messages as one card. A turn with no
/// agent message comes back as its bubbles alone.
public func nativeUserBlocks(_ bubbles: [NativeUserBubble]) -> [NativeUserBlock] {
    var blocks: [NativeUserBlock] = []
    var run: [NativeAgentMessageItem] = []
    var runSentAt: Double?
    func close() {
        guard let first = run.first else { return }
        blocks.append(.agents(id: first.id, messages: run, sentAt: runSentAt))
        run = []
        runSentAt = nil
    }
    for bubble in bubbles {
        guard let agent = bubble.agentMessage else {
            close()
            blocks.append(.bubble(bubble))
            continue
        }
        if run.isEmpty { runSentAt = bubble.sentAt }
        run.append(NativeAgentMessageItem(id: bubble.id, content: agent))
    }
    close()
    return blocks
}

extension NativeThreadMessage {
    /// A send this client captured that the host has not accepted: the thread draws it as "Sending…" in the place its
    /// accepted echo (`pending:<id>`, "pending" or "queued") then takes over.
    public static let sendingStatus = "sending"
}

extension NativeThreadSubmission {
    /// What stands under a send that is still waiting for the host.
    public static let sendingNote = "Sending…"
}

extension NativeTurn {
    /// The note under a user turn's last bubble: "Sending…" while the host has not accepted it.
    public var sendingNote: String? { bubbles.last?.sending == true ? NativeThreadSubmission.sendingNote : nil }
}

/// A skill or prompt template the user sent with `/skill:name` or `/name`, which pi expanded
/// before the thread saw it. A skill's block names itself in pi's history; a template's name only
/// the host remembers (`NativeThreadMessage.typedCommand`).
public struct NativeSentCommand: Equatable, Sendable {
    public enum Kind: Sendable { case skill, prompt }
    public var kind: Kind
    public var name: String
    /// The skill's SKILL.md, where pi read it (on the agent's host).
    public var location: String?
    /// What pi sent in the command's place: the skill's body, or the filled-in template.
    public var text: String
    /// What the user wrote after the command; empty when they sent it alone.
    public var words: String
    /// Additional attachment cards in the same message. Only the first carries the user's words.
    public private(set) var additionalSkills: [NativeSentCommand] = []

    /// The command as it was typed, to send again.
    public var typed: String { (["/" + (kind == .skill ? "skill:" : "") + name, words].filter { !$0.isEmpty }).joined(separator: " ") }

    /// "SKILL.md · 6.1k chars", or "38 lines" for a template.
    public var meta: String {
        let count = text.count
        let chars = count < 1000 ? "\(count) chars" : String(format: "%.1fk chars", Double(count) / 1000)
        if kind == .skill { return "SKILL.md · " + chars }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).count
        return lines == 1 ? "1 line" : "\(lines) lines"
    }

    /// pi's skill block (`parseSkillBlock` in pi's agent-session), else the template `typed`
    /// expanded to `text`, else nil: a message the user wrote out in full.
    public static func parse(_ text: String, typed: String?) -> NativeSentCommand? {
        var remainder = text[...]
        if var first = skill(&remainder) {
            var names: Set<String> = [first.name]
            while let next = skill(&remainder) {
                if names.insert(next.name).inserted { first.additionalSkills.append(next) }
            }
            first.words = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            return first
        }
        guard let typed, typed.hasPrefix("/"), !typed.hasPrefix("/skill:"), typed != text else { return nil }
        let body = typed.dropFirst()
        let name = body.prefix { !$0.isWhitespace }
        guard !name.isEmpty else { return nil }
        let words = body.dropFirst(name.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return NativeSentCommand(kind: .prompt, name: String(name), location: nil, text: text, words: words)
    }

    /// pi's skill block, read as pi's `parseSkillBlock` does: `<skill name="…" location="…">`, a
    /// line break, the body, the first `\n</skill>` that ends the text or is followed by a blank
    /// line and the user's words.
    private static func skill(_ text: inout Substring) -> NativeSentCommand? {
        let open = "<skill name=\"", between = "\" location=\"", head = "\">\n", close = "\n</skill>"
        guard text.hasPrefix(open) else { return nil }
        let afterOpen = text.dropFirst(open.count)
        guard let nameEnd = afterOpen.range(of: between) else { return nil }
        let name = afterOpen[..<nameEnd.lowerBound]
        let afterName = afterOpen[nameEnd.upperBound...]
        guard let locationEnd = afterName.range(of: head) else { return nil }
        let location = afterName[..<locationEnd.lowerBound]
        guard !name.isEmpty, !name.contains("\""), !location.isEmpty, !location.contains("\"") else { return nil }
        let rest = afterName[locationEnd.upperBound...]
        var from = rest.startIndex
        while let found = rest.range(of: close, range: from..<rest.endIndex) {
            let after = rest[found.upperBound...]
            if after.isEmpty || (after.hasPrefix("\n\n") && after.count > 2) {
                // pi's own first line, not the skill's.
                var body = rest[..<found.lowerBound]
                if body.hasPrefix("References are relative to "), let line = body.range(of: "\n\n") { body = body[line.upperBound...] }
                text = after.drop(while: { $0.isWhitespace })
                return NativeSentCommand(kind: .skill, name: String(name), location: String(location), text: String(body), words: "")
            }
            from = found.upperBound
        }
        return nil
    }
}

public func nativeUserBubbles(_ message: NativeThreadMessage) -> [NativeUserBubble] {
    let sending = message.status == NativeThreadMessage.sendingStatus
    let pending = message.status == "pending" || message.status == "queued" || sending
    let references = message.designReferences ?? []
    let elements = message.browserElements ?? []
    let text = message.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n")
    if let batch = message.workReportBatch {
        let reports = message.workReports
        if !reports.isEmpty {
            return [NativeUserBubble(id: batch.id.uuidString, text: text, sentAt: message.timestamp, images: 0,
                                     pending: pending, workReports: reports)]
        }
    }
    // Only the host's structured record makes a card, never the words: a person's paste
    // of the same text carries none and falls through to a plain bubble below.
    if let delivered = message.agentMessage {
        let agent = NativeAgentMessageContent(delivered)
        // The operation survives the pending row and pi's saved message both, so the card
        // keeps its identity (and its open state) from the queue into history.
        let id = message.operationID?.uuidString ?? message.entryID
        return [NativeUserBubble(id: id, text: text, sentAt: message.timestamp, images: 0,
                                 pending: pending, agentMessage: agent)]
    }
    // pi expands a command over the whole message, so one sent from the queue is one bubble too:
    // its part holds what was typed, not what pi read.
    let command = message.role == "user" ? NativeSentCommand.parse(text, typed: message.typedCommand) : nil
    if command == nil, let parts = message.origin?.parts, !parts.isEmpty {
        // The references go with the part that says so, else the last; elements go with the last
        // (a message carrying them is delivered alone).
        let line = DesignReferenceFence.humanLine(count: references.count)
        let carrier = references.isEmpty ? nil : parts.lastIndex { $0.text.hasSuffix(line) } ?? parts.count - 1
        // The message's images in the order its parts carried them; only when they add up.
        var refs = message.blocks.compactMap(\.image)
        let everyOneNamed = refs.count == message.blocks.count { $0.kind == .unsupportedImage } && refs.count == parts.reduce(0) { $0 + $1.images }
        return parts.enumerated().map { index, part in
            let last = index == parts.count - 1
            let mine = everyOneNamed ? Array(refs.prefix(part.images)) : []
            if everyOneNamed { refs.removeFirst(min(part.images, refs.count)) }
            return NativeUserBubble(id: "\(message.entryID)/\(index)", text: part.text, sentAt: part.sentAt,
                                    images: part.images, pending: pending, references: index == carrier ? references : [],
                                    elements: last ? elements : [], imageRefs: mine, sending: sending,
                                    capture: NativeCaptureCard.parse(part.text))
        }
    }
    let images = message.blocks.count { $0.kind == .unsupportedImage }
    let refs = message.blocks.compactMap(\.image)
    return [NativeUserBubble(id: message.entryID, text: command?.words ?? text, sentAt: message.origin?.parts?.first?.sentAt ?? message.timestamp,
                             images: images, pending: pending, references: references,
                             elements: elements, imageRefs: refs.count == images ? refs : [], command: command, sending: sending,
                             capture: command == nil ? NativeCaptureCard.parse(text) : nil)]
}

/// Turns keep their identity while pi persists them: a user turn is its first message (or the
/// optimistic echo it replaced, through `aliases`), and a reply is the user turn it answers,
/// so the live reply and its saved copy are one view. A reply with no user turn above it (the
/// start of a paged history) is its first message.
///
/// A steer stays inside the reply it steered, where pi read it (the host marks it `.steered`,
/// and remembers that across relaunches). The reply keeps one footer and one changes card. A
/// user message after a tool result is not taken for one: a tool can end pi's run itself.
public func nativeTurns(_ messages: [NativeThreadMessage], aliases: [String: String] = [:]) -> [NativeTurn] {
    nativeTurns(messages, aliases: aliases, tailEntryID: messages.last?.entryID)
}

func nativeTurns(_ messages: [NativeThreadMessage], aliases: [String: String], tailEntryID: String?) -> [NativeTurn] {
    var turns: [NativeTurn] = []
    // pi's system entries (prompt-section updates) and blank messages have nothing to read; kept,
    // they render as stray notes and stretch the turn's duration to the next system update.
    // User messages always stay: they are the turn boundaries. So does finished thinking the
    // host timed, though the model shared none of it: it reads "Thought for Ns". And the thread's
    // last message thinking now with nothing shared yet: it is the live "Thinking…"
    // (ResponseVisibility › A), the model's own thinking event, not the wait before any.
    for message in messages where message.role == "user" || message.compaction != nil || message.question != nil || (message.role != "system" && (message.toolName != nil
        || message.role == "toolResult" || message.truncated || message.status == "error" || message.status == "aborted"
        || message.blocks.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || $0.kind == .unsupportedImage }
        || (message.status == "streaming" && message.blocks.last?.kind == .thinking && tailEntryID != nil && message.entryID == tailEntryID)
        || (message.status != "streaming" && nativeThoughtIsTimed(message.thinkingSeconds) && message.blocks.contains { $0.kind == .thinking }))) {
        let isUser = message.role == "user"
        if isUser, message.origin == .steered, let last = turns.last, !last.isUser {
            turns[turns.count - 1].messages.append(message)
            continue
        }
        if let last = turns.last, last.isUser == isUser {
            turns[turns.count - 1].messages.append(message)
        } else {
            let id = isUser ? aliases[message.entryID] ?? message.entryID
                : turns.last.map { $0.id + "/reply" } ?? message.entryID
            turns.append(NativeTurn(id: id, isUser: isUser, messages: [message]))
        }
    }
    return turns
}

// MARK: Subagent cards

/// The four card states. `running` covers queued; every non-complete terminal state
/// (failed/stopped/rejected) renders as failed, since all of them end without a result.
/// `asked` is a child that put a question to its parent and waits for the answer. It is never
/// waiting on the user: only a thread's own question asks for the user's attention.
public enum NativeSubagentState: Equatable, Sendable { case running, asked, done, failed }

public func nativeSubagentState(_ run: ChildRun) -> NativeSubagentState {
    if run.needsAttention { return .asked }
    switch run.state {
    case "running", "queued": return .running
    case "complete": return .done
    default: return run.isTerminal ? .failed : .running
    }
}

/// A turn's subagents placed where their spawn calls were: `byToolCall` keys the cards that
/// replace their `shepherd_child_start` row; `trailing` are the turn's cards with no matching
/// row (rendered after the turn's last item).
public struct NativeSubagentPlacement: Equatable, Sendable {
    public var byToolCall: [String: [ChildRun]] = [:]
    public var trailing: [ChildRun] = []
    public init(byToolCall: [String: [ChildRun]] = [:], trailing: [ChildRun] = []) {
        self.byToolCall = byToolCall
        self.trailing = trailing
    }
    public var all: [ChildRun] { byToolCall.values.flatMap { $0 } + trailing }
    public var isEmpty: Bool { byToolCall.isEmpty && trailing.isEmpty }
}

/// Every subagent belongs to the turn whose tool rows contain its spawn call. An unloaded
/// or unknown spawn has no transcript placement; the tray and inspector still expose the run.
/// Assigning it to the latest reply would move old records whenever another turn arrives.
public func nativeSubagentPlacements(_ subagents: [ChildRun], turns: [NativeTurn]) -> [String: NativeSubagentPlacement] {
    var placements: [String: NativeSubagentPlacement] = [:]
    var owner: [String: String] = [:]
    for turn in turns where !turn.isUser {
        for id in turn.messages.compactMap(\.toolCallID) { owner[id] = turn.id }
    }
    for run in subagents {
        if let id = run.toolCallID, let turnID = owner[id] {
            placements[turnID, default: NativeSubagentPlacement()].byToolCall[id, default: []].append(run)
        }
    }
    return placements
}

/// "922k" / "1.6m" lower-case, as the board writes token counts.
public func nativeCompactTokens(_ tokens: Int) -> String {
    NativeGoal.compactTokens(tokens).lowercased()
}

/// "37m 21s" style durations for card headers and "37m" for sidebar rows. Live runs count
/// from `startedAt` to now; finished runs freeze at `endedAt`.
public func nativeSubagentElapsed(_ run: ChildRun, now: Date) -> Double? {
    guard let started = run.startedAt else { return nil }
    let end = run.isTerminal ? (run.endedAt ?? started) : now.timeIntervalSince1970 * 1000
    return max(0, (end - started) / 1000)
}

/// A run's short duration, in a row or the sidebar's right slot: "37m", "48s", "2h".
public func nativeSubagentShortDuration(_ seconds: Double) -> String {
    let whole = Int(reportedCount: seconds) ?? 0
    switch whole {
    case ..<60: return "\(whole)s"
    case ..<3600: return "\(whole / 60)m"
    default: return "\(whole / 3600)h"
    }
}

// MARK: Spawn groups

/// True when a spawn group has finished: every run terminal and none still waiting on its parent's answer.
public func nativeSubagentGroupIsTerminal(_ runs: [ChildRun]) -> Bool {
    !runs.isEmpty && runs.allSatisfy { $0.isTerminal && !$0.needsAttention }
}

/// First sentence of `text`, tail-truncated with an ellipsis at `limit` characters.
public func nativeFirstSentence(_ text: String, limit: Int = 72) -> String {
    let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    var sentence = Substring(flat)
    var cursor = flat.startIndex
    while let end = flat[cursor...].firstIndex(where: { ".!?".contains($0) }) {
        let after = flat.index(after: end)
        // "v1.2 shipped." ends at the second period: punctuation must precede a space or the end.
        if after == flat.endIndex || flat[after].isWhitespace { sentence = flat[...end]; break }
        cursor = after
    }
    guard sentence.count > limit else { return String(sentence) }
    return String(sentence.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
}

/// Sibling runs of `runID` in spawn order (the group that shares its spawn turn, else all),
/// for the inspector's ‹ › stepping and "3 of 3".
public func nativeSubagentSiblings(of runID: String, in subagents: [ChildRun], turns: [NativeTurn]) -> [ChildRun] {
    let placements = nativeSubagentPlacements(subagents, turns: turns)
    let group = placements.values.first { $0.all.contains { $0.runID == runID } }?.all ?? subagents
    return group.sorted { ($0.startedAt ?? 0) < ($1.startedAt ?? 0) }
}

/// "11:09 AM" from milliseconds since epoch; `meridiem: false` gives the board's bare "11:09"
/// (inspector header, from-parent captions).
public func nativeClockText(_ milliseconds: Double, meridiem: Bool = true, timeZone: TimeZone = .current) -> String {
    // Foundation reuses the format style's ICU formatter across rows and threads; the locale and
    // calendar are built once, not per bubble per render.
    let format: Date.FormatString = meridiem
        ? "\(hour: .defaultDigits(clock: .twelveHour, hourCycle: .oneBased)):\(minute: .twoDigits) \(dayPeriod: .standard(.abbreviated))"
        : "\(hour: .defaultDigits(clock: .twelveHour, hourCycle: .oneBased)):\(minute: .twoDigits)"
    return Date(timeIntervalSince1970: milliseconds / 1000).formatted(.verbatim(
        format, locale: nativeClockLocale, timeZone: timeZone, calendar: nativeClockCalendar))
}

private let nativeClockLocale = Locale(identifier: "en_US_POSIX")
private let nativeClockCalendar = Calendar(identifier: .gregorian)

/// Turn footer time slot: "11:09 AM · 45m 12s" from the user message that opened the turn
/// to the turn's last message. nil when pi gave no timestamps.
public func nativeTurnTimeText(startedAt: Double?, endedAt: Double?) -> String? {
    guard let startedAt else { return nil }
    var parts = [nativeClockText(startedAt)]
    if let endedAt, endedAt - startedAt >= 1000 { parts.append(nativeDurationText((endedAt - startedAt) / 1000, live: true)) }
    return parts.joined(separator: " · ")
}

/// One automatic history page per visit to the top, one more for each upward gesture once that
/// page has landed and left the top in view, and a few to fill a thread too short to leave
/// its tail. A failed or unchanged cursor is not retried by layout or polling; a new session
/// starts a fresh paging history.
@MainActor
public final class NativeHistoryPaging {
    public var visible = false

    /// Layout can hide and reveal the sentinel while prepending. Only another scroll away
    /// from it opens a new visit, never those transient visibility changes.
    public func beginScroll() {
        if !visible { loadedThisVisit = false }
    }

    /// A finger or a wheel starts a new gesture, which may move up once (`scrolledUp`).
    public func beginGesture() { upwardTaken = false }

    /// The gesture moves up. True when that opens a new visit: the top is still in view and the
    /// page it took has landed, so the cursor moved past the one asked for. The caller then asks
    /// again with `takeRequest`.
    @discardableResult
    public func scrolledUp() -> Bool {
        guard canOpenVisit, !upwardTaken else { return false }
        upwardTaken = true
        loadedThisVisit = false
        return true
    }

    private var canOpenVisit: Bool { visible && loadedThisVisit && latestCursor != nil && latestCursor != attemptedCursor }

    /// Ticks of a wheel with no scroll phase this close together are one gesture.
    public static let wheelBurst = Duration.milliseconds(350)

    /// Such a tick. True when it is the first of its gesture to move up and a new visit may open;
    /// the caller then waits out the gesture (`afterWheelBurst`) before `scrolledUp`, so that a
    /// page does not land under the ticks still coming.
    public func wheelTick(upward: Bool, at now: ContinuousClock.Instant) -> Bool {
        if lastTick.map({ $0.duration(to: now) > Self.wheelBurst }) ?? true {
            beginGesture()
            burstMovedUp = false
        }
        lastTick = now
        guard upward, !burstMovedUp else { return false }
        burstMovedUp = true
        return canOpenVisit
    }

    /// Runs `ask` once the wheel has been still for `wheelBurst`.
    public func afterWheelBurst(_ ask: @escaping @MainActor () -> Void) {
        burstEnd?.cancel()
        burstEnd = Task { [weak self] in
            while let end = self?.lastTick?.advanced(by: Self.wheelBurst), end > .now {
                do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            }
            guard !Task.isCancelled else { return }
            ask()
        }
    }
    private var session: String?
    private var attemptedCursor: String?
    /// Apart from `attemptedCursor`: a fill that failed leaves the reader's own visit to try that page.
    private var filledCursor: String?
    private var loadedThisVisit = false
    private var filled = 0
    private var lostCursor: String?
    private var lostFills = 0
    private var latestCursor: String?
    private var upwardTaken = false
    private var lastTick: ContinuousClock.Instant?
    private var burstMovedUp = false
    private var burstEnd: Task<Void, Never>?

    /// Pages a thread may take to fill its window.
    public static let fillLimit = 5
    /// Fills of one page that may get nothing before a returning connection stops asking again.
    public static let lostFillLimit = 3
    /// How long a view waits before a fill, for the rows it now holds to be laid out and measured.
    public static let fillSettle = Duration.milliseconds(100)

    public init() {}

    public func takeRequest(session: String?, cursor: String?, enabled: Bool) -> Bool {
        follow(session)
        latestCursor = cursor
        guard enabled, visible, !loadedThisVisit, let cursor, cursor != attemptedCursor else { return false }
        attemptedCursor = cursor
        loadedThisVisit = true
        return true
    }

    /// A page for a following thread that cannot detach (`NativeScrollProbe.cannotDetach`), which
    /// would otherwise never reach its history. It does not spend the visit to the top.
    public func takeFill(session: String?, cursor: String?, enabled: Bool) -> Bool {
        follow(session)
        guard enabled, filled < Self.fillLimit, let cursor, cursor != filledCursor else { return false }
        filledCursor = cursor
        filled += 1
        return true
    }

    /// The store is live again: a fill it dropped or that failed may be asked once more. `cursor` still being
    /// the one asked for means it got no page, so it does not count toward `fillLimit`. A fill that times out
    /// takes its connection with it, so a page that keeps getting nothing stops at `lostFillLimit`.
    public func retryFill(cursor: String?) {
        if let cursor, cursor == filledCursor {
            if cursor != lostCursor {
                lostCursor = cursor
                lostFills = 0
            }
            lostFills += 1
            guard lostFills < Self.lostFillLimit else { return }
            filled -= 1
        }
        filledCursor = nil
    }

    /// A person showed the thread again, which cannot repeat by itself: the lost tries start over.
    public func shownAgain(cursor: String?) {
        if let cursor, cursor == filledCursor { filled -= 1 }
        filledCursor = nil
        lostCursor = nil
    }

    private func follow(_ session: String?) {
        guard self.session != session else { return }
        self.session = session
        attemptedCursor = nil
        filledCursor = nil
        latestCursor = nil
        loadedThisVisit = false
        upwardTaken = false
        burstEnd?.cancel()
        filled = 0
        lostCursor = nil
    }
}

// MARK: Previous and next turn

/// The row Previous Turn (`forward` false) or Next Turn goes to, or nil for the tail. `turns` are the reader's own messages and
/// `rows` every row, both oldest first. `jumped` is the turn the last of these commands went to, which repeated presses count from
/// while the thread is still moving; without it they count from `place`, the first row on screen and whether its top is scrolled
/// off, or from the tail when the thread follows it (`place` nil).
public func nativeTurnTarget(forward: Bool, turns: [String], rows: [String], jumped: String?,
                             place: (rowID: String, cutOff: Bool)?) -> String? {
    if let index = jumped.flatMap(turns.firstIndex(of:)) {
        if !forward { return turns[max(0, index - 1)] }
        return turns.indices.contains(index + 1) ? turns[index + 1] : nil
    }
    guard let place, let at = rows.firstIndex(of: place.rowID) else { return forward ? nil : turns.last }
    let own = Set(turns)
    if forward { return rows[(at + 1)...].first(where: own.contains) }
    // Above the reader's first turn there is none to go back to: its own row comes to the top, never a turn further down.
    return rows[..<(place.cutOff ? at + 1 : at)].last(where: own.contains) ?? place.rowID
}

// MARK: Sticky scroll

/// bb's sticky-bottom rule as a value: follow the tail until the user scrolls away, re-stick
/// once they return to within `threshold` of the bottom. Programmatic growth never detaches.
public struct NativeScrollFollower: Equatable, Sendable {
    public static let threshold: Double = 80
    public var sticky = true
    /// Set for the duration of a wheel/drag gesture (or shortly after a wheel tick).
    public var userScrolling = false
    /// Output arrived while detached (`contentArrived`); cleared on re-stick.
    public var unseen = false
    /// A programmatic jump (previous/next turn) has not left the bottom band yet: its first
    /// frames start at the tail, and those positions are not the reader asking to follow.
    public var jumping = false
    /// The reader sent a message that goes into the thread now: land on the tail once its turn
    /// is there (`userTurnArrived`). The reader leaving the tail before then cancels it.
    public var awaitingSentTurn = false
    /// A send owns the tail until the reader navigates away. Its collapsing accessories can
    /// deliver an offset adjustment after the size-change observation has already settled.
    public var followingSentTurn = false

    public init(sticky: Bool = true, userScrolling: Bool = false, unseen: Bool = false) {
        self.sticky = sticky
        self.userScrolling = userScrolling
        self.unseen = unseen
    }

    /// One scroll-geometry observation. Only `userIntent` detaches: the caller passes it when a
    /// live gesture or wheel tick moved the offset up with the layout unchanged. A gesture that
    /// is merely in progress while rows re-measure is layout, not the user (that stranded the
    /// view detached at the bottom with the jump pill showing).
    public mutating func observe(distanceFromBottom: Double, userIntent: Bool = false) {
        if jumping {
            // The jump ends once it leaves the band (it landed on an earlier turn) or the reader
            // scrolls; until then, positions inside the band don't re-stick.
            guard userIntent || distanceFromBottom > Self.threshold else { return }
            jumping = false
        }
        if distanceFromBottom <= Self.threshold {
            sticky = true
            unseen = false
            return
        }
        if userIntent {
            sticky = false
            awaitingSentTurn = false
            followingSentTurn = false
        }
    }

    /// The thread's tail changed: a row arrived, or the last one grew. Detached, that is output
    /// the reader has not seen. The content height is not this signal: a lazy stack measuring
    /// the rows a scroll or a turn jump reveals grows it too, and that is nothing new.
    public mutating func contentArrived() {
        if !sticky { unseen = true }
    }

    /// The reader sent a message. One that goes into the thread now re-attaches: stick, and land
    /// on its turn once it is there. A follow-up that waits in Up next (`queued`) is not in the
    /// thread and leaves the reader's place alone; when it goes later, it is output like any other.
    /// `turnPresent`: its turn was already in the thread as "Sending…", so no change of the last user turn is coming
    /// to land on (waiting for one would take the reader to the tail at some later turn instead).
    public mutating func sent(queued: Bool, turnPresent: Bool = false) {
        guard !queued else { return }
        jumpToLatest()
        awaitingSentTurn = !turnPresent
        followingSentTurn = true
    }

    /// The thread's last user turn changed. True when that is the reader's own send landing, and
    /// the view should scroll to its tail.
    public mutating func userTurnArrived() -> Bool {
        guard awaitingSentTurn else { return false }
        awaitingSentTurn = false
        return true
    }

    /// The user asked for the tail (jump pill, send): stick and forget what was missed.
    public mutating func jumpToLatest() {
        sticky = true
        unseen = false
        jumping = false
    }

    /// A jump to an earlier turn starts: detach, and don't let the scroll's first frames (still
    /// at the tail) re-stick. No timing is involved: the jump ends when it leaves the band.
    public mutating func beginJump() {
        sticky = false
        jumping = true
        awaitingSentTurn = false
        followingSentTurn = false
    }

    /// The pill shows while detached and something is happening or already happened below.
    public func showsJump(running: Bool) -> Bool { Self.showsJump(sticky: sticky, unseen: unseen, running: running) }

    /// The pill's rule over the parts of the follower a view draws, for a view that mirrors them
    /// instead of observing the whole follower.
    public static func showsJump(sticky: Bool, unseen: Bool, running: Bool) -> Bool { !sticky && (running || unseen) }

    /// A stuck view this far above its tail after a layout change is moved back onto it.
    public static let repinSlack: Double = 4

    /// Two scroll-geometry readings in a row. Intent is a live gesture (`gesture`: a finger or a
    /// wheel) moving the offset up with the layout unchanged; an offset change alone never is,
    /// because a layout change and the offset shift it causes arrive in separate readings.
    /// Returns true when a stuck view should land on its tail again: its offset overshot the
    /// end, or moved above it, including an offset adjustment delivered after layout changed,
    /// which the scroll view's size-change anchor does not follow on its own. Never during a
    /// gesture: a drag up measures the rows it reveals, and moving the view then would pull it
    /// out from under the finger (on iOS it also ends the drag, so the reader could never leave
    /// the tail). The gesture's next reading detaches it, or its end re-sticks it.
    ///
    /// `nativeAnchor` says whether the scroll view also keeps the tail itself
    /// (`defaultScrollAnchor(.bottom, for: .sizeChanges)`, as iOS before 27.1 and macOS before 27 do). Its adjustments follow the layout in another reading, so a view
    /// past the end while the layout is still changing is left to it. Without one (iOS from 27.1
    /// and macOS from 27, which follow by scrolling alone) nothing else moves the offset: a reading
    /// past the end is final, whatever changed with it (history shrinking, the composer
    /// collapsing, a turn settling), and the view lands on its tail at once rather than drawing
    /// blank space past the last row.
    ///
    /// `repinsShift` is for a scroll view that moves itself away from the tail with the layout unchanged (macOS 26's, as the rows of a
    /// restored thread settle: it clamps to a layout that was short for an instant, and its anchor does not follow the layout back).
    /// With no gesture, and no scroll of its own under way (momentum, an animated scroll: the caller says so), that reading lands on
    /// the tail again at once, where it would otherwise sit above it until a slower check found it.
    public mutating func observe(from old: NativeScrollProbe, to new: NativeScrollProbe, gesture: Bool,
                                 nativeAnchor: Bool = true, repinsShift: Bool = false) -> Bool {
        let layoutChanged = new.layoutDiffers(from: old)
        let intent = gesture && new.distance > old.distance && !layoutChanged
        // Layout and recovery can clamp a detached viewport into the bottom band. A reader
        // moving down may also remeasure lazy rows, but clamping a shrunken document moves up.
        let returning = gesture && new.offset > old.offset && new.distance < old.distance
        if sticky || jumping || (gesture && (!layoutChanged || returning)) {
            observe(distanceFromBottom: new.distance, userIntent: intent)
        }
        // With a native anchor, negative distances during layout are intermediate readings, not a
        // settled scroll position. SwiftUI can also leave the top content margin below the tail
        // on older systems.
        let pastTail = (!layoutChanged || !nativeAnchor) && new.distance < min(0, new.content - new.container)
            - max(0, new.insetTop) - Self.repinSlack
        let shifted = repinsShift && !layoutChanged && new.distance > old.distance && new.distance > Self.repinSlack
        return sticky && !gesture && (pastTail || ((layoutChanged || followingSentTurn) && new.distance > Self.repinSlack) || shifted)
    }
}

/// One reading of a thread's scroll view, in points: how far the visible bottom sits above the
/// end of the content, and the sizes whose change is layout rather than the reader.
public struct NativeScrollProbe: Equatable, Sendable {
    public var distance: Double
    public var content: Double
    public var container: Double
    /// The bottom inset (the composer, and on iOS the keyboard).
    public var inset: Double
    /// The top content margin can remain below the tail after native size anchoring.
    public var insetTop: Double

    /// From SwiftUI's `ScrollGeometry`: `container` is the viewport less both insets, and the
    /// offset runs from `-insetTop` to `content + insetBottom - frame`, so at the tail the
    /// distance is exactly 0. Content that fits the viewport reads negative.
    public init(content: Double, offset: Double, container: Double, insetTop: Double, insetBottom: Double) {
        distance = content - offset - container - insetTop
        self.content = content
        self.container = container
        inset = insetBottom
        self.insetTop = insetTop
    }

    public var offset: Double { content - distance - container - insetTop }

    /// Too little content to scroll out of the follow band, so the view never stops following.
    /// False until both sizes are measured.
    public var cannotDetach: Bool { content > 0 && container > 0 && content - container <= NativeScrollFollower.threshold }

    public func layoutDiffers(from other: NativeScrollProbe) -> Bool {
        content != other.content || container != other.container || inset != other.inset || insetTop != other.insetTop
    }
}

/// Decides whether landing a stuck thread on its tail again still helps. The follower says the view
/// belongs at its tail, but a lazy stack that keeps re-estimating answers every landing with a new
/// layout, and the iPhone Duo's main thread spun in one Core Animation commit for minutes
/// (ios-duo-1). A landing that leaves the tail no nearer than the one before is a miss and `limit`
/// misses stall the pin. A turn that brought output or moved the viewport (`resized`: the width, the
/// composer, the keyboard, the side pane's animation) is never a miss, so those are followed while
/// they last, up to `maxRun` landings in a row. A stall ends at a tail at rest, the end of the
/// reader's scroll or an ask.
///
/// Feed it a run-loop turn's events (`reading`, `outputArrived`, `asked`, `reader(scrolling:touching:)`,
/// `quietPassed`), then call `take()` once to learn whether to land. The pin's first few landings may
/// come from `takeInPass()` instead, in the layout pass that asked; they are the only ones allowed there.
/// Either one can stall the pin: watch `stalled` around both.
public struct NativeTailRepin: Equatable, Sendable {
    /// Misses that stop the landings.
    public static let limit = 4
    /// Landings in a row with no output, rest, ask or gesture between them; resizes count.
    public static let maxRun = 90
    /// How long a stalled tail is left alone before it gets one try, doubling per try.
    public static let quiet: Duration = .milliseconds(100)
    public static let maxQuietTries = 5
    /// Landings a pin may make inside layout passes, counted from its first (`takeInPass`).
    public static let inPassLimit = 8

    /// The landings stopped. A tail at rest, the end of the reader's scroll or an ask start them
    /// again; output and the quiet's tries each give one landing and leave it stalled.
    public private(set) var stalled = false
    /// Landings that left the tail no nearer, since it last rested.
    public private(set) var misses = 0
    /// A landing is wanted and has not happened: the follower asked, and nothing since has said otherwise.
    public private(set) var pending = false
    /// How long without a reading before a stalled tail gets its next try.
    public private(set) var quietWait: Duration = NativeTailRepin.quiet
    /// Tries the quiet has given since the stall.
    public private(set) var quietTries = 0
    /// Landings this pin has made for the thread it shows, in a pass or after one: a rest does not clear
    /// them, and only a new thread refills them (`takeInPass`, `newThread(refillingPass:)`).
    public private(set) var landings = 0
    /// The tail guard is walking the view (`hold()`): nothing is asked, landed or counted until `release()`.
    public private(set) var held = false

    private var run = 0
    /// The last reading's distance from the tail, and whether one came since the last landing.
    private var gap: Double?
    private var fresh = false
    /// Where the previous landing set out from, to tell whether it helped.
    private var setOut: Double?
    private var scrolling = false
    private var touching = false
    private var turnResized = false
    private var turnOutput = false
    private var turnAsked = false
    private var turnQuiet = false
    /// The latest reading's `wants`, until a pass lands for it.
    private var asking = false

    public init() {}

    /// A scroll-geometry reading. `wants` is the follower's answer; `resized` says the viewport
    /// itself changed since the reading before. A reading on the tail ends the chase.
    ///
    /// `distance` is measured from where a landing leaves the view (the bottom marker), not from
    /// the end of the content: a view that sits on the marker reads 0 and rests. Take it from
    /// `distance(of:belowMarker:)`; a raw probe distance reads short of 0 for good on a view that
    /// landed, which never rests, and a stall never clears.
    public mutating func reading(distance: Double, wants: Bool, resized: Bool) {
        guard !held else { return }
        let gap = abs(distance)
        self.gap = gap
        asking = wants
        fresh = true
        if resized { turnResized = true }
        if gap <= NativeScrollFollower.repinSlack {
            rest()
        } else if wants {
            pending = true
        }
    }

    /// A probe's distance from the bottom marker, which a landing brings to the viewport's bottom.
    /// `gap` is what the thread keeps below the marker (its bottom padding). A thread that overflows
    /// its viewport by less than that cannot bring the marker down that far: it lands at its top,
    /// and reads 0 there.
    public static func distance(of probe: NativeScrollProbe, belowMarker gap: Double) -> Double {
        probe.distance - min(gap, max(0, probe.content - probe.container))
    }

    /// Whether the view sits past the end of its content, with a gap under the last row. UIKit moves the offset by what a top inset
    /// loses (a bar over the thread leaving), which takes a view at its tail there. The very end, below the marker's padding, is a
    /// place a reader scrolls to and is not past it; a thread that fits its viewport always reads so and is left alone.
    public static func isPastEnd(_ probe: NativeScrollProbe) -> Bool {
        probe.content > probe.container && probe.distance < -NativeScrollFollower.repinSlack
    }

    /// Output reached the tail: this turn's landing is never a miss, the run starts over, and a
    /// stalled tail gets this turn's try.
    public mutating func outputArrived() {
        guard !held else { return }
        turnOutput = true
        run = 0
    }

    /// The reader asked for the tail (a send, their turn arriving, the jump pill): land on the next
    /// turn, whatever the gap, with a fresh budget, unless a finger is down (`reader(scrolling:touching:)`).
    public mutating func asked() {
        guard !held else { return }
        turnAsked = true
    }

    /// The reader's scroll started, changed phase or ended. No automatic landing while it moves, so
    /// a flick is never pulled back; the request stays, and the end gives a fresh budget. A reader's
    /// own ask is held back only while `touching`, a finger on the thread: it ends a coast, as
    /// scrolling to the tail does, and lands in the next turn.
    public mutating func reader(scrolling: Bool, touching: Bool) {
        self.touching = scrolling && touching
        guard scrolling != self.scrolling else { return }
        self.scrolling = scrolling
        if !scrolling { freshBudget() }
    }

    /// Whether a turn should run now that the reader's scroll changed phase: an ask no finger holds
    /// back, or, with the scroll over, a landing wanted or output, an ask or a quiet try waiting.
    /// The other events schedule their own turns: a reading that asks, or that resized the viewport
    /// (its turn clears the resize), output, an ask, the quiet's try. `take()` decides what each lands.
    public var wantsTurn: Bool {
        if scrolling { return turnAsked && !touching }
        return pending || turnAsked || turnOutput || turnQuiet
    }

    /// Whether to land now, inside the layout pass of the reading that asked, instead of at the next
    /// turn. Only a pin's first `inPassLimit` landings may. A transcript that mounts draws its first
    /// frames out of those passes, and a lazy stack that has not realized its tail needs a few landings
    /// (one of them at rest, where it moves nothing but keeps the tail anchored while the composer
    /// settles) before the view stays there; a landing a turn later shows the rows' top for a frame.
    /// Every later landing waits for `take()`, so a layout that asks again inside its own passes
    /// (ios-duo-1) lands inside them at most `inPassLimit` times per thread the pin shows, whatever it
    /// does. A pass that gets the tail no nearer can stall the pin here, as a turn's landing can.
    public mutating func takeInPass() -> Bool {
        guard !held, landings < Self.inPassLimit, asking, !scrolling else { return false }
        asking = false
        if pending { return take() }
        landings += 1
        return true
    }

    /// The thread under the pin changed (the session, or a reused view's ref). What the old one did, a
    /// stall, its misses, a landing it wanted, says nothing of the new one. The reader's scroll stays:
    /// the view is the same.
    ///
    /// `refillingPass` gives the new thread its own `inPassLimit` landings in passes, as a mount has:
    /// its first frames belong at the tail too. Pass it only for a change that no layout drives, a
    /// session or a ref, so a layout that asks again inside its passes cannot refill what it spends;
    /// a view that leaves the screen keeps its count.
    public mutating func newThread(refillingPass: Bool) {
        var next = NativeTailRepin()
        next.scrolling = scrolling
        next.touching = touching
        next.held = held
        next.landings = refillingPass ? 0 : landings
        self = next
    }

    /// The tail guard starts walking the view to get it out of a stranded offset: whatever it lands on meanwhile is dropped,
    /// so a landing the pin asked for would count as made (against `inPassLimit`, as a miss as the view moves under the walk)
    /// and stall a pin that has done nothing. Held, the pin forgets what it wanted and ignores readings, output and asks; the
    /// guard lands the tail itself when the walk ends, and the next reading starts the pin over. Its budget, its stall and
    /// the reader's scroll are as they were.
    public mutating func hold() {
        held = true
        pending = false
        asking = false
        fresh = false
        setOut = nil
        turnResized = false
        turnOutput = false
        turnAsked = false
        turnQuiet = false
    }

    /// The walk is over: the pin takes readings again.
    public mutating func release() {
        held = false
    }

    /// A stalled tail saw no reading for `quietWait`: it gets one try, and the wait doubles.
    public mutating func quietPassed() {
        guard !held, stalled, quietTries < Self.maxQuietTries else { return }
        quietTries += 1
        quietWait *= 2
        turnQuiet = true
    }

    /// Whether to land now. Call it once per run-loop turn, after the turn's events. A pass that
    /// asked for a landing (`takeInPass`) calls it too, for the events it finds waiting.
    public mutating func take() -> Bool {
        guard !held else { return false }
        if scrolling, !(turnAsked && !touching) { return false }
        let resized = turnResized, output = turnOutput, asked = turnAsked, quiet = turnQuiet
        let measured = fresh
        turnResized = false
        turnOutput = false
        turnAsked = false
        turnQuiet = false
        fresh = false
        if asked {
            freshBudget()
            return landing(measured)
        }
        // `pending` is set only by a reading beyond the slack, and a reading within it rests.
        guard pending else { return false }
        if !stalled, measured, let setOut, let gap, !output, !resized, gap >= setOut { misses += 1 }
        if misses >= Self.limit || run >= Self.maxRun { stalled = true }
        if stalled, !output, !quiet { return false }
        if !output { run += 1 }
        return landing(measured)
    }

    private mutating func landing(_ measured: Bool) -> Bool {
        pending = false
        landings += 1
        if measured { setOut = gap }
        return true
    }

    private mutating func freshBudget() {
        stalled = false
        misses = 0
        run = 0
        quietTries = 0
        quietWait = Self.quiet
        setOut = nil
    }

    private mutating func rest() {
        freshBudget()
        pending = false
    }
}
