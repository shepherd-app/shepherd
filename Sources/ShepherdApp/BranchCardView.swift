import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdUI

/// The thread details card over a thread's top right (ThreadDetailsCard board), shown while the
/// thread works in a git checkout or has subagents. Where the transcript's column and the card both
/// fit beside each other it is the whole card; narrower (a small window), it folds to one row that
/// opens on hover or a click, so it never sits on the transcript's text. It reads only while its
/// thread is on screen, and never takes focus.
/// Wide enough, the card takes a column at the right and the transcript centers in the rest;
/// narrower, the card folds to one row over the corner.
struct BranchCardDock: ViewModifier {
    /// The side pane carries the card in its Changes tab (GXSidePane), so the thread keeps no card of its own beside it.
    @Environment(\.sidePaneOpen) private var paneOpen
    let store: BranchCardStore?
    let branch: String?
    /// The checkout's changed-file count, for a layout whose model carries it (a remote page's):
    /// the card reads again when it moves. A local layout leaves it 0 and the view model asks
    /// the store instead, so the count is no input of the layout.
    var changedFiles = 0
    let active: Bool
    /// The Mac the thread runs on, for a thread on another one: its card is read-only (GXRemote).
    var runsOn: String?
    /// The thread's subagents, which the card lists in place of the composer's tray.
    var subagents: ThreadDetailsSubagents? = nil
    /// Where the thread runs, the card's first group.
    var location: ThreadDetailsLocation? = nil
    @State private var wide = true
    /// The subagents group's fold, kept while the card folds and opens.
    @State private var subagentState = SubagentTrayState()

    func body(content: Content) -> some View {
        let shows = store?.card != nil || subagents?.store.hasTray == true
        let docked = wide && shows && !paneOpen
        content
            .environment(\.subagentsInDetailsCard, subagents != nil)
            .padding(.trailing, docked ? AppLayout.branchCardColumn : 0)
            .overlay(alignment: .topTrailing) {
                if !paneOpen, store != nil || subagents != nil {
                    BranchCardOverlay(store: store, active: active, wide: wide, runsOn: runsOn,
                                      subagents: subagents, subagentState: subagentState, location: location)
                }
            }
            .onGeometryChange(for: Bool.self) { $0.size.width >= AppLayout.branchCardWideThread } action: { wide = $0 }
            // On the thread, not the card: the card draws nothing until its first read lands.
            .task(id: store.flatMap { store in
                branch.map { ReadKey(branch: $0, changedFiles: changedFiles, active: active, request: store.refreshRequest) }
            }) {
                guard let store, active else { return }
                while !Task.isCancelled {
                    await store.refresh()
                    try? await Task.sleep(for: BranchCardStore.interval)
                }
            }
    }

    /// Read again when the branch moves, a turn ends, the view model asks (its checkout's count
    /// moved while the thread was on screen), or the thread shows.
    private struct ReadKey: Equatable {
        let branch: String
        let changedFiles: Int
        let active: Bool
        let request: Int
    }
}

extension EnvironmentValues {
    /// The thread's side pane (or its subagent inspector) is open beside it.
    @Entry var sidePaneOpen = false
}

struct BranchCardOverlay: View {
    let store: BranchCardStore?
    let active: Bool
    /// The thread docks the whole card (`BranchCardDock`); else it folds to one row.
    let wide: Bool
    /// A thread on another Mac: the card names that Mac and offers only what this Mac can do (`BranchCardView.runsOn`).
    var runsOn: String?
    /// The card as the side pane's Changes tab draws it (GXSidePane): the pane's width, flat, never folded.
    var inPane = false
    var subagents: ThreadDetailsSubagents?
    var subagentState: SubagentTrayState?
    var location: ThreadDetailsLocation?
    @State private var hovering = false
    @State private var pinnedOpen = false
    /// Switch branch and Change base open the Branch picker under the card's branch.
    @State private var picking: Picking?
    /// Where the branch row ends in the card, which the picker opens under.
    @State private var pickerTop: CGFloat = AppLayout.branchCardHeaderHeight

    enum Picking { case branch, base }

