import SwiftUI
import UIKit
import ShepherdUI
import ShepherdViews
import ShepherdProtocol
import ShepherdRemote

/// The user's turn: one `SHUserBubble` per message, each with its time (touch has no hover, so
/// times show at rest). Messages the queue delivered together open with "From the queue · N". A
/// send pi has not read yet stands at 70%.
struct UserTurnView: View, Equatable {
    struct Bubble: Equatable {
        var text: String
        /// Each design reference it carried: the piece (named as the thread's host sees it), its
        /// chip's crumbs and version.
        var pieces: [DesignReference?] = []
        var references: [[String]] = []
        var versions: [String?] = []
        var images: Int
        /// The images when the thread names every one (its pictures draw in the bubble); else the count stands as chips.
        var imageRefs: [NativeImageRef] = []
        var caption: String?
        var pending: Bool
        /// The skill or prompt template it was sent as, leading the bubble (SentCommandsA).
        var command: NativeSentCommand?
        /// A screen capture's message (MobileCapture): a video card, its poster and duration, the note under them.
        var capture: NativeCaptureCard?
        /// What dispatched threads sent back: their cards stand here, and no bubble.
        var workReports: [NativeWorkReport] = []
        var sentAt: Double?
    }

    /// One block of the turn as it draws: a bubble, or a card of adjacent agent messages.
    enum Block: Equatable {
        case bubble(Bubble)
        case agents(id: String, messages: [NativeAgentMessageItem], sentAt: Double?)

        /// A card stands clear of its neighbour; bubbles in a row sit close.
        var isCard: Bool {
            switch self {
            case .bubble(let bubble): !bubble.workReports.isEmpty
            case .agents: true
            }
        }
    }

    let blocks: [Block]
    var fromQueue: Int?
    /// Under the last bubble while the host has not accepted it ("Sending…").
    var note: String?
    /// The thread's host: a reference chip's picture comes from its files.
    var host: UUID?

    init(turn: NativeTurn, host: UUID? = nil) {
        self.host = host
        blocks = turn.blocks.map { block in
            switch block {
            case .bubble(let bubble):
                // References show as chips above the words, so the line that names them comes off.
                .bubble(Bubble(text: bubble.references.isEmpty ? bubble.text : DesignReferenceFence.withoutHumanLine(bubble.text, count: bubble.references.count),
                               pieces: bubble.references.map(\.reference),
                               references: bubble.references.map(DesignReferencePresentation.crumbs),
                               versions: bubble.references.map { DesignReferencePresentation.version($0.revision) },
                               images: bubble.images, imageRefs: bubble.imageRefs, caption: bubble.sentAt.map { nativeClockText($0) }, pending: bubble.pending,
                               command: bubble.command, capture: bubble.capture, workReports: bubble.workReports, sentAt: bubble.sentAt))
            case .agents(let id, let messages, let sentAt):
                .agents(id: id, messages: messages, sentAt: sentAt)
            }
        }
        fromQueue = turn.fromQueue
        note = turn.sendingNote
    }

