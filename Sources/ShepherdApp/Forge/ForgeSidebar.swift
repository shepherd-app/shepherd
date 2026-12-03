import AppKit
import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

// MARK: The destination's list

/// The sidebar while Issues & PRs is on screen (IssueSidebarA3): back, Issues | Pull requests as
/// text tabs and New issue; one field that searches (or opens a pasted link) and holds Filter;
/// the active filters' chips; then the sections, one lazy list.
struct ForgeSidebarPanel: View {
    var vm: ShepherdViewModel

    var body: some View {
        let store = vm.forgeStore
        VStack(alignment: .leading, spacing: 0) {
            ForgeSidebarHeader(vm: vm, store: store)
            ForgeSearchField(store: store)
                .padding(.horizontal, AppLayout.forgeSidebarControlInset)
                .padding(.top, SH.Space.s)
            ForgeFilterChips(store: store)
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if store.items.isEmpty, !store.loadingKinds.isEmpty || store.searching {
                        SHLoadingRows().padding(.top, SH.Space.l)
                    }
                    ForEach(store.items) { item in
                        ForgeListItemView(item: item, open: { ref in Task { await store.open(ref) } },
                                          toggle: { id in Task { await store.toggleSection(id) } },
                                          more: { Task { await store.loadBrowse(more: true) } },
                                          retry: { id in Task { await store.loadSection(id) } })
                            .equatable()
                    }
                }
                .padding(.bottom, SH.Space.m)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, AppLayout.sidebarPadding)
    }
}

/// Back, Issues | Pull requests with their counts, and New issue on the Issues tab. A narrow sidebar
/// (or a larger text size) shortens "Pull requests" to "PRs" rather than clipping it.
private struct ForgeSidebarHeader: View {
    var vm: ShepherdViewModel
    @Bindable var store: ForgeStore
    @State private var newIssue = false

    var body: some View {
        HStack(spacing: SH.Space.xs) {
            Button { vm.leaveForge() } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.shIcon(size: SH.Height.controlS))
                .help("Back to threads")
                .accessibilityLabel("Back to threads")
            ViewThatFits(in: .horizontal) {
                tabs(pullRequests: "Pull requests")
                tabs(pullRequests: "PRs")
            }
            Spacer(minLength: 0)
            // Pull requests open from a thread or on GitHub, so their tab has no +.
            Button { newIssue = true } label: { Image(systemName: "plus") }
                .buttonStyle(.shIcon(size: SH.Height.controlS))
                .help("New issue")
                .accessibilityLabel("New issue")
                .disabled(store.repos.isEmpty)
                .opacity(store.kind == .issue ? 1 : 0)
                .accessibilityHidden(store.kind != .issue)
        }
        .padding(.horizontal, SH.Space.xs)
        .frame(minHeight: AppLayout.forgeSidebarHeaderHeight)
        .sheet(isPresented: $newIssue) { ForgeNewIssueSheet(store: store) { newIssue = false } }
    }

    private func tabs(pullRequests: String) -> some View {
        HStack(spacing: SH.Space.l) {
            tab(.issue, "Issues", spoken: "Issues")
            tab(.pullRequest, pullRequests, spoken: "Pull requests")
        }
        .fixedSize()
        .accessibilityElement(children: .contain)
    }

    private func tab(_ kind: ForgeKind, _ title: String, spoken: String) -> some View {
        let selected = store.kind == kind
        let count = store.counts[kind]
        return Button { store.kind = kind } label: {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.xs) {
                Text(title).font(.sh(.ui, weight: .semibold))
                    .foregroundStyle(selected ? Color.sh.textPrimary : Color.sh.textTertiary)
                if let count { Text("\(count)").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary) }
            }
            .contentShape(Rectangle())
            .shFocusRing(radius: SH.Radius.s)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(count.map { "\(spoken), \($0)" } ?? spoken)
        .accessibilityAddTraits(selected ? [.isSelected, .isHeader] : [])
    }
}

/// A menu's words and its small chevron (the boards' `.gch-menu`, `.gch-repo`).
struct ForgeMenuLabel: View {
    let title: String
    var mono = false
    var dim = true
    var weight: Font.Weight = .regular

    var body: some View {
        HStack(spacing: SH.Space.xs) {
            Text(title)
                .font(mono ? .shMono(SHTextStyle.caption.size) : .sh(.ui, weight: weight))
                .foregroundStyle(dim ? Color.sh.textSecondary : Color.sh.textPrimary)
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.shSans(AppLayout.forgeChevron, .semibold))
                .foregroundStyle(Color.sh.textTertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, SH.Space.s)
        .frame(height: SH.Height.controlS)
        .contentShape(Rectangle())
    }
}

/// "Search all repos" (or "Search payments"): searches the list, opens a pasted GitHub link, and
/// holds Filter at its trailing end. A narrow field says "Search".
private struct ForgeSearchField: View {
    @Bindable var store: ForgeStore