    /// `picking` opens the card with a picker already out (previews).
    init(store: BranchCardStore?, active: Bool, wide: Bool, runsOn: String? = nil, inPane: Bool = false,
         subagents: ThreadDetailsSubagents? = nil, subagentState: SubagentTrayState? = nil, location: ThreadDetailsLocation? = nil,
         picking: Picking? = nil) {
        self.store = store
        self.active = active
        self.wide = wide
        self.runsOn = runsOn
        self.inPane = inPane
        self.subagents = subagents
        self.subagentState = subagentState
        self.location = location
        _picking = State(initialValue: picking)
    }

    private var hasSubagents: Bool { subagents?.store.hasTray == true }

    var body: some View {
        Group {
            let card = store?.card
            if card != nil || hasSubagents {
                if wide || hovering || pinnedOpen || picking != nil {
                    // The picker opens under the card's branch row, over the rest of the card (GXBranchPicker).
                    ZStack(alignment: .topTrailing) {
                        BranchCardView(card: card, status: runsOn == nil ? store?.status : nil, runsOn: runsOn, fills: inPane,
                                       pushing: store?.pushing, location: location, branchRowBottom: { pickerTop = $0 },
                                       showsSubagents: hasSubagents && subagents != nil) { action in
                            switch action {
                            case .pickBranch: picking = picking == .branch ? nil : .branch
                            case .pickBase: picking = .base
                            default:
                                pinnedOpen = false
                                store?.handle.perform(action)
                            }
                        } subagents: {
                            if let subagents {
                                ThreadDetailsSubagentSection(subagents: subagents, state: subagentState ?? SubagentTrayState(), active: active)
                            }
                        }
                        .modifier(CardChrome(inPane: inPane))
                        if let picking, let store, let card {
                            picker(picking, card: card, store: store)
                                .padding(.top, pickerTop)
                        }
                    }
                } else {
                    Button { pinnedOpen = true } label: {
                        BranchCardCompact(branch: card?.branch, git: runsOn == nil ? store?.status?.git : nil,
                                          subagents: hasSubagents ? subagents?.store.tray.map(ThreadDetailsSubagentSection.summary) : nil)
                    }
                    .buttonStyle(.plain)
                    .help("Show the thread’s details")
                }
            }
        }
        .onHover { inside in
            hovering = inside && !wide
            if !inside { pinnedOpen = false }
        }
        .onExitCommand { picking = nil }
        .padding(.top, AppLayout.branchCardTop)
        .padding(.trailing, inPane ? AppLayout.branchCardInset : SH.Space.xl)
        .padding(.leading, inPane ? AppLayout.branchCardInset : 0)
        .focusable(false)
        .shAnimation(.content, value: wide || hovering || pinnedOpen || picking != nil)
        // The pane's width decides the form; only crossing the line redraws it.
        .frame(maxWidth: .infinity, alignment: .topTrailing)
    }
}

/// The card's surface: it lifts over a thread, and sits flat in the pane.
private struct CardChrome: ViewModifier {
    let inPane: Bool
    func body(content: Content) -> some View {
        if inPane { content.shCard() } else { content.shCard(lift: true) }
    }
}

/// The branch card at the top of the side pane's Changes tab (GXSidePane): the same card, the pane's width, above the files.
struct BranchCardPaneHost: View {
    let store: BranchCardStore
    var runsOn: String?
    var location: ThreadDetailsLocation?

    var body: some View {
        if store.card != nil {
            BranchCardOverlay(store: store, active: true, wide: true, runsOn: runsOn, inPane: true, location: location)
                // The board's `.pbody` pads its card 12pt from the tabs; the rows or the diff below add their own 12.
                .padding(.top, SH.Space.l)
        }
    }
}

extension BranchCardOverlay {
    @ViewBuilder fileprivate func picker(_ mode: Picking, card: BranchCardModel, store: BranchCardStore) -> some View {
        let handle = store.handle
        let directory = card.directory
        let fetch: () async throws -> Void = {
            guard let directory else { return }
            try await Task.detached { try BranchGit.fetchAll(cwd: directory) }.value
        }
        let finish: (BranchCardAction?) -> Void = { action in
            picking = nil
            pinnedOpen = false
            if let action { handle.perform(action) }
        }
        switch mode {
        case .branch:
            BranchPickerMenu(selected: card.branch, load: handle.branches,
                             choose: { finish($0.map(BranchCardAction.switchBranch)) },
                             move: { finish(.moveToCheckout($0, $1)) },
                             newBranch: { finish(.newBranch) }, fetch: fetch, close: { picking = nil })
        case .base:
            BranchPickerMenu(prompt: "Search for a base branch", selected: store.status?.git.base.map { "origin/\($0)" }, load: handle.branches,
                             choose: { finish($0.map(BranchCardAction.changeBase)) }, fetch: fetch, close: { picking = nil })
        }
    }
}

