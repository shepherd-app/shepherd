import Foundation
import ShepherdProtocol

/// Where a turn's subagents show in its thread: the spawn call ids the record stands for (they
/// and the parent's bookkeeping calls leave no activity line), and the record itself ("Started
/// 3 subagents", then "3 subagents finished").
public struct NativeCardLayout: Equatable, Hashable, Sendable {
    public var callIDs: Set<String>
    public var record: NativeSubagentRecord?

    public init(callIDs: Set<String> = [], record: NativeSubagentRecord? = nil) {
        self.callIDs = callIDs
        self.record = record
    }

    public static let none = NativeCardLayout()

    /// A turn's placement as its thread records it.
    public init(_ placement: NativeSubagentPlacement?) {
        guard let placement, !placement.isEmpty else { self.init(); return }
        self.init(callIDs: Set(placement.byToolCall.keys), record: NativeSubagentRecord(placement.all))
    }
}

/// An agent turn as the thread draws it (SHThread board): thinking, prose, activity lines,
/// the subagent record (where they started and where they finished), notes and errors, then
/// the changes card and the footer. Built once per turn change; views only read it.
public struct NativeTurnPresentation: Equatable, Sendable {
    public enum Item: Equatable, Sendable, Identifiable {
        /// Thinking for one stretch of work (merged between prose), or the live block. `text` is
        /// only what the reader can read, normalized, "" when the model shared none: then the
        /// finished row is a plain "Thought for Ns" line, and it is left out when it was not
        /// timed either. `blocks` is finished text parsed as Markdown (reasoning summaries are
        /// Markdown: "**Inspecting SSH config**"). Live thinking is parsed too once the provider
        /// shared readable text (ResponseVisibility › B: the live disclosure), and `since` is when
        /// the host saw it start (ms), for its clock; nil from older hosts.
        case thinking(id: String, text: String, blocks: [NativeMarkdownBlock], seconds: Double?, live: Bool, since: Double?)
        /// `prose`: the text parsed as Markdown, in chunks a view builds as they come into view;
        /// `endsInOpenFence` is the text ending inside a fence still open (the block a reply is writing).
        case prose(id: String, text: String, prose: NativeProse)
        /// Consecutive activity lines, one per phase of work (exploring, editing, running: ActivityHeadlines
        /// › B), between prose, notes, errors, steers and the subagent record. The thinking between a
        /// phase's calls is folded into its line. `id` follows the first burst.
        case activity(id: String, bursts: [NativeActivityBurst])
        /// The turn's subagent record: where they started, and where they finished. Both lines
        /// are one item while nothing came between them, so they sit together as activity
        /// lines do (SubagentsDone).
        case subagents(id: String, lines: [NativeSubagentRecordLine])
        case note(id: String, text: String)
        /// Images a tool returned (a screenshot, a chart), where the call ended: the host names each one and a client fetches it
        /// (`NativeThreadImages`). A client that cannot draw them shows how many.
        case images(id: String, images: [NativeImageRef])
        /// Goal set and completion checks divide stretches of automatic work.
        case goalRecord(id: String, text: String)
        /// What a hook did, where it happened (`shepherd.hook` messages, HookThreadScene).
        case hook(id: String, row: NativeHookRow)
        /// A failed request to the model, pi's automatic retries of it merged in. `final` when it
        /// ended the turn (it offers Retry); `folded` when it shows as one line: pi retried it
        /// and the turn went on, or the next turn failed the same way (the store folds those).
        case error(id: String, error: NativeTurnError, final: Bool, folded: Bool)
        /// pi retrying the request that just failed, at the end of the live turn.
        case retrying(id: String, line: NativeRetryLine)
        /// A message the user steered in, where pi read it (after the tool work before it).
        /// `sentAt` is when it was sent (ms); `images` how many it carried, `imageRefs` the images when the thread names every one.
        case steer(id: String, text: String, sentAt: Double?, images: Int, imageRefs: [NativeImageRef] = [])
        /// What dispatched threads sent back, read mid-turn: their cards, never the person's bubble. `id` is the delivery's.
        case workReports(id: String, reports: [NativeWorkReport], sentAt: Double?)
        /// Messages other agents sent, read mid-turn: their cards, never the person's bubble.
        /// Adjacent ones share one card; `id` and `sentAt` are the first's.
        case agentMessages(id: String, messages: [NativeAgentMessageItem], sentAt: Double?)
        /// A compaction where it happened, and what the agent kept.
        case compaction(NativeCompactionRow)
        /// A question pi asked, where it asked, and the user's answer (QuestionAnswered).
        case question(NativeQuestionRecordRow)

