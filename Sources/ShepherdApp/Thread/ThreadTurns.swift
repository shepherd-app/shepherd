import Observation
import SwiftUI
import AppKit
import ShepherdUI
import ShepherdViews
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

/// Whether the pointer is over one message (a turn). The turn owns it, and only what shows its
/// quiet details reads it: an agent turn's footer, or a user turn (just its bubbles). The
/// pointer crossing a thread never re-renders an agent turn's parts, other turns, or the thread.
@MainActor
@Observable
final class MessageHover {
    var hovering: Bool

    /// `hovering` seeds the state, for previews and tests.
    init(hovering: Bool = false) {
        self.hovering = hovering
    }
}

extension View {
    /// Reports the pointer entering and leaving this message to `hover`. The whole row counts:
    /// hover follows hit-testing, so without the shape the gaps between parts and the hidden
    /// details' own place would drop it, and the footer would fade away on the way to it.
    func messageHover(_ hover: MessageHover) -> some View {
        contentShape(Rectangle())
            .onHover { inside in
                if hover.hovering != inside { hover.hovering = inside }
            }
    }
}

/// The user's turn: one `SHUserBubble` per message, each with its time beneath while the turn
/// is hovered. Messages the queue delivered together open with "From the queue · N", one bubble
/// per message with the time it was sent. A send pi has not read yet stands at 70%. No speaker
/// label: shape carries the role.
struct UserTurn: View, Equatable {
    /// One bubble as the turn draws it.
    struct Bubble: Equatable {
        var text: String
        var images: Int
        /// The time: "2:41 PM", or "10:58" in a child's transcript.
        var caption: String?
        var pending: Bool
        /// The design references it carries, drawn as chips above its words.
        var references: [DesignReferenceRecord] = []
        /// The page elements it carries, as chips beside the references.
        var elements: [BrowserElement] = []
        /// The images it carries, when the host names every one: thumbnails above the bubble. Otherwise `images` chips.
        var imageRefs: [NativeImageRef] = []
        /// The skill or prompt template it was sent as, leading the bubble (SentCommandsA).
        var command: NativeSentCommand?
        /// A screen capture's message (CaptureThread): its contact sheet and label in the bubble, the note under them.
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
    /// How many images the host named across the turn's bubbles.
    private var sentImages: Int {
        blocks.reduce(0) {
            switch $1 {
            case .bubble(let bubble): $0 + bubble.imageRefs.count
            case .agents: $0
            }
        }
    }
    /// "From the queue · N" above the bubbles, when the queue delivered them.
    var fromQueue: Int?
    /// Follows the last time and always shows: "from parent" in a child's transcript.
    var note: String?
    @State private var hover: MessageHover

    /// A thread's user turn: each bubble with its own time.
    init(turn: NativeTurn, hover: MessageHover? = nil) {
        self.init(blocks: turn.blocks.map { block in
            switch block {
            case .bubble(let bubble):
                // Its chips stand for the line saying how many references went with it.
                .bubble(Bubble(text: bubble.references.isEmpty ? bubble.text
                                   : DesignReferenceFence.withoutHumanLine(bubble.text, count: bubble.references.count),
                               images: bubble.images, caption: bubble.sentAt.map { nativeClockText($0) }, pending: bubble.pending,
                               references: bubble.references, elements: bubble.elements, imageRefs: bubble.imageRefs, command: bubble.command,
                               capture: bubble.capture, workReports: bubble.workReports, sentAt: bubble.sentAt))
            case .agents(let id, let messages, let sentAt):
                .agents(id: id, messages: messages, sentAt: sentAt)
            }
        }, fromQueue: turn.fromQueue, note: turn.sendingNote, hover: hover)
    }

    /// A transcript's turn (the subagent inspector): `caption` under the last message.
    init(messages: [NativeThreadMessage], caption: String? = nil, note: String? = nil, hover: MessageHover? = nil) {
        let bubbles = messages.enumerated().map { index, message in
            Bubble(text: message.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n"),
                   images: message.blocks.count { $0.kind == .unsupportedImage },
                   caption: index == messages.count - 1 ? caption : nil,
                   pending: message.status == "pending" || message.status == "queued")
        }
        self.init(bubbles: bubbles, note: note, hover: hover)
    }

