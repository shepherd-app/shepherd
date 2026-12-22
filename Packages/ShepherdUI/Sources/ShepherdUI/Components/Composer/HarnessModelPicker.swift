import SwiftUI

// The model picker with its harness rail (HarnessPicker boards: PickerMac, PickerMacSearch, PickerMacEmpty, PickerMacMany,
// PickerIPad), in New thread and in a thread alike: one popover for the model, the thinking level and the speed. A search on top spans every
// harness; the rail at the left is Recent, then each harness; the list is the harness's models by provider, ending in
// "Sign in to another provider…"; Thinking and Speed are pinned under it. Plain values in; what a pick does is the caller's.

/// One place in the rail: Recent or a harness, with a search's count, or "Sign in" while it has no model.
public struct SHHarnessRailItem: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var count: Int?
    public var signIn: Bool

    public init(id: String, title: String, count: Int? = nil, signIn: Bool = false) {
        self.id = id
        self.title = title
        self.count = count
        self.signIn = signIn
    }
}

/// A model's row: its name in mono, a bolt when it offers Fast, its context size, a check on the current one.
public struct SHHarnessModelRow: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var note: String?
    public var fast: Bool
    public var isCurrent: Bool
    /// What VoiceOver names it: the model's whole id ("anthropic/claude-opus-5"), as its tooltip shows it.
    public var name: String

    public init(id: String, title: String, note: String? = nil, fast: Bool = false, isCurrent: Bool = false, name: String? = nil) {
        self.name = name ?? id
        self.id = id
        self.title = title
        self.note = note
        self.fast = fast
        self.isCurrent = isCurrent
    }
}

public struct SHHarnessModelSection: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var rows: [SHHarnessModelRow]

    public init(id: String, title: String, rows: [SHHarnessModelRow]) {
        self.id = id
        self.title = title
        self.rows = rows
    }
}

/// What a harness with nothing signed in says (PickerMacEmpty), and its one action.
public struct SHHarnessEmpty: Equatable, Sendable {
    public var title: String
    public var message: String
    public var action: String

    public init(title: String, message: String, action: String) {
        self.title = title
        self.message = message
        self.action = action
    }
}

/// The picker's sizes: the Mac's (PickerMac), and the iPad's touch ones (PickerIPad).
public enum SHHarnessPickerMetrics {
    static func preferredHeight(tabs: Int, rows: Int, empty: Bool, settings: Int, reset: Bool) -> CGFloat {
        let rail = CGFloat(tabs) * railItemHeight + 2 * railInset + SH.Space.s
        let list = searchHeight + CGFloat(empty ? 3 : max(1, rows)) * rowHeight + 2 * listInset
        let footer = settings == 0 ? 0 : settingsInsets.top + settingsInsets.bottom
            + CGFloat(settings) * segmentHeight + CGFloat(settings - 1) * settingsGap
        return min(bodyHeight, max(rail, list) + footer + (reset ? rowHeight : 0))
    }