        public var id: String {
            switch self {
            case .thinking(let id, _, _, _, _, _), .prose(let id, _, _), .subagents(let id, _), .note(let id, _), .images(let id, _), .goalRecord(let id, _), .hook(let id, _), .error(let id, _, _, _),
                 .steer(let id, _, _, _, _), .activity(let id, _), .retrying(let id, _), .workReports(let id, _, _),
                 .agentMessages(let id, _, _): id
            case .compaction(let row): "compaction:" + row.id
            case .question(let row): "question:" + row.id
            }
        }

        /// A reply with the text of one that is parsed off the main thread (`NativeThreadStore.offMainProseBytes`) and no blocks, which draws
        /// as nothing until its parse lands: the estimate that costs and sizes its row meanwhile. A text with nothing to draw (whitespace,
        /// a comment) has no blocks once parsed either, so only the store, which knows whether a parse is out, says that one is awaited
        /// (`NativeThreadStore.tailAwaitsParse`).
        public var awaitsParse: Bool {
            guard case .prose(_, let text, let prose) = self, prose.isEmpty, text.utf8.count >= NativeThreadStore.offMainProseBytes else { return false }
            return text.contains { !$0.isWhitespace }
        }
    }

    public var items: [Item]
    /// A goal can stop streaming while it rests. Its progress is still the current reply.
    var continuesGoal = false
    /// Files the turn edited, for the card that ends it (nil when it edited nothing).
    public var changes: NativeTurnChanges?
    /// Tool calls the reader can count: spawn calls a card replaced are not among them.
    public var toolCalls: Int
    /// The turn's prose, for Copy. Joined when read, not kept: a growing reply would hold its text a
    /// second time in every presentation it rebuilds and compare it again in every `==`.
    public var copyText: String {
        var texts: [String] = []
        for case .prose(_, let text, _) in items { texts.append(text) }
        return texts.joined(separator: "\n\n")
    }

    /// Whether `copyText` has anything in it, without joining it.
    public var hasCopyText: Bool {
        var seen = false
        for case .prose(_, let text, _) in items {
            if seen || !text.isEmpty { return true }
            seen = true
        }
        return false
    }

    /// When the turn's last message landed (ms).
    public var endedAt: Double?
    /// The live turn has nothing moving (LiveText): no call running, no thinking streaming, and
    /// no reply being written. pi is between tools, so the thread ends in its live line
    /// ("Waiting for response", `NativeLiveWait`).
    public var betweenTools: Bool
    /// The finished turn's Response timing: its last model request, when the host measured it.
    public var timing: NativeResponseTimingReport?

    /// The turn ended in a failed request: its error card carries Retry and Copy, so the turn
    /// has no footer (ThreadError).
    public var endsInError: Bool {
        if case .error? = items.last { return true }
        return false
    }

    /// A finished turn's work, folded under "Worked for 6m 21s" above its reply (WorkedFor boards): nil while the turn is live,
    /// when it sent no reply at the end (an error, a stop, a last tool call), or when it called no tool. The work is everything
    /// before the reply that the reader does not need to act on; the subagent record, questions, steers, a compaction (what the
    /// agent kept, which explains what it forgot) and a failed request stay in place, so a closed fold shows them between its line
    /// and the reply.
    public func workFold(live: Bool) -> NativeWorkFold? {
        guard !live, !continuesGoal else { return nil }
        // The reply is the turn's last run of prose. Records that land after it (subagents that finished later, a question pi asked
        // at the end) stay where they are and don't make it any less the reply.
        var end = items.count
        while end > 0, Self.recordAfterReply(items[end - 1]) { end -= 1 }
        var start = end
        while start > 0, case .prose = items[start - 1] { start -= 1 }
        guard start < end, start > 0 else { return nil }
        var hidden: Set<String> = []
        var worked = false
        for item in items[..<start] {
            switch item {
            case .activity: worked = true; hidden.insert(item.id)
            case .thinking, .prose, .note, .images, .goalRecord, .hook: hidden.insert(item.id)
            case .error(_, _, _, let folded): if folded { hidden.insert(item.id) }
            case .subagents, .steer, .workReports, .agentMessages, .question, .compaction, .retrying: break
            }
        }
        return worked ? NativeWorkFold(hidden: hidden) : nil
    }

