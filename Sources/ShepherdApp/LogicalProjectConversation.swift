import ShepherdSessions
import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// The Project conversation (ProjectLead-Started, -Question, -Paused, -Resolved): the shared thread over the
// coordinator's own native store, never a copied transcript. The composer is the thread's own card; only its send
// goes through the Project runtime. Before the first message there is no coordinator, so the page shows the Project's
// context (the Empty overview) and the composer; the first send creates the conversation.

/// The main column: the pause banner (while the person has it paused), then the thread (or the empty overview) with the composer.
struct LogicalProjectConversation: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let project: Project
    let presentation: ProjectPagePresentation

    var body: some View {
        VStack(spacing: 0) {
            if presentation.archived { ProjectArchivedBanner(vm: vm, ref: ref) }
            else if presentation.paused { ProjectPausedBanner(vm: vm, ref: ref, stopping: presentation.stopping) }
            // The coordinator's own thread: this Mac's for a local Project, the owner's for a remote one (read through the owner).
            if let agent = project.coordinatorAgentID {
                ConversationThread(vm: vm, ref: ref, project: project, presentation: presentation, agent: agent)
            } else {
                ConversationThread.empty(vm: vm, ref: ref, project: project, presentation: presentation)
            }
        }
        .background(Color.sh.bgWindow)
    }
}

/// "Paused. Threads stopped at a safe point and nothing new starts. Messages wait until you resume." and Resume
/// (ProjectLead-PausedV2). Until the owner has seen every thread stop, the line says so and Resume waits: the runtime refuses it.
struct ProjectPausedBanner: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let stopping: Bool

    var body: some View {
        HStack(spacing: SHLeadMetrics.bannerGap) {
            Image(systemName: "pause").font(.system(size: SHLeadMetrics.bannerGlyph)).foregroundStyle(Color.sh.textSecondary)
                .accessibilityHidden(true)
            Text(stopping ? "Paused. Stopping threads at a safe point. Messages wait until you resume."
                          : "Paused. Threads stopped at a safe point and nothing new starts. Messages wait until you resume.")
                .font(.sh(.ui, weight: .regular))
                .foregroundStyle(Color.sh.textPrimary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Resume") { Task { _ = await vm.logicalProjects.setPaused(ref, false) } }
                .buttonStyle(SHLeadSecondaryButton())
                .disabled(vm.logicalProjects.busy.contains(ref) || stopping)
        }
        .padding(SHLeadMetrics.bannerPadding)
        .frame(minHeight: SHLeadMetrics.bannerHeight)
        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.m))
        .shBorder(Color.sh.lineStrong, radius: SH.Radius.m)
        .padding(.horizontal, SHLeadMetrics.bannerInset)
        .padding(.top, SHLeadMetrics.bannerTop)
        .accessibilityElement(children: .contain)
    }
}

/// "Archived. Nothing runs and it's out of your project list. Its conversation, memory and threads are kept." and Unarchive, in the
/// Paused banner's place and style (ProjectArchiveB). Unarchive clears the archive and resumes the Project.
struct ProjectArchivedBanner: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef

    var body: some View {
        HStack(spacing: SHLeadMetrics.bannerGap) {
            Image(systemName: "archivebox").font(.system(size: SHLeadMetrics.bannerGlyph)).foregroundStyle(Color.sh.textSecondary)
                .accessibilityHidden(true)
            Text("Archived. Nothing runs and it's out of your project list. Its conversation, memory and threads are kept.")
                .font(.sh(.ui, weight: .regular))
                .foregroundStyle(Color.sh.textPrimary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Unarchive") { Task { _ = await vm.logicalProjects.setArchived(ref, false) } }
                .buttonStyle(SHLeadSecondaryButton())
                .disabled(vm.logicalProjects.busy.contains(ref))
        }
        .padding(SHLeadMetrics.bannerPadding)
        .frame(minHeight: SHLeadMetrics.bannerHeight)
        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.m))
        .shBorder(Color.sh.lineStrong, radius: SH.Radius.m)
        .padding(.horizontal, SHLeadMetrics.bannerInset)
        .padding(.top, SHLeadMetrics.bannerTop)
        .accessibilityElement(children: .contain)
    }
}

