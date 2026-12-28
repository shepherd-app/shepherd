import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdRemote
import ShepherdSpeech

/// New thread (MobileNewThread, DuoClosedNewThread, iPadNewThread boards): Cancel, the title and Send in the bar, then one raised
/// card holding the prompt and, under it, one row: Attach, "repo on host" and the model with its thinking level. Under the card,
/// "New worktree on shepherd · Where it runs… changes the repo, host and branch." opens Where it runs (MobileWorkspace). On iPhone
/// the repo, host and worktree choices are that sheet; on iPad the repo, host and model each open a popover from the row.
struct NewThreadScreen: View {
    let preferredHost: UUID?
    var orchestrator = false
    @Environment(MobileHosts.self) private var hosts
    @Environment(ThreadStores.self) private var threads
    @Environment(MobileNavigator.self) private var navigator
    @State private var model: NewThreadModel?

    var body: some View {
        Group {
            if let model {
                NewThreadForm(model: model, pad: navigator.layout == .pad)
            } else {
                Color.sh.bgWindow
            }
        }
        .background(Color.sh.bgWindow)
        .navigationTitle(orchestrator ? "New Orchestrator" : "New thread")
        .navigationBarTitleDisplayMode(navigator.layout == .phone ? .large : .inline)
        .toolbar {
            if navigator.layout == .phone {
                ToolbarItem(placement: .cancellationAction) {
                    Button { navigator.dismissPresented() } label: { Label("Cancel", systemImage: "xmark") }
                        .tint(Color.sh.textPrimary)
                }
            } else {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { navigator.dismissPresented() }
                        .tint(Color.sh.textPrimary)
                }
            }
            if let model {
                // The ink circle (the boards' `.gt-gl.pri`): a symbol with a title, so iPhone Duo's closed display stacks it in its column.
                ToolbarItem(placement: .confirmationAction) {
                    Button { model.start() } label: { Label("Send", systemImage: "arrow.up") }
                        .buttonStyle(.glassProminent)
                        .tint(Color.sh.primary)
                        .disabled(navigator.layout == .pad ? model.blocker != nil || model.readiness != nil : !model.canSend)
                        .accessibilityLabel(model.starting ? "Starting thread" : navigator.layout == .pad ? "Start thread" : "Send")
                        .accessibilityHint(model.blocker?.message ?? model.modelBlocker ?? "")
                }
                .visibilityPriority(.high)
            }
        }
        .onAppear {
            guard model == nil else { return }
            if let reclaimed = NewThreadModel.reclaimed {
                NewThreadModel.reclaimed = nil
                model = reclaimed
                return
            }
            let model = NewThreadModel(hosts: hosts, threads: threads, navigator: navigator, preferredHost: preferredHost,
                                       context: navigator.selectedThread, orchestrator: orchestrator)
            self.model = model
            model.begin()
        }
    }
}