    /// Whether a closed fold keeps what `message` says or did out of sight, so a jump to it (Find, the context details' Largest)
    /// opens the fold first. Prose and note items carry no entry id, so they are matched by their words.
    public func foldHides(_ message: NativeThreadMessage, live: Bool) -> Bool {
        guard let fold = workFold(live: live) else { return false }
        let texts = Set(message.blocks.filter { $0.kind == .text }.map(\.text))
        return items.contains { item in
            guard fold.hidden.contains(item.id) else { return false }
            switch item {
            case .activity(_, let bursts):
                // A board's line stays in sight.
                return bursts.contains { burst in !burst.showsBoard && burst.calls.contains { $0.entryID == message.entryID } }
            case .prose(_, let text, _), .note(_, let text): return texts.contains(text)
            default: return false
            }
        }
    }

    private static func recordAfterReply(_ item: Item) -> Bool {
        switch item {
        case .subagents, .question: true
        default: false
        }
    }

    /// The host's files the turn's prose shows as images, in order, each source once (as the turn's last message has it).
    /// Empty when the host serves none: the prose draws their chips.
    public var replyImages: [NativeReplyImage]

    public init(items: [Item], changes: NativeTurnChanges?, toolCalls: Int, endedAt: Double?,
                betweenTools: Bool = false, timing: NativeResponseTimingReport? = nil, replyImages: [NativeReplyImage] = []) {
        self.replyImages = replyImages
        self.items = items
        self.changes = changes
        self.toolCalls = toolCalls
        self.endedAt = endedAt
        self.betweenTools = betweenTools
        self.timing = timing
    }
}

extension NativeActivityBurst {
    /// A line that stands for one board the agent showed, wrote or drew: drawn as the board's card, which a closed "Worked for"
    /// fold keeps in sight.
    public var showsBoard: Bool { calls.count == 1 && calls.first?.designBoard != nil }
}

/// What a closed "Worked for" fold hides: its items, by id (`NativeTurnPresentation.workFold`).
public struct NativeWorkFold: Equatable, Hashable, Sendable {
    public var hidden: Set<String>

    public init(hidden: Set<String>) {
        self.hidden = hidden
    }
}

/// The fold's line: "Worked for 6m 21s" from the user's message to the turn's last, or "Worked" when the turn was not timed
/// (history from older hosts) or took under a second.
public func nativeWorkedForText(startedAt: Double?, endedAt: Double?) -> String {
    guard let seconds = nativeWorkedSeconds(startedAt: startedAt, endedAt: endedAt) else { return "Worked" }
    return "Worked for " + nativeDurationText(seconds, live: true)
}

/// `nativeWorkedForText` as VoiceOver says it: "Worked for 6 minutes 21 seconds".
public func nativeWorkedForSpokenText(startedAt: Double?, endedAt: Double?) -> String {
    guard let seconds = nativeWorkedSeconds(startedAt: startedAt, endedAt: endedAt) else { return "Worked" }
    return "Worked for " + nativeSpokenDuration(seconds)
}

private func nativeWorkedSeconds(startedAt: Double?, endedAt: Double?) -> Double? {
    guard let startedAt, let endedAt, endedAt - startedAt >= 1000 else { return nil }
    return (endedAt - startedAt) / 1000
}

