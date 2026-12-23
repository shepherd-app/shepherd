import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// Issues & PRs (MobileIPList, MobileIssueList, MobilePRStates; iPadIPReview, iPadIssue,
/// iPadPRStates; DuoBookPR, DuoClosedIPList): the title with the repository picker, Issues | Pull
/// requests, the search field (a pasted link opens its item), then the list's sections. iPhone
/// pushes an item; iPad shows the chosen one beside the list, and half open the list ends at the
/// fold. An older host says to update the Mac.
struct ForgeListScreen: View {
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        VerticalBars { verticalBars in content(verticalBars: verticalBars) }
    }

    @ViewBuilder private func content(verticalBars: Bool) -> some View {
        let store = ForgeStore.of(hosts)
        let pad = sizeClass == .regular
        Group {
            if pad {
                ForgeSplit(store: store, verticalBars: verticalBars)
            } else {
                ForgeListColumn(store: store, chosen: nil, controlsInBar: true) { ForgeHooks.open($0, store: store, navigator: navigator) }
            }
        }
        .background(Color.sh.bgWindow)
        .task(id: store.sessionsKey) { await store.loadRepos() }
        .task(id: store.listKey(.issue)) { await store.loadLists() }
        .task(id: store.browseID) { await store.loadBrowse() }
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle("Issues & PRs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        // iPad draws its own heads over the list and the item (iPadIPReview); where the bars run
        // down the side (iPhone Duo) Back and ••• stay the system's.
        .toolbar(pad && !verticalBars ? .hidden : .automatic, for: .navigationBar)
        .toolbar {
            if verticalBars {
                // Down the side (DuoClosedIPList) the bar holds Back and •••: the repository, New issue and Refresh are in it.
                ToolbarOverflowMenu {
                    ForgeRepoMenuItems(store: store)
                    ForgeNewIssueButton(store: store, window: navigator.forgeWindow, inMenu: true)
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await store.loadRepos(); await store.loadLists() }
                    }
                }
            } else if !pad, store.kind == .issue {
                // New issue in the bar (IssueSidebarA3 · phone); the repository is in Filter.
                ToolbarItem(placement: .topBarTrailing) { ForgeNewIssueButton(store: store, window: navigator.forgeWindow) }
            }
        }
    }
}

/// The list column: its head, the switch, the field, and the sections.
struct ForgeListColumn: View {
    let store: ForgeStore
    /// The row the iPad shows beside the list.
    let chosen: ForgeItemKey?
    /// The repository and New issue are the screen's bar's; otherwise the column's head draws them.
    var controlsInBar = false
    let open: (ForgeItemKey) -> Void
    /// Back, under a hidden bar with no other way out: the column alone (an iPad window too narrow for
    /// the item beside the list), or beside its item while the sidebar overlays or is hidden.
    var back: (() -> Void)? = nil
    @Environment(MobileNavigator.self) private var navigator
    @State private var query = ""
    @FocusState private var searching: Bool