/// The thread, mounted once per coordinator, with the Project's composer wiring.
struct ConversationThread: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let project: Project
    let presentation: ProjectPagePresentation
    let agent: AgentID?

    /// No coordinator yet: the shared thread over an empty store, so the composer and its empty state are the real ones.
    static func empty(vm: ShepherdViewModel, ref: LogicalProjectRef, project: Project, presentation: ProjectPagePresentation) -> some View {
        ConversationThread(vm: vm, ref: ref, project: project, presentation: presentation, agent: nil)
    }

    var body: some View {
        ThreadView(store: store, active: true, isFocused: true, request: request, preview: preview, commandKey: nil, agentName: project.name,
                   workingDirectory: workingDirectory,
                   listModels: ownerModels, allowsLocalFiles: ref.home == .local,
                   retainedInput: agent.map { vm.threadStores.input(for: $0) } ?? vm.emptyProjectInput)
            .environment(\.projectComposerSend, composerSend)
            .environment(\.shUserBubbleMetrics, .lead)   // the boards' bubble: 520pt measure, 12 / 16 padding
            .environment(\.shProseHalfLeading, true)     // and CSS's half-leading above and below a paragraph's lines
            .environment(\.projectActionCards, actionCards)
            .environment(\.shProseTaskLinks, ProjectTaskLinks.table(project: ref.id, presentation: presentation))
            // A design the Project made, named on a line of its own in the coordinator's reply: its card (Projects · Designs "2 · Done").
            .environment(\.shProseTaskCard, { [vm, ref, presentation] url in
                guard let link = URL(string: url), let id = ProjectTaskLinks.task(in: link, project: ref.id, presentation: presentation),
                      let row = presentation.rows.first(where: { $0.id == id }) else { return AnyView(EmptyView()) }
                return AnyView(ProjectDesignTaskCard(vm: vm, ref: ref, row: row).frame(maxWidth: SHLeadMetrics.columnWidth, alignment: .leading))
            })
            .environment(\.shThreadLinks, vm.threadLinks)
            .environment(\.threadLinkSelf, agent?.rawValue)
            // A login that no longer works: the error card's Sign in again, as an ordinary thread's. This Mac signs in its own
            // coordinator only; a remote owner's sign-in is on that host.
            .environment(\.turnErrorSignIn, ref.home == .local ? { [vm, agent, model = project.settings.conversationModel] in
                vm.openSignIn(model.flatMap(ShepherdViewModel.provider(ofModel:)) ?? agent.flatMap { vm.provider(of: $0) }, origin: .agentCard)
            } : nil)
            .environment(\.openURL, OpenURLAction { [vm, ref] url in
                ProjectTaskLinks.open(url, in: vm, ref: ref, presentation: presentation) ? .handled : .systemAction
            })
            .id(agent?.rawValue ?? "empty")
            // This Mac's own coordinator is held off by the view model from the owner's state (`coordinatorHeldOff`), on every adoption and
            // when its store is made. A remote owner's store is told here, from the Project it pushed (this Mac cannot see the owner's
            // processes: a pi the owner runs still serves, and a served snapshot is ready whatever `offline` says).
            .onChange(of: agent != nil && ProjectComposerSend.isOffline(paused: project.paused, messages: project.messages, coordinatorLive: false),
                      initial: true) { _, offline in
                if ref.home != .local { store.offline = offline }
            }
    }

    private var workingDirectory: String? {
        // Like preview, read the owner's snapshot without observing agent removal and re-picking the thread's store.
        guard let owner = vm.localHost?.state, let agent, case .local = ref.home, let record = owner.agents.first(where: { $0.id == agent }),
              let paneID = record.paneID else { return nil }
        return owner.tabs.first(where: { $0.id == record.tabID })?.layout.leaf(withID: paneID)?.cwd
    }

    /// A local coordinator's saved history, read from pi's session file while its pi is not running (a relaunched Project's coordinator
    /// is not launched until a message is sent), as an ordinary thread does. A remote owner serves its own.
    private var preview: NativeThreadStore.Preview? {
        // The owner's own snapshot, not the view model's observed state: the page must not re-pick its store when the agent changes.
        // The background host's, as its client (observed, but the store is picked by the agent's ID alone).
        guard let owner = vm.localHost?.state, let agent, case .local = ref.home, let record = owner.agents.first(where: { $0.id == agent }),
              let paneID = record.paneID,
              let pane = owner.tabs.first(where: { $0.id == record.tabID })?.layout.leaf(withID: paneID) else { return nil }
        return PiSessionFile.previewLoader(sessionID: record.effectivePiSessionID, cwd: pane.cwd, sessionsRoot: vm.pi.sessionsRoot)
    }

    /// The owner's own model catalog for a remote Project (this Mac's, when nil), as a remote thread's picker lists.
    private var ownerModels: (() async -> ModelCatalog)? {
        guard case .host(let host) = ref.home else { return nil }
        return { [vm] in
            guard let listing = try? await vm.remoteHosts.listModels(hostID: host) else { return .empty }
            let allLevels = vm.remoteHosts.allConnections.first { $0.id == host }?.supportsAllThinkingLevels ?? false
            return await ModelCatalog.derive(listing, hostTakesAllLevels: allLevels)
        }
    }

    /// The coordinator's thread: this Mac's own store for a local Project, a store read through the OWNER for a remote one (its
    /// coordinator is not an agent this Mac runs or lists).
    private var store: NativeThreadStore {
        guard let agent else { return vm.emptyProjectConversation }
        switch ref.home {
        case .local: return vm.threadStores.store(for: agent)
        case .host(let host): return vm.remoteThreadStores.store(for: RemoteAgentRef(hostID: host, agentID: agent))
        }
    }

    private var request: NativeThreadStore.Request {
        if agent != nil, case .host(let host) = vm.projectOwner(ref.home) {
            return { [vm, projectID = ref.id] native in
                guard case .native(let result) = try await vm.remoteHosts.projectRuntime(
                    hostID: host, request: .conversation(projectID: projectID, request: native)) else {
                    throw LogicalProjectsError("protocol", "The host answered with something other than the conversation.")
                }
                return result
            }
        }
        guard agent != nil else {
            // No coordinator exists until the first message: the thread is an empty, ready one (no turns, nothing that can be
            // steered), so the composer shows and no connection is claimed lost. It accepts a send, which is the Project's own
            // (the store's `send` is never called); images are the Project owner's to carry (`ProjectComposerSend.carriesImages`).
            return { _ in .snapshot(value: Self.emptySnapshot) }
        }
        // No host connected yet.
        return { _ in throw BackgroundHostClient.HostStarting() }
    }

    private static let emptySnapshot = NativeThreadSnapshot(piSessionID: "project-empty", generation: "0", revision: 0, running: false,
                                                            supportedActions: ["send"], dialogsSupported: true, dialogs: [], messages: [],
                                                            provisional: [], clipped: false, runtime: "rpc")

    /// The typed results the transcript draws inline. Each is resolved against the owner's CURRENT project here: the task or the
    /// proposal must still exist, and the reference's own project must be this one. A gone task or a consumed proposal draws nothing.
    private var actionCards: ProjectActionCards {
        let messages = store.rows.flatMap(\.turn.messages) + store.messages
        let resolver = ProjectActionResolver(project: project, presentation: presentation, firstReferences:
            ProjectActionResolver.firstTaskReferences(messages),
            namedInReply: ProjectActionResolver.namedInReply(store.rows.map(\.turn.messages), project: project.id),
            cardedInProse: ProjectActionResolver.cardedInProse(messages, project: project.id, presentation: presentation))
        return ProjectActionCards(resolved: { resolver.resolve($0) }, card: { [vm, ref] card in
            switch card {
            case .task(let row): AnyView(ProjectTaskCard(vm: vm, ref: ref, row: row))
            case .proposal(let proposal): AnyView(SpaceOffer(vm: vm, ref: ref, proposal: proposal))
            }
        }, startingThreads: project.tasks.contains { $0.phase == .queued || $0.phase == .reserved })
    }

    private var composerSend: ProjectComposerSend {
        let name = project.name
        // A task whose answer is already held by the owner is not asked again: its row says what became of it.
        let answered = Set(project.tasks.filter { $0.pendingAnswer != nil }.map(\.id))
        let questions: [ProjectTaskRow] = presentation.rows.filter { $0.phase == .waiting && $0.detail != nil && !answered.contains($0.id) }
        // A pending proposal is drawn inline where its typed tool result sits in the transcript. Only one the transcript has no card for
        // (its result is outside the loaded history, or came from a different path) is offered above the composer, so it is never
        // lost and never drawn twice. An accepted or denied proposal is consumed and drawn nowhere.
        let inline = Set((store.messages + store.rows.flatMap(\.turn.messages)).compactMap { $0.projectAction?.proposalID })
        let offers = project.spaceProposals.filter { $0.phase == .pending && !inline.contains($0.id) }
        return ProjectComposerSend(
            placeholder: presentation.archived ? "Unarchive to send a message…"
                : presentation.paused ? "Paused. Your message waits until you resume…" : "Ask \(name) a question or start a task…",
            carriesImages: vm.projectCarriesImages(ref.home),
            sendDisabled: presentation.archived,
            send: { [vm, ref] text, images in await vm.sendProjectMessage(ref, text: text, images: images) },
            refusal: { [vm] in vm.logicalProjects.failure?.message },
            emptyState: agent == nil ? { AnyView(LogicalProjectOverview(vm: vm, ref: ref, project: project)) } : nil,
            dock: (presentation.summary != nil || !offers.isEmpty) ? { [vm, ref] in
                AnyView(VStack(spacing: SHLeadMetrics.dockGap) {
                    ForEach(offers) { proposal in SpaceOffer(vm: vm, ref: ref, proposal: proposal) }
                    // Read in the dock, not the thread's body: observed there, a refused send redraws the thread and leaves its Send
                    // disabled once the owner has dropped the coordinator.
                    if !questions.isEmpty, let questionFailure = vm.logicalProjects.failure?.message {
                        SHInlineProblem(questionFailure).accessibilityLabel(questionFailure)
                    }
                    ForEach(questions) { task in TaskQuestion(vm: vm, ref: ref, task: task, paused: presentation.paused) }
                    if let summary = presentation.summary {
                        ProjectSummaryStrip(vm: vm, ref: ref, summary: summary, rows: presentation.rows)
                    }
                })
            } : nil,
            held: { [store, project, paused = presentation.paused] in
                // Consumed native operations: the thread's own user messages (saved or pending echoes) name the send that became them.
                let consumed = Set((store.messages + store.pending + store.rows.flatMap(\.turn.messages)).compactMap { $0.operationID })
                // The owner hands nothing over while the coordinator is mid-turn or the Project is stopped (by the person or the runtime).
                return ProjectHeldMessages.held(messages: project.messages, paused: paused, blocked: store.running || project.paused,
                                                consumed: consumed)
            },
            runtimeOperations: Set(project.messages.filter { $0.source != nil }.flatMap { [$0.id] + [$0.nativeDeliveryID].compactMap { $0 } }
                                   + project.retiredWakeups),
            model: ProjectConversationModel(
                current: project.settings.conversationModel ?? (ref.home == .local ? vm.settings.defaultModel(piHome: vm.pi.home) : nil),
                // Before a coordinator exists, the level a new one starts with: the owner's default (a local owner's is known here).
                thinking: project.settings.conversationThinking ?? (agent == nil && ref.home == .local ? vm.settings.agentDefaults.thinking.rawValue : nil),
                choose: { [vm, ref] id, level in await vm.logicalProjects.saveSettings(ref) {
                    $0.conversationModel = id
                    if let level { $0.conversationThinking = level }
                } },
                chooseThinking: vm.projectKeepsConversationThinking(ref.home)
                    ? { [vm, ref] level in await vm.logicalProjects.saveSettings(ref) { $0.conversationThinking = level } } : nil))
    }
}