/// The folded card: the branch, its +/- and how far behind, then what the subagents are doing, on one row.
struct BranchCardCompact: View {
    let branch: String?
    let git: BranchCardGit?
    /// The subagents' summary ("2 running"), when the thread has them.
    var subagents: String? = nil

    var body: some View {
        HStack(spacing: SH.Space.s) {
            if let branch {
                SHGlyph.gitBranch.image.font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                // The branch keeps its room before the subagents' words do.
                Text(branch).font(.sh(.mono)).foregroundStyle(Color.sh.textPrimary).lineLimit(1).truncationMode(.middle)
                    .layoutPriority(1)
                if let git {
                    SHDiffStat(added: git.additions, removed: git.deletions, font: .sh(.mono))
                    if git.behind > 0 {
                        Text("↓\(git.behind)").font(.sh(.mono)).foregroundStyle(Color.sh.textSecondary)
                            .accessibilityLabel("\(git.behind) behind \(git.base ?? "base")")
                    }
                }
            }
            if let subagents {
                Image(systemName: "person.2").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).accessibilityHidden(true)
                Text(subagents).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).lineLimit(1).fixedSize()
                    .accessibilityLabel("Subagents: \(subagents)")
            }
        }
        .padding(.horizontal, SH.Space.m)
        .frame(height: SH.Height.controlS)
        .frame(maxWidth: subagents == nil ? AppLayout.branchCardCompactMaxWidth : AppLayout.branchCardCompactSubagentsMaxWidth)
        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.s))
        .shBorder(Color.sh.lineSubtle, radius: SH.Radius.s)
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// The card itself, from values (`GlassBranchCard`): where the thread runs (the Mac, Open in), the
/// branch (⌄ holds Switch Branch… and the branch's actions), a row while a push runs, the pull
/// request and its checks, Changes, and the base with Update when it has moved; then the subagents.
struct BranchCardView<Subagents: View>: View {
    /// nil: the thread works outside git, and the card holds where it runs and its subagents.
    let card: BranchCardModel?
    let status: BranchCardStatus?
    /// The Mac the thread runs on, when it is not this one (GXRemote).
    var runsOn: String?
    /// In the side pane the card takes the pane's width; over a thread it is the boards' 324pt.
    var fills = false
    /// The commits a push in flight sends.
    var pushing: Int?
    var location: ThreadDetailsLocation?
    /// Where the branch row ends, for the picker that opens under it.
    var branchRowBottom: (CGFloat) -> Void = { _ in }
    /// The thread has subagents: the last group lists them.
    var showsSubagents = false
    let perform: (BranchCardAction) -> Void
    @ViewBuilder var subagents: () -> Subagents

    private var place: ThreadDetailsLocation? {
        if let runsOn { return ThreadDetailsLocation(mac: runsOn, directory: nil) }
        if let location { return ThreadDetailsLocation(mac: location.mac, directory: card?.directory ?? location.directory) }
        return card.map { ThreadDetailsLocation(mac: "This Mac", directory: $0.directory) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let place {
                // Another Mac's checkout: this Mac can't tell its worktree from your checkout.
                ThreadDetailsLocationGroup(location: place, worktree: runsOn == nil ? card?.worktree : nil)
            }
            if let card {
                if place != nil { DetailsSeparator() }
                branchGroup(card)
            }
            if showsSubagents {
                if place != nil || card != nil { DetailsSeparator() }
                subagents()
            }
        }
        .padding(SH.Space.s)
        .coordinateSpace(.named(Self.space))
        .frame(width: fills ? nil : AppLayout.branchCardWidth)
        .frame(maxWidth: fills ? .infinity : nil, alignment: .leading)
    }

    private static var space: String { "branchCard" }

