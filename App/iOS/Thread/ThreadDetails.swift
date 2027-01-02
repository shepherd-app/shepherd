import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar
import ShepherdViews

// The thread details card on iPhone, iPad and iPhone Duo (TDPhoneB, TDPhoneBOpen, TDPad, TDDuo boards): the Mac's card
// (ThreadDetailsCard) at touch sizes, drawn from the same ShepherdUI parts. Where it runs, the branch with its pull request,
// Changes and how far behind its base, then the thread's subagents, which no longer sit above the composer. A pill under the
// bar folds it to the branch and what the subagents are doing, and opens the card over the thread; an iPad thread wide enough
// docks the whole card at its right, as the Mac does. iPhone Duo's inner display shows neither: the bar's side pane button
// floats the card (`ThreadDetailsPlacement`).

extension EnvironmentValues {
    /// The thread details card lists this thread's subagents, so the composer docks no tray.
    @Entry var subagentsInDetailsCard = false
}

/// What the card needs of the thread, resolved once by the screen.
struct ThreadDetailsSource: Equatable {
    let ref: AgentRef
    let store: NativeThreadStore
    let host: MobileHost?
    let branch: AgentBranchLabel?

    /// The store by identity, what it holds the card reads itself, so a parent's redraw that leaves these alone skips it. The host
    /// is the ref's: its object is made afresh as its state comes in, and the card reads it only when a row is tapped.
    static func == (a: Self, b: Self) -> Bool {
        a.ref == b.ref && a.store === b.store && a.branch == b.branch
    }

    /// Shows while the thread works on a branch or has subagents.
    @MainActor var shows: Bool { branch != nil || store.hasTray }
}

/// The pill under the bar (TDPhoneB, TDDuo): the branch, its +/− and the subagents' words; a tap opens the card over the thread.
struct ThreadDetailsPill: View, Equatable {
    let source: ThreadDetailsSource
    @State private var open = false

    nonisolated static func == (a: Self, b: Self) -> Bool { a.source == b.source }

    var body: some View {
        let _ = SHRenderProbe.tick("details.pill")
        let status = BranchStatusStore.of(source.ref).status
        Button { open = true } label: {
            SHDetailsCompact(branch: source.branch?.branch,
                             git: status.map { SHDetailsCompact.Git(additions: $0.additions, deletions: $0.deletions, behind: $0.behind, base: $0.base) },
                             subagents: source.store.traySummary)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows where the thread runs, its branch and its subagents")
        .popover(isPresented: $open, arrowEdge: .top) {
            ThreadDetailsCard(source: source) { open = false }
                .padding(SH.Space.s)
                .frame(width: SHDetailsCardMetrics.width)
                // A phone keeps it a popover over the thread (TDPhoneBOpen) rather than a sheet.
                .presentationCompactAdaptation(.popover)
        }
        .padding(.top, MobileLayout.detailsPillTop)
        .padding(.bottom, SH.Space.s)
        .padding(.horizontal, MobileLayout.gutter)
        .frame(maxWidth: .infinity)
        // A band of the window's color, as the bar above it: the transcript scrolls under it, never through the pill.
        .background(Color.sh.bgWindow)
    }
}

/// The card docked at a wide iPad thread's right (TDPad).
struct ThreadDetailsDock: View {
    let source: ThreadDetailsSource

    var body: some View {
        ThreadDetailsCard(source: source)
            .padding(SH.Space.s)
            .frame(width: SHDetailsCardMetrics.width)
            .shCard(lift: true)
            .padding(.top, SH.Space.m)
            .padding(.trailing, SH.Space.xl)
            .frame(maxHeight: .infinity, alignment: .top)
    }
}

/// The card floating over an open iPhone Duo's conversation, at its trailing edge under the title. A tap outside it, or
/// VoiceOver's escape, closes it. The thread under it stays as it was: nothing resizes.
struct ThreadDetailsInspector: View {
    let source: ThreadDetailsSource
    let close: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
                .accessibilityHidden(true)
            // Scrolls only where the keyboard or a long list leaves the card too little height.
            ViewThatFits(in: .vertical) {
                card
                ScrollView { card }.scrollBounceBehavior(.basedOnSize)
            }
            .padding(.top, SHPadPaneMetrics.duoHeadHeight)
            .padding(.bottom, SH.Space.m)
            .padding(.trailing, SH.Space.m)
        }
    }

    private var card: some View {
        ThreadDetailsCard(source: source, leaving: close)
            .padding(SH.Space.s)
            .frame(width: SHDetailsCardMetrics.width)
            .shCard(lift: true)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Thread details")
            .accessibilityAction(.escape, close)
    }
}

/// The card's groups. `leaving` closes what floats it before a row takes the person elsewhere.
struct ThreadDetailsCard: View {
    let source: ThreadDetailsSource
    var leaving: () -> Void = {}
    @Environment(MobileNavigator.self) private var navigator
    @State private var subagentsCollapsed = false
    @State private var choosingUpdate = false

    var body: some View {
        let branchStore = BranchStatusStore.of(source.ref)
        VStack(alignment: .leading, spacing: 0) {
            // Where it runs: the Mac, and a worktree Shepherd made or your own checkout.
            SHDetailsRow(symbol: "desktopcomputer", label: source.host?.name ?? "Mac") {
                if let kind = source.branch?.kind { Text(kind == .worktree ? "Worktree" : "Your checkout") }
            }
            if let branch = source.branch {
                SHDetailsSeparator()
                branchGroup(branch, store: branchStore)
            }
            if source.store.hasTray {
                SHDetailsSeparator()
                subagents
            }
        }
        .task { await branchStore.load(source.host) }
    }