/// "2 of 3 done · 1 needs you": the strip over the composer. Counted from the tasks, never typed in.
struct ProjectSummaryStrip: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let summary: String
    let rows: [ProjectTaskRow]
    @State var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            Button { withSHAnimation(.disclosure) { expanded.toggle() } } label: {
                HStack(spacing: SH.Space.s) {
                    SHTurningChevron(isOpen: expanded)
                        .font(.system(size: SHLeadMetrics.summaryChevron, weight: .medium))
                        .accessibilityHidden(true)
                    Text(summary).font(.sh(.caption))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Color.sh.textTertiary)
                .padding(SHLeadMetrics.summaryPadding)
                .frame(height: SHLeadMetrics.summaryHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .shFocusRing(radius: SHLeadMetrics.summaryRadius)
            .accessibilityLabel(expanded ? "Hide project tasks" : "Show project tasks")
            .accessibilityValue("\(expanded ? "Expanded" : "Collapsed"), \(summary)")

            if expanded {
                SHHairline()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            SHLeadThreadRow(title: row.title, lead: row.lead, detail: Self.detail(row),
                                            tone: row.tone,
                                            age: row.settledAt.map(LogicalProjectPane.age)) {
                                vm.openProjectTask(row.id)
                            }
                        }
                    }
                }
                .frame(height: min(CGFloat(rows.count) * SHLeadMetrics.threadRowHeight, SHLeadMetrics.summaryListMaxHeight))
                .scrollBounceBehavior(.basedOnSize)
                .padding(SHLeadMetrics.summaryPadding)
            }
        }
        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SHLeadMetrics.summaryRadius))
        .shBorder(Color.sh.lineStrong, radius: SHLeadMetrics.summaryRadius)
        .onChange(of: ref) { _, _ in expanded = false }
    }

    /// Only the owner's question, failure or recorded outcome: worker activity is refreshed by the pane, not here, so it could be stale.
    nonisolated static func detail(_ row: ProjectTaskRow) -> String? { row.detail }
}