    #if os(macOS)
    public static let width: CGFloat = 540
    public static let bodyHeight: CGFloat = 372
    public static let searchHeight: CGFloat = 38
    /// The least room a picker opens into on its anchor's side before it takes the other side's: the search, a few rows, Thinking
    /// and Speed.
    public static let leastHeight: CGFloat = searchHeight + rowHeight * 8
    static let searchInset: CGFloat = 14
    static let searchSize: CGFloat = 13
    static let searchGlyph: CGFloat = 12
    static let railWidth: CGFloat = 56
    static let railInset: CGFloat = SH.Space.s
    static let railItemHeight: CGFloat = 40
    static let railRadius: CGFloat = SH.Radius.s
    static let listInset: CGFloat = SH.Space.s
    static let rowHeight: CGFloat = SHComposerMetrics.menuRowHeight
    static let rowRadius: CGFloat = SH.Radius.s
    static let headerTop: CGFloat = 0
    static let checkWidth: CGFloat = SHComposerMetrics.modelCheckWidth
    static let checkSize: CGFloat = 10
    static let boltSize: CGFloat = 9
    static let chevronSize: CGFloat = 9
    static let idSize: CGFloat = SHComposerMetrics.modelIdSize
    static let settingsInsets = EdgeInsets(top: SH.Space.m, leading: 14, bottom: SH.Space.m, trailing: 10)
    static let settingsGap: CGFloat = SH.Space.s
    static let settingsLabelWidth: CGFloat = 58
    /// A segment answers over the desktop's 24pt; its card is drawn 22pt, 2pt in from the track's edge (`hp-segs`).
    static let segmentHeight: CGFloat = SH.Height.controlS
    public static let segmentTrackPadding: CGFloat = 1
    static let segmentCardInset: CGFloat = 1
    static let segmentTrackRadius: CGFloat = SH.Radius.m
    static let segmentRadius: CGFloat = 6
    static let segmentSize: CGFloat = 12.5
    static let emptyInsets = EdgeInsets(top: 14, leading: SH.Space.l, bottom: 14, trailing: SH.Space.l)
    static let messageSize: CGFloat = 12.5
    static let messageLine: CGFloat = 18
    #else
    public static let width: CGFloat = 560
    public static let bodyHeight: CGFloat = 388
    public static let searchHeight: CGFloat = 52
    static let searchInset: CGFloat = SH.Space.xl
    static let searchSize: CGFloat = 15
    static let searchGlyph: CGFloat = 15
    static let railWidth: CGFloat = 60
    static let railInset: CGFloat = SH.Space.m
    static let railItemHeight: CGFloat = SH.Height.touch
    static let railRadius: CGFloat = SH.Radius.m
    static let listInset: CGFloat = SH.Space.m
    static let rowHeight: CGFloat = SH.Height.touch
    static let rowRadius: CGFloat = SH.Radius.m
    static let headerTop: CGFloat = SH.Space.m
    static let checkWidth: CGFloat = 18
    static let checkSize: CGFloat = 13
    static let boltSize: CGFloat = 11
    static let chevronSize: CGFloat = 11
    static let idSize: CGFloat = 15
    static let settingsInsets = EdgeInsets(top: SH.Space.l, leading: SH.Space.xl, bottom: 14, trailing: SH.Space.xl)
    static let settingsGap: CGFloat = 10
    static let settingsLabelWidth: CGFloat = 72
    static let segmentHeight: CGFloat = 32
    public static let segmentTrackPadding: CGFloat = SH.Space.xxs
    static let segmentCardInset: CGFloat = 0
    static let segmentTrackRadius: CGFloat = 18
    static let segmentRadius: CGFloat = 16
    static let segmentSize: CGFloat = 15
    static let emptyInsets = EdgeInsets(top: SH.Space.xl, leading: SH.Space.l, bottom: SH.Space.xl, trailing: SH.Space.l)
    static let messageSize: CGFloat = 15
    static let messageLine: CGFloat = 22
    #endif
}

/// The list as it scrolls: section headers, model rows and the closing sign-in row, flattened once per input.
struct SHHarnessListItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case header(String)
        case model(SHHarnessModelRow)
        case signIn(String)
    }

    let id: String
    let kind: Kind
    var source: String? = nil

    var selectable: Bool {
        if case .header = kind { return false }
        return true
    }
}

/// Where ⇥ has put the keys: the list (↑↓ ↩), or a segmented row (←→ change it).
enum SHHarnessPickerZone: Equatable { case list, thinking, speed }

/// The popover. The search field keeps the keyboard: typing searches, ↑↓ move, ↩ picks, ←/→ switch harness while the search is
/// empty, ⇥ moves to Thinking and Speed (where ←/→ change them), Esc clears the search, then closes.
public struct SHHarnessModelPicker: View {
    @Binding var query: String
    let rail: [SHHarnessRailItem]
    /// The rail's place showing; nil while a search spans them all.
    let tab: String?
    let sections: [SHHarnessModelSection]
    /// The harness showing has nothing signed in.
    let empty: SHHarnessEmpty?
    /// The list's last row (a harness's models, no search): "Sign in to another provider…".
    let signIn: String?
    let loading: Bool
    let thinking: [SHThinkingOption]
    let currentThinking: String?
    let speeds: [SHSpeedOption]
    let currentSpeed: String
    var modelEnabled = true
    var thinkingEnabled = true
    var speedEnabled = true
    let shortcut: String?
    let maxHeight: CGFloat?
    let chooseTab: (String) -> Void
    let chooseModel: (String) -> Void
    let openSettings: () -> Void
    let chooseThinking: (String) -> Void
    let chooseSpeed: (String) -> Void
    let close: () -> Void
    let items: [SHHarnessListItem]

    /// The row ↑↓ or the pointer lit; nil lights the opening one (`opening`), so opening draws each row once.
    @State private var highlighted: String?
    @State private var zone = SHHarnessPickerZone.list
    /// The row the pointer just highlighted, until the highlight's change is seen (it never scrolls the list).
    @State private var pointed: String?
    /// Holds the list at its top while the popover grows in (`SHMenuListStartsAtTop`).
    @State private var listMotion = SHMenuListMotion()
    /// What a row's click does, as of this drawing: a row that did not change keeps its first closure, so it calls through here.
    @State private var actions = SHHarnessPickerActions()
    @FocusState private var searching: Bool