    var body: some View {
        let kind = Binding(get: { store.kind }, set: { kind in
            store.kind = kind
            store.clearSearch()
            query = ""
        })
        @Bindable var window = navigator.forgeWindow
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MobileLayout.blockSpacing) {
                head(kind)
                SHTouchSearchField(store.allRepos ? "Search all repos" : "Search \(store.repo?.repo.name ?? "")", text: $query, focus: $searching) {
                    Task { if let key = await store.submit(query) { query = ""; open(key) } }
                } trailing: {
                    ForgeFilterMenu(store: store)
                }
                .accessibilityHint("Or paste a GitHub link to open it")
                .onChange(of: query) { _, text in if text.isEmpty { store.clearSearch() } }
                ForgeFilterChips(store: store)
                ForgeListBody(store: store, chosen: chosen, plain: !controlsInBar, open: open)
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.bottom, MobileLayout.sectionSpacing)
        }
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await store.loadRepos()
            await store.loadLists()
            await store.loadBrowse()
        }
        .sheet(isPresented: $window.composingIssue) { ForgeNewIssueSheet(store: store, opened: open) }
    }

    /// Issues | Pull requests as the title (IssueSidebarA3 · phone), with their counts; on iPad,
    /// with Back and New issue. Too narrow for both words, "Pull requests" reads "PRs"; still too narrow,
    /// the iPad head drops the counts (spoken either way).
    private func head(_ kind: Binding<ForgeKind>) -> some View {
        HStack(spacing: SH.Space.m) {
            if let back { ForgeBackButton(action: back) }
            ViewThatFits(in: .horizontal) {
                tabs(kind, pullRequests: "Pull requests")
                tabs(kind, pullRequests: "PRs")
                tabs(kind, pullRequests: "PRs", counts: controlsInBar)
            }
            Spacer(minLength: 0)
            if !controlsInBar {
                // Pull requests open from a thread or on GitHub; their tab keeps the room so the tabs don't shift.
                ForgeNewIssueButton(store: store, window: navigator.forgeWindow)
                    .font(.sh(.headline))
                    .frame(width: SH.Height.touch, height: SH.Height.touch)
                    .opacity(store.kind == .issue ? 1 : 0)
                    .disabled(store.kind != .issue)
                    .accessibilityHidden(store.kind != .issue)
            }
        }
        .padding(.horizontal, SH.Space.xs)
    }

    private func tabs(_ kind: Binding<ForgeKind>, pullRequests: String, counts: Bool = true) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.xl) {
            tab(kind, .issue, "Issues", spoken: "Issues", showsCount: counts)
            tab(kind, .pullRequest, pullRequests, spoken: "Pull requests", showsCount: counts)
        }
        .fixedSize()
    }

    private func tab(_ kind: Binding<ForgeKind>, _ value: ForgeKind, _ title: String, spoken: String, showsCount: Bool) -> some View {
        let selected = kind.wrappedValue == value
        let count = store.list(value)?.value?.count
        return Button { kind.wrappedValue = value } label: {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.xs) {
                Text(title).font(tabFont(MobileLayout.touchTitleFont, .bold))
                    .foregroundStyle(selected ? Color.sh.textPrimary : Color.sh.textTertiary)
                if showsCount, let count {
                    Text("\(count)").font(tabFont(MobileLayout.touchBodyFont)).foregroundStyle(Color.sh.textTertiary)
                }
            }
            .frame(minHeight: SH.Height.touch)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.map { "\(spoken), \($0)" } ?? spoken)
        .accessibilityAddTraits(selected ? [.isSelected, .isHeader] : [])
    }

    /// The iPad's head shares a 340pt column with Back and New issue, so its tabs stop growing where bar text does.
    private func tabFont(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        controlsInBar ? .shSans(size, weight) : .shBarSans(size, weight)
    }
}

/// Back, in a head drawn under a hidden bar.
private struct ForgeBackButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.sh(.headline))
                .foregroundStyle(Color.sh.textPrimary)
                .frame(width: SH.Height.touch, height: SH.Height.touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Back")
    }
}

/// New issue, in the bar or the iPad column's head.
struct ForgeNewIssueButton: View {
    let store: ForgeStore
    let window: ForgeWindow
    /// In a menu it is a titled item; in the bar, its glyph.
    var inMenu = false

    var body: some View {
        if store.browseHost != nil {
            let button = Button("New issue", systemImage: "square.and.pencil") { window.composeIssue(in: store) }
                .tint(Color.sh.textPrimary)
                .disabled(store.repos.isEmpty)
            if inMenu { button } else { button.labelStyle(.iconOnly) }
        }
    }
}

/// What the list holds now: why there is nothing, a search's results, or the sections.
private struct ForgeListBody: View {
    let store: ForgeStore
    let chosen: ForgeItemKey?
    /// iPad's list: rows on the page with a rule between them, the chosen one filled, not cards.
    let plain: Bool
    let open: (ForgeItemKey) -> Void