/// A waiting task's question, from the worker's own native dialog (never a copy): its options as the asker offered them,
/// answered through the Project so the same dialog is not answered twice.
struct TaskQuestion: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let task: ProjectTaskRow
    var paused = false

    /// What happens to a reply, truthfully: the worker is blocked on this question (nothing is guessed), and while the person has the
    /// Project paused the owner holds an answer until Resume.
    static func footer(title: String, paused: Bool = false) -> String {
        paused ? "Or just reply in chat. Your answer waits until you resume." : "Or just reply in chat. \(title) is waiting for your answer."
    }

    var body: some View {
        let store = vm.projectWorkerStore(ref.home, task.workerAgentID)
        Group {
            if let dialog = store.dialogs.first, let session = store.session { card(store, dialog, session) }
        }
        // The dialog is the worker's own native one: read it while the card is up. The pane runs the same store when it has this
        // task open, so only one loop ever polls it.
        .task(id: vm.logicalProjectPaneTask == task.id) {
            guard vm.logicalProjectPaneTask != task.id else { return }
            await store.run(request: vm.projectWorkerRequest(ref, task: task.id), preview: nil)
        }
    }

    @ViewBuilder private func card(_ store: NativeThreadStore, _ dialog: NativeThreadDialog, _ session: NativeThreadSession) -> some View {
        let prompt = NativeQuestionPrompt(dialog: dialog)
        SHLeadQuestionCard(
                question: prompt.question,
                options: prompt.options.map { SHLeadQuestionCard.Option(id: $0.number, title: $0.title, detail: $0.detail, recommended: $0.recommended) },
                footer: Self.footer(title: task.title, paused: paused),
                enabled: store.supports("answer") && prompt.blocked == nil && !vm.logicalProjects.busy.contains(ref),
                textPlaceholder: prompt.allowsText ? prompt.placeholder : nil,
                submit: { words in
                    send(prompt.answer(NativeQuestionPicks(text: words)).flatMap(prompt.dialogAnswer), dialog, session)
                }) { option in
                    guard let picked = prompt.options.first(where: { $0.number == option.id }) else { return }
                    send(prompt.dialogAnswer(.option(picked)), dialog, session)
                }
                .id("\(session.piSessionID):\(session.generation):\(dialog.id)")
    }

    /// One answer through the Project, exactly as the native prompt maps it (a choice's words and options both answer its input).
    private func send(_ reply: NativeDialogAnswer?, _ dialog: NativeThreadDialog, _ session: NativeThreadSession) {
        guard let reply else { return }
        let request = NativeThreadRequest.answer(expectedSessionID: session.piSessionID, generation: session.generation,
                                                 operationID: UUID(), dialogID: dialog.id, answer: reply)
        Task { _ = await vm.logicalProjects.answer(ref, task: task.id, request: request) }
    }
}

