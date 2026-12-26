import Foundation
import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import ShepherdSidebar

extension EnvironmentValues {
    /// The harness a thread runs on: a pick on it changes the model, a pick on another switches the thread's harness.
    @Entry var threadHarness: AgentEngine = .pi
    @Entry var threadModelHostID: UUID? = nil
    /// Another host's listing for its thread's picker, with every harness's models (`ModelListing.everyHarness`); nil for This
    /// Mac's threads, which read `modelPickerContext`, and for a conversation with its own catalog (a Project's).
    @Entry var threadModelListing: (@MainActor () async -> ModelListing?)? = nil
    /// This Mac's harnesses that are on, where Settings opens for each, and This Mac's listing with every harness's models.
    @Entry var modelPickerContext: ModelPickerContext? = nil
}

/// What a model picker reads from the app (`EnvironmentValues.modelPickerContext`). Equal on the harnesses: the actions are
/// the app's own, so a new value with the same harnesses redraws no composer.
struct ModelPickerContext: Equatable {
    static func == (a: Self, b: Self) -> Bool { a.harnesses == b.harnesses }

    /// Settings ▸ Harnesses' rows that are on, This Mac's.
    var harnesses: [HarnessModelPicker.Harness]
    /// Opens the selected harness’s Settings page.
    var openSettings: (AgentEngine, UUID?) -> Void
    /// This Mac's listing, with what New thread offers of each harness (`SessionServer.offeredModels`).
    var listing: () async -> ModelListing
    var remoteListing: (UUID) async -> ModelListing? = { _ in nil }
    /// A host's listing as last read (nil: This Mac's), for a picker's first frame (`RemoteHostStore.knownModels`).
    var known: (UUID?) -> ModelListing? = { _ in nil }
    /// `ShepherdViewModel.retryFailedModels`: the listing is read again after it.
    var retryFailed: (UUID?) async -> Void = { _ in }
}

extension ShepherdViewModel {
    /// This Mac's harnesses that are on, for a picker of This Mac's models, in the host's order (`SessionServer.offeredModels`).
    var harnessesOn: [HarnessModelPicker.Harness] {
        AgentEngine.byDefault(settings.harnessRows.filter(\.on).map {
            HarnessModelPicker.Harness(id: AgentEngine(rawValue: $0.id), name: $0.name)
        }, engine: \.id)
    }

    /// Settings ▸ Pi, or the harness's own page.
    func openHarnessSettings(_ engine: AgentEngine, hostID: UUID? = nil) {
        settingsSection = switch engine {
        case .muse: .muse
        case .claude: .claude
        case .codex: .codex
        case .antigravity: .antigravity
        case .kestrel: .kestrel
        default: .pi
        }
        harnessSettingsHostID = hostID != localHost?.id ? hostID : nil
        showSettings = true
    }

    var modelPickerContext: ModelPickerContext {
        ModelPickerContext(harnesses: harnessesOn, openSettings: { [weak self] in self?.openHarnessSettings($0, hostID: $1) },
                           listing: { [weak self] in await self?.modelListing() ?? ModelListing(models: [], defaultModel: nil) },
                           remoteListing: { [weak self] host in try? await self?.remoteHosts.listModels(hostID: host) },
                           known: { [weak self] in self?.remoteHosts.knownModels(hostID: $0) },
                           retryFailed: { [weak self] in await self?.retryFailedModels(hostID: $0) })
    }
}

/// Where a model picker hung from a page's card opens, and how tall it may be (New thread, New design): under the card, in the
/// room down to the page's bottom; over the card where that room is short of the picker's least height and there is more
/// above. A shorter window gives the picker less height: its list scrolls, Thinking and Speed stay on screen.
struct PickerRoom: Equatable {
    var below: CGFloat = .infinity
    var above: CGFloat = 0
    /// The card's height, which an opening above clears.
    var card: CGFloat = 0

    init() {}

    /// Measured from the card, in the page's coordinate space `space`.
    init(_ proxy: GeometryProxy, in space: String) {
        guard let page = proxy.bounds(of: .named(space)) else { return }
        let margin = AppLayout.menuGap + AppLayout.menuMargin
        card = proxy.size.height
        below = max(0, page.maxY - card - margin)
        above = max(0, -page.minY - margin)
    }

    var opensAbove: Bool { below < SHHarnessPickerMetrics.leastHeight && above > below }
    var maxHeight: CGFloat { opensAbove ? above : below }
}

extension View {
    /// Hangs a picker overlaid at the card's bottom 8pt under the card, or 8pt over it (`PickerRoom.opensAbove`).
    func pickerPlacement(_ room: PickerRoom) -> some View {
        alignmentGuide(.bottom) { room.opensAbove ? $0[.bottom] + AppLayout.menuGap + room.card : $0[.top] - AppLayout.menuGap }
    }
}

