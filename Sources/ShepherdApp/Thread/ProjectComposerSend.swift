import SwiftUI
import ShepherdRemote
import ShepherdProtocol
import ShepherdCore
import ShepherdUI

/// How a Project's conversation composer sends (ProjectLead boards). The shared composer draws the same card; only
/// its send, placeholder, empty state and the strip over the card differ. `send` returns true when the Project
/// runtime accepted the message (queued, or delivered), so the draft clears only then; a refusal leaves the words in
/// the field.
struct ProjectComposerSend {
    /// "Ask Sample App a question or start a task…".
    var placeholder: String
    /// Sends the words and the images on the card. True only when the runtime accepted BOTH; then the composer clears the draft and
    /// exactly the images it submitted. A refusal or a lost connection keeps every word and every image.
    /// Whether the Project's owner carries images. The composer's paperclip, paste and drop all ask this, not the coordinator's thread.
    var carriesImages: Bool = true
    /// An archived Project takes no message at all (the owner refuses one): Send stays off until Unarchive, where a paused one holds it.
    var sendDisabled = false
    /// The Orchestrator's inbox is independent of the read-only native transcript. No native steer or queue.
    var inboxOnly = false
    /// A lead can stop its team without a native thread to abort.
    var stopTeam: (() -> Void)?
    var send: (String, [NativeImage]) async -> Bool
    /// Why the last send was refused, for the composer's own failed line. nil when it has nothing to say.
    var refusal: () -> String? = { nil }
    /// The conversation's empty state (the Project overview) while it has no turns.
    var emptyState: (() -> AnyView)? = nil
    /// The strip over the card ("2 of 3 done · 1 needs you"), drawn only when there are tasks.
    var dock: (() -> AnyView)? = nil
    /// The person's own messages the runtime accepted but the native transcript does not show yet. One that really waits (behind a
    /// running turn, an earlier message, or Pause) is drawn in the composer's own Up next, read-only (`ProjectHeldMessages.upNext`);
    /// one on its way, or not delivered (unknown, failed), after the transcript as a pending bubble with its note.
    var held: () -> [ProjectHeldMessage] = { [] }
    /// Operations the owner itself recorded as worker events (a message with a `source`): the runtime's own wake-ups of the coordinator,
    /// which are not the person's words and which the boards never draw. Matched by the operation the native user message carries,
    /// never by its text.
    var runtimeOperations: Set<UUID> = []
    /// The column's width: a Project's conversation is 680pt (ProjectLead boards), not an ordinary thread's 820.
    var columnWidth: CGFloat = SHLeadMetrics.columnWidth
    /// The conversation's main model. The same chip and picker as any thread; see `ProjectConversationModel`.
    var model: ProjectConversationModel? = nil

    /// The coordinator's pi is off and nothing will start it now, so the thread's store is told so (`NativeThreadStore.offline`):
    /// no pi is running, and no message is queued or in flight that the owner would launch it for (a paused Project holds every
    /// message; a relaunch, a Resume alone or a pi that exited leave none). The next message the owner can deliver launches the pi,
    /// and from then the thread's start is the ordinary, timed warm-up.
    static func isOffline(paused: Bool, messages: [ProjectMessage], coordinatorLive: Bool) -> Bool {
        !coordinatorLive && (paused || !messages.contains { $0.phase == .queued || $0.phase == .delivering })
    }
}