/// One pending proposal to add a Space (ProjectLead-AddsSpace). The owner's own Space is named when the proposal names its ID,
/// otherwise the folder's own name; the path is what the owner recorded, and the host is the owner's name (never this Mac by default).
struct SpaceOffer: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let proposal: ProjectSpaceProposal

    var body: some View {
        let space = proposal.spaceID.flatMap { id in vm.ownerSpaces(of: ref.home).first { $0.id == id } }
        let path = space.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? proposal.displayPath
        SHLeadSpaceOffer(name: space?.name ?? (path as NSString).lastPathComponent,
                         path: "\(path) · \(vm.ownerName(of: ref.home))",
                         enabled: !vm.logicalProjects.busy.contains(ref)) {
            Task { _ = await vm.logicalProjects.decideSpace(ref, proposal: proposal, accept: false) }
        } add: {
            Task { _ = await vm.logicalProjects.decideSpace(ref, proposal: proposal, accept: true) }
        }
    }
}

/// One task of the project as an inline card in its conversation. Pressing it opens the task in the pane; a task that needs you
/// carries its own question and "View thread".
struct ProjectTaskCard: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let row: ProjectTaskRow

    var body: some View {
        if row.drawnDesignID != nil {
            ProjectDesignTaskCard(vm: vm, ref: ref, row: row)
        } else {
            taskCard
        }
    }

    @ViewBuilder private var taskCard: some View {
        let waiting = row.group == .waiting
        SHLeadTaskCard(
            title: row.title,
            tone: row.tone,
            // Only live work shows activity; a stopped or resolved card says its execution fact and any recorded outcome instead.
            detail: waiting ? nil : row.group == .working ? vm.workerActivity(row.workerAgentID, home: ref.home) : row.outcomeLine,
            question: waiting ? row.detail : nil,
            files: row.files.map { .init(id: $0.id, name: $0.name) },
            designs: row.designIDs.map { .init(id: $0.rawValue, name: vm.projectDesignName($0, of: ref.home) ?? "Design") },
            open: { open() },
            openFile: { chip in
                // The file is the owner's, named by its receipt: it is read through the owner, never looked up on this Mac.
                guard let file = row.files.first(where: { $0.id == chip.id }) else { return }
                vm.logicalProjectPaneOpen = true
                vm.logicalProjectPaneTask = nil
                vm.logicalProjectPaneTab = .files
                vm.logicalProjectPaneFile = (ref, file)
            },
            openDesign: { chip in vm.openProjectDesign(DesignID(rawValue: chip.id), of: ref) },
            viewThread: waiting ? { open() } : nil)
    }

    private func open() {
        vm.openProjectTask(row.id)
    }
}