/// An open picker's search, the rail's place and the lists it shows, derived again only when the query, the place or the
/// models change, never while drawing.
@MainActor @Observable
final class HarnessPickerState {
    var query = "" {
        didSet { if query != oldValue { rebuild() } }
    }
    private(set) var tab: HarnessModelPicker.Tab = .harness(.pi)
    private(set) var rail: [SHHarnessRailItem] = []
    private(set) var sections: [SHHarnessModelSection] = []
    private(set) var empty: SHHarnessEmpty?
    private(set) var signIn: String?
    /// The harness showing lists what it had: its list couldn't be read just now.
    private(set) var failure: SHHarnessEmpty?
    /// Why New thread can't start on the model it holds, over that model's harness, and what the notice's buttons do. The picker is
    /// where another model is chosen, so it offers no button for that.
    private(set) var notice: SHHarnessNotice?
    @ObservationIgnored private(set) var noticeActions: [NewThreadReadiness.Action] = []
    private(set) var loading = true
    @ObservationIgnored private(set) var picker: HarnessModelPicker?
    @ObservationIgnored private var recent: [String] = []
    @ObservationIgnored private(set) var current: String?
    /// The list that failed is being asked for again, and which ask it is: opening the picker again leaves the last one behind.
    @ObservationIgnored private var retrying = false
    @ObservationIgnored private var attempt = 0

    init() {}

    init(_ picker: HarnessModelPicker?, recent: [String], current: String?) {
        open(picker, recent: recent, current: current)
    }

    /// The picker opens: a new search, on the current model's harness.
    // A refresh can briefly publish an empty or partial catalog while the popover is open.
    @ObservationIgnored private var requestedTab: HarnessModelPicker.Tab?

    func open(_ picker: HarnessModelPicker?, recent: [String], current: String?) {
        requestedTab = nil
        retrying = false
        attempt += 1
        self.picker = picker
        self.recent = recent
        self.current = current.flatMap { $0.isEmpty ? nil : $0 }
        tab = picker?.openingTab(current: self.current) ?? .harness(.pi)
        if query.isEmpty { rebuild() } else { query = "" }
    }

    /// The models arrived or changed while it is open; the place stays where it can.
    func update(_ picker: HarnessModelPicker?, current: String?) {
        let opening = self.picker == nil
        self.picker = picker
        self.current = current.flatMap { $0.isEmpty ? nil : $0 }
        if let requestedTab, picker?.tabs.contains(requestedTab) == true {
            tab = requestedTab
        } else if opening || !(picker?.tabs.contains(tab) ?? false) {
            tab = picker?.openingTab(current: self.current) ?? .harness(.pi)
        }
        rebuild()
    }

    func choose(tab id: String) {
        guard let next = Self.tab(id) else { return }
        requestedTab = next
        guard next != tab || !query.isEmpty else { return }
        tab = next
        if query.isEmpty { rebuild() } else { query = "" }
    }

    /// Asks for the list that couldn't be read again: its action is off until `ask`, which updates the picker, ends.
    func retry(_ ask: @MainActor () async -> Void) async {
        guard empty?.retries == true || failure != nil, !retrying else { return }
        attempt += 1
        let mine = attempt
        retrying = true
        rebuild()
        await ask()
        guard mine == attempt else { return }
        retrying = false
        rebuild()
    }

    /// The harness Settings opens for: the one showing, else the current model's.
    var settingsEngine: AgentEngine {
        if case .harness(let engine) = tab { return engine }
        return AgentEngine.parse(current ?? "").engine
    }

    static func id(_ tab: HarnessModelPicker.Tab) -> String {
        switch tab {
        case .recent: "recent"
        case .harness(let engine): "harness:" + engine.rawValue
        }
    }

    static func tab(_ id: String) -> HarnessModelPicker.Tab? {
        if id == "recent" { return .recent }
        guard id.hasPrefix("harness:") else { return nil }
        return .harness(AgentEngine(rawValue: String(id.dropFirst("harness:".count))))
    }