    static let settingsID = "#settings"
    static let signInID = "#sign-in"
    static let loadingID = "#loading"

    public init(query: Binding<String>, rail: [SHHarnessRailItem], tab: String?, sections: [SHHarnessModelSection],
                empty: SHHarnessEmpty? = nil, signIn: String? = nil, loading: Bool = false,
                thinking: [SHThinkingOption], currentThinking: String?, speeds: [SHSpeedOption], currentSpeed: String,
                modelEnabled: Bool = true, thinkingEnabled: Bool = true, speedEnabled: Bool = true,
                shortcut: String? = nil, maxHeight: CGFloat? = nil,
                chooseTab: @escaping (String) -> Void, chooseModel: @escaping (String) -> Void, openSettings: @escaping () -> Void,
                chooseThinking: @escaping (String) -> Void, chooseSpeed: @escaping (String) -> Void, close: @escaping () -> Void) {
        _query = query
        self.rail = rail
        self.tab = tab
        self.sections = sections
        self.empty = empty
        self.signIn = signIn
        self.loading = loading
        self.thinking = thinking
        self.currentThinking = currentThinking
        self.speeds = speeds
        self.currentSpeed = currentSpeed
        self.modelEnabled = modelEnabled
        self.thinkingEnabled = thinkingEnabled
        self.speedEnabled = speedEnabled
        self.shortcut = shortcut
        self.maxHeight = maxHeight
        self.chooseTab = chooseTab
        self.chooseModel = chooseModel
        self.openSettings = openSettings
        self.chooseThinking = chooseThinking
        self.chooseSpeed = chooseSpeed
        self.close = close
        items = Self.items(sections, signIn: query.wrappedValue.isEmpty ? signIn : nil, recent: tab == "recent")
    }

    static func items(_ sections: [SHHarnessModelSection], signIn: String?, recent: Bool = false) -> [SHHarnessListItem] {
        var items: [SHHarnessListItem] = []
        for section in sections where !section.rows.isEmpty {
            if !recent { items.append(SHHarnessListItem(id: "#" + section.id, kind: .header(section.title))) }
            for row in section.rows {
                items.append(SHHarnessListItem(id: section.id + "/" + row.id, kind: .model(row), source: recent ? section.title : nil))
            }
        }
        if let signIn { items.append(SHHarnessListItem(id: signInID, kind: .signIn(signIn))) }
        return items
    }

    /// The empty harness's page shows (no search): no list, and no Thinking or Speed.
    private var showsEmpty: Bool { empty != nil && query.isEmpty }
    private var showsThinking: Bool { !thinking.isEmpty && !showsEmpty }
    private var showsSpeed: Bool { !speeds.isEmpty && !showsEmpty }

    /// What ↑↓ step through, top to bottom.
    private var stops: [String] { showsEmpty ? [Self.settingsID] : items.filter(\.selectable).map(\.id) }

    /// The row to light first: the current model, else the first.
    private var opening: String? {
        if showsEmpty { return Self.settingsID }
        if query.isEmpty, let current = items.first(where: { if case .model(let row) = $0.kind { row.isCurrent } else { false } }) {
            return current.id
        }
        return stops.first
    }

    /// The lit row.
    private var lit: String? { highlighted ?? opening }

    private var tabs: [SHHarnessRailItem] { rail.filter { $0.id != "reset" } }
    private var reset: SHHarnessRailItem? { rail.first { $0.id == "reset" } }

    private var bodyHeight: CGFloat {
        let room = (maxHeight ?? .infinity) - SHHarnessPickerMetrics.searchHeight
        let height = SHHarnessPickerMetrics.preferredHeight(tabs: tabs.count, rows: items.count, empty: showsEmpty,
                                                            settings: [showsThinking, showsSpeed].filter { $0 }.count, reset: reset != nil)
        return max(SHHarnessPickerMetrics.rowHeight * 4, min(height, room))
    }