    /// `hover` seeds the pointer state, for previews and tests.
    init(bubbles: [Bubble], fromQueue: Int? = nil, note: String? = nil, hover: MessageHover? = nil) {
        self.init(blocks: bubbles.map(Block.bubble), fromQueue: fromQueue, note: note, hover: hover)
    }

    init(blocks: [Block], fromQueue: Int? = nil, note: String? = nil, hover: MessageHover? = nil) {
        self.blocks = blocks
        self.fromQueue = fromQueue
        self.note = note
        _hover = State(initialValue: hover ?? MessageHover())
    }

    static func == (lhs: UserTurn, rhs: UserTurn) -> Bool {
        lhs.blocks == rhs.blocks && lhs.fromQueue == rhs.fromQueue && lhs.note == rhs.note
    }

    var body: some View {
        let _ = SHRenderProbe.tick("thread.userTurn")
        VStack(alignment: .trailing, spacing: AppLayout.blockSpacing) {
            if let fromQueue { SHQueueDivider(count: fromQueue) }
            VStack(alignment: .trailing, spacing: AppLayout.activitySpacing) {
                // By position, not entry: an echo and the message pi saves for it have different
                // entries, and the bubble must stay one view to settle in place (70% → 100%).
                ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                    let last = index == blocks.count - 1
                    blockView(block, last: last)
                        // A card stands clear of its neighbour; bubbles in a row sit close.
                        .padding(.top, index > 0 && (block.isCard || blocks[index - 1].isCard) ? SH.Space.m : 0)
                        .opacity(blockOpacity(block))
                        .shAnimation(.hover, value: blockPending(block))
                }
            }
            // The neutral count of the images the turn carries (ThreadImagesSent), from the images the host actually named; a turn whose images it
            // did not name keeps its "Image" chips and says nothing here. No verb: pi's saved image has no file name and no producer.
            if sentImages > 0, !blocks.contains(where: { if case .bubble(let bubble) = $0 { bubble.capture != nil } else { false } }) {
                SHActivityLine(kind: .images, label: nativeCount(sentImages, "image"), meta: "")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .messageHover(hover)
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
            // No board draws a sent message's page elements as chips (the user's decision,
            // 2026-09-29): only the composer's chip and the queue row's stand for them.
            VStack(alignment: .trailing, spacing: SH.Space.s) {
                if !bubble.workReports.isEmpty {
                    WorkReportCard<HighlightedCodeBlock>(reports: bubble.workReports, at: bubble.sentAt).equatable()
                } else if let capture = bubble.capture {
                    // The images it carries are the agent's (its contact sheet and frames): never drawn here.
                    SHUserBubble(capture.note, attachments: [],
                                 timestamp: bubble.caption, note: last ? note : nil, revealed: hover.hovering) {
                        CaptureCardHead(capture: capture, refs: bubble.imageRefs)
                    }
                } else {
                SHUserBubble(bubble.text, attachments: bubble.imageRefs.isEmpty ? Array(repeating: "Image", count: bubble.images) : [],
                             timestamp: bubble.caption, note: last ? note : nil, revealed: hover.hovering) {
                    if let command = bubble.command {
                        SentCommandLine(command: command)
                        ForEach(command.additionalSkills, id: \.name) { skill in SentCommandLine(command: skill) }
                    }
                    if !bubble.references.isEmpty { SentReferenceChips(records: bubble.references) }
                    // The images it carries, in the bubble above its words (GXImagesSent), when the host names each of them.
                    if !bubble.imageRefs.isEmpty {
                        SentImages(refs: bubble.imageRefs, names: bubble.imageRefs.indices.map { "Image \($0 + 1)" }, origin: "Sent by you")
                    }
                }
                // On macOS, combining selectable text with a hidden timestamp
                // can leave a plain bubble with no spoken text.
                }
            }
        case .agents(_, let messages, let sentAt):
            AgentMessageCard<HighlightedCodeBlock>(messages: messages, at: sentAt).equatable()
        }
    }
}

/// A capture's head in its bubble (CaptureThread): a video card, its poster with ▶ and "Capture 0:33".
/// The note is the bubble's text. On the Mac that recorded it, the poster is the video's first frame
/// and a click plays it in the viewer; elsewhere the poster comes from the message's images (a
/// marked frame, else the first cell of the contact sheet) and a click shows that frame.
struct CaptureCardHead: View {
    let capture: NativeCaptureCard
    let refs: [NativeImageRef]
    @Environment(\.viewImages) private var view
    @Environment(\.threadImages) private var images
    @State private var poster: CGImage?
    @State private var local: URL?

