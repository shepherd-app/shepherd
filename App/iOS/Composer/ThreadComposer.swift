import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdSpeech
import ShepherdCore

/// The composer slot at the bottom of `ThreadScreen` (thread track): a question in the field's
/// place while pi asks one (or a subagent's, once its row's Answer is tapped); otherwise the
/// subagents and Up next in one card (`SubagentTraySection`, the host's queue), the
/// slash-command list while the draft is "/…", and the field.
///
/// - **Every size** (the Mobile, iPad and Duo thread boards): one pill, the + beside the field, the
///   model chip (and its thinking level where there is room), the context ring and Send. The + opens
///   Photos, Files and Commands; the model chip opens the model picker, which also holds the thinking
///   level and the speed. A narrow column (iPhone Duo's front screen, a phone with dictation) draws the words over a row of
///   the buttons instead (DuoComposerA), so the field and the model's name are both read whole.
/// - **A design's chat on iPad** (iPadDesign): the same pill with no "/" (typing / still opens the
///   commands), the model's name and thinking level kept whole, no context ring, and no goal or
///   subagents card above it.
///
/// Send queues the message while pi works (it goes when the turn ends); hold it for the other way
/// (`NativeSendChoice`): steer now, which stops pi and sends at once. Stop is Send's corner while
/// pi works with nothing to send, and also in the thread's header. The context ring sits just before Send on both (ContextIdeas › A); a tap opens its
/// details as a sheet.
struct ThreadComposer: View {
    let ref: AgentRef
    @Environment(\.mobileWindow) private var window
    /// A Project's conversation or worker thread (`ProjectComposerTarget`): its store and state are the Project's, and the
    /// conversation sends through the Project's owner. nil for every other thread.
    var project: ProjectComposerTarget? = nil
    @Environment(ThreadStores.self) private var threads
    @Environment(MobileHosts.self) private var hosts
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(MobileNavigator.self) private var navigator
    /// The thread's details card lists its subagents (TDPhoneB, TDPad), so no tray docks here.
    @Environment(\.subagentsInDetailsCard) private var subagentsInCard
    /// A thread iPad keeps mounted behind the selected one presents nothing (`threadDetailActive`).
    @Environment(\.threadDetailActive) private var detailActive
    @Environment(\.composerCovered) private var covered
    @Environment(\.composerBottomPadding) private var composerBottomPadding
    /// A design's chat (iPadDesign): the card without "/", the ring or the goal and subagents cards (DesignPad/).
    @Environment(\.composerDesignChat) private var designChat
    /// Whether the field has the keyboard (`ComposerTextView` follows and reports it).
    @State private var focused = false
    /// The @ picker for the host's designs (`design.references.v1`), the Mac's picker rules.
    @State private var mentions = MentionPickerState()
    /// The threads the picker links on "#" (ThreadLinkA): the thread's own host's.
    @Environment(\.shThreadLinks) private var threadLinks
    /// Something is being dragged over the composer.
    @State private var dropTargeted = false
    /// The pill is narrower than `MobileLayout.narrowPillWidth`.
    @State private var narrow = false
    /// The pill is narrower than `MobileLayout.thinkingPillWidth`.
    @State private var compact = false
    /// The pill is changing between one row and two with the keyboard up (`keepKeyboard`).
    @State private var restacking = false
    /// This composer's field, as the navigator tracks the keyboard.
    @State private var fieldID = UUID()
    /// A Project conversation's sends are with its owner: no second one until it answers (but see `Conversation.bypassesSending`).
    @State private var projectSends = 0

    private var presentation: ComposerPresentation { navigator.composerPresentation.state(for: ref) }
    private var dictationCaret: DictationCaret { presentation.caret }
    /// The model picker is a popover from the chip, as New thread's is (iPad, an open iPhone Duo); a sheet on iPhone.
    private var pickerPopover: Bool { navigator.layout == .pad }

    /// Open the harness's own settings from its picker.
    private func openHarnessSettings(_ engine: AgentEngine) {
        presentation.choosingModel = false
        navigator.open(.settings(SettingsPage.harness(engine).route(host: ref.host)))
    }
    private var conversation: ProjectComposerTarget.Conversation? { project?.conversation }

    /// Both panes read the same notice. While answering a run, show it once by the reply draft.
    private func showsNoticeBesideReply(_ store: NativeThreadStore) -> Bool {
        guard project == nil, navigator.layout == .pad, navigator.sidePane.isOpen, navigator.sidePane.tab == .subagents,
              let runID = SubagentInspection.of(navigator).selected(in: ref) else { return false }
        return store.subagents.contains { $0.runID == runID && nativeRunPhase($0) == .asked }
    }