/// The Project's conversation model and reasoning level as the composer's model chip shows and sets them. While the coordinator's pi
/// does not serve (no coordinator yet, held off, paused, starting) the chip reads and writes the Project's `conversationModel` and
/// `conversationThinking` settings, which the owner applies at launch and before each message it delivers. While it serves, a setting
/// is saved FIRST and the thread's own `setModel`/`setThinking` runs only after the owner accepted it, so the live thread and the one a
/// relaunch uses never disagree; a refused save changes nothing and says why.
struct ProjectConversationModel {
    /// The Project's saved conversation model, else the app's default; nil when neither is named.
    var current: String?
    /// The Project's saved reasoning level for its coordinator; nil keeps the coordinator's own (the owner's default for a new one).
    var thinking: String? = nil
    /// Saves the pick as the Project's conversation model, with the reasoning level clamped to it when that changed (nil keeps it); true
    /// only when the owner accepted it. Nothing else changes the model before it does.
    var choose: (String, String?) async -> Bool
    /// Saves a reasoning level as the Project's; nil where the owner cannot keep one (an older remote owner), which leaves the coordinator's
    /// live thread its own setting while it serves, as before.
    var chooseThinking: ((String) async -> Bool)? = nil
    /// The conversation's own speed, where its owner keeps one (an Orchestrator's lead); nil leaves speed to the thread, as in any other.
    var speed: ProjectConversationSpeed? = nil
    /// What the chip says while no model is named: the launch will use the default.
    static let defaultName = "Default model"

    /// The owner stores a picker id. Only the native action uses an explicit `pi:` when switching back.
    @MainActor func savePick(_ id: String, on harness: AgentEngine, thinking: String?, catalog: ModelCatalog?) async -> String? {
        let level = chooseThinking == nil ? nil : Composer.clampedThinking(thinking, to: catalog?.model(id)?.levels)
        guard await choose(id, level == thinking ? nil : level) else { return nil }
        return HarnessModelPicker.threadModelChange(for: id, on: harness)
    }
}

/// A conversation owner's speed setting: what the chip and the Speed menu show and set. The owner accepts a pick or refuses it.
struct ProjectConversationSpeed {
    var current: ServiceTier
    /// The tiers the owner offers for the conversation's model, Standard first; Speed shows only past one.
    var offered: [ServiceTier]
    /// Saves a pick for the next message; true only when the owner took it.
    var choose: (ServiceTier) -> Bool
}

/// Conversations use the owner's catalog. For a worker, prefer its directly paired executor.
/// A remote owner's third Mac is only reachable through that owner; keep its picker on the owner.
struct ProjectThreadModels: ViewModifier {
    let vm: ShepherdViewModel
    let home: LogicalProjectHome?
    let agent: AgentID?
    var fallback: String?

    static func workerHome(owner: LogicalProjectHome, destination: ProjectHostReference?,
                           binding: (UUID) -> UUID?) -> LogicalProjectHome? {
        switch destination {
        case .local: return owner
        case .remote(let host, let expected):
            guard owner == .local else { return owner }
            return binding(host) == expected ? .host(host) : nil
        default: return nil
        }
    }

    func body(content: Content) -> some View {
        let host: UUID? = if case .host(let id) = home { id } else { nil }
        let record = agent.flatMap { id -> Agent? in
            switch home {
            case .local: return vm.localHost?.state.agents.first { $0.id == id }
            case .host(let host): return vm.remoteAgent(RemoteAgentRef(hostID: host, agentID: id))
            case nil: return nil
            }
        }
        let levels = host.map { id in vm.remoteHosts.allConnections.first { $0.id == id }?.supportsAllThinkingLevels == true } ?? true
        let engine = record.map { $0.engine ?? .pi } ?? fallback.map { AgentEngine.parse($0).engine } ?? .pi
        content
            .environment(\.threadHarness, engine)
            .environment(\.threadModelHostID, host)
            .environment(\.threadModelListing, listing(host))
            .environment(\.projectModelSource, ProjectModelSource(home: home, allLevels: levels))
    }

    private func listing(_ host: UUID?) -> (@MainActor () async -> ModelListing?)? {
        guard let host else { return nil }
        return { [vm] in try? await vm.remoteHosts.listModels(hostID: host) }
    }
}

struct ProjectModelSource: Equatable {
    let home: LogicalProjectHome?
    let allLevels: Bool

    /// Saved picks are already qualified. The native snapshot normally carries only the harness's bare id.
    static func current(saved: String?, live: String?, settingsOnly: Bool, harness: AgentEngine) -> String? {
        if settingsOnly, let saved { return saved }
        guard let live, !live.isEmpty else { return saved }
        let parsed = AgentEngine.parse(live)
        return parsed.model == live ? harness.qualified(live) : parsed.engine.qualified(parsed.model)
    }
}