    @ViewBuilder private func branchGroup(_ branch: AgentBranchLabel, store: BranchStatusStore) -> some View {
        // The branch opens the branch sheet (GitPhoneA): copy its name, see the space's other branches.
        Button { go { navigator.present(.review(.branch(source.ref))) } } label: {
            SHDetailsRow(symbol: SHGlyph.gitBranch.symbolName, label: branch.branch, mono: true, chevron: .right)
        }
        .buttonStyle(.shRow(radius: SH.Radius.m))
        if let sync = store.status?.sync, sync.branch == branch.branch {
            SHDetailsRow(symbol: SHGlyph.resync.symbolName, label: "Sync") { Text(BranchSyncPresentation(sync).label) }
        }
        if let pull = store.status?.pull {
            Button { go { navigator.open(.forge(.pullRequest(host: source.ref.host, ref: pull.ref))) } } label: {
                SHDetailsRow(symbol: ForgeGlyph.pullRequest, label: "Pull request #\(pull.ref.number)", chevron: .right) {
                    let word = pullRequestWord(pull)
                    let open = pull.state != .merged && pull.state != .closed
                    let running = open && pull.checks == .running
                    // Passing and running checks are quiet words (running ones shimmer); a failure or an end says itself in its color.
                    Text(word.text).shShimmer(active: running)
                        .foregroundStyle(running || (open && pull.checks == .passed) ? Color.sh.textTertiary : word.color)
                }
            }
            .buttonStyle(.shRow(radius: SH.Radius.m))
        }
        let status = store.status
        let changed = status.map { BranchChangesRow(additions: $0.additions, deletions: $0.deletions, changedFiles: branch.changedFiles) }
        if changed == BranchChangesRow.none {
            SHDetailsRow(symbol: "plus.forwardslash.minus", label: "Changes") { Text("None") }
        } else {
            Button { go { navigator.open(.paneScreen(.changes, thread: source.ref)) } } label: {
                SHDetailsRow(symbol: "plus.forwardslash.minus", label: "Changes", chevron: .right) {
                    if case .files(let files) = changed { Text(files) }
                    else if let status { SHDiffStat(added: status.additions, removed: status.deletions, font: .sh(.caption)) }
                }
            }
            .buttonStyle(.shRow(radius: SH.Radius.m))
        }
        if let conflict = status?.conflict {
            SHDetailsRow(symbol: "exclamationmark.triangle",
                         label: conflict.files.count == 1 ? "Stopped on a conflict" : "Stopped on \(conflict.files.count) conflicts") {
                Button("Abort") { Task { await store.abort(source.host) } }
                    .font(.sh(.caption, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                    .disabled(store.busy)
                    .accessibilityHint("Puts the branch back as it was before Update")
            }
        } else if let status, let base = status.base, status.behind > 0 {
            SHDetailsRow(symbol: SHGlyph.resync.symbolName, label: "\(base) has \(status.behind) new commit\(status.behind == 1 ? "" : "s")") {
                if store.busy {
                    Text("Updating…").shShimmer(active: true)
                } else {
                    Button("Update") { choosingUpdate = true }
                        .font(.sh(.caption, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                        .confirmationDialog("Update from \(base)", isPresented: $choosingUpdate, titleVisibility: .visible) {
                            Button("Rebase") { Task { await store.update(source.host, rebase: true) } }
                            Button("Merge") { Task { await store.update(source.host, rebase: false) } }
                        } message: {
                            Text("Fetches \(base), then puts this branch on top of it. Uncommitted changes stop it.")
                        }
                }
            }
        }
        if let error = store.error {
            Text(error).font(.sh(.caption)).foregroundStyle(Color.sh.failed)
                .padding(.horizontal, SHDetailsCardMetrics.rowInset).padding(.vertical, SH.Space.xs)
        }
    }

    @ViewBuilder private var subagents: some View {
        if let tray = source.store.tray {
            let commands = SubagentCommands(store: source.store, enabled: source.store.takesSubagentCommands)
            SHDetailsSubagentsHeader(title: tray.title, summary: tray.detailsSummary, collapsed: subagentsCollapsed) {
                withSHAnimation(.disclosure) { subagentsCollapsed.toggle() }
            }
            if !subagentsCollapsed {
                let rows = ForEach(tray.rows) { row in
                    VStack(spacing: 0) {
                        if let run = source.store.subagents.first(where: { $0.id == row.id }) {
                            subagent(row, run: run, last: row.id == tray.rows.last?.id, commands: commands)
                        }
                    }
                }
                if tray.rows.count > MobileLayout.detailsSubagentsShown {
                    // A workflow of many runs scrolls inside the card, building the rows in view.
                    ScrollView { LazyVStack(spacing: 0) { rows } }
                        .frame(height: CGFloat(MobileLayout.detailsSubagentsShown) * SHDetailsCardMetrics.subagentRowHeight)
                } else {
                    VStack(spacing: 0) { rows }
                }
            }
        }
    }

    private func subagent(_ row: NativeTrayRow, run: NativeSubagent, last: Bool, commands: SubagentCommands) -> some View {
        let open = { go { navigator.open(.subagents(.run(source.ref, runID: run.runID))) } }
        return Button(action: open) {
            SHDetailsSubagentRow(row.detailsValue, last: last)
        }
        .buttonStyle(.shRow(radius: SH.Radius.m))
        .contextMenu {
            Button("Open", systemImage: "arrow.up.right", action: open)
            SubagentControlItems(run: run, commands: commands)
        }
        .accessibilityActions {
            if commands.enabled {
                ForEach(nativeRunControls(run), id: \.self) { control in
                    Button(control.title) { commands.control(run.runID, control) }
                }
            }
        }
    }

    /// Closes the popover, then goes.
    private func go(_ action: @escaping () -> Void) {
        leaving()
        action()
    }
}