    public var body: some View {
        let sh = Color.sh
        let _ = actions.update(chooseModel: chooseModel, openSettings: openSettings, modelEnabled: modelEnabled)
        VStack(spacing: 0) {
            searchRow
            VStack(spacing: 0) {
                if let reset {
                    Button(reset.title) { chooseTab(reset.id) }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, minHeight: SHHarnessPickerMetrics.rowHeight, alignment: .leading)
                        .padding(.horizontal, SH.Space.l)
                    SHHairline()
                }
                HStack(spacing: 0) {
                    SHHarnessRail(items: tabs, selected: tab, choose: chooseTab)
                    SHHairline(.vertical)
                    VStack(spacing: 0) {
                        if let selected = tabs.first(where: { $0.id == tab }) {
                            Text(selected.title).font(.sh(.ui, weight: .medium)).foregroundStyle(sh.textPrimary)
                                .frame(maxWidth: .infinity, minHeight: SHHarnessPickerMetrics.searchHeight, alignment: .leading)
                                .padding(.horizontal, SH.Space.l)
                                .accessibilityAddTraits(.isHeader)
                            SHHairline()
                        }
                        if showsEmpty, let empty {
                            ScrollView { emptyPage(empty) }.scrollBounceBehavior(.basedOnSize)
                        } else {
                            list
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                if showsThinking || showsSpeed {
                    SHHairline()
                    settingsRows
                }
            }
            #if os(macOS)
            // A definite height (the composer passes the room it has): the lazy list builds its rows once, for one viewport.
            .frame(height: bodyHeight)
            #else
            // Its board height, or less where the room under its anchor is less (an iPad popover over the keyboard).
            .frame(idealHeight: bodyHeight, maxHeight: bodyHeight)
            #endif
        }
        // The board's width, or narrower when that is all the room offered (a composer beside a docked pane).
        .frame(idealWidth: SHHarnessPickerMetrics.width, maxWidth: SHHarnessPickerMetrics.width)
        .background(sh.bgRaised)
        .shPopover()
        .task {
            // On the Mac typing searches at once. Touch leaves the keyboard down until the search is tapped: it would cover the list.
            #if os(macOS)
            // The picker can replace a focused menu: let its focus release finish before claiming the search field.
            await Task.yield()
            guard !Task.isCancelled else { return }
            searching = true
            #endif
        }
        .onChange(of: tab) { _, _ in highlighted = nil; zone = .list }
        .onChange(of: query) { _, _ in highlighted = nil; zone = .list }
        .onChange(of: items) { _, _ in if let highlighted, !stops.contains(highlighted) { self.highlighted = nil } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(rail.contains { $0.id == "reset" } ? "Choose model" : "Model, thinking and speed")
    }

    // MARK: Search

    private var searchRow: some View {
        let sh = Color.sh
        return HStack(spacing: SH.Space.m) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: SHHarnessPickerMetrics.searchGlyph, weight: .medium))
                .foregroundStyle(sh.textTertiary)
                .accessibilityHidden(true)
            TextField(text: $query, prompt: Text("Search models").foregroundStyle(sh.textTertiary)) { Text("Search models") }
                .textFieldStyle(.plain)
                .font(.shSans(SHHarnessPickerMetrics.searchSize))
                .foregroundStyle(sh.textPrimary)
                .focused($searching)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onKeyPress(.downArrow) { vertical(1); return .handled }
                .onKeyPress(.upArrow) { vertical(-1); return .handled }
                .onKeyPress(.leftArrow) { horizontal(-1) }
                .onKeyPress(.rightArrow) { horizontal(1) }
                .onKeyPress(.return) { pick(); return .handled }
                .onKeyPress(keys: [.tab]) { press in
                    cycle(press.modifiers.contains(.shift) ? -1 : 1)
                    return .handled
                }
                .onKeyPress(.escape) {
                    if query.isEmpty { close() } else { query = "" }
                    return .handled
                }
                .accessibilityLabel("Search models")
            if let shortcut {
                Text(shortcut).font(.sh(.caption)).foregroundStyle(sh.textTertiary).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, SHHarnessPickerMetrics.searchInset)
        .frame(height: SHHarnessPickerMetrics.searchHeight)
        .overlay(alignment: .bottom) { SHHairline() }
    }

    // MARK: List

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if loading && items.filter(\.selectable).isEmpty {
                        SHBusyLabel("Loading models…")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, SH.Space.m)
                            .frame(height: SHHarnessPickerMetrics.rowHeight)
                            .id(Self.loadingID)
                    } else if items.isEmpty {
                        Text(query.isEmpty ? "No recent models" : "No matching models").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .padding(.horizontal, SH.Space.m)
                            .frame(height: SHHarnessPickerMetrics.rowHeight)
                    }
                    ForEach(items) { item in
                        SHHarnessListRow(item: item, highlighted: zone == .list && item.id == lit, enabled: modelEnabled,
                                         choose: { [actions] in actions.choose(item) }, hover: {
                                             guard lit != item.id else { return }
                                             pointed = item.id
                                             highlighted = item.id
                                         })
                            .equatable()
                    }
                }
                .padding(.horizontal, SHHarnessPickerMetrics.listInset)
            }
            .scrollBounceBehavior(.basedOnSize)
            .modifier(SHMenuListStartsAtTop(top: items.first?.id, proxy: proxy, list: listMotion))
            // Outside the scroll view, as the menus' lists have it: the first row's top is the list's top.
            .padding(.vertical, SHHarnessPickerMetrics.listInset)
            .frame(maxHeight: .infinity)
            .onChange(of: highlighted) { _, id in
                defer { pointed = nil }
                guard let id, id != pointed else { return }
                listMotion.moved = true
                proxy.scrollTo(id)
            }
        }
    }

    private func emptyPage(_ empty: SHHarnessEmpty) -> some View {
        let sh = Color.sh
        let lit = zone == .list && self.lit == Self.settingsID
        return VStack(alignment: .leading, spacing: SH.Space.s) {
            Text(empty.message)
                .font(.shSans(SHHarnessPickerMetrics.messageSize))
                .lineSpacing(SHHarnessPickerMetrics.messageLine - SHHarnessPickerMetrics.messageSize * 1.2)
                .foregroundStyle(sh.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(empty.action)
                .font(.sh(.ui, weight: .medium))
                .foregroundStyle(sh.lanternText)
                .padding(.horizontal, SH.Space.m)
                .frame(height: SHHarnessPickerMetrics.railItemHeight)
                .background(lit ? sh.bgSelected : .clear, in: RoundedRectangle(cornerRadius: SHHarnessPickerMetrics.rowRadius))
                .contentShape(RoundedRectangle(cornerRadius: SHHarnessPickerMetrics.rowRadius))
                .onTapGesture(perform: openSettings)
                .onHover { if $0 { highlighted = Self.settingsID } }
                .padding(.horizontal, -SH.Space.m)
                .padding(.top, SH.Space.xs)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { openSettings() }
        }
        .padding(SHHarnessPickerMetrics.emptyInsets)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Thinking and Speed

    private var settingsRows: some View {
        VStack(spacing: SHHarnessPickerMetrics.settingsGap) {
            if showsThinking {
                SHHarnessSegmentRow(label: "Thinking", segments: thinking.map { SHModelSettingsSegment(id: $0.id, title: $0.title, note: $0.note) },
                                    current: currentThinking, focused: zone == .thinking, enabled: thinkingEnabled, choose: chooseThinking)
            }
            if showsSpeed {
                SHHarnessSegmentRow(label: "Speed", segments: speeds.map {
                    SHModelSettingsSegment(id: $0.id, title: $0.title, note: $0.detail, bolt: $0.boosted)
                }, current: currentSpeed, focused: zone == .speed, enabled: speedEnabled, choose: chooseSpeed)
            }
        }
        .padding(SHHarnessPickerMetrics.settingsInsets)
    }

    // MARK: Keys

    private func vertical(_ step: Int) {
        switch zone {
        case .list:
            let stops = stops
            guard !stops.isEmpty else { return }
            let index = lit.flatMap(stops.firstIndex(of:)) ?? (step > 0 ? -1 : stops.count)
            highlighted = stops[min(max(0, index + step), stops.count - 1)]
        case .thinking:
            if step > 0, showsSpeed { zone = .speed } else if step < 0 { zone = .list }
        case .speed:
            if step < 0 { zone = showsThinking ? .thinking : .list }
        }
    }

    private func horizontal(_ step: Int) -> KeyPress.Result {
        switch zone {
        case .thinking:
            if thinkingEnabled, let next = Self.neighbor(of: currentThinking, in: thinking.map(\.id), by: step) { chooseThinking(next) }
            return .handled
        case .speed:
            if speedEnabled, let next = Self.neighbor(of: currentSpeed, in: speeds.map(\.id), by: step) { chooseSpeed(next) }
            return .handled
        case .list:
            // With words typed, the arrows move the caret.
            guard query.isEmpty else { return .ignored }
            if let next = Self.neighbor(of: tab, in: rail.map(\.id).filter { $0 != "reset" }, by: step), next != tab { chooseTab(next) }
            return .handled
        }
    }

    static func neighbor(of current: String?, in ids: [String], by step: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else { return ids.first }
        return ids[min(max(0, index + step), ids.count - 1)]
    }

    private func cycle(_ step: Int) {
        let zones = [SHHarnessPickerZone.list] + (showsThinking ? [.thinking] : []) + (showsSpeed ? [.speed] : [])
        let index = zones.firstIndex(of: zone) ?? 0
        zone = zones[(index + step + zones.count) % zones.count]
    }

    private func pick() {
        guard zone == .list, let lit else { return }
        if lit == Self.settingsID { openSettings(); return }
        if let item = items.first(where: { $0.id == lit }) { choose(item) }
    }

    private func choose(_ item: SHHarnessListItem) { actions.choose(item) }
}

/// The picker's actions as of its latest drawing, read when a row is clicked: an equal row is not drawn again, so the closure it
/// was first given would act on what the caller knew then (a Project's level saved since). Bookkeeping, never drawn.
@MainActor final class SHHarnessPickerActions {
    private var chooseModel: (String) -> Void = { _ in }
    private var openSettings: () -> Void = {}
    private var modelEnabled = true

    func update(chooseModel: @escaping (String) -> Void, openSettings: @escaping () -> Void, modelEnabled: Bool) {
        self.chooseModel = chooseModel
        self.openSettings = openSettings
        self.modelEnabled = modelEnabled
    }

    func choose(_ item: SHHarnessListItem) {
        switch item.kind {
        case .header: break
        case .model(let row): if modelEnabled { chooseModel(row.id) }
        case .signIn: openSettings()
        }
    }
}

/// Shared by the popover and compact sheet. The list and rail scroll independently.
public struct SHHarnessRail: View {
    let items: [SHHarnessRailItem]
    let selected: String?
    let choose: (String) -> Void

    public init(items: [SHHarnessRailItem], selected: String?, choose: @escaping (String) -> Void) {
        self.items = items
        self.selected = selected
        self.choose = choose
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        SHHarnessRailButton(item: item, selected: item.id == selected) { choose(item.id) }
                            .padding(.bottom, item.id == "recent" ? SH.Space.s : 0)
                    }
                }
                .padding(SHHarnessPickerMetrics.railInset)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of: selected, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
        .frame(width: SHHarnessPickerMetrics.railWidth)
        .background(Color.sh.bgWindow)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Harnesses")
    }
}