extension EnvironmentValues {
    @Entry var projectModelSource: ProjectModelSource? = nil
    /// Set by a Project's conversation around its thread; nil everywhere else.
    @Entry var projectComposerSend: ProjectComposerSend? = nil
}

extension EnvironmentValues {
    /// A Project's worker thread, opened in the Threads pane (ProjectLead-ThreadRunning): the day separator over its first turn and
    /// the board's placeholder ("Steer this thread…"). The thread's sends stay native; nil everywhere else.
    @Entry var projectWorkerThread: ProjectWorkerThreadStyle? = nil
}

/// Who wrote each message of a user turn, from the operation it carries (never its text). Consecutive user messages are one turn, so a
/// person's words can share it with the owner's assignment (a worker thread) or wake-ups (the coordinator).
struct ProjectUserOrigins: Equatable {
    var assignment: Set<UUID> = []
    var runtime: Set<UUID> = []
    /// A Project's conversation (the coordinator's transcript): its marked wake-ups go, and its card answers draw as a line, even
    /// before the owner names any `runtime` delivery.
    var coordinator = false

    enum Segment: Equatable {
        /// The coordinator's assignment: plain prose (ProjectLead-ThreadRunning).
        case assignment(String)
        /// The person's answer on a decision card: one quiet line, "You chose …" (`ProjectWakeups.decisionAnswer`).
        case decision(NativeProjectInput)
        /// The person's own messages: the ordinary bubbles, with their images and design references.
        case person(NativeTurn)
    }

    var isEmpty: Bool { assignment.isEmpty && runtime.isEmpty && !coordinator }

    /// Nothing in the turn is the person's or the assignment's: the owner's wake-ups only.
    func hides(_ turn: NativeTurn) -> Bool {
        turn.isUser && ProjectWakeups.visible(turn, operations: runtime) == nil
    }

    /// A row the coordinator's conversation never draws: a turn of wake-ups only, or a reply it ended with no reply
    /// (`ProjectWakeups.visible`, the rule iOS draws by too).
    func drops(_ row: NativeThreadRow) -> Bool {
        ProjectWakeups.visible(row.turn, operations: runtime) == nil
    }

    /// The turn in order, one segment per run of one origin; wake-ups drop out.
    func segments(_ turn: NativeTurn) -> [Segment] {
        guard !isEmpty else { return [.person(turn)] }
        var result: [Segment] = []
        var person: [NativeThreadMessage] = []
        func flush() {
            if !person.isEmpty { result.append(.person(NativeTurn(id: turn.id, isUser: true, messages: person))) }
            person = []
        }
        for message in turn.messages {
            if ProjectWakeups.contains(message, operations: runtime) { continue }
            if let answer = ProjectWakeups.decisionAnswer(message) {
                flush()
                result.append(.decision(answer))
            } else if message.operationID.map(assignment.contains) == true {
                flush()
                result.append(.assignment(message.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n\n")))
            } else {
                person.append(message)
            }
        }
        flush()
        return result
    }
}

/// A user turn that mixes the owner's assignment with a person's words: the assignment as the board's plain prose, the person's
/// messages as their own bubbles, in the order sent.
struct ProjectUserSegments: View, Equatable {
    let segments: [ProjectUserOrigins.Segment]

    var body: some View {
        VStack(alignment: .leading, spacing: SHLeadMetrics.turnGap) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .assignment(let text): Prose(text: text, maxWidth: SHLeadMetrics.columnWidth).equatable()
                case .decision(let answer):
                    // The card it answers left the dock with the answer: hovering names its question.
                    SHLeadStatusLine(ProjectWakeups.decisionLead(answer), glyph: .resolved, emphasis: ProjectWakeups.decisionChoice(answer))
                        .help(answer.question ?? "")
                        .accessibilityHint(answer.question ?? "")
                case .person(let turn): UserTurn(turn: turn).equatable()
                }
            }
        }
    }
}