    var body: some View {
        let sh = Color.sh
        VStack(alignment: .leading, spacing: SH.Space.m) {
            Button(action: open) {
                ZStack {
                    if let poster {
                        Image(decorative: poster, scale: 1).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        sh.bgSunken.aspectRatio(16.0 / 10.0, contentMode: .fit)
                    }
                    SHGlyph.capture.image
                        .font(.shSans(AppLayout.captureStagePlayGlyph))
                        .foregroundStyle(sh.textPrimary)
                        .frame(width: AppLayout.captureStagePlay, height: AppLayout.captureStagePlay)
                        .background(sh.bgRaised, in: Circle())
                        .shPopover(radius: AppLayout.captureStagePlay / 2)
                }
                // The box takes the poster's shape, so no bars show beside it.
                .aspectRatio(poster.map { CGFloat($0.width) / CGFloat(max(1, $0.height)) } ?? 16.0 / 10.0, contentMode: .fit)
                .frame(maxWidth: AppLayout.captureCardWidest, maxHeight: AppLayout.captureCardTallest)
                .clipShape(RoundedRectangle(cornerRadius: SH.Radius.l))
                .shBorder(sh.lineSubtle, radius: SH.Radius.l)
            }
            .buttonStyle(.plain)
            .help(local == nil ? "The video is on the Mac that recorded it" : "Play the capture")
            .accessibilityLabel(local == nil ? "Capture poster" : "Play the capture")
            // The picture sits 8pt from the bubble's edges, as a sent image does.
            .padding(.top, -SHThreadImageMetrics.sentInset.top)
            .padding(.horizontal, -SHThreadImageMetrics.sentInset.side)
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.s) {
                SHGlyph.capture.image
                    .font(.shSans(AppLayout.captureCardGlyph))
                    .foregroundStyle(sh.textSecondary)
                    .accessibilityHidden(true)
                Text("Capture").font(.sh(.headline)).foregroundStyle(sh.textPrimary)
                Text(capture.duration).font(.sh(.ui)).monospacedDigit().foregroundStyle(sh.textSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Screen capture, \(capture.duration)")
        .task(id: (capture.folder ?? "") + "|" + (refs.first.map { "\($0.id)" } ?? "")) { await load() }
    }

    /// The video on this Mac: its first frame. Else the poster cut from the message's images.
    private func load() async {
        if let path = capture.folderPath(), CaptureViewerWindow.canOpen(path) {
            let folder = URL(fileURLWithPath: path)
            local = folder
            let file = try? CapturePaths.file(CaptureBuilder.posterFile, in: folder)
            poster = await Task.detached(priority: .userInitiated) {
                file.flatMap { try? Data(contentsOf: $0) }.flatMap { CapturePoster.image($0, cut: false, frames: 1, longest: CaptureBuilder.posterPixels) }
            }.value
            if poster != nil { return }
        }
        guard let pick = CapturePoster.source(images: refs.count), pick.index < refs.count, let images,
              case .image(let data) = await images.image(refs[pick.index]) else { return }
        let frames = capture.frames
        poster = await Task.detached(priority: .userInitiated) {
            CapturePoster.image(data, cut: pick.cut, frames: frames, longest: CaptureBuilder.posterPixels)
        }.value
    }

    private func open() {
        if let local {
            CaptureViewerWindow.open(folder: local, overPanels: false)
        } else if refs.count > 1 {
            // Not on this Mac: the frame the poster is.
            view(ThreadImageSet(refs: [refs[1]], names: ["Capture"], origin: "Capture"), 0)
        }
    }
}

/// A sent skill or prompt template's line in its bubble. A skill's SKILL.md opens when it is on
/// this Mac (a remote host's path is not).
struct SentCommandLine: View {
    let command: NativeSentCommand

    var body: some View {
        let file = command.location.flatMap { FileManager.default.fileExists(atPath: $0) ? URL(fileURLWithPath: $0) : nil }
        SHSentCommand(kind: command.kind == .skill ? .skill : .prompt, name: command.name, meta: command.meta,
                      text: command.text, open: file.map { url in { NSWorkspace.shared.open(url) } })
    }
}

/// Whether the reader, or a jump to something inside it, opened a turn's "Worked for" fold. Never saved: a finished turn starts
/// folded.
@MainActor
@Observable
final class ThreadWorkFold {
    var isOpen: Bool

    init(isOpen: Bool = false) {
        self.isOpen = isOpen
    }
}

/// A thread's folds by row, so a row scrolled away and back stays open. One object per turn: opening one redraws only its turn.
@MainActor
final class ThreadWorkFolds {
    private var folds: [String: ThreadWorkFold] = [:]

    func fold(_ rowID: String) -> ThreadWorkFold {
        if let fold = folds[rowID] { return fold }
        let fold = ThreadWorkFold()
        folds[rowID] = fold
        return fold
    }
}

/// One agent turn (SHThread board): thinking, prose, activity lines, the subagent record (where
/// they started and where they finished), then, once it has finished, the changes card and the
/// footer (shown while
/// the turn is hovered). Everything it shows was derived once per turn change
/// (`NativeTurnPresentation`), and it redraws only when that, its placement, or its flags
/// change; hovering redraws only the footer.
struct AgentTurn: View, Equatable {
    let presentation: NativeTurnPresentation
    /// True while this turn is the one streaming.
    let live: Bool
    var subagents = TurnSubagents()
    var subagentActions: SubagentActions? = nil
    /// Timestamp (ms) of the user message that opened this turn: the footer's time and duration.
    var startedAt: Double? = nil
    /// Resend the prompt that opened this turn; nil hides Retry.
    var retry: (() -> Void)? = nil
    /// No checkpoint to continue from: puts the failed prompt back in the composer; nil hides it.
    var restore: (() -> Void)? = nil
    /// Opens the review pane at a file.
    var review: ((String) -> Void)? = nil
    /// The turn the host recorded (its "Edited N files" card, with Undo and Redo).
    var recordedTurn: ChangesTurn? = nil
    var turnActions: TurnChangesActions? = nil
    /// The live turn is between tools (`NativeThreadStore.showsThinking`): it ends in the live
    /// line (LiveText), which says what `wait` does ("Waiting for response" and its clock).
    var thinking = false
    var wait = NativeLiveWait()
    /// The turn just arrived in a thread on screen: its first parts make their entrance too.
    /// Read only when the turn is created; not part of equality.
    var arriving = false
    /// The thread is on screen and caught up: parts that stream in make their entrance. False
    /// while it loads, so what a catch-up brings is simply there. Not part of equality.
    var settled = true
    /// The turn's footer (its time, Copy and Retry) ends it; an answer inside a design comment's
    /// card has none (DZCanvas).
    var footer = true
    /// What a Project conversation's typed references resolve to now. Part of equality: a task that resolves, finishes or goes redraws
    /// its card, though the turn's own messages did not change. Empty in every ordinary thread.
    var cards: [ProjectActionResolver.Card?] = []
    @Environment(\.projectActionCards) private var projectCards
    @Environment(\.projectWorkerThread) private var workerStyle
    /// The dispatches this thread sent, drawn where their `fleet_dispatch` calls are (FleetDispatch).
    @Environment(\.fleetThread) private var fleet
    @State private var openThinking: Set<String> = []
    /// The turn's fold as the thread holds it, so a jump into the turn can open it; nil where no thread does.
    var threadFold: ThreadWorkFold? = nil
    @State private var ownFold: ThreadWorkFold
    private var workOpen: Bool { (threadFold ?? ownFold).isOpen }
    @State private var shown = TurnShown()
    @State private var hover: MessageHover

    /// `hover` seeds the pointer state, for previews and tests.
    init(presentation: NativeTurnPresentation, live: Bool, subagents: TurnSubagents = TurnSubagents(),
         subagentActions: SubagentActions? = nil, startedAt: Double? = nil, retry: (() -> Void)? = nil, restore: (() -> Void)? = nil,
         review: ((String) -> Void)? = nil,
         recordedTurn: ChangesTurn? = nil, turnActions: TurnChangesActions? = nil,
         thinking: Bool = false, wait: NativeLiveWait = NativeLiveWait(), arriving: Bool = false, settled: Bool = true, footer: Bool = true,
         cards: [ProjectActionResolver.Card?] = [], hover: MessageHover? = nil, openThinking: Set<String> = [], workOpen: Bool = false, threadFold: ThreadWorkFold? = nil) {
        self.presentation = presentation
        self.live = live
        self.subagents = subagents
        self.subagentActions = subagentActions
        self.startedAt = startedAt
        self.retry = retry
        self.restore = restore
        self.review = review
        self.recordedTurn = recordedTurn
        self.turnActions = turnActions
        self.thinking = thinking
        self.wait = wait
        self.arriving = arriving
        self.settled = settled
        self.footer = footer
        self.cards = cards
        _hover = State(initialValue: hover ?? MessageHover())
        _openThinking = State(initialValue: openThinking)
        _ownFold = State(initialValue: ThreadWorkFold(isOpen: workOpen))
        self.threadFold = threadFold
    }

    /// A transcript with no store behind it (the subagent inspector): the presentation is
    /// memoised per turn. Its thinking is never live: a transcript holds finished messages, and
    /// the run's own tail says what moves (`RunLiveTail`).
    init(messages: [NativeThreadMessage], live: Bool) {
        self.init(presentation: TurnPresentationMemo.presentation(messages, live: false), live: live)
    }

    static func == (lhs: AgentTurn, rhs: AgentTurn) -> Bool {
        lhs.presentation == rhs.presentation && lhs.live == rhs.live && lhs.subagents == rhs.subagents
            && lhs.startedAt == rhs.startedAt && lhs.thinking == rhs.thinking && lhs.wait == rhs.wait && lhs.recordedTurn == rhs.recordedTurn
            && lhs.footer == rhs.footer && lhs.cards == rhs.cards
            && lhs.threadFold === rhs.threadFold
            && (lhs.turnActions == nil) == (rhs.turnActions == nil)
            && (lhs.retry == nil) == (rhs.retry == nil) && (lhs.restore == nil) == (rhs.restore == nil)
            && (lhs.review == nil) == (rhs.review == nil)
            && (lhs.subagentActions == nil) == (rhs.subagentActions == nil)
            && lhs.subagentActions?.inspectedRunID == rhs.subagentActions?.inspectedRunID
    }

    /// Parts that stream in once the turn is on screen (activity lines, prose, cards, notes,
    /// errors) fade in, and the changes card and footer that end it rise into place. Text inside
    /// a part, and the parts a turn opens or scrolls back in with, appear at once.
    var body: some View {
        let _ = SHRenderProbe.tick("thread.agentTurn")
        let entering = (shown.appeared || arriving) && settled
        // Found once per render, not once per activity item (a walk of every call).
        let planCallID = planCallID
        let fold = workFold
        VStack(alignment: .leading, spacing: projectCards != nil || workerStyle != nil ? SHLeadMetrics.turnGap : AppLayout.turnItemSpacing) {
            if fold != nil {
                SHWorkedFor(nativeWorkedForText(startedAt: startedAt, endedAt: presentation.endedAt),
                            spokenTitle: nativeWorkedForSpokenText(startedAt: startedAt, endedAt: presentation.endedAt),
                            isExpanded: Binding(get: { workOpen }, set: { (threadFold ?? ownFold).isOpen = $0 }))
            }
            ForEach(presentation.items) { item in
                // Activity lines make their own entrances as they stream in. Live thinking
                // carries on the thread's live line, so it never enters.
                let folded = !workOpen && fold?.hidden.contains(item.id) == true
                switch item {
                case .activity(_, let bursts):
                    // A closed fold keeps the boards the agent showed: they are what it put in front of the reader, as a picture is.
                    let shown = folded ? bursts.filter(\.showsBoard) : bursts
                    if !shown.isEmpty {
                        let lines = ActivityLinesView(bursts: shown, review: review, entering: entering, cards: projectCards, planCallID: planCallID)
                        if !lines.drawsNothing { lines.equatable() }
                    }
                    if let fleet {
                        // The cards of the dispatches the burst's `fleet_dispatch` calls made: work sent to another Mac stays in
                        // sight under a closed fold, as the subagent record does.
                        ForEach(bursts.flatMap(\.calls).filter { $0.name == "fleet_dispatch" }.compactMap { fleet.card(forToolCall: $0.toolCallID) }) { card in
                            FleetDispatchCardView(card: card, actions: fleet.actions, compactRows: true).equatable()
                        }
                    }
                case _ where folded:
                    EmptyView()
                case .thinking(_, _, _, _, true, _):
                    itemView(item)
                default:
                    itemView(item).shArrival(entering, Self.entrance(item), edge: .bottom)
                }
            }
            // Between tools the turn ends in "Thinking…", which passes from the thread's tail into
            // the reply unchanged: it never enters.
            if thinking { liveLine }
            if !live, !presentation.items.isEmpty {
                Group {
                    if AppSettings.shared.showsEditedFiles, let changes = cardChanges {
                        TurnChangesCard(changes: changes, actions: turnActions, review: review)
                    }
                    // The ProjectLead boards draw no footer under the coordinator's replies (a hidden one still reserves 40pt of the
                    // column); worker threads and every ordinary thread keep theirs.
                    if footer, projectCards == nil, !presentation.endsInError { turnFooter }
                }
                .shArrival(entering, .list, edge: .bottom)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .messageHover(hover)
        .accessibilityElement(children: .contain)
        .onAppear { shown.appeared = true }
    }

    /// The finished turn's work as it folds under "Worked for" (WorkedFor boards). A Project's threads and an answer inside a
    /// design comment's card draw their own boards, which show every step.
    private var workFold: NativeWorkFold? {
        guard footer, projectCards == nil, workerStyle == nil else { return nil }
        return presentation.workFold(live: live)
    }

    /// "Waiting for response" and its clock, or in a Project thread its typed status line (ProjectRunStatus).
    @ViewBuilder private var liveLine: some View {
        if projectCards != nil || workerStyle != nil { ProjectLiveLine(startedAt: startedAt, justAssigned: ProjectRunStatus.justAssigned(presentation)) } else { LiveWaitLine(wait: wait) }
    }

    /// The call that carries this turn's latest explicit plan: the Steps card is drawn there and nowhere else.
    private var planCallID: String? {
        guard presentation.latestProjectPlan != nil else { return nil }
        for case .activity(_, let bursts) in presentation.items.reversed() {
            if let call = bursts.reversed().lazy.flatMap({ $0.calls.reversed() }).first(where: { $0.projectPlan != nil }) { return call.id }
        }
        return nil
    }

    /// A failed request rises in like a row; everything else streaming in just fades.
    private static func entrance(_ item: NativeTurnPresentation.Item) -> SH.Motion {
        if case .error(_, _, _, false) = item { return .list }
        return .content
    }

    @ViewBuilder private func itemView(_ item: NativeTurnPresentation.Item) -> some View {
        switch item {
        case .thinking(let id, _, let blocks, let seconds, let live, let since):
            ThinkingRow(seconds: seconds, blocks: blocks, live: live, since: since, isExpanded: openThinking.contains(id)) {
                if openThinking.remove(id) == nil { openThinking.insert(id) }
            }
            .equatable()
        case .prose(_, _, let prose):
            // The fence a streaming reply is writing is colored as it grows, not on every chunk.
            Prose(prose: prose, maxWidth: projectCards != nil || workerStyle != nil ? SHLeadMetrics.columnWidth : AppLayout.proseMaxWidth, writingFence: live && prose.endsInOpenFence).equatable()
                .environment(\.shProseHTML, true)
                .environment(\.shProsePictures, SHProsePictures(presentation.replyImages))
        case .activity: EmptyView()
        case .subagents where projectCards != nil:
            // A Project's coordinator delegates through ordinary Project threads, never subagents, and its conversation has no
            // inspector: the record line would be a control that opens nothing. A worker's helpers keep theirs, as in any thread.
            EmptyView()
        case .subagents(_, let lines):
            // Where they started, and where they finished: both open the first run in the
            // inspector, whose ‹ › browse the rest. Adjacent, they sit together as activity
            // lines do.
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                // By position: two lines of one turn can share a title ("Started 1 subagent" twice).
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    SHSubagentRecordLine(title: line.title, meta: line.meta, action: openFirstRun)
                }
            }
        case .goalRecord(_, let text):
            GoalRecordLine(text: text)
        case .hook(_, let row):
            ThreadHookRow(row: row).equatable()
        case .images(_, let images):
            // What the agent made or a tool returned, where it happened (ThreadImagesReceived): the neutral count, then the pictures.
            VStack(alignment: .leading, spacing: SH.Space.m) {
                SHThreadImageLabel(nativeCount(images.count, "image"))
                ReceivedImages(refs: images)
            }
            .frame(maxWidth: AppLayout.proseMaxWidth, alignment: .leading)
        case .note(_, let text):
            Text(text).font(Font.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                .lineLimit(3).truncationMode(.tail).help(text).textSelection(.enabled)
                .padding(.leading, AppLayout.noteIndent)
                .overlay(alignment: .leading) { Color.sh.lineStrong.frame(width: SHThreadMetrics.ruleWidth) }
                .frame(maxWidth: AppLayout.proseMaxWidth, alignment: .leading)
        case .error(_, let error, let final, let folded):
            // Every column's width, not the prose measure (ThreadError).
            TurnErrorItem(error: error, folded: folded, retry: final ? retry : nil, restore: final ? restore : nil)
        case .retrying(_, let line):
            RetryLineItem(line: line)
        case .steer(_, let text, let sentAt, let images, let refs):
            // Where pi read it, inside the turn it steered.
            SteeredBubble(text: text, images: images, refs: refs, time: sentAt.map { nativeClockText($0) }, hover: hover)
        case .workReports(_, let reports, let sentAt):
            WorkReportCard<HighlightedCodeBlock>(reports: reports, at: sentAt).equatable()
        case .agentMessages(_, let messages, let sentAt):
            AgentMessageCard<HighlightedCodeBlock>(messages: messages, at: sentAt).equatable()
        case .compaction(let row):
            CompactionItem(row: row)
        case .question(let row):
            // Where pi asked, and the answer as the user's bubble.
            QuestionRecordItem(row: row, hover: hover)
        }
    }

    /// The card the turn ends with: the host's record of it when there is one (its files as the
    /// repository saw them), else the files the turn's edit calls named.
    private var cardChanges: NativeTurnChanges? {
        if let recordedTurn { return NativeTurnChanges(turn: recordedTurn) }
        return presentation.changes
    }

    /// Opens the turn's first subagent; nil while nothing can open it.
    private var openFirstRun: (() -> Void)? {
        guard let subagentActions, let first = subagents.first else { return nil }
        return { subagentActions.inspect(first) }
    }

    /// Copy and retry, then "2:44 PM · 3m 12s · 23 tool calls" and "3 subagents" as a link to
    /// the first run.
    /// A folded turn's footer is its time alone: "Worked for" already says how long, and its line opens to the calls.
    private var turnFooter: some View {
        let meta = workFold != nil ? startedAt.map { nativeClockText($0) } ?? ""
            : [nativeTurnTimeText(startedAt: startedAt, endedAt: presentation.endedAt),
               presentation.toolCalls > 0 ? nativeCount(presentation.toolCalls, "tool call") : nil]
                .compactMap { $0 }.joined(separator: " · ")
        return TurnFooter(
            hover: hover,
            meta: meta,
            link: subagents.count == 0 || subagentActions == nil ? nil : nativeCount(subagents.count, "subagent"),
            onLink: openFirstRun,
            onCopy: presentation.hasCopyText ? {
                copyToClipboard(presentation.copyText)
            } : nil,
            onRetry: retry,
            timing: presentation.timing.map(SHResponseTimingModel.init))
    }
}

/// A turn's subagents as the turn needs them: how many, and the first spawned (what the record
/// and the footer's "3 subagents" open). Compared by the first run's id alone, so a poll that
/// moves a live run redraws the tray, never the turn.
struct TurnSubagents: Equatable {
    var count = 0
    var first: ChildRun?

    init(_ placement: NativeSubagentPlacement? = nil) {
        let all = placement?.all ?? []
        count = all.count
        first = all.min { ($0.startedAt ?? 0, $0.id) < ($1.startedAt ?? 0, $1.id) }
    }

    static func == (a: TurnSubagents, b: TurnSubagents) -> Bool {
        a.count == b.count && a.first?.runID == b.first?.runID
    }
}

/// A message steered into the turn, where pi read it: "Steered" and a running line, and its time
/// while the turn is hovered. It reads the turn's hover itself, as the footer does.
private struct SteeredBubble: View {
    let text: String
    let images: Int
    /// The images, when the host names every one: thumbnails in the bubble, as a sent message draws them. Otherwise `images` chips.
    let refs: [NativeImageRef]
    let time: String?
    let hover: MessageHover

    var body: some View {
        SHUserBubble(text, attachments: refs.isEmpty ? Array(repeating: "Image", count: images) : [], timestamp: time, revealed: hover.hovering,
                     origin: .steered) {
            if !refs.isEmpty { SentImages(refs: refs, names: refs.indices.map { "Image \($0 + 1)" }, origin: "Sent by you") }
        }
            .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// A question pi asked, where it asked, with the answer's time while the turn is hovered, like
/// every bubble's. It reads the turn's hover itself.
private struct QuestionRecordItem: View {
    let row: NativeQuestionRecordRow
    let hover: MessageHover

    var body: some View {
        SHQuestionRecord(question: row.question, title: row.title, text: row.text, answered: row.answered,
                         timestamp: row.caption(), revealed: hover.hovering)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.accessibilityLabel)
    }
}

/// The turn's footer, reading the turn's hover itself: the pointer entering or leaving a turn
/// re-renders only this.
private struct TurnFooter: View {
    let hover: MessageHover
    let meta: String
    let link: String?
    let onLink: (() -> Void)?
    let onCopy: (() -> Void)?
    let onRetry: (() -> Void)?
    let timing: SHResponseTimingModel?

    var body: some View {
        SHTurnFooter(meta: meta, link: link, onLink: onLink, onCopy: onCopy, onRetry: onRetry, timing: timing, revealed: hover.hovering)
    }
}

/// Presentations for transcripts built outside a store (the subagent inspector), keyed by the
/// turn's first entry so a live child turn is rebuilt only when its messages change.
@MainActor
enum TurnPresentationMemo {
    private static var entries: [String: (messages: [NativeThreadMessage], live: Bool, value: NativeTurnPresentation)] = [:]

    static func presentation(_ messages: [NativeThreadMessage], live: Bool) -> NativeTurnPresentation {
        let key = messages.first?.entryID ?? ""
        if let entry = entries[key], entry.live == live, entry.messages == messages { return entry.value }
        let value = nativeTurnPresentation(messages, live: live)
        if entries.count > 128 { entries.removeAll(keepingCapacity: true) }
        entries[key] = (messages, live, value)
        return value
    }
}

/// Whether a turn has been on screen, read by its parts as they are created. A reference, so
/// noting the first appearance never re-renders the turn.
@MainActor
final class TurnShown {
    var appeared = false
}

/// What a changes card can do (ChangesCard): open the Changes pane on the turn (at a file), open one of its files over the
/// window (`view`, OutsideFileE: the file, the card's other files a step away; nil where the files can't be read here), and
/// undo or redo the turn. Undo and Redo answer with why they refused, or nil.
struct TurnChangesActions {
    var review: (_ turnID: UUID?, _ path: String?) -> Void
    var undo: (UUID) async -> String?
    var redo: (UUID) async -> String?
    var view: ((_ turnID: UUID?, _ path: String, _ paths: [String]) -> Void)? = nil
}

/// The "Edited N files" card with its own Undo and Redo state: busy while one runs, and the
/// refusal under the card until the next try.
private struct TurnChangesCard: View {
    let changes: NativeTurnChanges
    let actions: TurnChangesActions?
    let review: ((String) -> Void)?
    @State private var busy = false
    @State private var notice: String?

    var body: some View {
        let turnID = changes.turnID
        SHChangesCard(
            title: changes.title, added: changes.added, removed: changes.removed,
            files: changes.files.map {
                SHChangedFile(path: $0.path, directory: $0.directory, name: $0.name,
                              status: SHChangedFile.Status(rawValue: $0.status.rawValue) ?? .modified, added: $0.added, removed: $0.removed)
            },
            total: changes.fileCount, phase: changes.undone ? .undone : .edited, busy: busy, notice: notice,
            onReview: reviewAction(turnID: turnID),
            onOpen: openAction(turnID: turnID),
            onUndo: turnID.flatMap { id in changes.canUndo && !changes.undone ? actions.map { actions in { run { await actions.undo(id) } } } : nil },
            onRedo: turnID.flatMap { id in changes.canRedo && changes.undone ? actions.map { actions in { run { await actions.redo(id) } } } : nil })
    }

    private func reviewAction(turnID: UUID?) -> (() -> Void)? {
        if let actions { return { actions.review(turnID, nil) } }
        return review.flatMap { review in changes.files.first.map { file in { review(file.path) } } }
    }

    private func openAction(turnID: UUID?) -> ((String) -> Void)? {
        if let view = actions?.view {
            let paths = changes.files.map(\.path)
            return { view(turnID, $0, paths) }
        }
        if let actions { return { actions.review(turnID, $0) } }
        return review
    }

    private func run(_ work: @escaping () async -> String?) {
        guard !busy else { return }
        busy = true
        notice = nil
        Task {
            let refusal = await work()
            busy = false
            notice = refusal
        }
    }
}