    @ViewBuilder private func branchGroup(_ card: BranchCardModel) -> some View {
        let git = runsOn == nil ? status?.git : nil
        Group {
            if runsOn == nil {
                DetailsMenuRow(row: DetailsRow(symbol: SHGlyph.gitBranch.symbolName, label: card.branch, mono: true, chevron: .down),
                               help: "Switch branch, commit or push") { localMenu }
            } else {
                DetailsMenuRow(row: DetailsRow(symbol: SHGlyph.gitBranch.symbolName, label: card.branch, mono: true, chevron: .down),
                               help: card.branch) {
                    Button("Show Changes") { perform(.showChanges) }
                    Divider()
                    Button("Copy Branch Name") { perform(.copyBranch) }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.space)).maxY } action: { branchRowBottom($0) }
        if let pushing {
            // Nothing spins: the words shimmer while the push runs, and the row goes when it lands.
            DetailsRow(symbol: "arrow.triangle.pull", label: "Pushing \(pushing) commit\(pushing == 1 ? "" : "s")")
                .shShimmer(active: true)
        }
        if let pull = status?.pull {
            Button { perform(.openPull(pull.ref)) } label: {
                DetailsRow(symbol: "arrow.triangle.pull", label: "Pull request #\(pull.ref.number)", chevron: .right) {
                    let word = Self.pullWord(pull)
                    let passed = pull.checks == .passed && pull.state != .merged && pull.state != .closed
                    let running = pull.checks == .running && pull.state != .merged && pull.state != .closed
                    // Passing checks and running ones are quiet words (running ones shimmer); a failure or an end says itself in its color.
                    Text(word.text).shShimmer(active: running).foregroundStyle(passed || running ? Color.sh.textTertiary : word.color)
                }
            }
            .buttonStyle(.shRow(radius: SH.Radius.m))
        }
        if let git, git.additions + git.deletions == 0 {
            DetailsRow(symbol: "plus.forwardslash.minus", label: "Changes") { Text("None") }
        } else {
            // Another Mac's numbers aren't read here: its row opens that Mac's Changes.
            Button { perform(.showChanges) } label: {
                DetailsRow(symbol: "plus.forwardslash.minus", label: "Changes", chevron: .right) {
                    if let git { SHDiffStat(added: git.additions, removed: git.deletions, font: .sh(.caption)) }
                }
            }
            .buttonStyle(.shRow(radius: SH.Radius.m))
            .help("Show Changes")
        }
        if let git, let base = git.base, git.behind > 0 {
            DetailsRow(symbol: SHGlyph.resync.symbolName, label: "\(base) has \(git.behind) new commit\(git.behind == 1 ? "" : "s")") {
                Button("Update") { perform(.update) }
                    .buttonStyle(.plain)
                    .font(.sh(.caption, weight: .semibold))
                    .foregroundStyle(Color.sh.textPrimary)
                    .help("Update from \(base)")
            }
        }
    }

    @ViewBuilder private var localMenu: some View {
        let git = status?.git
        Button("Switch Branch…") { perform(.pickBranch) }
        Divider()
        Button("Commit…") { perform(.commit) }
        Button(Self.pushTitle(git?.ahead ?? 0)) { perform(.push) }.disabled(git == nil || git?.ahead == 0 || pushing != nil)
        Button("Update from \(git?.base ?? "Base")") { perform(.update) }.disabled(git?.base == nil)
        Divider()
        Button("New Branch from Here…") { perform(.newBranch) }
        Button("Rename Branch…") { perform(.renameBranch) }
        if card?.worktree == true { Button("Change Base…") { perform(.pickBase) } }
        Divider()
        Button("Copy Branch Name") { perform(.copyBranch) }
        if card?.directory != nil { Button("Show in Finder") { perform(.showInFinder) } }
    }

    /// "Push 2 Commits", "Push 1 Commit", or "Push" with nothing to send.
    static func pushTitle(_ ahead: Int) -> String {
        ahead == 0 ? "Push" : "Push \(ahead) Commit\(ahead == 1 ? "" : "s")"
    }

    /// A finished pull request says how it ended; an open one, its checks.
    static func pullWord(_ pull: PullRequestSummary) -> (text: String, color: Color) {
        let (text, state): (String, AgentState) = switch (pull.state, pull.checks) {
        case (.merged, _): ("Merged", .done)
        case (.closed, _): ("Closed", .idle)
        case (_, .passed): ("Checks passed", .done)
        case (_, .failing): ("Checks failed", .failed)
        case (_, .running): ("Checks running", .running)
        case (.draft, .none): ("Draft", .idle)
        case (.open, .none): ("Open", .idle)
        }
        return (text, state.textColor)
    }
}