struct ProjectWorkerThreadStyle: Equatable {
    var placeholder = "Steer this thread…"
    /// The operations that carried the coordinator's assignment: a user message with one of them is the coordinator's words (drawn as
    /// the board's plain prose), never a person's bubble. Any other user message here is the person's and stays a bubble.
    var assignmentOperations: Set<UUID> = []
    /// The pane's own thread column sits 16pt from the pane's left edge, and its composer card 16pt in and 32pt from the right
    /// (ProjectLead-ThreadRunning: prose x 1137...1584, card 1137...1568 in a pane 1121...1600).
    var gutter: CGFloat = SHLeadMetrics.paneThreadGutter
    var composerTrailing: CGFloat = SHLeadMetrics.paneComposerTrailing
    /// A resolved task takes no more messages: its thread draws no composer at all (the resolved footer card stands in), and the
    /// transcript reaches the bottom of the pane.
    var composerHidden = false
    /// The owner already holds an answer to this worker's question (queued for Resume, or on its way): the thread's own question dock
    /// stays visible but offers no second answer, so two active buttons never compete.
    var answerHeld = false
}

/// How a Project's conversation draws a Project tool's typed result inline (ProjectLead-Started / -AddsSpace): a task card or the
/// offer to add a Space, resolved against the owner's CURRENT Project. nil draws the ordinary activity line. A reference is display
/// identity only: it authorizes nothing, and a card whose task or proposal is gone is not drawn at all.
struct ProjectActionCards {
    /// What the current Project says about each typed reference (the task or the pending proposal), so the transcript line is equal
    /// only while those answers are: a task that resolves, or goes, redraws it.
    var resolved: (NativeProjectAction) -> ProjectActionResolver.Card?
    /// The card for a resolved reference.
    var card: (ProjectActionResolver.Card) -> AnyView
    /// The owner still has a thread to start (a task `queued` or `reserved`): the conversation's live line says so.
    var startingThreads = false
}

/// What a Project thread's live line says, from typed state only: the owner's task phases for the coordinator and the worker's own
/// turn start for a worker. nil is "nothing Project-specific to say": the ordinary "Thinking…" stays.
enum ProjectRunStatus {
    /// The coordinator has just started a thread: the last thing its live turn did was a `project_assign` call whose result carries a
    /// typed task reference. The turn is still working (it is between tools), so the line says what it was doing, not "Thinking…".
    static func justAssigned(_ presentation: NativeTurnPresentation) -> Bool {
        guard case .activity(_, let bursts)? = presentation.items.last,
              let call = bursts.last?.calls.last else { return false }
        return call.name == "project_assign" && call.state == .done && call.projectAction?.taskID != nil
    }

    static func text(startingThreads: Bool, worker: Bool, startedAt: Double?, now: Date) -> String? {
        if startingThreads && !worker { return "Starting threads" }
        guard worker else { return nil }
        guard let startedAt else { return "Working" }
        return "Working · " + nativeDurationText(max(0, now.timeIntervalSince1970 - startedAt / 1000), live: true)
    }
}