    private func rebuild() {
        guard let picker else {
            (rail, sections, empty, signIn, failure, notice, noticeActions, loading) = ([], [], nil, nil, nil, nil, [], true)
            return
        }
        loading = false
        rail = picker.rail(query: query).map {
            SHHarnessRailItem(id: Self.id($0.tab), title: $0.title, count: $0.count, signIn: $0.signIn, warning: $0.warning)
        }
        sections = picker.sections(tab: tab, query: query, recent: recent, current: current).map { section in
            SHHarnessModelSection(id: section.id, title: section.title, rows: section.rows.map {
                SHHarnessModelRow(id: $0.id, title: $0.title, note: $0.context, fast: $0.fast, isCurrent: $0.isCurrent,
                                  name: AgentEngine.parse($0.id).model, spoken: $0.name, unavailable: $0.unavailable)
            })
        }
        if let card = picker.card(on: tab) {
            noticeActions = card.actions.filter { $0 != .chooseModel && $0 != .chooseThinking }
            notice = SHHarnessNotice(title: card.title, message: card.message, actions: noticeActions.map(\.title))
            (failure, empty, signIn) = (nil, nil, nil)
            return
        }
        (notice, noticeActions) = (nil, [])
        if case .harness(let engine) = tab, picker.failedBeside(engine) {
            failure = SHHarnessEmpty(title: picker.name(of: engine), message: HarnessModelPicker.failedMessage,
                                     action: HarnessModelPicker.retryTitle, retries: true, busy: retrying)
        } else {
            failure = nil
        }
        if case .harness(let engine) = tab, !picker.offersModels(engine) {
            let name = picker.name(of: engine)
            empty = picker.failedToLoad(engine)
                ? SHHarnessEmpty(title: name, message: HarnessModelPicker.failedMessage, action: HarnessModelPicker.retryTitle, retries: true,
                                 busy: retrying, keepsSettings: current.map { AgentEngine.parse($0).engine } == engine)
                : SHHarnessEmpty(title: HarnessModelPicker.emptyTitle(name), message: HarnessModelPicker.emptyMessage(engine, name: name),
                                 action: HarnessModelPicker.settingsTitle(name))
            signIn = nil
        } else {
            empty = nil
            if case .harness(let engine) = tab, ![.muse, .codex, .antigravity].contains(engine), query.isEmpty { signIn = HarnessModelPicker.signInRow } else { signIn = nil }
        }
    }
}

/// The model picker over `SHHarnessModelPicker`, with the picker's chord in its search row. Equal while it shows the same
/// picker with the same Thinking and Speed: its search, place and lists reach it through the state's observation, so a
/// composer redraw for something else leaves it alone.
struct HarnessPicker: View, Equatable {
    @Bindable var state: HarnessPickerState
    var thinking: [SHThinkingOption]
    var currentThinking: String?
    var speeds: [SHSpeedOption]
    var currentSpeed: String
    var modelEnabled = true
    var thinkingEnabled = true
    var speedEnabled = true
    var maxHeight: CGFloat?
    var resetTitle: String? = nil
    let choose: (String) -> Void
    let chooseThinking: (String) -> Void
    let chooseSpeed: (String) -> Void
    let openSettings: (AgentEngine) -> Void
    let close: () -> Void
    /// What a button of New thread's notice does (`HarnessPickerState.notice`).
    var act: (NewThreadReadiness.Action) -> Void = { _ in }
    /// Has the host ask for a list that failed again, and gives the state what it answers.
    var retry: @MainActor () async -> Void = {}

    static func == (a: Self, b: Self) -> Bool {
        a.state === b.state && a.thinking == b.thinking && a.currentThinking == b.currentThinking && a.speeds == b.speeds
            && a.currentSpeed == b.currentSpeed && a.modelEnabled == b.modelEnabled && a.thinkingEnabled == b.thinkingEnabled
            && a.speedEnabled == b.speedEnabled && a.maxHeight == b.maxHeight && a.resetTitle == b.resetTitle
    }

    private var rail: [SHHarnessRailItem] {
        var items = state.rail
        if let resetTitle, !items.isEmpty {
            items.insert(SHHarnessRailItem(id: "reset", title: resetTitle), at: 1)
        }
        return items
    }

    var body: some View {
        SHHarnessModelPicker(
            query: $state.query, rail: rail, tab: state.query.isEmpty ? HarnessPickerState.id(state.tab) : nil,
            sections: state.sections, empty: state.empty, signIn: state.signIn, failure: state.failure,
            notice: state.notice, actOnNotice: { if state.noticeActions.indices.contains($0) { act(state.noticeActions[$0]) } }, loading: state.loading,
            thinking: thinking, currentThinking: currentThinking, speeds: speeds, currentSpeed: currentSpeed,
            modelEnabled: modelEnabled, thinkingEnabled: thinkingEnabled, speedEnabled: speedEnabled,
            shortcut: resetTitle == nil ? KeybindingsStore.shared.display(.modelPicker) : nil, maxHeight: maxHeight,
            chooseTab: { if $0 == "reset" { choose("") } else { state.choose(tab: $0) } }, chooseModel: choose,
            openSettings: { openSettings(state.settingsEngine) },
            chooseThinking: chooseThinking, chooseSpeed: chooseSpeed, close: close,
            retry: { Task { await state.retry(retry) } })
    }
}