    var body: some View {
        if store.repos.isEmpty {
            if store.reposLoading {
                SHLoadingRows().frame(height: MobileLayout.rowHeight * 2)
            } else if let error = store.reposError {
                ForgeErrorState(error: error) { Task { await store.loadRepos() } }
            } else if !store.olderHosts.isEmpty, store.servingHosts.isEmpty {
                SHEmptyState(Text("Update Shepherd on the Mac"),
                             message: "\(store.olderHosts.joined(separator: ", ")) runs a Shepherd from before Issues & PRs. Update it to see its issues and pull requests here.")
                    .frame(maxWidth: .infinity).padding(.top, SH.Space.xxl)
            } else if store.servingHosts.isEmpty {
                SHEmptyState(Text("No host connected"), message: "Connect to a Mac running Shepherd to see its repositories' issues and pull requests.")
                    .frame(maxWidth: .infinity).padding(.top, SH.Space.xxl)
            } else {
                SHEmptyState(Text("No GitHub repositories"),
                             message: "Add a space whose origin is on GitHub, on the Mac, and its issues and pull requests show here.")
                    .frame(maxWidth: .infinity).padding(.top, SH.Space.xxl)
            }
        } else if let results = store.results {
            if let model = results.value {
                if model.sections.allSatisfy(\.rows.isEmpty) {
                    Text(store.filter.text.isEmpty && store.resultsQuery.isEmpty ? "Nothing matches these filters." : "No matches.")
                        .shText(.caption).foregroundStyle(Color.sh.textTertiary).padding(.horizontal, SH.Space.xs)
                } else {
                    sections(model, emptyClosed: false)
                }
                if store.resultsNext != nil {
                    Button { Task { await store.loadBrowse(more: true) } } label: {
                        HStack(spacing: SH.Space.s) {
                            Text("Load more").shShimmer(active: store.loadingMore)
                        }
                        .font(.sh(.ui, weight: .medium))
                        .foregroundStyle(Color.sh.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: SH.Height.touch)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.loadingMore)
                    .onAppear { Task { await store.loadBrowse(more: true) } }
                }
            } else if let error = results.error {
                ForgeErrorState(error: error) {}
            } else {
                SHLoadingRows().frame(height: MobileLayout.rowHeight * 2)
            }
        } else if let load = store.list(store.kind) {
            if let model = load.value {
                if model.isEmpty, !model.sections.contains(where: { $0.id == .closed && $0.loaded && !$0.rows.isEmpty }) {
                    ForgeNothingWaiting(kind: store.kind, repoName: store.allRepos ? "any repository" : store.repo?.repo.name ?? "") {
                        Task { await store.expand(.closed) }
                    }
                } else {
                    sections(model, emptyClosed: true)
                }
            } else if let error = load.error {
                ForgeErrorState(error: error) { Task { await store.loadList(store.kind) } }
            } else {
                SHLoadingRows().frame(height: MobileLayout.rowHeight * 2)
            }
        } else {
            SHLoadingRows().frame(height: MobileLayout.rowHeight * 2)
        }
        if let failure = store.failure {
            SHBanner(.failed, title: failure) {
                Button("OK") { store.failure = nil }.buttonStyle(.sh(.secondary))
            }
        }
    }