    static func == (lhs: UserTurnView, rhs: UserTurnView) -> Bool {
        lhs.blocks == rhs.blocks && lhs.fromQueue == rhs.fromQueue && lhs.note == rhs.note && lhs.host == rhs.host
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: MobileLayout.turnItemSpacing) {
            if let fromQueue { SHQueueDivider(count: fromQueue) }
            VStack(alignment: .trailing, spacing: MobileLayout.activitySpacing) {
                // By position: an echo and the message pi saves for it have different entries,
                // and the bubble must stay one view to settle in place (70% → 100%).
                ForEach(Array(blocks.enumerated()), id: \.offset) { position, block in
                    blockView(block, last: position == blocks.count - 1)
                        // A card stands clear of its neighbour; bubbles in a row sit close.
                        .padding(.top, position > 0 && (block.isCard || blocks[position - 1].isCard) ? SH.Space.m : 0)
                        .opacity(blockOpacity(block))
                        .shAnimation(.hover, value: blockPending(block))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// A send pi has not read yet stands at 70%; a card always stands full.
    private func blockOpacity(_ block: Block) -> Double {
        if case .bubble(let bubble) = block, bubble.pending, bubble.workReports.isEmpty { return 0.7 }
        return 1
    }

    private func blockPending(_ block: Block) -> Bool {
        if case .bubble(let bubble) = block { return bubble.pending }
        return false
    }

    @ViewBuilder private func blockView(_ block: Block, last: Bool) -> some View {
        switch block {
        case .bubble(let bubble):
            VStack(alignment: .trailing, spacing: SH.Space.s) {
                ForEach(Array(bubble.references.enumerated()), id: \.offset) { index, crumbs in
                    if let host {
                        MobileReferenceChip(host: host, reference: bubble.pieces[index], crumbs: crumbs, version: bubble.versions[index])
                    } else {
                        SHDesignReferenceChip(crumbs: crumbs, version: bubble.versions[index]).fixedSize(horizontal: true, vertical: false)
                    }
                }
                if !bubble.workReports.isEmpty {
                    WorkReportCard<SHCodeBlock>(reports: bubble.workReports, at: bubble.sentAt).equatable()
                } else if let capture = bubble.capture {
                    // The images it carries are the agent's (its contact sheet and frames): never drawn here.
                    SHUserBubble(capture.note, attachments: [],
                                 timestamp: bubble.caption, note: last ? note : nil) {
                        CaptureCardHead(capture: capture, refs: bubble.imageRefs)
                    }
                } else if !bubble.text.isEmpty || bubble.images > 0 || bubble.references.isEmpty || bubble.command != nil {
                    // The skill file is on the agent's host, so touch has Copy and no Open.
                    SHUserBubble(bubble.text, attachments: bubble.imageRefs.isEmpty ? Array(repeating: "Image", count: bubble.images) : [],
                                 timestamp: bubble.caption, note: last ? note : nil) {
                        // The images it carries, in the bubble above its words (GXImagesSent), when the host names each of them.
                        if !bubble.imageRefs.isEmpty {
                            SentImages(refs: bubble.imageRefs, names: bubble.imageRefs.indices.map { "Image \($0 + 1)" }, origin: "Sent by you")
                        }
                        if let command = bubble.command {
                            SHSentCommand(kind: command.kind == .skill ? .skill : .prompt, name: command.name,
                                          meta: command.meta, text: command.text)
                            ForEach(command.additionalSkills, id: \.name) { skill in
                                SHSentCommand(kind: .skill, name: skill.name, meta: skill.meta, text: skill.text)
                            }
                        }
                    }
                }
            }
        case .agents(_, let messages, let sentAt):
            AgentMessageCard<SHCodeBlock>(messages: messages, at: sentAt).equatable()
        }
    }
}

/// What an agent turn can do beyond drawing itself. Closures stay out of equality: a turn
/// compares only whether each action exists.
struct AgentTurnActions {
    /// Resend the prompt that opened this turn; nil hides Retry.
    var retry: (() -> Void)?
    /// No checkpoint to continue from: puts the failed prompt back in the composer; nil hides it.
    var restore: (() -> Void)?
    /// Open review at a file (the changes card, an edit line); nil hides Review.
    var review: ((String) -> Void)?
    /// Open review on all of the turn's changes (the changes card's Review).
    var reviewChanges: (() -> Void)?
    /// Open the turn's first subagent (the footer's "3 subagents").
    var subagents: (() -> Void)?
    /// The changes card of a turn the host recorded: Review scoped to it, Undo and Redo.
    var reviewTurn: ((UUID) -> Void)?
    var undo: ((UUID) -> Void)?
    var redo: ((UUID) -> Void)?
}

/// One agent turn (MobileThread board): thinking, prose, activity lines, the subagent record
/// (where they started and where they finished), notes and errors, then, once finished, the
/// changes card and the footer. In a design's chat, the comments the design agent proposed from
/// Pencil markup follow its words (iPadDesign), in place of their call's activity line.
/// Everything it draws was derived once per turn change (`NativeTurnPresentation`).
struct AgentTurnView<Proposals: View>: View, Equatable {
    let thread: AgentRef
    let presentation: NativeTurnPresentation
    let live: Bool
    /// The turn's row: whose "Worked for" fold the reader opened (`ComposerPresentation.openWork`).
    var turnID = ""
    /// How many subagents the turn started (the footer's "3 subagents").
    var subagents = 0
    /// Timestamp (ms) of the user message that opened this turn: the footer's time and duration.
    var startedAt: Double?
    /// The live turn is between tools (`NativeThreadStore.showsThinking`): it ends in the live
    /// "Thinking…" (LiveText).
    var thinking = false
    var wait = NativeLiveWait()
    /// The "Edited N files" card, once the turn is over.
    var changes: NativeChangesCard?
    /// Its Undo or Redo is on its way to the host.
    var changesBusy = false
    /// Comments proposed from Pencil markup (a design's chat), drawn by `proposalsView`.
    var proposals: NativeMarkupProposals?
    /// The Work cards among this turn's notes. Prose, including the live tail, always draws normally.
    /// Optional: a transcript drawn outside the app's scenes has none, and shows the card.
    @Environment(MobileAppearance.self) private var appearance: MobileAppearance?
    var actions = AgentTurnActions()
    @ViewBuilder var proposalsView: () -> Proposals
    @Environment(MobileNavigator.self) private var navigator
    private var expansion: ComposerPresentation { navigator.composerPresentation.state(for: thread) }

    static func == (lhs: AgentTurnView, rhs: AgentTurnView) -> Bool {
        lhs.thread == rhs.thread && lhs.presentation == rhs.presentation && lhs.live == rhs.live && lhs.turnID == rhs.turnID
            && lhs.subagents == rhs.subagents && lhs.startedAt == rhs.startedAt && lhs.thinking == rhs.thinking
            && lhs.wait == rhs.wait && lhs.changes == rhs.changes && lhs.changesBusy == rhs.changesBusy && lhs.proposals == rhs.proposals
            && (lhs.actions.undo == nil) == (rhs.actions.undo == nil)
            && (lhs.actions.retry == nil) == (rhs.actions.retry == nil)
            && (lhs.actions.restore == nil) == (rhs.actions.restore == nil)
            && (lhs.actions.review == nil) == (rhs.actions.review == nil)
            && (lhs.actions.reviewChanges == nil) == (rhs.actions.reviewChanges == nil)
            && (lhs.actions.subagents == nil) == (rhs.actions.subagents == nil)
    }

    var body: some View {
        let fold = presentation.workFold(live: live)
        let open = expansion.openWork.contains(turnID)
        VStack(alignment: .leading, spacing: MobileLayout.turnItemSpacing) {
            if fold != nil {
                SHWorkedFor(nativeWorkedForText(startedAt: startedAt, endedAt: presentation.endedAt),
                            spokenTitle: nativeWorkedForSpokenText(startedAt: startedAt, endedAt: presentation.endedAt),
                            isExpanded: Binding(get: { open }, set: { _ in
                                if expansion.openWork.remove(turnID) == nil { expansion.openWork.insert(turnID) }
                            }))
            }
            ForEach(presentation.items) { item in
                if open || fold?.hidden.contains(item.id) != true {
                    itemView(item)
                } else if case .activity(_, let bursts) = item, bursts.contains(where: \.showsBoard) {
                    // A closed fold keeps the boards the agent showed: they are what it put in front of the reader.
                    ActivityLinesView(bursts: bursts.filter(\.showsBoard), review: actions.review, thread: thread).equatable()
                }
            }
            if proposals != nil, !live { proposalsView() }
            if thinking { LiveWaitLine(wait: wait) }
            if !live, !presentation.items.isEmpty {
                if let changes, appearance?.showsEditedFiles != false { changesCard(changes) }
                if !presentation.endsInError { footer }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func itemView(_ item: NativeTurnPresentation.Item) -> some View {
        switch item {
        case .thinking(let id, _, let blocks, let seconds, let live, let since):
            ThinkingRow(seconds: seconds, blocks: blocks, live: live, since: since, isExpanded: expansion.openThinking.contains(id)) {
                if expansion.openThinking.remove(id) == nil { expansion.openThinking.insert(id) }
            }
            .equatable()
        case .prose(_, _, let prose):
            ProseView(prose: prose, writingFence: live && prose.endsInOpenFence).equatable()
                .environment(\.shProseHTML, true)
                .environment(\.shProsePictures, SHProsePictures(presentation.replyImages))
        case .activity(_, let bursts):
            // The proposals card stands for its call.
            let shown = proposals == nil ? bursts : bursts.filter { !$0.calls.allSatisfy { $0.name == "markup_propose" } }
            if !shown.isEmpty {
                ActivityLinesView(bursts: shown, review: actions.review, thread: thread).equatable()
            }
        case .subagents(_, let lines):
            // Where they started, and where they finished: both open the thread's subagents.
            // Adjacent, they sit together as activity lines do.
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                ForEach(lines, id: \.title) { line in
                    SHSubagentRecordLine(title: line.title, meta: line.meta, action: actions.subagents)
                }
            }
        case .goalRecord(_, let text):
            GoalRecordLine(text: text)
        case .hook(_, let row):
            HookEventRow(row: row).equatable()
        case .images(_, let images):
            // What the agent made or a tool returned, where it happened (GXImagesReceived): the neutral count, then the pictures.
            VStack(alignment: .leading, spacing: SH.Space.m) {
                SHThreadImageLabel(nativeCount(images.count, "image"))
                ReceivedImages(refs: images)
            }
        case .note(_, let text):
            Text(text).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                .lineLimit(3).truncationMode(.tail).textSelection(.enabled)
                .padding(.leading, MobileLayout.noteIndent)
                .overlay(alignment: .leading) { Color.sh.lineStrong.frame(width: SHThreadMetrics.ruleWidth) }
        case .error(_, let error, let final, let folded):
            TurnErrorItem(error: error, folded: folded, retry: final ? actions.retry : nil, restore: final ? actions.restore : nil)
        case .retrying(_, let line):
            RetryLineItem(line: line)
        case .steer(_, let text, let sentAt, let images, let refs):
            SHUserBubble(text, attachments: refs.isEmpty ? Array(repeating: "Image", count: images) : [], timestamp: sentAt.map { nativeClockText($0) },
                         origin: .steered) {
                if !refs.isEmpty { SentImages(refs: refs, names: refs.indices.map { "Image \($0 + 1)" }, origin: "Sent by you") }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .workReports(_, let reports, let sentAt):
            WorkReportCard<SHCodeBlock>(reports: reports, at: sentAt).equatable()
        case .agentMessages(_, let messages, let sentAt):
            AgentMessageCard<SHCodeBlock>(messages: messages, at: sentAt).equatable()
        case .compaction(let row):
            // Where it happened; Show summary opens what the agent kept in place.
            CompactionItem(row: row)
        case .question(let row):
            // Where pi asked, and the answer as the user's bubble.
            QuestionRecordView(row: row)
        }
    }

    /// The "Edited N files" card (ChangesStates › ChangesCard): Undo while the host can put the
    /// turn's edits back, Redo once undone, Review scoped to the turn, a row opening its file.
    private func changesCard(_ card: NativeChangesCard) -> some View {
        let turnID = card.turnID
        let undo = turnID.flatMap { id in actions.undo.map { undo in { undo(id) } } }
        let redo = turnID.flatMap { id in actions.redo.map { redo in { redo(id) } } }
        let review = turnID.flatMap { id in actions.reviewTurn.map { review in { review(id) } } } ?? actions.reviewChanges
        return SHTurnChangesCard(
            title: card.title, added: card.added, removed: card.removed,
            files: card.rows.map {
                SHTurnChangesCard.File(path: $0.path, directory: $0.directory, name: $0.name, isNew: $0.isNew, added: $0.added, removed: $0.removed)
            },
            total: card.fileCount, undone: card.state == .undone, busy: changesBusy,
            onUndo: card.state == .ready && card.canUndo ? undo : nil,
            onRedo: card.state == .undone && card.canRedo ? redo : nil,
            onReview: review,
            onOpen: actions.review)
        .equatable()
    }

    /// Copy and Retry, then "2:44 PM · 3m 12s · 6 tool calls", and "3 subagents" as a link.
    /// A folded turn's footer is its time alone: "Worked for" already says how long, and its line opens to the calls.
    private var footer: some View {
        let runs = subagents
        let meta = presentation.workFold(live: live) != nil ? startedAt.map { nativeClockText($0) } ?? ""
            : [nativeTurnTimeText(startedAt: startedAt, endedAt: presentation.endedAt),
               presentation.toolCalls > 0 ? nativeCount(presentation.toolCalls, "tool call") : nil]
                .compactMap { $0 }.joined(separator: " · ")
        return SHTurnFooter(
            meta: meta,
            link: runs == 0 || actions.subagents == nil ? nil : nativeCount(runs, "subagent"),
            onLink: actions.subagents,
            onCopy: presentation.hasCopyText ? { UIPasteboard.general.string = presentation.copyText } : nil,
            onRetry: actions.retry,
            timing: presentation.timing.map(SHResponseTimingModel.init))
        // The glyphs sit flush with the reply's text (iPadReview), the 44pt targets reaching out into the gutter.
        .padding(.leading, -(SH.Height.touch - SHThreadMetrics.footerGlyph) / 2)
    }
}

/// A question pi asked, where it asked (QuestionAnswered): "Agent asked:" and the question, then
/// the answer as the user's bubble with its time (touch has no hover, so it shows at rest).
struct QuestionRecordView: View {
    let row: NativeQuestionRecordRow

    var body: some View {
        SHQuestionRecord(question: row.question, title: row.title, text: row.text, answered: row.answered,
                         timestamp: row.caption())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.accessibilityLabel)
    }
}

/// Agent prose: parsed Markdown drawn by `SHAgentProse`, inline runs styled once per text
/// (`SHProseInline`). A host's files are not on this device: the images it serves are fetched
/// (`SHProsePictures`), and any other is a chip.
struct ProseView: View, Equatable {
    let prose: NativeProse
    var writingFence = false

    init(prose: NativeProse, writingFence: Bool = false) {
        self.prose = prose
        self.writingFence = writingFence
    }

    var body: some View {
        let last = prose.chunks.last?.id
        SHProseChunks(prose.chunks, id: \.id, continuesList: \.continuesList, estimatedHeight: \.height, eagerTail: Self.lazyChunks ? prose.eagerTail : .max) { chunk in
            ProseChunkView(chunk: chunk, writingFence: writingFence && chunk.id == last).equatable()
        }
        .frame(maxWidth: SHThreadMetrics.proseMeasure, alignment: .leading)
    }

    /// Every chunk is laid out for real on iOS, a giant reply's too (`NativeProse.eagerTail`): the transcript anchors on
    /// row ids and the subagent run opens at its tail under a native bottom anchor, and a lazy stack nested in those lazy
    /// rows (whose height they estimate) drew a reply blank on iOS 27.0. Laziness for iOS 27.1 and later waits on the
    /// scroll-up check on the iPhone and the iPad there, at light and dark, in the thread and in a subagent run.
    static let lazyChunks = false
}

/// One chunk of a reply's prose (`ProseView`), drawn by `SHProseChunk`. Equatable, so a chunk
/// that did not change is not drawn again.
struct ProseChunkView: View, Equatable {
    let chunk: NativeProseChunk
    let writingFence: Bool

    var body: some View {
        let parts = zip(chunk.parts, ProseBlocks.styled(chunk.blocks)).map { part, block in
            SHProsePart(id: .init(block: part.id.block, stretch: part.id.stretch), block: block)
        }
        SHProseChunk<SHCodeBlock>(parts, writingFence: writingFence)
            .frame(maxWidth: SHThreadMetrics.proseMeasure, alignment: .leading)
    }
}

/// Consecutive activity lines (MobileThread: one line per burst of work), each expanding to its
/// calls. The running call's line is the thread's live indicator (LiveText).
struct ActivityLinesView: View, Equatable {
    let bursts: [NativeActivityBurst]
    var review: ((String) -> Void)?
    /// Whose thread: a board call's card reads the host's copy for it (`MobileBoardCard`).
    var thread: AgentRef?

    static func == (lhs: ActivityLinesView, rhs: ActivityLinesView) -> Bool {
        lhs.bursts == rhs.bursts && (lhs.review == nil) == (rhs.review == nil) && lhs.thread == rhs.thread
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MobileLayout.activitySpacing) {
            ForEach(bursts) { burst in
                if let thread, let board = burst.calls.first?.designBoard, burst.calls.count == 1 {
                    MobileBoardCard(thread: thread, id: board) { ActivityLineView(burst: burst, review: review).equatable() }
                } else {
                    ActivityLineView(burst: burst, review: review).equatable()
                }
            }
        }
    }
}

/// One burst of tool work: `ThreadActivityLine`, as the Mac draws it, with the full output in a sheet.
struct ActivityLineView: View, Equatable {
    let burst: NativeActivityBurst
    var review: ((String) -> Void)?
    /// A thread iPad keeps mounted behind the selected one presents nothing (`threadDetailActive`).
    @Environment(\.threadDetailActive) private var detailActive

    static func == (lhs: ActivityLineView, rhs: ActivityLineView) -> Bool {
        lhs.burst == rhs.burst && (lhs.review == nil) == (rhs.review == nil)
    }

    var body: some View {
        ThreadActivityLine(burst: burst, review: review, presents: detailActive,
                           imageDetails: { AnyView(ReceivedImages(refs: $0.observationImages)) }) { output, _ in ToolOutputSheet(output: output) }
    }
}

struct ToolOutputSheet: View {
    let output: ThreadToolOutput
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView([.vertical, .horizontal]) {
                Text(output.text).font(.sh(.code)).lineSpacing(SHTextStyle.code.lineSpacing).foregroundStyle(Color.sh.textSecondary)
                    .textSelection(.enabled).fixedSize().padding(MobileLayout.gutter)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .safeAreaInset(edge: .bottom) {
                if output.truncated {
                    Text("The host left part of this output out; the full text is in the agent's session file.")
                        .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).padding(MobileLayout.gutter)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.sh.bgWindow)
                }
            }
            .background(Color.sh.bgWindow)
            .navigationTitle(output.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = output.text }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