struct SHHarnessRailButton: View {
    let item: SHHarnessRailItem
    let selected: Bool
    let choose: () -> Void
    @State private var hovering = false

    var body: some View {
        let sh = Color.sh
        let shape = RoundedRectangle(cornerRadius: SHHarnessPickerMetrics.railRadius)
        HStack(spacing: SH.Space.xxs) {
            mark.frame(width: 22, height: 22)
            if let count = item.count {
                Text("\(count)").font(.sh(.caption)).monospacedDigit().foregroundStyle(sh.textSecondary)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
        }
        .frame(maxWidth: .infinity, minHeight: SHHarnessPickerMetrics.railItemHeight)
        .overlay(alignment: .bottomTrailing) {
            if item.signIn && item.count == nil {
                Image(systemName: "key").font(.sh(.caption)).foregroundStyle(sh.textSecondary)
                    .background(sh.bgWindow, in: Circle())
            }
        }
        .background(selected ? sh.bgSelected : hovering ? sh.bgHover : .clear, in: shape)
        .contentShape(shape)
        .onTapGesture(perform: choose)
        .onHover { hovering = $0 }
        .help(item.signIn ? "\(item.title) · Sign in" : item.title)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityValue(item.signIn ? "Sign in" : item.count.map { "\($0) models" } ?? "")
        .accessibilityAction { choose() }
    }

    @ViewBuilder private var mark: some View {
        switch item.id {
        case "recent": Image(systemName: "clock")
        default:
            let id = String(item.id.dropFirst("harness:".count))
            if SHHarnessLogo.names[id] != nil {
                SHHarnessLogo(id: id)
                    .frame(width: id == "pi" ? 17 : 22, height: id == "pi" ? 17 : 22)
            } else {
                Text(item.title.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased())
                    .font(.sh(.ui, weight: .medium))
            }
        }
    }
}

public struct SHHarnessLogo: View {
    let id: String
    public init(id: String) { self.id = id }
    fileprivate static let names = ["pi": "pi-logo", "kestrel": "kestrel", "muse": "muse", "claude": "claude"]
    #if os(macOS)
    private static let logos: [String: NSImage] = names.compactMapValues { name in
        Bundle.module.url(forResource: name, withExtension: name == "claude" ? "png" : "svg", subdirectory: "Glyphs").flatMap(NSImage.init(contentsOf:))
    }