    @ViewBuilder private func sections(_ model: ForgeListModel, emptyClosed: Bool) -> some View {
        ForEach(model.sections) { section in
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                if section.loaded, let error = section.error {
                    header(section, symbol: nil)
                    ForgeSectionFailed(message: error, loading: store.list(store.kind)?.loading == true) {
                        Task { await store.loadList(store.kind) }
                    }
                } else if section.loaded {
                    if !section.rows.isEmpty || section.id.loadsOnDemand {
                        if section.id.loadsOnDemand {
                            Button { store.collapse(section.id) } label: {
                                header(section, symbol: "chevron.down")
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Hides this section")
                        } else {
                            header(section, symbol: nil)
                        }
                        if section.rows.isEmpty {
                            Text("Nothing here").shText(.caption).foregroundStyle(Color.sh.textTertiary).padding(.horizontal, SH.Space.xs)
                        } else if plain {
                            // No rule on either side of the chosen row's fill; its room stays, so no row moves.
                            let underChosen = section.rows.firstIndex { $0.key == chosen }.flatMap { section.rows.dropFirst($0 + 1).first?.id }
                            LazyVStack(spacing: 0) {
                                ForEach(section.rows) { row in
                                    VStack(spacing: 0) {
                                        if row.id != section.rows.first?.id {
                                            ReviewRowRule().opacity(row.key == chosen || row.id == underChosen ? 0 : 1)
                                        }
                                        Button { open(row.key) } label: {
                                            ForgeRowView(row: row, selected: row.key == chosen, chevron: false).equatable()
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        } else {
                            SHLazyListCard(section.rows) { row in
                                Button { open(row.key) } label: {
                                    ForgeRowView(row: row, selected: row.key == chosen).equatable()
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                } else if emptyClosed {
                    // Collapsed until opened: Needs my team's review, Closed.
                    Button { Task { await store.expand(section.id) } } label: {
                        header(section, symbol: "chevron.right")
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows this section")
                }
            }
        }
    }

    private func header(_ section: ForgeSectionRows, symbol: String?) -> some View {
        // On the title's baseline: the head's top padding would leave a centred chevron above it.
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.s) {
            ReviewSectionHead(title: section.title, count: section.loaded && section.error == nil ? "\(section.rows.count)" : nil)
            if let symbol {
                Image(systemName: symbol).font(.shSans(MobileLayout.touchDetailFont, .medium)).foregroundStyle(Color.sh.textTertiary)
                    .padding(.trailing, MobileLayout.gutter)
                    .accessibilityHidden(true)
            }
        }
        // A section that opens and closes is a full target; a plain head keeps the boards' rhythm.
        .frame(minHeight: symbol == nil ? nil : SH.Height.touch, alignment: .bottom)
        .contentShape(Rectangle())
    }
}

/// A section GitHub didn't answer while it answered the others: why, and Try again (the list again).
private struct ForgeSectionFailed: View {
    let message: String
    let loading: Bool
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.xxs) {
            Text(message).shText(.caption).foregroundStyle(Color.sh.textTertiary).fixedSize(horizontal: false, vertical: true)
            Button(action: retry) { Text("Try again").shShimmer(active: loading) }
                .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .shSans(MobileLayout.touchDetailFont + 1, .medium)))
                .frame(minHeight: SH.Height.touch)
                .disabled(loading)
        }
        .padding(.horizontal, SH.Space.xs)
    }
}

/// An empty list (MobilePRStates' "List, nothing waiting"): the words in a card, Show closed under.
private struct ForgeNothingWaiting: View {
    let kind: ForgeKind
    let repoName: String
    let showClosed: () -> Void

    var body: some View {
        VStack(spacing: SH.Space.l) {
            VStack(spacing: SH.Space.s) {
                Text(ForgePresentation.emptyTitle(kind))
                    .font(.shSans(MobileLayout.touchBodyFont, .semibold)).foregroundStyle(Color.sh.textPrimary)
                Text(ForgePresentation.emptyDetail(kind, repoName: repoName))
                    .font(.shSans(MobileLayout.touchDetailFont + 1)).lineSpacing(SH.Space.xxs).foregroundStyle(Color.sh.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, SH.Space.xl)
            .padding(.vertical, SH.Space.xxl)
            .shCard(radius: MobileLayout.touchCardRadius, lift: true)
            .accessibilityElement(children: .combine)
            Button("Show closed", action: showClosed)
                .buttonStyle(.shLink(color: Color.sh.textPrimary, font: .shSans(MobileLayout.touchBodyFont, .medium)))
                .frame(minHeight: SH.Height.touch)
        }
        .padding(.top, SH.Space.s)
    }
}

/// iPad: the list beside the chosen item; with a pull request's file open, the pull request beside
/// its diff (iPadPRChanges). Too narrow for both: the list alone, its rows pushing the item, or the
/// diff alone.
private struct ForgeSplit: View {
    let store: ForgeStore
    let verticalBars: Bool
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let window = navigator.forgeWindow
        let current = Self.current(store, window)
        let file = window.padFile
        // With the sidebar over the screen or hidden there is no way out, so the split draws its own Back.
        let sidebarAway = navigator.padSidebarOverlays || navigator.padColumns == .detailOnly
        let back: (() -> Void)? = !verticalBars && sidebarAway ? { navigator.close(.forge(.list)) } : nil
        Group {
            if let current, let file, current.ref.kind == .pullRequest {
                GeometryReader { proxy in
                    // Half open (iPhone Duo) the two meet at the fold (DuoBookPR). Flat and too narrow to read the diff
                    // beside the pull request, the diff takes the width and its Close brings the page back.
                    let fold = proxy.verticalFold
                    let width = fold?.lowerBound ?? MobileLayout.forgeDetailBesideDiffWidth
                    let gap = fold.map { $0.upperBound - $0.lowerBound } ?? 0
                    // Its open sheet is drawn inside the page, so the page stays until the sheet closes.
                    let alone = fold == nil && proxy.size.width - width < PadSplitLayout.paneMinWidth && window.sheet?.key != current
                    // Both stay mounted, so neither loses its place as the window or the fold changes.
                    ZStack(alignment: .topLeading) {
                        ForgePullRequestContent(key: current, layout: .pad(verticalBars: verticalBars), openFile: { window.padFile = $0 },
                                                back: back == nil ? nil : { window.padFile = nil })
                            .frame(width: alone ? proxy.size.width : width)
                            .opacity(alone ? 0 : 1)
                            .disabled(alone)
                            .accessibilityHidden(alone)
                        HStack(spacing: 0) {
                            if !alone { SHHairline(.vertical) }
                            ForgeDiffPane(key: current, path: file, choose: { window.padFile = $0 }) { window.padFile = nil }
                        }
                        .padding(.leading, alone ? 0 : width + gap)
                    }
                }
                .onAppear { navigator.listDrawn(.forge(.list), beside: true) }
            } else {
                PadListDetail(listWidth: MobileLayout.forgeListWidth) {
                    ForgeListColumn(store: store, chosen: current, controlsInBar: verticalBars, open: { window.choose($0, in: store) }, back: back)
                } detail: {
                    if let current {
                        ForgeItemContent(key: current, layout: .pad(verticalBars: verticalBars), openFile: { window.padFile = $0 })
                            .onAppear { window.reveal = nil }
                    } else {
                        ForgePadHead(title: "Issues & PRs", subtitle: nil, verticalBars: verticalBars) { EmptyView() }
                            .frame(maxHeight: .infinity, alignment: .top)
                    }
                } single: {
                    ForgeListColumn(store: store, chosen: nil, controlsInBar: verticalBars, open: { push($0) },
                                    back: verticalBars ? nil : { navigator.close(.forge(.list)) })
                        .task(id: window.reveal) {
                            guard let key = window.reveal else { return }
                            window.reveal = nil
                            push(key)
                        }
                } drawn: {
                    navigator.listDrawn(.forge(.list), beside: $0)
                }
            }
        }
        // A diff beside the pull request takes the whole window: the sidebar steps aside
        // (iPadPRChanges; half open it does anyway, DuoBookPR, `PadShell`).
        .onChange(of: file != nil, initial: true) { _, open in navigator.padForgeDiff = open }
        .onDisappear { navigator.padForgeDiff = false }
    }

    private func push(_ key: ForgeItemKey) {
        navigator.open(.forge(key.ref.kind == .pullRequest ? .pullRequest(host: key.host, ref: key.ref) : .issue(host: key.host, ref: key.ref)))
    }

    /// The chosen item, else the first row of the list on show.
    static func current(_ store: ForgeStore, _ window: ForgeWindow) -> ForgeItemKey? {
        if let chosen = window.chosen { return chosen }
        let model = store.browsing ? store.results?.value : store.list(store.kind)?.value
        return model?.sections.lazy.flatMap(\.rows).first?.key
    }
}

/// The item beside the list: a pull request or an issue.
struct ForgeItemContent: View {
    let key: ForgeItemKey
    let layout: ForgeDetailLayout
    var openFile: (String) -> Void = { _ in }

    var body: some View {
        if key.ref.kind == .pullRequest {
            ForgePullRequestContent(key: key, layout: layout, openFile: openFile)
        } else {
            ForgeIssueContent(key: key, layout: layout)
        }
    }
}

/// How a detail is framed: the phone's screen under its bar, or the iPad's column with its own
/// head (Back, the title, •••) where the bars don't run down the side.
enum ForgeDetailLayout: Equatable {
    case phone(verticalBars: Bool)
    case pad(verticalBars: Bool)

    var isPad: Bool { if case .pad = self { true } else { false } }
    var verticalBars: Bool {
        switch self {
        case .phone(let vertical), .pad(let vertical): vertical
        }
    }
}

/// The iPad detail's head (iPadIPReview): "#31" over "payments · Open" at the page's 32pt inset, and the item's menu
/// in a glass circle. It has a Back only beside a diff while the sidebar overlays or is hidden (iPadPRChanges);
/// else the list stands beside it. Where the bars run down the side (iPhone Duo) Back and ••• are the
/// bar's, and the head is only the title, centred over its column (DuoBookPR).
struct ForgePadHead<Items: View>: View {
    let title: String
    let subtitle: String?
    let verticalBars: Bool
    var back: (() -> Void)? = nil
    @ViewBuilder let menu: () -> Items

    var body: some View {
        HStack(spacing: SH.Space.m) {
            if let back { ForgeBackButton(action: back) }
            ForgeTitle(title: title, subtitle: subtitle, alignment: verticalBars ? .center : .leading)
                .frame(maxWidth: .infinity, alignment: verticalBars ? .center : .leading)
            if !verticalBars {
                Menu { menu() } label: {
                    Image(systemName: "ellipsis")
                        .font(.sh(.headline))
                        .foregroundStyle(Color.sh.textPrimary)
                        .frame(width: SH.Height.touch, height: SH.Height.touch)
                        .contentShape(Circle())
                }
                .glassEffect(.regular, in: Circle())
                .accessibilityLabel("More")
            }
        }
        .padding(.leading, verticalBars ? SH.Space.s : back == nil ? MobileLayout.forgePadInset : SH.Space.l)
        .padding(.trailing, verticalBars ? SH.Space.s : MobileLayout.forgePadInset)
        .frame(minHeight: SH.Height.touch + SH.Space.m)
        .background(Color.sh.bgWindow)
    }
}

/// "#31" over "payments · Open".
struct ForgeTitle: View {
    let title: String
    let subtitle: String?
    var alignment: HorizontalAlignment = .center

    var body: some View {
        VStack(alignment: alignment, spacing: SH.Space.xxs) {
            Text(title).font(.shBar(.title)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
            if let subtitle {
                Text(subtitle).font(.shBar(.caption)).foregroundStyle(Color.sh.textSecondary).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