/// Resolves a typed Project reference (from a tool result) against the owner's CURRENT Project. The reference is display identity
/// only: the Project must be this one, and the task or pending proposal must still exist, or nothing is drawn. No title, prose or
/// timing is ever consulted.
struct ProjectActionResolver {
    enum Card: Equatable {
        case task(ProjectTaskRow)
        case proposal(ProjectSpaceProposal)
    }

    let project: Project
    let presentation: ProjectPagePresentation
    /// Each task's first typed reference in the transcript (`firstTaskReferences`). A later assign, follow-up or resolve receipt for
    /// the same task draws nothing: the card already drawn shows its current state, so a second one only repeats it.
    var firstReferences: [ProjectTaskID: UUID] = [:]
    /// The receipts whose own reply links the same task in its prose (`namedInReply`).
    var namedInReply: Set<UUID> = []
    /// Designs the Project made that a reply names on a line of their own, which draws their card there (`cardedInProse`): the
    /// receipt that started one draws nothing, so the conversation shows each design once, where it was last summed up.
    var cardedInProse: Set<ProjectTaskID> = []

    func resolve(_ action: NativeProjectAction) -> Card? {
        guard action.projectID == project.id else { return nil }
        if let taskID = action.taskID {
            if let first = firstReferences[taskID], first != action.operationID { return nil }
            guard let row = presentation.rows.first(where: { $0.id == taskID }) else { return nil }
            if row.drawnDesignID != nil { return cardedInProse.contains(taskID) ? nil : .task(row) }
            // The reply names the task as a chip, which shows its status and opens it: a card would only say it twice. A card that
            // holds what a chip can't (the question it waits on you with, or files it published) stays.
            if namedInReply.contains(action.operationID), row.group != .waiting, row.files.isEmpty { return nil }
            return .task(row)
        }
        if let proposalID = action.proposalID {
            return project.spaceProposals.first { $0.id == proposalID && $0.phase == .pending }.map(Card.proposal)
        }
        return nil
    }

    /// The operation of each task's earliest typed reference among `messages`. A task with no reference among them yet (assigned
    /// in the live turn) is not limited, so its card never waits for the turn to finish.
    static func firstTaskReferences(_ messages: [NativeThreadMessage]) -> [ProjectTaskID: UUID] {
        var first: [ProjectTaskID: (at: Double, operation: UUID)] = [:]
        for message in messages {
            guard let action = message.projectAction, let task = action.taskID else { continue }
            let at = message.timestamp ?? .infinity
            if let seen = first[task], seen.at <= at { continue }
            first[task] = (at, action.operationID)
        }
        return first.mapValues(\.operation)
    }