    private var full: String { store.repo == nil ? "Search all repos" : "Search \(store.repoName)" }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ZStack {
                Text(full).font(.sh(.ui)).padding(.horizontal, AppLayout.forgeSearchChrome).fixedSize().hidden()
                field(full)
            }
            field("Search")
        }
        .onSubmit { Task { await store.submitSearch() } }
    }

    private func field(_ placeholder: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: SH.Radius.m)
        return HStack(spacing: SH.Space.m) {
            Image(systemName: "magnifyingglass")
                .font(.shSans(SHDesignsHomeMetrics.filterGlyph, .medium))
                .foregroundStyle(Color.sh.textTertiary)
                .accessibilityHidden(true)
            TextField("", text: $store.query, prompt: Text(placeholder).foregroundStyle(Color.sh.textTertiary))
                .textFieldStyle(.plain)
                .font(.sh(.ui, weight: .regular))
                .foregroundStyle(Color.sh.textPrimary)
                .tint(Color.sh.lantern)
                .focused($focused)
                .accessibilityLabel("Search or paste a link")
                // On the field alone: on the row it would name Filter's menu too.
                .help("Search issues and pull requests, or paste a GitHub link")
            if !store.query.isEmpty {
                Button { store.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.shSans(SHDesignsHomeMetrics.filterGlyph)).foregroundStyle(Color.sh.textTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
            ForgeFilterMenu(store: store)
        }
        .padding(.leading, AppLayout.forgeSearchPadding)
        .padding(.trailing, SH.Space.xxs)
        .frame(height: SH.Height.controlM)
        .background(Color.sh.bgHover, in: shape)
        .overlay { Color.clear.shFocusRing(focused, radius: SH.Radius.m).allowsHitTesting(false) }
    }

    @FocusState private var focused: Bool
}

/// One element of the list, redrawn only when its values change.
private struct ForgeListItemView: View, Equatable {
    let item: ForgeListItem
    let open: (ForgeItemRef) -> Void
    let toggle: (ForgeSectionID) -> Void
    let more: () -> Void
    let retry: (ForgeSectionID) -> Void