private struct NewThreadForm: View {
    @Bindable var model: NewThreadModel
    let pad: Bool
    @FocusState private var promptFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The row's width, which says whether its chips fit on one line.
    @State private var rowWidth: CGFloat = .infinity
    /// The one-line row's width with the thinking level and nothing cut, measured unseen.
    @State private var leveledRowWidth: CGFloat = 0
    /// The start has taken past `MobileLayout.startingIndicatorDelay`: only then does the form say "Starting…".
    @State private var startingShown = false
    /// Popovers widen with the text size, so a host's name still fits at accessibility sizes.
    @ScaledMetric(relativeTo: .body) private var popoverWidth = MobileLayout.newThreadPopoverWidth
    /// The model picker's search, harness and lists while it is open.
    @State private var harnessPicker = MobileHarnessPicker()
    @State private var dictationCaret = DictationCaret()
    /// The prompt's selection, so dictation's words go in at the cursor.
    @State private var promptSelection: TextSelection?
    @Environment(\.mobileWindow) private var window
    private var dictationKey: String { MobileDictation.newThreadKey(window: window.id) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SH.Space.l) {
                card
                readinessCard
                footnote
                status
            }
            // The thread opens as the host takes it, which is at once: only a slow start says so.
            .task(id: model.starting) {
                startingShown = false
                guard model.starting else { return }
                try? await Task.sleep(for: MobileLayout.startingIndicatorDelay)
                if !Task.isCancelled { startingShown = true }
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.top, SH.Space.m)
            .padding(.bottom, SH.Space.xl)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.sh.bgWindow)
        .onAppear { promptFocused = model.readiness?.card == nil }
        // A picker needs the room the keyboard takes, most of all an iPad popover.
        .onChange(of: model.panel) { _, panel in if panel != nil { promptFocused = false } }
        // Send waits for the card's own buttons, which the keyboard would cover on iPhone.
        .onChange(of: model.readiness?.card, initial: true) { _, card in if card != nil { promptFocused = false } }
        .sheet(isPresented: panel(.workspace)) {
            NewThreadWhereItRuns(model: model)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Color.sh.bgWindow)
        }
        .sheet(isPresented: pad ? .constant(false) : panel(.model)) {
            NewThreadModelSheet(model: model, picker: harnessPicker)
                .presentationDragIndicator(.visible)
                .presentationBackground(Color.sh.bgRaised)
        }
        .shAnimation(.disclosure, value: model.attachments.count)
        .shAnimation(.content, value: model.errorText)
        .onDisappear { MobileDictation.shared.driver.forget(dictationKey) }
    }

    private var promptField: some View {
        TextField(model.orchestrator ? "What should the Orchestrator get done?" : "What should the agent do?", text: $model.prompt, selection: $promptSelection, axis: .vertical)
            .font(.shSans(MobileLayout.newThreadPromptSize))
            .lineSpacing(SH.Space.xs)
            .foregroundStyle(Color.sh.textPrimary)
            .focused($promptFocused)
            .accessibilityLabel("Prompt")
            .frame(maxWidth: .infinity, alignment: .leading)
            .onChange(of: promptSelection) { _, selection in dictationCaret.range = Self.range(selection, in: model.prompt) }
    }

    /// A text field's selection as UTF-16 offsets of `text`; nil when there is none or it no longer fits the text.
    static func range(_ selection: TextSelection?, in text: String) -> NSRange? {
        guard let selection, case .selection(let range) = selection.indices,
              range.lowerBound >= text.startIndex, range.upperBound <= text.endIndex else { return nil }
        return NSRange(range, in: text)
    }

    /// The raised card (the boards' `.gt-field`): images waiting to go, the prompt (a tap anywhere above the row types), the row.
    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: SH.Radius.xxl)
        return VStack(alignment: .leading, spacing: 0) {
            if !model.attachments.isEmpty { NewThreadAttachmentStrip(model: model) }
            promptField
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(Rectangle())
                .onTapGesture { promptFocused = true }
            if let live = dictationLive {
                // Listening (DictationAPhone's line): the dot, the waveform and the time, then × and ✓.
                HStack(spacing: SH.Space.l) {
                    DictationListeningRow(live: live)
                    HStack(spacing: SH.Space.s) {
                        Button { MobileDictation.shared.driver.cancel() } label: { Image(systemName: "xmark").font(.sh(.ui, weight: .semibold)) }
                            .buttonStyle(.shIcon(bordered: true, size: SHComposerMetrics.actionSize, round: true, exact: true))
                            .accessibilityLabel("Cancel dictation")
                        SHDictationButton(listening: true) { MobileDictation.shared.driver.stop() }
                    }
                }
                .padding(.top, SH.Space.l)
            } else {
                row.padding(.top, SH.Space.l)
            }
        }
        .padding(EdgeInsets(top: SH.Space.xl, leading: SH.Space.xl, bottom: SH.Space.m, trailing: SH.Space.xl))
        .frame(maxWidth: .infinity, minHeight: MobileLayout.newThreadCardHeight, alignment: .topLeading)
        .shBorder(Color.sh.lineSubtle, radius: SH.Radius.xxl)
        .shLift(shape)
    }

    /// Attach, the repo on its host, and the model: one line that never wraps, the host's name giving way first. They stack, each whole,
    /// where one line cannot hold them: from xxxLarge, and in a window as narrow as Slide Over's (three chips beside each other were
    /// cut to their first letters).
    private var row: some View {
        let stacked = typeSize >= .xxxLarge || rowWidth < MobileLayout.newThreadRowStackWidth
        return rowParts(stacked: stacked)
            // The width on offer, not the stack's own: a sheet that opens narrow would otherwise stay stacked once it has grown.
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
            .background(alignment: .leading) { if !stacked { leveledRow } }
            .padding(.horizontal, -SH.Space.m)
            .frame(minHeight: SH.Height.touch)
            .disabled(model.starting)
            .buttonStyle(.plain)
    }

    @ViewBuilder private func rowParts(stacked: Bool) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: SH.Space.xs))
        layout {
            NewThreadAttachButton(model: model)
            workplace(stacked: stacked)
            if !stacked { Spacer(minLength: 0) }
            // On one line the thinking word gives way before the host's name; the picker still shows it.
            modelChip(level: model.offersThinking && (stacked || leveledRowWidth <= rowWidth))
            // On phone/Duo the keyboard already carries dictation; keeping it off the narrow row gives repo + model room (DuoRedesignClosedNewThread).
            if pad, MobileDictation.shared.driver.enabled {
                SHDictationButton(listening: false) { MobileDictation.shared.driver.toggle(dictationComposer) }
            }
        }
    }

    /// `rowParts` on one line as it would be with everything whole, for its width alone. A measure rather than
    /// `ViewThatFits`, which would swap the chip out from under its own popover as the level changes.
    private var leveledRow: some View {
        HStack(spacing: SH.Space.xs) {
            Color.clear.frame(width: SH.Height.touch, height: 0)
            HStack(spacing: SH.Space.xs) {
                repoLabel(model.repoName ?? "Choose repo")
                hostLabel(model.host?.name ?? "Choose host")
            }
            .font(.sh(.caption, weight: .regular))
            .padding(.horizontal, pad ? SH.Space.m : SH.Space.xs)
            Color.clear.frame(width: 0, height: 0)
            modelChipLabel(level: model.offersThinking)
            if pad, MobileDictation.shared.driver.enabled { SHDictationButton(listening: false) {} }
        }
        .fixedSize()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { leveledRowWidth = $0 }
        .hidden()
        .disabled(true)
        .accessibilityHidden(true)
    }

    private func repoLabel(_ repo: String) -> some View {
        HStack(spacing: SH.Space.xs) {
            Image(systemName: SHGlyph.repository.symbolName).font(.sh(.caption, weight: .regular)).accessibilityHidden(true)
            Text(repo).fontWeight(.medium).foregroundStyle(Color.sh.textPrimary).lineLimit(1).truncationMode(.middle)
        }
    }

    private func hostLabel(_ host: String) -> some View {
        HStack(spacing: SH.Space.xs) {
            Text("on \(host)").lineLimit(1).truncationMode(.tail)
            SHChipChevron()
        }
    }

    // MARK: Dictation

    private var dictationLive: DictationLive? {
        MobileDictation.shared.driver.enabled ? MobileDictation.shared.driver.live(for: dictationKey) : nil
    }

    private var dictationComposer: DictationComposer {
        let model = model, caret = dictationCaret
        return DictationComposer(id: dictationKey, read: { model.prompt }, write: { model.prompt = $0 }, selection: { caret.range },
                                 send: { if model.canSend { model.start() } }, host: model.host?.id.uuidString)
    }

    /// "shepherd on Studio ⌄". On iPhone one button opens Where it runs; on iPad the repo and the host each open a popover.
    @ViewBuilder private func workplace(stacked: Bool) -> some View {
        let repo = model.repoName ?? "Choose repo"
        let host = model.host?.name ?? "Choose host"
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: SH.Space.xs))
        layout {
            Button { open(pad ? .repo : .workspace) } label: {
                repoLabel(repo)
                    .frame(minHeight: SH.Height.touch)
                    .contentShape(Rectangle())
            }
            // The host's name gives way first, as the row's note says: the repo is what the thread is about.
            // ⌥⌘P and ⇧⌘M on a hardware keyboard, as the Mac's Choose Space… and Choose Model….
            .keyboardShortcut(MobileShortcut.chooseSpace.shortcut)
            .layoutPriority(1)
            .accessibilityLabel("Repo, \(repo)")
            .popover(isPresented: pad ? panel(.repo) : .constant(false), arrowEdge: .top) { repoPopover }
            Button { open(pad ? .host : .workspace) } label: {
                hostLabel(host)
                    .frame(minHeight: SH.Height.touch)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Host, \(host)")
            .popover(isPresented: pad ? panel(.host) : .constant(false), arrowEdge: .top) { hostPopover }
        }
        .font(.sh(.caption, weight: .regular))
        .foregroundStyle(Color.sh.textSecondary)
        .padding(.horizontal, pad ? SH.Space.m : SH.Space.xs)
    }

    /// "claude-opus ⌄", with the thinking level after it on iPad where the row has room: opens the sheet (popover on iPad)
    /// that chooses both.
    private func modelChip(level: Bool) -> some View {
        Button { open(.model) } label: {
            modelChipLabel(level: level)
        }
        .keyboardShortcut(MobileShortcut.chooseModel.shortcut)
        .accessibilityLabel(model.offersThinking ? "Model and thinking" : "Model")
        .accessibilityValue([model.selectedHarness.map { HarnessModelPicker.name(of: $0) }, modelTitle].compactMap { $0 }.joined(separator: ", "))
        .popover(isPresented: pad ? panel(.model) : .constant(false), arrowEdge: .top) {
            // The picker with its harness rail (PickerIPad), at its own width.
            NewThreadModelPopover(model: model, picker: harnessPicker)
                .presentationCompactAdaptation(.popover)
                .presentationBackground(Color.sh.bgRaised)
                .accessibilityLabel("Model")
        }
    }

    private var modelTitle: String {
        if let readiness = model.readiness, !readiness.keepsChoice { return NewThreadReadiness.Action.chooseModel.title }
        return ModelNames.shared.name(of: model.defaults.model).map { NativeModelChoices.chipTitle(model.defaults.model, name: $0) }
            ?? NativeModelChoices.composerName(NewThreadRules.shortModel(AgentEngine.parse(model.defaults.model).model))
    }

    /// The harness's mark before the model on iPad; on phone/Duo closed, text + thinking alone so repo and model fit on one line
    /// without truncating (DuoRedesignClosedNewThread).
    private func modelChipLabel(level: Bool) -> some View {
        SHTouchModelChipLabel(model: modelTitle, harness: pad ? model.selectedHarness?.rawValue : nil, thinking: level ? model.thinking.title : nil,
                              warning: model.readiness?.keepsChoice == true, padding: pad ? SH.Space.m : SH.Space.xs, minHeight: SH.Height.touch)
    }

    private func open(_ panel: NewThreadModel.Panel) {
        model.workspaceAnchor = nil
        model.panel = panel
    }

    private var repoPopover: some View {
        popover("Repo") {
            NavigationStack {
                ScrollView { NewThreadRepoList(model: model, carded: false) }
                    .background(Color.sh.bgRaised)
                    .navigationTitle("Repo")
                    .navigationBarTitleDisplayMode(.inline)
                    .navigationDestination(item: $model.folders) { NewThreadFolderScreen(model: model, browser: $0) }
            }
            .frame(idealHeight: MobileLayout.newThreadPopoverHeight)
        }
    }

    private var hostPopover: some View {
        popover("Run on") {
            VStack(alignment: .leading, spacing: 0) {
                Text("Run on")
                    .font(.sh(.ui))
                    .foregroundStyle(Color.sh.textPrimary)
                    .padding(.horizontal, SH.Space.xl)
                    .frame(minHeight: MobileLayout.rowHeight)
                    .accessibilityAddTraits(.isHeader)
                SHHairline()
                // Every host where there's room (iPadNewThread); with less, they scroll under the header.
                ScrollView { NewThreadHostList(model: model, carded: false) }
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    private func popover<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(width: min(popoverWidth, MobileLayout.newThreadPopoverMaxWidth))
            // Its ideal height sizes the popover. With less room under its anchor the popover is
            // shorter and the content keeps its top: the header stays, the rest scrolls.
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Color.sh.bgRaised)
            .presentationCompactAdaptation(.popover)
            .presentationBackground(Color.sh.bgRaised)
            .accessibilityLabel(title)
    }

    /// "New worktree from nightly ⌄" (DuoRedesignClosedNewThread's `.nt-under`): compact single-line picker that stays clear of the keyboard.
    private var footnote: some View {
        let text = NewThreadRules.worktreePickerLabel(repo: model.space?.name, worktree: model.usesWorktree, base: model.base.base, noSpace: model.noSpace)
        return Button {
            model.workspaceAnchor = .worktree
            model.panel = pad ? .worktree : .workspace
        } label: {
            HStack(spacing: SH.Space.xs) {
                Text(text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                SHChipChevron()
            }
            .font(.sh(.caption, weight: .regular))
            .foregroundStyle(Color.sh.textSecondary)
            .frame(minHeight: SH.Height.touch, alignment: .center)
            .padding(.horizontal, SH.Space.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(text)
        .accessibilityHint("Changes where the thread works")
        .popover(isPresented: pad ? panel(.worktree) : .constant(false), arrowEdge: .top) {
            popover("New worktree") {
                // A stack, so the Base row pushes the branch list.
                NavigationStack(path: $model.workspacePath) {
                    ScrollView {
                        NewThreadWorktreeCard(model: model)
                            .padding(MobileLayout.gutter)
                    }
                    .background(Color.sh.bgWindow)
                    .toolbar(.hidden, for: .navigationBar)
                    .newThreadPages(model)
                }
                .frame(idealHeight: MobileLayout.newThreadPopoverHeight)
            }
        }
    }

    /// Why nothing can start with the chosen model, and what fixes it: right under the prompt (HarnessReadyPhone).
    @ViewBuilder private var readinessCard: some View {
        if let card = model.readiness?.card {
            SHStartProblemCard(title: card.title, message: card.message,
                               actions: card.actions.map { action in .init(action.title) { model.act(on: action) } })
        }
    }

    /// Why dictation didn't listen or stopped, then what stops Start, or the host's error. Waiting on the host reads as progress.
    @ViewBuilder
    private var status: some View {
        if MobileDictation.shared.driver.enabled, let problem = MobileDictation.shared.driver.problems[dictationKey] {
            SHBanner(.failed, title: problem)
        }
        if let error = model.errorText {
            SHBanner(.failed, title: "Couldn't start the thread", message: error) {
                switch model.blocker {
                case .defaultsFailed:
                    Button("Try again") { model.loadDefaults() }.buttonStyle(.sh(.secondary, size: .s))
                case .baseUnresolved:
                    Button("Resolve") { model.resolveBase(fetch: nil) }.buttonStyle(.sh(.secondary, size: .s))
                default:
                    EmptyView()
                }
            }
        } else if let blocker = model.blocker, blocker != .starting || (!pad && startingShown) {
            HStack(spacing: SH.Space.s) {
                Text(blocker.message)
                    .shText(.caption)
                    .shShimmer(active: blocker.isPending)
                    .foregroundStyle(Color.sh.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                if case .defaultsFailed = blocker {
                    Button("Try again") { model.loadDefaults() }.buttonStyle(.shLink)
                } else if case .baseUnresolved = blocker {
                    Button("Resolve") { model.resolveBase(fetch: nil) }.buttonStyle(.shLink)
                }
            }
        }
    }

    private func panel(_ panel: NewThreadModel.Panel) -> Binding<Bool> {
        Binding(get: { model.panel == panel }, set: { shown in
            if shown { model.panel = panel } else if model.panel == panel { model.panel = nil }
        })
    }
}