    /// The operation of each task receipt whose own turn (one element of `turns`) links that task in the coordinator's prose:
    /// `[words](shepherd-project-task://<project>/<task>)`.
    static func namedInReply(_ turns: [[NativeThreadMessage]], project: ProjectID) -> Set<UUID> {
        var named: Set<UUID> = []
        for messages in turns {
            let prose = messages.lazy.filter { $0.role == "assistant" }.flatMap(\.blocks).filter { $0.kind == .text }.map(\.text)
            for message in messages {
                guard let action = message.projectAction, action.projectID == project, let task = action.taskID else { continue }
                let link = "](\(ProjectTaskLinks.url(project: project, task: task)))"
                if prose.contains(where: { $0.contains(link) }) { named.insert(action.operationID) }
            }
        }
        return named
    }

    /// The design tasks a reply names on a line of their own: `[words](shepherd-project-task://<project>/<task>)` alone.
    static func cardedInProse(_ messages: [NativeThreadMessage], project: ProjectID, presentation: ProjectPagePresentation) -> Set<ProjectTaskID> {
        let designs = presentation.rows.filter { $0.drawnDesignID != nil }
        guard !designs.isEmpty else { return [] }
        var carded: Set<ProjectTaskID> = []
        for message in messages where message.role == "assistant" {
            for block in message.blocks where block.kind == .text {
                for line in block.text.split(whereSeparator: \.isNewline) {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    guard trimmed.hasPrefix("["), trimmed.hasSuffix(")") else { continue }
                    for row in designs where trimmed.hasSuffix("](\(ProjectTaskLinks.url(project: project, task: row.id)))") { carded.insert(row.id) }
                }
            }
        }
        return carded
    }
}

/// The typed task references of the coordinator's prose: `[words](shepherd-project-task://<projectID>/<taskID>)`, a standard Markdown
/// link. A reference resolves only when its Project is this one and its task still exists; its chip shows the task's own current
/// title (the model's words are never read), so a renamed or duplicate title still opens the right task.
extension ProjectTaskRow {
    var tone: SHLeadTaskCard.Tone {
        switch group {
        case .waiting: .attention
        case .working: .running
        case .stopped: .stopped
        case .resolved: .resolved
        }
    }
    /// "Stopped · No outcome recorded", "Accepted · per coordinator", or nil for a resolved task with no recorded outcome (unknown, not success).
    var outcomeLine: String? { lead.map { [$0, detail].compactMap { $0 }.joined(separator: " · ") } }
}

enum ProjectTaskLinks {
    static func url(project: ProjectID, task: ProjectTaskID) -> String { "\(SHProseTaskLinks.scheme)://\(project.rawValue)/\(task.rawValue)" }

    static func table(project: ProjectID, presentation: ProjectPagePresentation) -> SHProseTaskLinks {
        SHProseTaskLinks(links: Dictionary(uniqueKeysWithValues: presentation.rows.map { row in
            (url(project: project, task: row.id),
             .init(title: row.title, tone: row.tone, card: row.drawnDesignID != nil))
        }))
    }

    /// A press on a link in the Project's prose. A reference to a task of THIS Project opens it in the pane. Any other reference with
    /// the scheme is inert and is never handed to the system, so nothing internal can reach a browser or another app; every other
    /// link is the system's, as in any thread (the result is whether this handled it).
    @MainActor static func open(_ url: URL, in vm: ShepherdViewModel, ref: LogicalProjectRef, presentation: ProjectPagePresentation) -> Bool {
        guard url.scheme == SHProseTaskLinks.scheme else { return false }
        if let task = task(in: url, project: ref.id, presentation: presentation), let row = presentation.rows.first(where: { $0.id == task }) {
            vm.openProjectRow(ref, row)
        }
        return true
    }

    /// The task a link names in this Project, or nil: a stale ID, another Project's or a malformed one.
    static func task(in url: URL, project: ProjectID, presentation: ProjectPagePresentation) -> ProjectTaskID? {
        guard url.scheme == SHProseTaskLinks.scheme, url.host == project.rawValue else { return nil }
        let id = ProjectTaskID(rawValue: url.path.dropFirst().description)
        return presentation.rows.first { $0.id == id }?.id
    }
}