    static func == (a: Self, b: Self) -> Bool { a.item == b.item }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch item {
            case .header(_, let title, let count, let section):
                SHSidebarSectionHeader(title, count: count, isExpanded: true) { if let section { toggle(section) } }
                    .disabled(section == nil)
            case .row(let row):
                ForgeListRowView(row: row) { open(row.ref) }
            case .more(let id, let title, let loading):
                Button { toggle(id) } label: {
                    HStack(spacing: SH.Space.s) {
                        Text(title).shShimmer(active: loading)
                        Spacer(minLength: SH.Space.xs)
                        if !loading {
                            Image(systemName: "chevron.right").font(.shSans(AppLayout.forgeChevron, .semibold))
                        }
                    }
                    .font(.sh(.caption, weight: .medium))
                    .foregroundStyle(Color.sh.textSecondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, SH.Space.m)
                .frame(height: SH.Height.controlM)
                .padding(.top, SH.Space.l)
                .accessibilityLabel("\(title), \(loading ? "loading" : "show")")
            case .loadMore(let loading):
                Button(action: more) {
                    HStack(spacing: SH.Space.s) {
                        Text("Load more").shShimmer(active: loading)
                    }
                    .font(.sh(.ui, weight: .regular))
                    .foregroundStyle(Color.sh.textSecondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(loading)
                .padding(.horizontal, SH.Space.m)
                .padding(.vertical, SH.Space.m)
                .onAppear { if !loading { more() } }
            case .empty(let title, let detail):
                VStack(alignment: .leading, spacing: SH.Space.s) {
                    Text(title).font(.sh(.ui)).foregroundStyle(Color.sh.textPrimary)
                    Text(detail).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, SH.Space.m)
                .padding(.top, AppLayout.forgeSectionTop + SH.Space.m)
                .padding(.bottom, SH.Space.l)
            case .message(let text):
                Text(text).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                    .padding(.horizontal, SH.Space.m)
                    .padding(.top, AppLayout.forgeSectionTop)
            case .failed(let id, let message, let loading):
                VStack(alignment: .leading, spacing: SH.Space.xs) {
                    Text(message).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).fixedSize(horizontal: false, vertical: true)
                    Button { retry(id) } label: { Text("Try again").shShimmer(active: loading) }
                        .buttonStyle(.shLink(color: Color.sh.textSecondary, font: .sh(.caption, weight: .medium)))
                        .disabled(loading)
                }
                .padding(.horizontal, SH.Space.m)
                .padding(.vertical, SH.Space.s)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A pull request's or issue's row (IssueSidebarA3): its title on one line over "payments #34 · 1h",
/// with its mark at the trailing edge: a dot, the linked pull request, or Draft.
private struct ForgeListRowView: View {
    let row: ForgeRow
    let open: () -> Void

    var body: some View {
        let sh = Color.sh
        Button(action: open) {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(row.title)
                    .shText(.ui)
                    .fontWeight(row.selected ? .medium : .regular)
                    .foregroundStyle(sh.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: SH.Space.m) {
                    Text(row.byline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ForgeRowMarkView(mark: row.mark).help(row.word)
                }
                .shText(.caption)
                .foregroundStyle(sh.textTertiary)
            }
            .padding(.horizontal, SH.Space.m)
            .padding(.top, SH.Space.s)
            .padding(.bottom, AppLayout.forgeRowBottom)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(selected: row.selected, radius: SH.Radius.m))
        .help(row.title)
        .accessibilityLabel("\(row.title), \(row.word), \(row.byline)")
        .accessibilityAddTraits(row.selected ? .isSelected : [])
        .contextMenu {
            Button("Open on GitHub") { ShepherdViewModel.openForgeURL(row.ref) }
            Button("Copy Link") { ShepherdViewModel.copyForgeLink(row.ref) }
        }
    }
}

/// A row's trailing mark: the tone's dot, "⇡ #31" for the pull request an issue waits on, or a word.
private struct ForgeRowMarkView: View {
    let mark: ForgeRowMark

    var body: some View {
        switch mark {
        case .none: EmptyView()
        case .dot(let tone): ForgeDot(tone: tone)
        case .pullRequest(let number):
            HStack(spacing: SH.Space.xxs) {
                Image(systemName: ForgeSymbol.pullRequest).accessibilityHidden(true)
                Text("#\(number)")
            }
            .fixedSize()
        case .word(let word): Text(word).lineLimit(1).fixedSize()
        }
    }
}

// MARK: Pinned (PRSidebarPinned)

/// A pin's row: opens the item in Issues & PRs; its menu unpins it; resting the pointer on it
/// shows what it is waiting on.
struct SidebarForgePinRow: View {
    var vm: ShepherdViewModel
    let pin: SidebarForgePin
    @State private var preview = false
    @State private var hover: Task<Void, Never>?

    var body: some View {
        SHSidebarRow(pin.title, leading: .glyph(ForgeSymbol.kind(pin.ref.kind), attention: pin.tagTone == .attention),
                     accessory: .text(pin.tag, tone: pin.tagTone == .failed ? .attention : pin.tagTone?.agentState))
            .help(pin.title)
            .sidebarTapRow { preview = false; vm.openForgeItem(pin.ref) }
            .onHover { inside in
                hover?.cancel()
                guard inside else { preview = false; return }
                hover = Task {
                    try? await Task.sleep(for: AppLayout.forgePinPreviewDelay)
                    if !Task.isCancelled { preview = true }
                }
            }
            .popover(isPresented: $preview, arrowEdge: .trailing) { SidebarForgePinPreview(pin: pin) }
            .accessibilityLabel("\(pin.title), \(pin.place), \(pin.tag)")
            .contextMenu {
                Button("Open in Issues & PRs") { vm.openForgeItem(pin.ref) }
                Button("Open on GitHub") { ShepherdViewModel.openForgeURL(pin.ref) }
                Button("Copy Link") { ShepherdViewModel.copyForgeLink(pin.ref) }
                Divider()
                Button("Unpin") { vm.unpinForgeItem(pin.ref, title: pin.title) }
            }
    }
}

/// The hover preview (PRSidebarPinned, the boards' `.gch-pin`): the state chip and place, the title, what it waits
/// on, and how to act on it.
struct SidebarForgePinPreview: View {
    let pin: SidebarForgePin

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: SH.Space.m) {
                if let badge = pin.badge { ForgeStateTag(label: badge.label, tone: badge.tone, plain: true) }
                Text(pin.place).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
            }
            Text(pin.title).font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, SH.Space.s)
            ForEach(pin.lines, id: \.text) { line in
                HStack(spacing: SH.Space.s) {
                    Group {
                        if let symbol = line.symbol ?? (line.text.hasPrefix("Thread:") ? ForgeSymbol.comment : nil) {
                            Image(systemName: symbol).font(.sh(.caption))
                        } else {
                            ForgeDot(tone: line.tone)
                        }
                    }
                    .frame(width: AppLayout.forgeAvatarSize - SH.Space.xxs)
                    Text(line.text).font(.sh(.ui, weight: .regular))
                }
                .foregroundStyle(line.symbol == "xmark" ? Color.sh.failed : Color.sh.textSecondary)
                .padding(.top, SH.Space.s)
            }
            Text("Click to open · right-click to unpin")
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .padding(.top, SH.Space.m + SH.Space.xxs)
                .padding(.bottom, SH.Space.xxs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .top) { SHHairline() }
                .padding(.top, SH.Space.m + SH.Space.xxs)
        }
        .padding(.horizontal, AppLayout.forgeBannerSide)
        .padding(.top, SH.Space.l)
        .padding(.bottom, SH.Space.m + SH.Space.xxs)
        .frame(width: AppLayout.forgePinPreviewWidth, alignment: .leading)
        .background(Color.sh.bgRaised)
    }
}