    var body: some View {
        let _ = SHRenderProbe.tick("composer.body")
        let store = project?.store ?? threads.store(for: ref)
        let state = project?.composer ?? ComposerStates.shared.state(for: ref)
        let host = hosts.host(ref.host)
        // A Project's conversation takes a message before its coordinator exists or while it is off: the owner starts it.
        let live = (project?.enabled ?? true) && (conversation != nil || store.isLive) && host?.phase.isConnected == true
        let wide = sizeClass == .regular
        let goalSize: SHGoalSize = wide && !navigator.padSidebarOverlays ? .desktop : .touch
        VStack(alignment: .leading, spacing: MobileLayout.composerSpacing) {
            if let failure = project?.failure {
                banner(failure, failed: true)
            }
            // A Project's agents are started by their owner, not from here.
            // A start that failed for a cause its host names has its card in the thread (`ThreadStartSection`).
            if project == nil, store.startProblem?.cause == nil, !store.stopsStart, let banner = NativeStartBanner(store: store, offered: restartOffered(host), connected: host?.connectedClient != nil,
                                              host: host?.name ?? "the host", engine: hosts.agent(ref)?.engine) {
                StartProblemBanner(banner: banner, perform: restartAgent).equatable()
                    .shTransition(.list, edge: .bottom)
            }
            if let orchestrator = hosts.agent(ref)?.orchestrator, orchestrator.stopped, let host, let client = host.connectedClient {
                let needsGrant = orchestrator.hasRemoteAssignments
                let allowed = !needsGrant || host.canControlAssignments(lead: ref.agent)
                SHBanner(.idle, title: "Work stopped", message: "Resume to pick it back up, or send a new request.", systemImage: "stop.circle", stacked: true) {
                    Button("Resume work") {
                        AgentActions.run("Couldn’t resume the work", navigator: navigator) {
                            do {
                                try await client.orchestrators(.resume(ref.agent))
                            } catch {
                                if needsGrant { host.clearAssignmentAccess(lead: ref.agent) }
                                throw error
                            }
                        }
                    }
                    .buttonStyle(.sh(.secondary))
                    .disabled(!allowed)
                }
                .task(id: host.session) {
                    if needsGrant { _ = await host.refreshAssignmentAccess(lead: ref.agent) }
                }
                .shTransition(.list, edge: .bottom)
            }
            if let notice = store.notice, !showsNoticeBesideReply(store) {
                banner(notice)
            }
            if let held = store.heldSwitchNote { banner(held) }
            if state.pendingImports > 0 { banner("Adding images…") }
            if threads.setAside.contains(ref) {
                banner("Not every unsent message saved on this device is shown here: the ones below fit; the full set is kept aside on this device, unchanged.", failed: true)
            }
            // Sends an earlier launch kept: their text only.
            ForEach(threads.recovered[ref] ?? []) { record in
                SubmissionBanner(typed: record.typed, refused: record.state == .failed, images: record.images, imagesKept: false,
                                 canRestore: state.canRestore(into: store), canDiscard: true) {
                    guard state.canRestore(into: store) else { return }
                    threads.restoreRecovered(record.id, for: ref)
                } discard: {
                    threads.discardRecovered(record.id, for: ref)
                }
            }
            ForEach(store.submissions.filter { $0.state != .sending }) { submission in
                SubmissionBanner(typed: submission.typed, refused: submission.state == .failed, images: submission.images.count,
                                 imagesKept: true, canRestore: state.canRestore(into: store),
                                 canDiscard: store.canDiscardSubmission(submission.id)) {
                    guard state.canRestore(into: store), let restored = store.restoreSubmission(submission.id) else { return }
                    Task { await state.restore(restored.images) }
                    state.saveDraft(store)
                } discard: {
                    guard store.discardSubmission(submission.id) else { return }
                    state.saveDraft(store)
                }
            }
            if let error = state.attachmentError {
                banner(error, failed: true)
            }
            if dictates, let problem = MobileDictation.shared.driver.problems[dictationKey] {
                banner(problem, failed: true)
            }
            ForEach(store.widgets) { widget in
                ComposerWidget(title: widget.title, text: widget.text)
            }
            // The goal is a chip centered over everything stacked on the composer (GoalChip board), and
            // stays while a question takes the field's place. A design's chat leaves it to the thread's own screen.
            if conversation == nil, !designChat, store.hasGoal {
                ThreadGoalChip(store: store, active: live, size: goalSize,
                               open: Binding(get: { presentation.showingGoal }, set: { presentation.showingGoal = $0 }))
                    .frame(maxWidth: .infinity)
                    .shTransition(.list, edge: .bottom)
            }
            // A Project conversation's waiting messages are its owner's, drawn in the transcript: no native queue here.
            if conversation == nil, store.dialogs.isEmpty {
                // What the agent left running, while any of it runs.
                if !designChat, !store.backgroundTasks.isEmpty {
                    BackgroundTaskSection(store: store, size: wide ? .pad : .phone, enabled: live)
                        .shTransition(.list, edge: .bottom)
                }
                // A design's chat draws the pill alone (iPadDesign): the subagents are on the thread's own screen.
                if !designChat, store.hasTray, !subagentsInCard {
                    SHDockStack(size: wide ? .pad : .phone, showsTray: true, showsQueue: !state.rows.isEmpty) {
                        SubagentTraySection(ref: project?.helpersThread ?? ref, store: store, state: state, size: wide ? .pad : .phone, enabled: live)
                    } queue: {
                        QueueSection(store: store, state: state, presentation: presentation, enabled: live, framed: false)
                    }
                    .shTransition(.list)
                } else {
                    QueueSection(store: store, state: state, presentation: presentation, enabled: live)
                }
            }
            if let dialog = store.dialogs.first, let session = store.session {
                let key = session.key + ":" + dialog.id
                let prompt = NativeQuestionPrompt(dialog: dialog)
                if state.questionHiding.isHidden(key) {
                    // Folded to read the thread; it still holds the composer's place.
                    SHQuestionCardHiddenLine(question: prompt.foldedQuestion) {
                        withSHAnimation(.disclosure) { state.questionHiding.show() }
                    }
                    .id(key + ":hidden")
                    .shTransition(.content)
                } else {
                    QuestionPanel(prompt: prompt, count: store.dialogs.count, enabled: live && store.supports("answer"),
                                  images: store.supportedActions.contains("images") ? store.images : nil,
                                  preview: { [store] option in await store.questionPreview(dialogID: dialog.id, option: option) },
                                  hide: { withSHAnimation(.disclosure) { state.questionHiding.hide(key) } },
                                  draft: Binding(get: { state.questionDrafts[key] }, set: { state.questionDrafts[key] = $0 })) { answer in
                        guard let reply = prompt.dialogAnswer(answer) else { return }
                        Task {
                            await store.answer(dialogID: dialog.id, sessionID: session.piSessionID, generation: session.generation,
                                               answer: reply)
                        }
                    }
                    .id(key)
                    .shTransition(.content)
                }
            } else {
                if mentions.isOpen {
                    mentionPicker(store: store)
                        .shTransition(.content)
                }
                if let matches = state.matches {
                    SHTouchCommandList(commands: matches.commands.map(Self.command), total: matches.total, query: matches.query,
                                       title: matches.title,
                                       wide: wide && !compact) { chosen in
                        if let command = matches.commands.first(where: { $0.name == chosen.name }) {
                            pick(command, from: matches, store: store)
                        }
                        focused = true
                    }
                    .shTransition(.content)
                }
                pill(store: store, state: state, host: host, live: live, wide: wide)
            }
        }
        .padding(.horizontal, designChat ? MobileLayout.padDesignComposerInset : wide ? MobileLayout.padThreadGutter : MobileLayout.gutter)
        .padding(.top, designChat ? MobileLayout.padDesignComposerTop : SH.Space.m)
        .padding(.bottom, composerBottomPadding ?? MobileLayout.composerBottom)
        .background(Color.sh.bgWindow)
        .modifier(ComposerDropTarget(state: state, store: store, takesImages: live && acceptsImages(store), targeted: $dropTargeted))
        .modifier(QueueEditorHost(store: store, state: state, presentation: presentation, queued: conversation == nil))
        .shAnimation(.content, value: store.dialogs.isEmpty)
        .shAnimation(.list, value: store.hasTray)
        .shAnimation(.list, value: store.backgroundTasks.isEmpty)
        .shAnimation(.list, value: store.goalID)
        .onAppear { state.restoreDraft(in: store) }
        .task(id: store.draft) {
            do { try await Task.sleep(for: ComposerState.draftSaveDelay) } catch { return }
            state.saveDraft(store)
        }
        .onDisappear {
            state.saveDraft(store)
            MobileDictation.shared.driver.leave(dictationKey)
            navigator.composerLeft(field: fieldID)
        }
        // iPad keeps a thread mounted behind the one shown: one no longer shown, or under the side pane, gives up the
        // keyboard, or what is typed for what is on screen would go to this one, and stops listening (its words stay).
        .onChange(of: !detailActive || covered) { _, unseen in
            guard unseen else { return }
            focused = false
            MobileDictation.shared.driver.leave(dictationKey)
        }
        // This host's shared vocabulary, for the next dictation here (never waited on).
        .task(id: host?.phase.isConnected == true && dictates) {
            if let host, host.phase.isConnected, dictates { await MobileDictation.shared.syncVocabulary([host]) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { state.saveDraft(store) }
        }
        .onChange(of: store.sentCount) { _, _ in
            putKeyboardAway(store: store, state: state)
            state.saveDraft(store)
        }
        .onChange(of: focused) { _, focused in focusChanged(focused) }
        .modifier(FindReturnsFocus(find: presentation.threadFind, focused: $focused))
        .modifier(CoveredDropsFocus(focused: $focused))
        .task { if project == nil { GoalNotifications.shared.watch(store, hosts: hosts, ref: ref) } }
        .task(id: navigator.refocusReturns) {
            if navigator.takeRefocus(ref, field: fieldID) { focused = true }
        }
        // Only once the thread says what is waiting: a store still loading has no session.
        .onChange(of: waitingQuestionKeys(store), initial: true) { _, keys in
            if let keys { state.keepQuestionDrafts(keys) }
        }
        .onChange(of: store.queue, initial: true) { _, queue in state.update(queue: queue) }
        .onChange(of: store.draft, initial: true) { _, draft in state.update(draft: draft, commands: commands(store)) }
        // A pasted design reference to this host's own design becomes a chip (RefPasted), pinned by the host.
        .onChange(of: store.draft) { old, new in
            pasteReferences(store: store, state: state, from: old, to: new)
            updateMentions(store: store)
        }
        // The picker's rows follow the host's listing, a design opened in it, and pictures landing.
        .onChange(of: MobileDesigns.of(hosts).library(ref.host)?.listing) { _, _ in updateMentions(store: store) }
        .onChange(of: MobileDesigns.of(hosts).library(ref.host)?.mentionsRevision) { _, _ in updateMentions(store: store) }
        .onChange(of: MobileDesigns.of(hosts).mentionPicturesVersion) { _, _ in if mentions.isOpen { updateMentions(store: store) } }
        .onChange(of: store.commands) { _, _ in state.update(draft: store.draft, commands: commands(store)) }
        // What a live agent of this host offers is kept for the next launch's first frame (`ComposerAttachPlan`).
        .onChange(of: store.ready && store.supportedActions.contains("send") ? acceptsImages(store) : nil, initial: true) { _, takes in
            if let takes, project == nil { hosts.noteTakesImages(takes, host: ref.host) }
        }
        // Whether the thread's model takes a thinking level: the host's catalog, once per connection.
        .task(id: ModelsAsk(session: host?.modelCatalogID, thinking: store.supportedActions.contains("setThinking"))) {
            if store.supportedActions.contains("setThinking") { await state.loadModels(host: host) }
        }
        .sheet(isPresented: Binding(get: { presentation.showingContext }, set: { presentation.showingContext = $0 }).whenActive(detailActive)) {
            ContextDetailsSheet(store: store, live: live) { id in presentation.find(id) }
        }
        // The conversation's own catalog and picks (an Orchestrator's lead), read once the composer is up.
        .task(id: conversation?.model?.lead == nil ? nil : host?.modelCatalogID) { _ = await conversation?.model?.lead?.load() }
        .sheet(isPresented: Binding(get: { presentation.choosingModel && !pickerPopover },
                                    set: { presentation.choosingModel = $0 }).whenActive(detailActive)) {
            modelPicker(.sheet, store: store, state: state, host: host, live: live)
                .presentationDragIndicator(.visible)
                .presentationBackground(Color.sh.bgRaised)
        }
    }

    private func waitingQuestionKeys(_ store: NativeThreadStore) -> [String]? {
        guard let session = store.session else { return nil }
        return store.dialogs.map { session.key + ":" + $0.id }
    }

    private func modelPicker(_ style: ThreadModelPicker.Style, store: NativeThreadStore, state: ComposerState, host: MobileHost?, live: Bool) -> some View {
        ThreadModelPicker(style: style, host: host, store: store, state: state, engine: project?.engine ?? hosts.agent(ref)?.engine ?? .pi,
                          project: project, live: live, close: { presentation.choosingModel = false }, openSettings: openHarnessSettings,
                          startsOn: startsOnModel(store, host: host))
    }

    /// The thread couldn't start: a model picked now starts it, on this device's say.
    private func startsOnModel(_ store: NativeThreadStore, host: MobileHost?) -> ((String) -> Void)? {
        guard project == nil, store.startProblem?.cause != nil, restartOffered(host), let client = host?.connectedClient else { return nil }
        let agent = ref.agent, engine = hosts.agent(ref)?.engine ?? .pi
        return { picked in
            Task {
                await NativeStartRestart.use(picked, on: engine, store: store, offered: true, connected: true,
                                             send: { try await client.agentAction(agentID: agent, action: $0) },
                                             ask: { try await client.nativeThread(agentID: agent, request: $0) })
            }
        }
    }

    /// Asks the catalog again for a new connection, or once the thread reports a thinking level.
    private struct ModelsAsk: Hashable {
        var session: UUID?
        var thinking: Bool
    }

    private func offersModel(_ store: NativeThreadStore) -> Bool {
        guard let conversation else { return store.model != nil || store.supportedActions.contains("setModel") || store.startProblem?.cause?.model != nil }
        guard let model = conversation.model else { return false }
        return model.lead == nil || model.current != nil
    }

    // MARK: Pill

    /// A tap on the Can't start banner's button: asks the agent's host to start pi again (the store keeps the progress and any refusal).
    private func restartAgent(_ action: NativeStartAction) {
        let host = hosts.host(ref.host)
        guard let client = host?.connectedClient else { return }
        let store = threads.store(for: ref), agent = ref.agent, offered = restartOffered(host)
        Task {
            await NativeStartRestart.perform(action, store: store, offered: offered, connected: true) {
                try await client.agentAction(agentID: agent, action: $0)
            }
        }
    }

    private func restartOffered(_ host: MobileHost?) -> Bool { host.map { NativeStartRestart.isOffered(by: $0.capabilities) } ?? false }

    /// The one-line pill (the boards' `.gt-cmp`), on every size; its attachments wait in a row above.
    @ViewBuilder private func pill(store: NativeThreadStore, state: ComposerState, host: MobileHost?, live: Bool, wide: Bool) -> some View {
        if !store.attachedReferences.isEmpty || !store.attachedElements.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: SH.Space.s) {
                    referenceChips(store)
                    elementChips(store)
                }
            }
            .scrollIndicators(.hidden)
        }
        if !state.attachments.isEmpty {
            attachments(state)
        }
        let placeholder = project?.placeholder ?? (designChat ? MobileLayout.padDesignComposerPlaceholder
            // With Goal on, the next message is the goal, and while it runs a message steers it (GoalChip board).
            : store.goal?.state == .ready ? "Describe the goal…"
            : store.goal?.isActive == true ? "Steer the goal…"
            : store.running ? "Queue a follow-up…"
            : !wide || commands(store).isEmpty ? "Follow up…"
            : store.commands.contains(where: { $0.source == "skill" }) ? "Follow up, / for commands, $ for skills…"
            : "Follow up, or / for commands…")
        let offersCommands = !commands(store).isEmpty && !designChat
        // The + comes from what the host is known to offer until the thread's agent has said (`ComposerAttachPlan`), so it does not
        // change once drawn: a thread opened while its agent starts, or on a host that takes no images, shows what it will end with.
        let plus = ComposerAttachPlan.decide(settled: store.ready && store.snapshot != nil, agentTakesImages: acceptsImages(store),
                                             hostTakesImages: host?.takesImages, offersCommands: offersCommands,
                                             decidedByThread: designChat || conversation != nil)
        // A narrow column (iPhone Duo's, beside its rail), or a phone-width one with dictation's mic, has no room for the words beside
        // the buttons: the words take the whole width over a row of them (DuoComposerA), the + and the mic at the left, the model with
        // its thinking level, the ring and the action at the right. It stays two rows while empty, so the first keystroke moves nothing.
        // A suggested prompt needs that room on a phone too (SuggestBPhone); the card keeps its rows until the suggestion goes, so using
        // or typing over it moves nothing.
        let suggests = project == nil && !designChat && live
        let suggesting = suggests && store.suggestedPrompt != nil
        let stacked = stacks(narrow: narrow, compact: compact, suggesting: suggesting)
        let suggestion = suggests && state.attachments.isEmpty && state.pendingImports == 0 ? store.composerSuggestion : nil
        // A command draft shows in mono while its list is open (iPadPortrait).
        let listening = dictates ? MobileDictation.shared.driver.live(for: dictationKey) : nil
        let fieldView = field(store: store, state: state, live: live, placeholder: placeholder, command: state.matches != nil,
                              dictation: listening?.display, suggestion: listening == nil ? suggestion : nil, suggestionFills: stacked)
        let micView = SHDictationButton(listening: false) { MobileDictation.shared.driver.toggle(dictationComposer(store: store, state: state)) }
        // Stacked, the mic sits beside the + (DuoComposerA); otherwise inside the field, before the model (DictationAPhoneIdle).
        let micLeads = stacked && plus.drawn
        let attachButton = AttachButton(state: state, enabled: live, offersImages: plus.offersImages, commands: offersCommands ? {
            if store.draft.isEmpty { store.draft = "/" }
            focused = true
        } : nil)
        let trailingView = HStack(spacing: 0) {
            if dictates && !micLeads { micView }
            if offersModel(store) {
                // The thinking level shows where the pill has room (480pt and wider), in a design's chat too (iPadDesign), and on the
                // stacked card's row of buttons (DuoComposerA).
                let engine = project?.engine ?? hosts.agent(ref).map { $0.engine ?? .pi }
                ModelChip(harness: conversation?.model?.shownHarness(store, engine: engine ?? .pi) ?? engine,
                          model: conversation?.model.map { $0.modelID(store, engine: project?.engine ?? .pi) ?? "Default model" } ?? store.model
                            ?? store.startProblem?.cause?.model.map { AgentEngine.parse($0).model },
                          thinking: (wide && !compact) || stacked ? (conversation?.model?.shownThinking(store) ?? store.thinking).map(NativeThinkingLevel.title) : nil,
                          canChange: live && (conversation != nil || store.supportedActions.contains("setModel") || startsOnModel(store, host: host) != nil)) {
                    presentation.choosingModel = true
                }
                // On iPad (and an open iPhone Duo) a thread's picker is New thread's popover (PickerIPad), from the chip.
                .popover(isPresented: Binding(get: { presentation.choosingModel && pickerPopover },
                                              set: { presentation.choosingModel = $0 }).whenActive(detailActive), arrowEdge: .bottom) {
                    modelPicker(.popover, store: store, state: state, host: host, live: live)
                        .presentationCompactAdaptation(.popover)
                        .presentationBackground(Color.sh.bgRaised)
                        .accessibilityLabel("Model")
                }
                // A design's chat keeps its model whole ("claude-opus Medium"): the field gives way first.
                .fixedSize(horizontal: designChat, vertical: false)
            }
            // The design chat's pill has no ring (iPadDesign): the context sheet is the thread's.
            if !designChat { contextMeter(store: store, state: state) }
        }
        let actionView = sendButton(store: store, state: state, live: live)
        Group {
            if let listening {
                // DictationAPhone: the words over the dot, the waveform and the time; × above ✓.
                let words = VStack(alignment: .leading, spacing: SH.Space.m) {
                    fieldView
                    DictationListeningRow(live: listening)
                }
                let controls = DictationTouchControls(cancel: { MobileDictation.shared.driver.cancel() }, insert: { MobileDictation.shared.driver.stop() })
                    .padding(.vertical, SH.Space.s)
                // The + stays where it is (DictationAPhone keeps it at the left while listening).
                if plus.drawn {
                    SHCapsuleComposer { attachButton } field: { words } trailing: { controls } action: { EmptyView() }
                } else {
                    SHCapsuleComposer { words } trailing: { controls } action: { EmptyView() }
                }
            } else if plus.drawn {
                SHCapsuleComposer {
                    HStack(spacing: 0) {
                        attachButton
                        if dictates && micLeads { micView }
                    }
                } field: { fieldView } trailing: { trailingView } action: { actionView }
                .stacked(stacked)
            } else {
                SHCapsuleComposer { fieldView } trailing: { trailingView } action: { actionView }
                    .stacked(stacked)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < MobileLayout.narrowPillWidth } action: {
            keepKeyboard(from: stacked, to: stacks(narrow: $0, compact: compact, suggesting: suggesting))
            narrow = $0
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < MobileLayout.thinkingPillWidth } action: {
            keepKeyboard(from: stacked, to: stacks(narrow: narrow, compact: $0, suggesting: suggesting))
            compact = $0
        }
        .onChange(of: suggesting) { was, now in
            keepKeyboard(from: stacks(narrow: narrow, compact: compact, suggesting: was), to: stacks(narrow: narrow, compact: compact, suggesting: now))
        }
        .overlay {
            Capsule().strokeBorder(Color.sh.textTertiary, lineWidth: 1).opacity(dropTargeted ? 1 : 0)
                .allowsHitTesting(false)
        }
    }

    private func stacks(narrow: Bool, compact: Bool, suggesting: Bool) -> Bool { narrow || (compact && (dictates || suggesting)) }

    /// The pill going from one row to two, or back, builds the field again (`SHCapsuleComposer`), and the old field ends its editing
    /// as it goes: the new one takes the keyboard (`focusChanged`). The side pane opening beside the thread does this with dictation on,
    /// and a suggested prompt coming or going does it on a phone. The accessibility sizes keep one field for both, so nothing ends.
    private func keepKeyboard(from stacked: Bool, to next: Bool) {
        guard focused, stacked != next, !typeSize.isAccessibilitySize else { return }
        restacking = true
        Task {
            try? await Task.sleep(for: MobileNavigator.focusReleaseDelay)
            restacking = false
        }
    }

    private func focusChanged(_ now: Bool) {
        if now {
            navigator.composerFocused(ref, field: fieldID)
        } else if restacking, detailActive, !covered {
            restacking = false
            focused = true
        } else {
            navigator.composerBlurred(field: fieldID)
        }
    }

    // MARK: Parts

    private func field(store: NativeThreadStore, state: ComposerState, live: Bool, placeholder: String, command: Bool = false,
                       style: SHTextStyle = .body, dictation: DictationDisplay? = nil,
                       suggestion: String? = nil, suggestionFills: Bool = false) -> some View {
        @Bindable var bindable = store
        let paste: (([NSItemProvider]) -> Void)? = live && acceptsImages(store) ? { providers in state.attach(providers: providers) } : nil
        let composer = dictationComposer(store: store, state: state)
        // A thread behind the one shown, or under the side pane: its field takes no key and no Focus Composer.
        let unseen = !detailActive || covered
        return ComposerTextView(text: $bindable.draft, placeholder: placeholder, focused: $focused, style: command ? .code : style,
                                label: "Message to agent", pasteImages: paste, dictation: dictation, caret: dictationCaret,
                                presses: dictates ? { key, down in MobileDictation.shared.press(key, down: down, in: composer) } : nil,
                                // Not only while the refocus waits: the pill going from one row to two (`stacked`) builds the field again after
                                // it was taken, and unfolding builds one before `adopt` asks for it.
                                restoresCaret: focused || navigator.focusedComposer == ref || navigator.refocusComposer == ref,
                                composerKey: { key, modifiers, composing in
                                    unseen || takes(key, modifiers: modifiers, composing: composing, store: store, state: state, live: live)
                                },
                                suggestion: suggestion, suggestionFills: suggestionFills,
                                useSuggestion: { if let suggestion, !unseen { store.draft = suggestion } })
            // ⌘/ (Focus Composer). A question in the field's place keeps the keyboard: no field, so nothing to focus.
            .onChange(of: presentation.focusRequest) { _, _ in if !unseen { focused = true } }
    }

    /// A hardware keyboard's ↩, Tab or Esc in the field. ↩ sends as the Send button does, under its own enabled test, and never
    /// stops pi; while the slash list or the @ picker is open, ↩ and Tab pick its first match and Esc closes it.
    private func takes(_ key: SHComposerKey.Key, modifiers: EventModifiers, composing: Bool,
                       store: NativeThreadStore, state: ComposerState, live: Bool) -> Bool {
        let listOpen = state.matches != nil || mentions.isOpen
        switch SHComposerKey.action(key, modifiers: modifiers, composing: composing, listOpen: listOpen) {
        case nil: return false
        case .pickFirst:
            if let matches = state.matches {
                if let command = matches.commands.first { pick(command, from: matches, store: store) }
            } else if let row = mentions.content.rows.first {
                chooseMention(row, store: store)
            }
            return true
        case .closeList:
            if state.matches != nil { state.closeCommands(for: store.draft) }
            if mentions.isOpen {
                mentions.dismissed = store.draft
                mentions.close()
            }
            return true
        case .send:
            // While dictation listens there is no Send: ✓ keeps the words first.
            guard MobileDictation.shared.driver.live(for: dictationKey) == nil, canSend(store: store, state: state, live: live) else { return true }
            if let conversation { sendToProject(conversation, store: store, state: state) }
            else { submit(NativeSendChoice.wait.delivery, store: store, state: state) }
            return true
        }
    }

    /// A slash command or skill chosen from the list, by a tap or the keyboard.
    private func pick(_ command: NativeCommand, from matches: NativeSlashMatches, store: NativeThreadStore) {
        // A skill takes the place of its "$de"; skills already in the draft stay.
        if command.source == "skill" {
            store.draft = ComposerSkillToken.draft(picking: command.name, for: matches.token)
        } else {
            store.draft = matches.completion(command)
        }
    }

    /// Whether the Send button takes a tap: a conversation's owner orders its messages (a typed "stop" still goes while one is on
    /// its way), a thread's store says when it takes a send.
    private func canSend(store: NativeThreadStore, state: ComposerState, live: Bool) -> Bool {
        guard live, store.hasDraft || !state.attachments.isEmpty, state.pendingImports == 0 else { return false }
        guard let conversation else { return store.acceptsSend && !store.busy }
        return projectSends == 0 || (state.attachments.isEmpty && conversation.bypassesSending(ComposerSkillToken.message(store.draft)))
    }

    // MARK: Dictation

    /// Dictation's experiment is on here (never a design's chat).
    private var dictates: Bool { MobileDictation.shared.driver.enabled && !designChat }

    private var dictationKey: String { MobileDictation.key(ref, window: window.id) }

    /// This composer as dictation's: its draft, its caret, the keyboard, Send, and its host's vocabulary.
    private func dictationComposer(store: NativeThreadStore, state: ComposerState) -> DictationComposer {
        let caret = dictationCaret, focus = $focused
        let send = {
            if let conversation { sendToProject(conversation, store: store, state: state); return }
            guard store.acceptsSend, !store.busy else { return }
            submit(NativeSendChoice.wait.delivery, store: store, state: state)
        }
        // The caret kept is a place in the words the field had: once dictation changes them (× puts the draft back), a field built anew
        // starts at their end.
        return DictationComposer(id: dictationKey, read: { store.draft },
                                 write: { if store.draft != $0 { caret.range = nil }; store.draft = $0 }, selection: { caret.range },
                                 focus: { focus.wrappedValue = true }, send: { send() }, host: ref.host.uuidString)
    }

    /// The context ring (no ring from a host that reports no context). Its own equatable view:
    /// a keystroke or a streamed chunk never redraws it.
    private func contextMeter(store: NativeThreadStore, state: ComposerState) -> some View {
        ContextMeterButton(store: store, expanded: presentation.showingContext) { presentation.showingContext = true }
            .equatable()
    }

    /// A Project conversation's images go with the message to its owner, which says whether it carries them.
    private func acceptsImages(_ store: NativeThreadStore) -> Bool {
        conversation.map(\.carriesImages) ?? store.supportedActions.contains("sendImages")
    }

    /// Send: queues the message while pi works, sends at once while it is idle. Held while pi
    /// works, it offers both ways to send (Steer now stops pi, where the host can). On a
    /// hardware keyboard ↩ does what Send does (`takes`) and ⌘↩ steers now, as on the Mac. While pi works with nothing to send (no
    /// words, no attachments) the same corner is Stop.
    @ViewBuilder private func sendButton(store: NativeThreadStore, state: ComposerState, live: Bool) -> some View {
        let stop = conversation?.stop
        let running = stop?.running ?? (store.running || store.stopsStart)
        if NativeSendChoice.stopsInPlaceOfSend(running: running, hasInput: store.hasDraft || !state.attachments.isEmpty || state.pendingImports > 0) {
            // A conversation with its own Stop sends it to its owner; any other thread's store aborts its agent.
            SHComposerActionButton(.stop, enabled: live && (stop != nil || store.supports("abort"))) {
                if let stop { Task { await stop.perform() } } else { Task { await store.abort() } }
            }
            .accessibilityLabel(stop == nil ? "Stop agent" : "Stop")
        } else if let conversation {
            // The Project's owner orders and holds its messages: one Send, no steer. A typed "stop" still goes while one is on its way.
            SHComposerActionButton(.send, enabled: canSend(store: store, state: state, live: live)) {
                sendToProject(conversation, store: store, state: state)
            }
            .accessibilityLabel("Send")
        } else {
            let enabled = canSend(store: store, state: state, live: live)
            SHComposerActionButton(.send, enabled: enabled) { submit(NativeSendChoice.wait.delivery, store: store, state: state) }
                .background {
                    Button("Steer now · ⌘↩") { submit(NativeSendChoice.now.delivery, store: store, state: state) }
                        .keyboardShortcut(MobileShortcut.alternateSend.shortcut)
                        // Opacity hides a covered thread, not its shortcuts.
                        .disabled(!enabled || covered)
                        .hidden()
                        .accessibilityHidden(true)
                }
                .contextMenu {
                    if running, enabled {
                        ForEach(NativeSendChoice.allCases) { choice in
                            Button(choice.title, systemImage: Self.symbol(choice)) { submit(choice.delivery, store: store, state: state) }
                        }
                    }
                }
                .accessibilityLabel(running ? NativeSendChoice.wait.title : "Send")
                .accessibilityHint(running ? NativeSendChoice.wait.detail : "")
                .accessibilityActions {
                    if running, enabled {
                        ForEach(NativeSendChoice.allCases.filter { $0 != .wait }) { choice in
                            Button(choice.title) { submit(choice.delivery, store: store, state: state) }
                        }
                    }
                }
        }
    }

    private static func symbol(_ choice: NativeSendChoice) -> String {
        switch choice {
        case .wait: "text.line.first.and.arrowtriangle.forward"
        case .now: "arrow.turn.down.right"
        }
    }

    /// `/btw` is offered in an ordinary thread's composer: not a Project's, nor a design's chat, nor a side chat's own, nor on
    /// Antigravity, which has no side chats.
    private var offersBtw: Bool {
        project == nil && !designChat && hosts.agent(ref).map { $0.sideChatOf == nil && $0.engine != .antigravity } == true
    }

    /// pi's commands, and `/btw` where it is offered.
    private func commands(_ store: NativeThreadStore) -> [NativeCommand] { offersBtw ? store.commands + [SlashBtw.command] : store.commands }

    /// Send, unless the draft is `/btw <question>`: the question goes to a new side chat on the thread's host, never to this thread,
    /// and the side chat shows (`SideChats`). `/btw` alone waits for its question. A refusal (an older host among them) is shown and
    /// the draft comes back.
    private func submit(_ delivery: NativeThreadDelivery, store: NativeThreadStore, state: ComposerState) {
        guard offersBtw, let question = SlashBtw.parse(store.draft) else {
            Self.send(delivery, store: store, state: state)
            return
        }
        guard !question.isEmpty else { return }
        let draft = store.draft
        store.draft = ""
        state.saveDraft(store)
        focused = false
        let (thread, hosts, navigator) = (ref, self.hosts, self.navigator)
        Task { @MainActor in
            do { try await SideChats.start(thread, question: question, hosts: hosts, navigator: navigator) } catch {
                if store.draft.isEmpty { store.draft = draft }
                navigator.present(.search(.problem(title: "Couldn’t start a side chat", message: String(describing: error))))
            }
        }
    }

    @MainActor @discardableResult
    static func send(_ delivery: NativeThreadDelivery, store: NativeThreadStore, state: ComposerState) -> Task<Void, Never> {
        guard state.pendingImports == 0 else { return Task {} }
        let images = state.attachments.map(\.image)
        let submitted = state.attachments.map(\.id)
        return Task {
            // Let go of the images as soon as the store owns them, not after the host answers. New attachments stay.
            _ = await store.send(images: images, delivery: delivery) {
                // The synchronous callback follows appending this send's record. A host without image support captures only text.
                if store.submissions.last?.images.isEmpty == false { for id in submitted { state.remove(id) } }
                if state.attachments.isEmpty { state.clearAttachments() }
            }
            state.saveDraft(store)
        }
    }

    /// A Project conversation's send: the words, skill chips spelled as pi reads them (`/skill:name`), and the images on the card go to
    /// the Project's owner. Only once it accepted does the draft clear, with exactly the images sent; a refusal keeps them all.
    private func sendToProject(_ conversation: ProjectComposerTarget.Conversation, store: NativeThreadStore, state: ComposerState) {
        guard state.pendingImports == 0 else { return }
        let draft = store.draft
        let text = ComposerSkillToken.message(draft).trimmingCharacters(in: .whitespacesAndNewlines)
        let images = state.attachments.map(\.image)
        let submitted = state.attachments.map(\.id)
        guard !text.isEmpty || !images.isEmpty else { return }
        guard projectSends == 0 || (images.isEmpty && conversation.bypassesSending(text)) else { return }
        projectSends += 1
        Task { @MainActor in
            defer { projectSends -= 1 }
            guard await conversation.send(text, images) else { return }
            if store.draft == draft { store.draft = "" }
            for id in submitted { state.remove(id) }
            putKeyboardAway(store: store, state: state)
        }
    }

    /// After an accepted send (`NativeSendChoice.putsKeyboardAwayAfterSend`).
    private func putKeyboardAway(store: NativeThreadStore, state: ComposerState) {
        let typing = !store.draft.isEmpty || store.hasDraft || !state.attachments.isEmpty || state.pendingImports > 0
        if NativeSendChoice.putsKeyboardAwayAfterSend(hardwareKeyboard: HardwareKeyboard.shared.attached, hasNextInput: typing) {
            focused = false
        }
    }

    private func attachments(_ state: ComposerState) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: SH.Space.s) { attachmentChips(state) }
        }
        .scrollIndicators(.hidden)
    }

    private func attachmentChips(_ state: ComposerState) -> some View {
        ForEach(state.attachments) { attachment in
            SHAttachmentChip(attachment.image.name ?? "Image", thumbnail: attachment.thumbnail,
                             detail: ByteCountFormatter.string(fromByteCount: Int64(attachment.image.data.count), countStyle: .file)) { state.remove(attachment.id) }
        }
    }

    /// The design references waiting beside the draft, first among the attachments (DesignRefStates' chip).
    private func referenceChips(_ store: NativeThreadStore) -> some View {
        ForEach(store.attachedReferences) { attached in
            MobileReferenceChip(host: ref.host, reference: attached.reference, crumbs: DesignReferencePresentation.crumbs(label: attached.label),
                                version: DesignReferencePresentation.version(attached.reference.revision)) {
                store.detachReference(attached.id)
            }
        }
    }

    /// The page elements picked in the thread's Browser, waiting beside the draft (iPadPaneBrowser's chip).
    private func elementChips(_ store: NativeThreadStore) -> some View {
        ForEach(store.attachedElements) { attached in
            SHElementChip(attached.element.label, source: attached.element.sourceShort) { store.detachElement(attached.id) }
        }
    }

    // MARK: The @ picker

    /// The picker over the composer: the host's designs at once, a design's pages and boards and a
    /// board's elements once it is opened (read from the files this device synced). A tap drills
    /// into a design or board, or picks the piece; Back goes up a level. Touch has no highlight.
    private func mentionPicker(store: NativeThreadStore) -> some View {
        let content = mentions.content
        let designs = MobileDesigns.of(hosts)
        let host = ref.host
        return SHMentionPicker(sections: content.sections, crumbs: content.crumbs, empty: content.empty, highlighted: nil,
                               maxHeight: MobileDesignLayout.mentionPickerMaxHeight,
                               choose: { chooseMention($0, store: store) }, drill: { chooseMention($0, store: store) },
                               back: { if let draft = mentions.back() { store.draft = draft } },
                               appear: { id in if let item = mentions.content.items[id] { designs.wantMentionPicture(item, host: host) } })
    }

    /// Follows the draft: open while it ends in a "#" mention, on the host's threads to link, or an "@"
    /// mention where the host takes references to its designs (never in a design's own chat).
    private func updateMentions(store: NativeThreadStore) {
        let designs = MobileDesigns.of(hosts)
        let threads = threadLinks.map { Array($0.links.values) } ?? []
        // A Project conversation's send carries words and images only: no design references there.
        guard store.supports("designReferences"), !designChat, conversation == nil, let library = designs.library(ref.host) else {
            if !designChat, threadLinks != nil {
                mentions.update(draft: store.draft, catalog: nil, threads: threads, excluding: ref.agent.rawValue, designs: false)
            } else if mentions.isOpen {
                mentions.close()
            }
            return
        }
        let opening = mentions.opens(for: store.draft)
        if opening, library.listing == nil, ComposerMention.token(in: store.draft)?.trigger == "@" { Task { await library.refresh() } }
        let scope = mentions.scope
        let host = ref.host
        let version = designs.mentionPicturesVersion
        mentions.update(draft: store.draft, catalog: library.listing == nil ? nil : library.mentionCatalog(),
                        place: hosts.host(host)?.name ?? "the host", threads: threads,
                        excluding: ref.agent.rawValue) { item in
            designs.mentionPicture(item, host: host).map { SHReferenceImage(id: item.id + "@\(version)", image: Image(uiImage: $0)) }
        }
        guard mentions.isOpen, opening || mentions.scope != scope else { return }
        switch mentions.scope {
        case .designs: break
        case .design(let id, _): Task { await library.openMentions(id) }
        case .board(let reference, _, _): Task { await library.openMentions(reference.designID) }
        }
    }

    /// A row tapped: a design or board drills in (the draft spells the way), anything else is
    /// pinned by the host and joins the composer as a chip.
    private func chooseMention(_ row: SHMentionRow, store: NativeThreadStore) {
        switch mentions.choose(row) {
        case .drill(let draft)?:
            store.draft = draft
        case .pick(let reference, let draft)?:
            store.draft = draft
            attach([reference], to: store, state: project?.composer ?? ComposerStates.shared.state(for: ref))
        case .link(let draft)?:
            store.draft = draft
        case nil:
            break
        }
    }

    private func attach(_ references: [DesignReference], to store: NativeThreadStore, state: ComposerState) {
        let designs = MobileDesigns.of(hosts)
        let host = ref.host
        Task {
            for reference in references {
                do { try await designs.attachReference(reference, to: store, host: host) } catch {
                    state.attachmentError = "That design reference didn't attach: \(MobileDesignsError.words(error))"
                }
            }
        }
    }

    /// A paste that brought `shepherd-design-ref://` words: each becomes a chip (the words around
    /// it stay), where the thread's host takes references to its designs.
    private func pasteReferences(store: NativeThreadStore, state: ComposerState, from old: String, to new: String) {
        guard store.supports("designReferences"), conversation == nil, let pasted = ComposerReferencePaste.extract(new, previous: old) else { return }
        store.draft = pasted.draft
        attach(pasted.references, to: store, state: state)
    }

    private func banner(_ text: String, failed: Bool = false) -> some View {
        Text(text).font(.sh(.caption)).foregroundStyle(failed ? Color.sh.failed : Color.sh.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func command(_ command: NativeCommand) -> SHTouchCommand {
        SHTouchCommand(name: command.name, description: command.description, arguments: command.arguments,
                       tag: NativeSlashMatches.tag(command))
    }
}

/// A send that did not go through (UX-02): refused by the host, with Restore back into an empty
/// composer, or of unknown outcome, shown whole to check against the thread and never resent or
/// restored by the app. Discard (after a confirmation: the text goes) only lets go of this
/// device's copy; it asks the host nothing.
private struct SubmissionBanner: View {
    let typed: String
    let refused: Bool
    let images: Int
    /// False for an earlier launch's send: only its text was kept.
    let imagesKept: Bool
    let canRestore: Bool
    let canDiscard: Bool
    let restore: () -> Void
    let discard: () -> Void
    @State private var confirming = false
    /// A thread iPad keeps mounted behind the selected one presents nothing (`threadDetailActive`).
    @Environment(\.threadDetailActive) private var detailActive

    var body: some View {
        let extra = images == 0 ? "" : " · \(images) image\(images == 1 ? "" : "s")" + (imagesKept ? "" : " not kept")
        Group {
            if refused {
                SHBanner(.failed, title: "Not sent" + extra,
                         message: typed.isEmpty ? nil : typed + (canRestore ? "" : "\nClear the composer to restore it.")) {
                    discardButton
                    Button("Restore") { restore() }
                        .buttonStyle(.sh(.secondary))
                        .disabled(!canRestore)
                }
                .lineLimit(4)
            } else {
                SHBanner(.attention, title: "Delivery unknown" + extra,
                         message: (typed.isEmpty ? "" : typed + "\n")
                            + "It may have reached the agent. Check the thread before sending it again.") {
                    discardButton
                }
                .lineLimit(8)
            }
        }
        .confirmationDialog(refused ? "Discard this unsent message?" : "Discard this message's copy?",
                            isPresented: $confirming.whenActive(detailActive), titleVisibility: .visible) {
            Button("Discard", role: .destructive) { discard() }
        } message: {
            Text(refused
                 ? "Its text and images are removed from this device. Nothing is sent."
                 : "This only removes the copy kept on this device. It doesn't cancel or recall the message if the agent already received it.")
        }
    }

    private var discardButton: some View {
        Button("Discard") { confirming = true }
            .buttonStyle(.sh(.ghost))
            .disabled(!canDiscard)
    }
}

/// An extension's text widget above the composer: its title in caps, then its text.
private struct ComposerWidget: View {
    let title: String?
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.xxs) {
            if let title { Text(title).shSectionLabel().foregroundStyle(Color.sh.textTertiary) }
            Text(text).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).lineLimit(4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// A covered composer gives the keyboard up, and any later ask for it (⌘/, the find bar closing): what is typed would go unseen.
private struct CoveredDropsFocus: ViewModifier {
    @Binding var focused: Bool
    @Environment(\.composerCovered) private var covered

    func body(content: Content) -> some View {
        content.onChange(of: covered && focused, initial: true) { _, hidden in
            if hidden { focused = false }
        }
    }
}

/// The composer takes the keyboard back when ⌘F's find bar closes, if it had it when the bar opened (`PadThreadFindBar`).
private struct FindReturnsFocus: ViewModifier {
    let find: ThreadFind
    @Binding var focused: Bool
    @State private var tookFocus = false

    func body(content: Content) -> some View {
        content.onChange(of: find.isOpen) { _, open in
            if open { tookFocus = focused } else if tookFocus { tookFocus = false; focused = true }
        }
    }
}