/// The Project thread's live line. Its clock is the only one: the seconds come from this view's own once-a-second timeline.
struct ProjectLiveLine: View {
    var startedAt: Double?
    /// The coordinator's live turn ended its last call with a `project_assign` (`ProjectRunStatus.justAssigned`).
    var justAssigned = false
    @Environment(\.projectActionCards) private var cards
    @Environment(\.projectWorkerThread) private var worker

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            if let text = ProjectRunStatus.text(startingThreads: cards?.startingThreads == true || justAssigned, worker: worker != nil,
                                                startedAt: startedAt, now: context.date) {
                SHLeadStatusLine(text)
            } else {
                SHThinking.live()
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var projectActionCards: ProjectActionCards? = nil
}

/// One accepted Project message the native transcript has not taken in. Its words are the person's own; the note is the state in
/// words. Nothing is retried for the person: an unknown or failed delivery says so, and sending the same words again is the
/// explicit retry (the runtime keeps one identity per exact text).
struct ProjectHeldMessage: Equatable, Identifiable {
    let id: UUID
    let text: String
    let note: String
    var phase: ProjectMessage.Phase = .queued
    /// The person paused the Project, so a queued message waits for Resume.
    var paused = false
    /// Its images' names; the bytes stay with the owner.
    var images: [NativeQueuedImage] = []
    /// Queued behind something (Pause, the coordinator's running turn, an earlier message the owner has not handed over), so it
    /// waits in Up next. A message with nothing ahead of it is on its way and is drawn in the transcript as "Sending…", the way an
    /// ordinary thread's send is. Unknown and failed are outcomes, drawn in the transcript with their note.
    var waiting = false
}

/// Which Project messages still need a place in the conversation, from the Project's real `messages` and the transcript's real
/// consumed operation identities. A message is represented once the native thread has a user message carrying its operation ID, or
/// the native delivery ID the owner recorded for it. Worker reports (a `source`) are the runtime's own and are never drawn here.
enum ProjectHeldMessages {
    /// `paused`: the person paused the Project, so a queued message waits for Resume. `blocked`: the owner sends nothing now (the
    /// coordinator is mid-turn, or the runtime stopped the Project), so a queued message waits.
    ///
    /// Only display: the owner alone decides when a message goes (one at a time, in this order), so drawing one as on its way never
    /// sends it, and a turn that starts before the owner hands it over moves it back to Up next.
    static func held(messages: [ProjectMessage], paused: Bool = false, blocked: Bool = false, consumed: Set<UUID>) -> [ProjectHeldMessage] {
        // The owner hands over the first queued message once nothing is delivering, so any queued or delivering message (a worker
        // report too) is ahead of every later one.
        var behind = false
        return messages.compactMap { message in
            let ahead = behind
            if message.phase == .queued || message.phase == .delivering { behind = true }
            guard !message.isWakeup else { return nil }
            if consumed.contains(message.id) || message.nativeDeliveryID.map(consumed.contains) == true { return nil }
            let note: String
            var waiting = false
            switch message.phase {
            case .queued:
                waiting = paused || blocked || ahead
                note = !waiting ? NativeThreadSubmission.sendingNote : paused ? Self.waitsForResume : "Waiting to send"
            // Handed to an idle pi (the owner checks): on its way until the transcript shows pi's own row for it.
            case .delivering: note = NativeThreadSubmission.sendingNote
            case .unknown: note = "Delivery unconfirmed. Send it again to retry."
            case .failed:
                // The owner's own redacted words for a definite refusal; an older record has none, and an unknown outcome never gets one.
                let reason = message.failureDetail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let sentence = reason.last.map { ".!?".contains($0) } == false ? reason + "." : reason
                note = reason.isEmpty ? "Not delivered. Send it again to retry." : "Not delivered. \(sentence) Send it again to retry."
            case .delivered: return nil
            }
            return ProjectHeldMessage(id: message.id, text: message.text, note: note, phase: message.phase, paused: paused,
                                      images: (message.images ?? []).map { NativeQueuedImage(mimeType: $0.mimeType, name: $0.name) },
                                      waiting: waiting)
        }
    }

    /// The waiting messages as the shared Up next stack takes a queue, in the owner's order. Read-only:
    /// the owner has no edit, delete, reorder or send-now for them. A message leaves once nothing is ahead of it (then the transcript
    /// draws it as "Sending…" until pi's own row for it takes over), so it is drawn in exactly one place.
    static func upNext(_ held: [ProjectHeldMessage]) -> ProjectUpNext {
        let waiting = held.filter(\.waiting)
        return ProjectUpNext(queue: waiting.map { NativeQueuedMessage(id: $0.id, text: $0.text, images: $0.images, sentAt: 0) },
                             paused: waiting.contains { $0.paused && $0.phase == .queued } ? Self.waitsForResume : nil)
    }

    static let waitsForResume = "Sends when the project resumes"
}

/// The owner's waiting messages, shaped as the queue the composer's shared Up next stack draws (`QueueStackView(readOnly:)`).
struct ProjectUpNext: Equatable {
    var queue: [NativeQueuedMessage] = []
    /// The header's Paused tooltip while the paused Project holds them.
    var paused: String?
}