    #else
    private static let logos: [String: UIImage] = names.compactMapValues { name in
        Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Glyphs").flatMap { UIImage(contentsOfFile: $0.path) }
    }
    #endif

    public var body: some View {
        if let logo = Self.logos[id] {
            #if os(macOS)
            Image(nsImage: logo).renderingMode(.original).resizable().scaledToFit()
            #else
            Image(uiImage: logo).renderingMode(.original).resizable().scaledToFit()
            #endif
        } else {
            Image(systemName: "cpu")
        }
    }
}

/// One row of the list. Equatable on what it draws, so a highlight moving redraws the two rows it moves between.
struct SHHarnessListRow: View, Equatable {
    let item: SHHarnessListItem
    let highlighted: Bool
    let enabled: Bool
    let choose: () -> Void
    let hover: () -> Void

    static func == (a: Self, b: Self) -> Bool { a.item == b.item && a.highlighted == b.highlighted && a.enabled == b.enabled }

    var body: some View {
        let sh = Color.sh
        let M = SHHarnessPickerMetrics.self
        VStack(spacing: 0) {
            switch item.kind {
            case .header(let title):
                #if os(macOS)
                SHMenuHeader(title, inset: SH.Space.m)
                #else
                // The touch boards' quiet section title (`gt-sh quiet`): the provider in sentence case, not a mono label.
                Text(title).font(.sh(.ui, weight: .regular)).foregroundStyle(sh.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(EdgeInsets(top: M.headerTop + SH.Space.s, leading: SH.Space.m, bottom: SH.Space.xs, trailing: SH.Space.m))
                    .accessibilityAddTraits(.isHeader)
                #endif
            case .model(let row):
                SHMenuRow(highlighted: highlighted, padding: EdgeInsets(top: 0, leading: SH.Space.m, bottom: 0, trailing: SH.Space.m),
                          height: M.rowHeight, highlight: sh.bgSelected, radius: M.rowRadius, action: choose, onHover: hover) {
                    check(row.isCurrent)
                    Text(row.title).font(.shMono(M.idSize)).foregroundStyle(sh.textPrimary)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let source = item.source {
                        Text(source).font(.sh(.caption)).foregroundStyle(sh.textSecondary).lineLimit(1)
                    }
                    HStack(spacing: SH.Space.m) {
                        if row.fast {
                            SHGlyph.fastBolt.image.font(.system(size: M.boltSize, weight: .medium)).foregroundStyle(sh.textSecondary)
                        }
                        if let note = row.note { Text(note).font(.sh(.caption)).foregroundStyle(sh.textTertiary).monospacedDigit() }
                    }
                    .fixedSize()

                }
                .shEnabledOpacity(enabled)
                .help(row.name)
                .accessibilityLabel(row.name + (item.source.map { ", \($0)" } ?? "") + (row.isCurrent ? ", current" : "") + (row.fast ? ", offers Fast" : ""))
            case .signIn(let title):
                SHMenuRow(highlighted: highlighted, padding: EdgeInsets(top: 0, leading: SH.Space.m, bottom: 0, trailing: SH.Space.m),
                          height: M.rowHeight, highlight: sh.bgSelected, radius: M.rowRadius, action: choose, onHover: hover) {
                    #if os(macOS)
                    Color.clear.frame(width: M.checkWidth)
                    #endif
                    Text(title).font(.sh(.ui)).foregroundStyle(sh.textSecondary)
                        #if os(iOS)
                        .lineLimit(2).multilineTextAlignment(.leading)
                        #else
                        .lineLimit(1)
                        #endif
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").font(.system(size: M.chevronSize, weight: .semibold)).foregroundStyle(sh.textTertiary)
                        .accessibilityHidden(true)
                }
                .accessibilityLabel(title)
            }
        }
    }

    private func check(_ on: Bool) -> some View {
        Image(systemName: "checkmark").font(.system(size: SHHarnessPickerMetrics.checkSize, weight: .semibold))
            .foregroundStyle(Color.sh.lanternText)
            .frame(width: SHHarnessPickerMetrics.checkWidth)
            .opacity(on ? 1 : 0)
            .accessibilityHidden(true)
    }
}

/// Thinking or Speed under the list: the label, then a track of equal segments, the chosen one a lifted card (`hp-segs`).
/// Up to four segments share a row; more (all seven thinking levels) wrap onto balanced rows of the same track. A segment is no
/// `Button`, as no menu row is: the search field keeps the keyboard, and the whole segment answers a click.
struct SHHarnessSegmentRow: View {
    let label: String
    let segments: [SHModelSettingsSegment]
    let current: String?
    /// ⇥ put the keys here: the chosen segment wears the focus ring.
    let focused: Bool
    let enabled: Bool
    let choose: (String) -> Void