/// Builds a turn's presentation, in the order things happened. Calls merge into activity lines, one per phase of work (exploring,
/// editing, running); prose, the subagent record and a call's own pictures split them where they fall. Thinking between calls
/// folds into the line it sits in and splits nothing; thinking with no call beside it is one "Thought for Ns". The block still
/// streaming stays last, live. `call` builds a call from its message
/// and `thinking` parses a stretch's finished thinking (the store passes memoised ones, so a
/// reply streaming under a thought never parses it again). `prose` parses an item by id, text
/// and streaming mode, so the store can reuse finished prose while the tail grows. `errors`
/// says where the agent runs and whether pi is retrying, for the turn's errors.
public func nativeTurnPresentation(
    _ messages: [NativeThreadMessage], live: Bool, cards: NativeCardLayout = .none,
    errors: NativeTurnErrorContext = NativeTurnErrorContext(),
    call: (NativeThreadMessage) -> NativeActivityCall = NativeActivityCall.init,
    thinking: (String) -> [NativeMarkdownBlock] = nativeThinkingBlocks,
    prose: (String, String, Bool) -> NativeProse = { _, text, streaming in
        NativeProse(nativeMarkdownParse(text, streaming: streaming))
    }
) -> NativeTurnPresentation {
    enum Raw {
        case thinking(String, Double?, message: String, since: Double?)
        /// `streaming`: the text block a reply is still writing.
        case prose(String, streaming: Bool)
        case tool(NativeThreadMessage)
        case note(String)
        case images([NativeImageRef])
        /// What a tool returned: drawn where its call ended, so the activity line stops there and the next call starts another.
        case toolImages([NativeImageRef])
        case goalRecord(String)
        case hook(NativeHookRow)
        /// Consecutive failed requests: pi's automatic retries of one.
        case error([NativeThreadMessage])
        case steer(String, Double?, Int, [NativeImageRef])
        case workReports(NativeUserBubble)
        case agentMessages([(NativeAgentMessageItem, Double?)])
        case compaction(NativeCompactionRow)
        case question(NativeQuestionRecordRow)
    }

    var raw: [Raw] = []
    // When each raw item's message landed (ms), for where the subagents' finished line goes.
    var times: [Double?] = []
    /// Whether a call follows the message at `position`. A reply still streaming has moved on
    /// from its last words then: the model is writing the call, whose row is what moves.
    func callFollows(_ position: Int) -> Bool {
        messages[(position + 1)...].contains { $0.toolName != nil || $0.role == "toolResult" }
    }
    for (position, message) in messages.enumerated() {
        defer { while times.count < raw.count { times.append(message.timestamp) } }
        if let compaction = message.compaction {
            raw.append(.compaction(NativeCompactionRow(entryID: message.entryID, compaction: compaction)))
            continue
        }
        if let question = message.question {
            raw.append(.question(NativeQuestionRecordRow(entryID: message.entryID, record: question, endedAt: message.timestamp)))
            continue
        }
        if message.role == "user" {
            if message.workReportBatch != nil, let delivery = nativeUserBubbles(message).first, !delivery.workReports.isEmpty {
                raw.append(.workReports(delivery))
                continue
            }
            let bubbles = nativeUserBubbles(message)
            if bubbles.count == 1, let agent = bubbles[0].agentMessage {
                let next = (NativeAgentMessageItem(id: bubbles[0].id, content: agent), bubbles[0].sentAt)
                if case .agentMessages(let list)? = raw.last { raw[raw.count - 1] = .agentMessages(list + [next]) } else { raw.append(.agentMessages([next])) }
                continue
            }
            let text = message.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n")
            let images = message.blocks.count { $0.kind == .unsupportedImage }
            let refs = message.blocks.compactMap(\.image)
            raw.append(.steer(text, message.timestamp, images, refs.count == images ? refs : []))
            continue
        }
        if message.role == "custom", message.customType == "shepherd.hook" {
            raw.append(.hook(message.hook.map(NativeHookRow.init) ?? NativeHookRow(text: message.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n"))))
            continue
        }
        // Where the thread moved to another Mac (`shepherd.move`, FleetMove) divides the conversation as a goal check does.
        if message.role == "custom", ["shepherd.goal.set", "shepherd.goal.check", "shepherd.move"].contains(message.customType ?? "") {
            raw.append(.goalRecord(message.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n")))
            continue
        }
        if message.toolName != nil || message.role == "toolResult" {
            raw.append(.tool(message))
            let refs = message.blocks.compactMap(\.image)
            // Shepherd's computer-use images are observations for their tool calls. Keeping them out of the raw item stream lets
            // the next action stay in the same activity burst; NativeActivityCall carries the refs into expanded call details.
            if !refs.isEmpty, !NativeComputerActivity.isTool(message.toolName ?? "") { raw.append(.toolImages(refs)) }
            continue
        }
        if message.role == "assistant", message.status == "error" {
            if case .error(let tries)? = raw.last { raw[raw.count - 1] = .error(tries + [message]) }
            else { raw.append(.error([message])) }
            continue
        }
        for (index, block) in message.blocks.enumerated() {
            switch block.kind {
            case .thinking:
                raw.append(.thinking(block.text, message.thinkingSeconds, message: message.entryID,
                                     since: message.status == "streaming" ? message.timing?.firstThinkingAt : nil))
            case .unsupportedImage:
                // An image the host names is drawn; one it does not offer stays the quiet note.
                if let ref = block.image {
                    if case .images(let refs)? = raw.last { raw[raw.count - 1] = .images(refs + [ref]) } else { raw.append(.images([ref])) }
                } else {
                    raw.append(.note("Image attached"))
                }
            case .text:
                if message.role == "assistant" || message.role == "user" {
                    raw.append(.prose(block.text, streaming: message.status == "streaming" && index == message.blocks.count - 1
                                      && !callFollows(position)))
                } else {
                    raw.append(.note(message.role == "custom" ? block.text : message.role.replacingOccurrences(of: "_", with: " ") + " · " + block.text))
                }
            }
        }
        if message.truncated { raw.append(.note("Output truncated")) }
        // The user stopped the run (the host's `aborted`): said quietly, never as an error.
        if message.role == "assistant", message.status == "aborted" { raw.append(.note("Stopped")) }
    }

    // The block still streaming is the turn's live thinking; everything else folds.
    var liveThinking: Raw?
    if live, case .thinking? = raw.last {
        liveThinking = raw.removeLast()
        times.removeLast()
    }
    // Only one thing moves at a time: a running call (even one the tray stands for, and one the
    // model is still writing: `streaming`), thinking, or the reply being written. With none of
    // them, pi is between tools. Words a call follows are finished, so a turn's last words are
    // being written only while nothing comes after them.
    let callRunning = messages.contains { message in
        (message.toolName != nil || message.role == "toolResult") && message.isError != true
            && (message.status == "running" || message.status == "streaming")
    }
    var writing = false
    if case .prose? = raw.last { writing = true }
    let betweenTools = live && liveThinking == nil && !callRunning && !writing

    var items: [NativeTurnPresentation.Item] = []
    var calls: [NativeActivityCall] = []
    var toolCalls = 0
    var ordinal = 0
    var placedStart = false
    var placedFinish = false
    let hasCards = !cards.callIDs.isEmpty

    func nextID(_ kind: String) -> String {
        defer { ordinal += 1 }
        return "\(kind):\(ordinal)"
    }

    /// The turn in the order it happened. Calls and the thinking between them gather into one stretch, which a piece of prose, a note,
    /// an error, a steer or the subagent record ends (`flushStretch`): its lines are one per phase of work, and its thinking folds into
    /// them (`nativeActivityLines`). Thinking with nothing to show splits nothing.
    var stretch: [NativeActivityStep] = []
    var stretchThinking: [(text: String, seconds: Double?, message: String)] = []
    var stretchHadThinking = false
    /// The thinking gathered so far becomes thoughts of the stretch, one per message: a reasoning summary in several parts is one.
    func settleThinking() {
        var message: String?
        var texts: [String] = []
        var seconds: Double?
        func close() {
            guard let message else { return }
            let text = RPCContentBlock.normalizedThinking(texts.filter(nativeThinkingIsReadable).joined(separator: "\n\n"))
            // Sub-second thinking with nothing to read is kept only to add up with its neighbours' (a standalone row sums them).
            if !text.isEmpty || seconds != nil {
                stretch.append(.thought(NativeActivityThought(id: "thought:" + message, text: text, blocks: [], seconds: seconds)))
            }
        }
        for part in stretchThinking {
            if part.message != message {
                close()
                message = part.message
                texts = []
                seconds = nil
            }
            texts.append(part.text)
            if seconds == nil { seconds = part.seconds }
        }
        close()
        stretchThinking = []
    }
    func flushStretch() {
        // The ordinal of the stretch's thinking row is spent either way (a row left out, or folded into a line, moves no other id).
        let thinkingID = stretchHadThinking ? nextID("thinking") : nil
        stretchHadThinking = false
        settleThinking()
        guard !stretch.isEmpty else { return }
        var lines = nativeActivityLines(stretch)
        stretch = []
        // Parsed only for thoughts a line holds and opens to: orphans are parsed once, merged, below.
        for line in lines.bursts.indices {
            for index in lines.bursts[line].thoughts.indices where !lines.bursts[line].thoughts[index].text.isEmpty {
                lines.bursts[line].thoughts[index].blocks = thinking(lines.bursts[line].thoughts[index].text)
            }
        }
        // Thinking with no line to hold it stands as a row, as it always did: one "Thought for Ns" for the stretch.
        if !lines.orphans.isEmpty, let id = thinkingID {
            let text = lines.orphans.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
            let timed = lines.orphans.compactMap(\.seconds)
            let seconds = timed.isEmpty ? nil : timed.reduce(0, +)
            if !text.isEmpty || nativeThoughtIsTimed(seconds) {
                items.append(.thinking(id: id, text: text, blocks: text.isEmpty ? [] : thinking(text), seconds: seconds, live: false, since: nil))
            }
        }
        if let first = lines.bursts.first { items.append(.activity(id: "activity:" + first.id, bursts: lines.bursts)) }
    }

    /// The record's lines: "Started" once, at the first spawn; "finished" once, after it.
    func placeStart() {
        guard let record = cards.record, !placedStart else { return }
        flushStretch()
        items.append(.subagents(id: "subagents:started", lines: [record.started]))
        placedStart = true
    }
    func placeFinish() {
        guard placedStart, !placedFinish, let finished = cards.record?.finished else { return }
        flushStretch()
        if case .subagents(let id, let lines)? = items.last, id == "subagents:started" {
            items[items.count - 1] = .subagents(id: id, lines: lines + [finished])
        } else {
            items.append(.subagents(id: "subagents:finished", lines: [finished]))
        }
        placedFinish = true
    }

    for (index, item) in raw.enumerated() {
        // They finished before this landed.
        if placedStart, !placedFinish, let finishedAt = cards.record?.finishedAt, let time = times[index], time > finishedAt {
            placeFinish()
        }
        switch item {
        case .thinking(let text, let seconds, let message, _):
            stretchThinking.append((text, seconds, message))
            stretchHadThinking = true
        case .tool(let message):
            settleThinking()
            toolCalls += 1
            // The record stands for the turn's children: their bookkeeping calls have no second
            // surface; unassociated calls stay visible so errors are not hidden.
            if hasCards, ["shepherd_child_wait", "shepherd_child_result"].contains(message.toolName ?? "") { continue }
            if let id = message.toolCallID, cards.callIDs.contains(id) {
                toolCalls -= 1
                // Later spawns leave no mark: the work around them stays one group.
                placeStart()
                continue
            }
            let value = call(message)
            stretch.append(.call(value))
            calls.append(value)
        case .prose(let text, let streaming):
            flushStretch()
            let id = nextID("prose")
            let parsed = prose(id, text, live && streaming)
            items.append(.prose(id: id, text: text, prose: parsed))
        case .goalRecord(let text):
            flushStretch()
            items.append(.goalRecord(id: nextID("goal"), text: text))
        case .hook(let row):
            flushStretch()
            items.append(.hook(id: nextID("hook"), row: row))
        case .note(let text):
            flushStretch()
            items.append(.note(id: nextID("note"), text: text))
        case .images(let refs), .toolImages(let refs):
            // A tool's images go under the call that returned them, before whatever the agent does next.
            flushStretch()
            items.append(.images(id: nextID("images"), images: refs))
        case .error(let tries):
            flushStretch()
            items.append(.error(id: nextID("error"), error: errors.error(tries), final: false, folded: true))
        case .steer(let text, let sentAt, let images, let refs):
            flushStretch()
            items.append(.steer(id: nextID("steer"), text: text, sentAt: sentAt, images: images, imageRefs: refs))
        case .workReports(let delivery):
            flushStretch()
            items.append(.workReports(id: delivery.id, reports: delivery.workReports, sentAt: delivery.sentAt))
        case .agentMessages(let list):
            flushStretch()
            items.append(.agentMessages(id: list[0].0.id, messages: list.map(\.0), sentAt: list[0].1))
        case .compaction(let row):
            flushStretch()
            items.append(.compaction(row))
        case .question(let row):
            flushStretch()
            items.append(.question(row))
        }
    }
    // Runs with no spawn call in this turn (older publishes, paged-out history) are recorded
    // at its end, as are runs that finished after its last word.
    placeStart()
    placeFinish()
    flushStretch()
    if case .thinking(let text, let seconds, _, let since)? = liveThinking {
        // Only what the provider shared, parsed as it grows; with none, the live line stays a line.
        let shared = RPCContentBlock.normalizedThinking(text)
        items.append(.thinking(id: nextID("thinking"), text: shared, blocks: nativeThinkingIsReadable(shared) ? thinking(shared) : [],
                               seconds: seconds, live: true, since: since))
    }
    // An error the turn ends with shows in full: with Retry once the turn is over, as the
    // retry line while pi retries it. One the turn went on from was retried: it folds.
    if case .error(let id, let error, _, _)? = items.last {
        if !live {
            items[items.count - 1] = .error(id: id, error: error, final: true, folded: false)
        } else if let retry = errors.retry {
            items[items.count - 1] = .retrying(id: id, line: NativeRetryLine(
                title: error.recoveryTitle, glyph: error.kind == .timeout ? "hourglass" : "arrow.clockwise",
                attempt: retry.attempt, maxAttempts: retry.maxAttempts, retryAt: retry.retryAt))
        } else if error.canRecoverWhileLive {
            // Retry events follow the failed message. Don't flash a red card between them.
            items.removeLast()
        } else {
            items[items.count - 1] = .error(id: id, error: error, final: false, folded: false)
        }
    }
    // A failed request, or pi retrying it, is what the live turn ends in: nothing else moves.
    var endsInError = false
    switch items.last {
    case .error?, .retrying?: endsInError = true
    default: break
    }
    // The request that wrote the reply: the turn's last answer pi finished, when the host timed it.
    var timing: NativeResponseTimingReport?
    if !live, !endsInError {
        let replies = messages.filter { $0.role == "assistant" && $0.question == nil }
        if let last = replies.last, last.status != "error", last.status != "aborted", let measured = last.timing {
            let requests: Int
            if measured.harnessTimed == true {
                // Back-to-back thinking and reply messages from one harness step share `sentAt`.
                requests = max(1, Set(replies.compactMap { $0.timing?.sentAt }).count)
            } else {
                requests = replies.count
            }
            timing = NativeResponseTimingReport(measured, hasText: last.blocks.contains { $0.kind == .text && nativeThinkingIsReadable($0.text) },
                                                requests: requests)
            if errors.host != nil, var report = timing {
                report.note = report.note.replacingOccurrences(of: "this Mac", with: "the agent’s host")
                timing = report
            }
        }
    }
    return NativeTurnPresentation(items: items, changes: live ? nil : nativeTurnChanges(calls), toolCalls: toolCalls,
                                  // A question's record is stamped when it was answered, not when pi worked.
                                  endedAt: messages.filter { $0.question == nil }.compactMap(\.timestamp).max(),
                                  betweenTools: betweenTools && !endsInError, timing: timing,
                                  replyImages: nativeReplyImages(messages))
}

/// The files `messages` show as images, in order, one per source: the latest reply's, which read the file last.
func nativeReplyImages(_ messages: [NativeThreadMessage]) -> [NativeReplyImage] {
    var images: [NativeReplyImage] = []
    for message in messages where message.role == "assistant" {
        for image in message.blocks.lazy.compactMap(\.replyImages).joined() {
            if let known = images.firstIndex(where: { $0.source == image.source }) { images[known] = image } else { images.append(image) }
        }
    }
    return images
}

/// What a turn's errors need beyond its messages: the machine the agent runs on (Details'
/// Host, and whom a network error failed from) and pi's retry in progress.
public struct NativeTurnErrorContext: Equatable, Hashable, Sendable {
    public var host: String?
    public var retry: NativeThreadRetry?
    public var timeZone: TimeZone

    public init(host: String? = nil, retry: NativeThreadRetry? = nil, timeZone: TimeZone = .current) {
        self.host = host
        self.retry = retry
        self.timeZone = timeZone
    }

    /// The error a run of failed tries shows: the last one's, and how many there were.
    func error(_ tries: [NativeThreadMessage]) -> NativeTurnError {
        let last = tries.last
        let text = last?.blocks.filter { $0.kind == .text }.map(\.text).last ?? ""
        return NativeTurnError(id: last?.entryID ?? "", text: text, provider: last?.provider, model: last?.model, host: host, attempts: tries.count,
                               firstAt: tries.first?.timestamp, at: last?.timestamp, timeZone: timeZone)
    }
}

/// A stretch's thinking as the expanded row draws it: normalized (no gap where an empty
/// summary part was), then parsed as Markdown.
public func nativeThinkingBlocks(_ text: String) -> [NativeMarkdownBlock] {
    nativeMarkdownBlocks(RPCContentBlock.normalizedThinking(text))
}

/// Thinking a reader can read: anything but whitespace.
public func nativeThinkingIsReadable(_ text: String) -> Bool {
    text.contains { !$0.isWhitespace }
}

/// Thinking timed at half a second or more, long enough to say how long.
public func nativeThoughtIsTimed(_ seconds: Double?) -> Bool {
    (seconds ?? 0) >= 0.5
}

/// "Thought for 4s", "Thought for 1m 04s", or "Thought" when it was shorter than half a
/// second or the host never timed it.
public func nativeThoughtText(_ seconds: Double?) -> String {
    guard let seconds, nativeThoughtIsTimed(seconds) else { return "Thought" }
    return "Thought for " + (seconds < 60 ? "\(Int(seconds.rounded()))s" : nativeDurationText(seconds))
}

/// `nativeThoughtText` as VoiceOver says it: "Thought for 4 seconds", "Thought for 1 minute
/// 4 seconds".
public func nativeThoughtSpokenText(_ seconds: Double?) -> String {
    guard let seconds, nativeThoughtIsTimed(seconds) else { return "Thought" }
    return "Thought for " + nativeSpokenDuration(seconds)
}

/// A duration as VoiceOver says it: "4 seconds", "1 minute 4 seconds", "2 hours 5 minutes".
func nativeSpokenDuration(_ seconds: Double) -> String {
    func unit(_ count: Int, _ name: String) -> String { "\(count) \(name)" + (count == 1 ? "" : "s") }
    if seconds < 60 { return unit(Int(seconds.rounded()), "second") }
    let whole = Int(seconds)
    let parts = whole < 3600
        ? [unit(whole / 60, "minute"), whole % 60 > 0 ? unit(whole % 60, "second") : nil]
        : [unit(whole / 3600, "hour"), (whole % 3600) / 60 > 0 ? unit((whole % 3600) / 60, "minute") : nil]
    return parts.compactMap { $0 }.joined(separator: " ")
}

// MARK: Question records (QuestionAnswered)

/// A question pi asked, as the thread keeps it where pi asked: one line, "Agent asked:" and the
/// question, then the answer as the user's bubble (the option's title, Yes or No, or the text
/// the user typed) with "2:51 PM · answered" under it. A question nobody answered (dismissed, or
/// its timeout passed) is the line alone, ending "· not answered".
public struct NativeQuestionRecordRow: Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var question: String
    /// The answer's title, in semibold: the chosen option's title, or Yes or No.
    public var title: String?
    /// Text under the title, or the typed answer on its own.
    public var text: String?
    public var answered: Bool
    /// When it was answered (ms).
    public var answeredAt: Double?

    public init(id: String, question: String, title: String? = nil, text: String? = nil, answered: Bool, answeredAt: Double? = nil) {
        self.id = id
        self.question = question
        self.title = title
        self.text = text
        self.answered = answered
        self.answeredAt = answeredAt
    }

    public init(entryID: String, record: NativeQuestionRecord, endedAt: Double?) {
        let question = record.question.trimmingCharacters(in: .whitespacesAndNewlines)
        var title: String?
        var text: String?
        let answered = record.outcome == .answered
        if answered {
            switch record.kind {
            case .select:
                title = record.answer.flatMap { NativeQuestionOption.options([$0]).first?.title }
            case .confirm:
                title = record.confirmed.map { $0 ? NativeConfirmAnswers.yes : NativeConfirmAnswers.no }
            case .input, .editor, nil:
                text = record.answer
            }
            // An empty field sent is still an answer.
            if title == nil, (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = "An empty answer" }
        }
        self.init(id: entryID, question: question.isEmpty ? "A question" : question, title: title, text: text,
                  answered: answered, answeredAt: answered ? endedAt : nil)
    }

    /// "2:51 PM · answered", shown under the bubble like every bubble's time.
    public func caption(timeZone: TimeZone = .current) -> String? {
        guard answered else { return nil }
        return answeredAt.map { nativeClockText($0, timeZone: timeZone) + " · answered" } ?? "answered"
    }

    /// What VoiceOver reads for the whole record.
    public var accessibilityLabel: String {
        let answer = [title, text].compactMap { $0 }.joined(separator: ", ")
        return answered ? "Agent asked: \(question), you answered: \(answer)" : "Agent asked: \(question), not answered"
    }
}