    var body: some View {
        let M = SHHarnessPickerMetrics.self
        let title = Text(label)
            .font(.shSans(M.segmentSize))
            .foregroundStyle(Color.sh.textSecondary)
            .frame(width: M.settingsLabelWidth, alignment: .leading)
            .accessibilityHidden(true)
        let row = HStack(spacing: 10) { title; track(columns: SHModelSettingsSegments.perRow) }
        #if os(macOS)
        row
        #else
        // A narrow popover can have less room beside the rail than a phone sheet.
        // Keep the full option names and move the label above the track, as the sheet does.
        ViewThatFits(in: .horizontal) {
            row
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                title
                track(columns: 2)
            }
        }
        #endif
    }

    private func track(columns: Int) -> some View {
        let M = SHHarnessPickerMetrics.self
        return VStack(spacing: SH.Space.xxs) {
            ForEach(SHModelSettingsSegments.rows(of: segments.count, perRow: columns), id: \.lowerBound) { range in
                HStack(spacing: 0) {
                    ForEach(range, id: \.self) { index in segment(index) }
                }
            }
        }
        .padding(M.segmentTrackPadding)
        .background(Color.sh.bgSelected, in: RoundedRectangle(cornerRadius: M.segmentTrackRadius))
        .shEnabledOpacity(enabled)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private func segment(_ index: Int) -> some View {
        let M = SHHarnessPickerMetrics.self
        let option = segments[index]
        let selected = option.id == current
        let shape = RoundedRectangle(cornerRadius: M.segmentRadius)
        return HStack(spacing: SH.Space.xs) {
            if option.bolt {
                SHGlyph.fastBolt.image.font(.system(size: SHHarnessPickerMetrics.boltSize, weight: .medium))
            }
            Text(option.title).lineLimit(1).fixedSize(horizontal: true, vertical: false)
        }
        .font(.shSans(M.segmentSize, selected ? .medium : .regular))
        #if os(iOS)
        .padding(.horizontal, SH.Space.s)
        #endif
        .foregroundStyle(selected ? Color.sh.textPrimary : Color.sh.textSecondary)
        .frame(maxWidth: .infinity).frame(height: M.segmentHeight)
        .background {
            // Every segment keeps its card and shows it while chosen: the tree never changes shape.
            Color.clear.shLift(shape, fill: .sh.bgRaised).padding(M.segmentCardInset).opacity(selected ? 1 : 0)
        }
        .overlay {
            if focused && selected { shape.strokeBorder(Color.sh.focusRing, lineWidth: 2).padding(M.segmentCardInset).allowsHitTesting(false) }
        }
        .contentShape(shape)
        .onTapGesture { if enabled { choose(option.id) } }
        .help(option.note ?? "")
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { if enabled { choose(option.id) } }
    }
}

#Preview("Harness model picker") {
    let rail = [SHHarnessRailItem(id: "recent", title: "Recent"), SHHarnessRailItem(id: "harness:pi", title: "Pi"),
                SHHarnessRailItem(id: "harness:kestrel", title: "Kestrel")]
    let sections = [
        SHHarnessModelSection(id: "openai", title: "OpenAI", rows: [
            SHHarnessModelRow(id: "kestrel:openai/gpt-6", title: "gpt-6", note: "400K", fast: true, isCurrent: true),
            SHHarnessModelRow(id: "kestrel:openai/gpt-6-mini", title: "gpt-6-mini", note: "400K"),
        ]),
        SHHarnessModelSection(id: "anthropic", title: "Anthropic", rows: [
            SHHarnessModelRow(id: "kestrel:anthropic/claude-opus-5", title: "claude-opus-5", note: "200K"),
        ]),
    ]
    let picker = SHHarnessModelPicker(
        query: .constant(""), rail: rail, tab: "harness:kestrel", sections: sections, signIn: "Sign in to another provider…",
        thinking: [SHThinkingOption(id: "low", title: "Low"), SHThinkingOption(id: "medium", title: "Medium"),
                   SHThinkingOption(id: "high", title: "High")], currentThinking: "medium",
        speeds: [SHSpeedOption(id: "standard", title: "Standard", detail: ""), SHSpeedOption(id: "fast", title: "Fast", detail: "", boosted: true)],
        currentSpeed: "standard", chooseTab: { _ in }, chooseModel: { _ in }, openSettings: {}, chooseThinking: { _ in },
        chooseSpeed: { _ in }, close: {})
    VStack(spacing: SH.Space.xl) {
        picker.environment(\.colorScheme, .light)
        picker.environment(\.colorScheme, .dark)
    }
    .padding(SH.Space.xl)
}
