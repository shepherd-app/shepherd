import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// A settings or form field chooses only a model. The empty value is the owner's reset action.
struct HarnessModelField: View {
    let title: String
    @Binding var selection: String
    let resetTitle: String
    let listing: ModelListing
    var imagesOnly = false
    /// A small job's model: only harnesses that can do it are offered. The label still names a saved model of another.
    var job: HarnessJob? = nil
    var explicitPi = false
    /// A subagent's model: helpers can't run on Antigravity.
    var forHelpers = false
    var hostID: UUID? = nil

    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.retryModelListing) private var retryListing
    @Environment(\.settingsColumn) private var inColumn
    @Environment(\.horizontalSizeClass) private var size
    @State private var picker = MobileHarnessPicker()
    @State private var presented = false

    private var label: String {
        guard !selection.isEmpty else { return resetTitle }
        let (engine, model) = AgentEngine.parse(selection)
        return HarnessModelPicker.name(of: engine) + " · " + (listing.name(of: selection) ?? ModelNames.shared.name(of: selection) ?? model)
    }

    static func choices(_ listing: ModelListing, imagesOnly: Bool, job: HarnessJob? = nil) -> HarnessModelPicker {
        let listing = job.map(listing.offering) ?? listing
        var available = listing.forNewThreads
        if imagesOnly { available.models = available.imageCapableModels }
        return HarnessModelPicker(listing: available, on: listing.pickerHarnesses)
    }

    private func choose(_ id: String) {
        presented = false
        selection = explicitPi && !id.isEmpty && AgentEngine.parse(id).engine == .pi ? "pi:" + id : id
    }

    private func openSettings(_ engine: AgentEngine) {
        presented = false
        let page = SettingsPage.harness(engine)
        if inColumn, ![.muse, .codex, .antigravity].contains(page) || hostID == nil { navigator.settingsSelection.page = page }
        else { navigator.open(.settings(page.route(host: hostID))) }
    }

    var body: some View {
        Button { presented = true } label: {
            SettingsMenuLabel(label, mono: !selection.isEmpty, wraps: true)
        }
        .accessibilityLabel(title)
        .accessibilityValue(label)
        .popover(isPresented: presentation(regular: true), arrowEdge: .top) { content(regular: true) }
        .sheet(isPresented: presentation(regular: false)) { content(regular: false) }
    }

    private func presentation(regular: Bool) -> Binding<Bool> {
        Binding(get: { presented && (size == .regular) == regular }, set: { presented = $0 })
    }

    @ViewBuilder private func content(regular: Bool) -> some View {
        let offered = Self.choices(listing, imagesOnly: imagesOnly, job: job)
        let choices = forHelpers ? offered.withoutHarness(.antigravity) : offered
        let current = selection.hasPrefix("pi:") ? String(selection.dropFirst(3)) : selection
        let settings = HarnessPickerSettings(thinking: [], currentThinking: nil, speeds: [], currentSpeed: "",
                                             chooseThinking: { _ in }, chooseSpeed: { _ in })
        if regular {
            HarnessModelPopover(picker: picker, models: choices, current: current, host: hostID, settings: settings,
                                choose: choose, openSettings: openSettings, retry: { await retryListing?() }, close: { presented = false },
                                resetTitle: resetTitle)
        } else {
            HarnessModelSheet(picker: picker, models: choices, current: current, host: hostID, settings: settings,
                              choose: choose, openSettings: openSettings, retry: { await retryListing?() }, resetTitle: resetTitle)
        }
    }
}

extension EnvironmentValues {
    /// Has the host a `HarnessModelField`'s listing came from ask for the lists that failed again, and reads the listing anew:
    /// set by the page that keeps the listing.
    @Entry var retryModelListing: (@MainActor () async -> Void)? = nil
}

extension MobileLayout {
    /// The compact model sheet uses 15pt mono names and 52pt rows.
    static let modelSheetNameSize: CGFloat = 15
    static let modelSheetRowHeight: CGFloat = 52
    static let modelSheetBoltSize: CGFloat = 11
}

/// An open picker's search, its harness and the lists it shows, derived again only when the query, the harness or the host's
/// models change (the Mac's `HarnessPickerState`). New thread's and a thread's alike.
@MainActor @Observable
final class MobileHarnessPicker {
    /// The picker on screen, for the screenshot fixtures' `prepare`.
    @ObservationIgnored static weak var active: MobileHarnessPicker?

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
    @ObservationIgnored private(set) var current: String?
    /// The host the picker's models are of: Recent is what threads there started with from this device.
    @ObservationIgnored var host: UUID?
    /// The list that failed is being asked for again, and which ask it is: opening the picker again leaves the last one behind.
    @ObservationIgnored private var retrying = false
    @ObservationIgnored private var attempt = 0

    func open(_ picker: HarnessModelPicker?, current: String?) {
        Self.active = self
        retrying = false
        attempt += 1
        self.picker = picker
        self.current = current.flatMap { $0.isEmpty ? nil : $0 }
        tab = picker?.openingTab(current: self.current) ?? .harness(.pi)
        if query.isEmpty { rebuild() } else { query = "" }
    }

    func update(_ picker: HarnessModelPicker?, current: String?) {
        let opening = self.picker == nil
        self.picker = picker
        self.current = current.flatMap { $0.isEmpty ? nil : $0 }
        if opening || !(picker?.tabs.contains(tab) ?? false) { tab = picker?.openingTab(current: self.current) ?? .harness(.pi) }
        rebuild()
    }

    func choose(tab id: String) {
        guard let next = Self.tab(id), next != tab || !query.isEmpty else { return }
        tab = next
        if query.isEmpty { rebuild() } else { query = "" }
    }

    /// Asks for the list that couldn't be read again: its action is off until `ask`, which updates the models, ends.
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

    var settingsEngine: AgentEngine {
        if case .harness(let engine) = tab { return engine }
        return .pi
    }

    var tabID: String { Self.id(tab) }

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
        // Recent is the models new threads on the host started with from this device, newest first.
        let recent = LastNewThreadModel.recent(host: host)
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
            let words = picker.emptyWords(engine)
            empty = picker.failedToLoad(engine)
                ? SHHarnessEmpty(title: name, message: HarnessModelPicker.failedMessage, action: HarnessModelPicker.retryTitle, retries: true,
                                 busy: retrying, keepsSettings: current.map { AgentEngine.parse($0).engine } == engine)
                : SHHarnessEmpty(title: words.title, message: words.message,
                                 action: HarnessModelPicker.settingsTitle(name))
            signIn = nil
        } else {
            empty = nil
            if case .harness(let engine) = tab, ![.muse, .codex, .antigravity].contains(engine), query.isEmpty { signIn = HarnessModelPicker.signInRow } else { signIn = nil }
        }
    }
}

/// Thinking and Speed as a picker offers them for its model, and what a choice does: New thread's draft, or a thread's agent.
struct HarnessPickerSettings {
    var thinking: [SHThinkingOption]
    var currentThinking: String?
    var speeds: [SHSpeedOption]
    var currentSpeed: String
    /// A thread whose agent is offline takes no change: the segments show, dimmed.
    var enabled = true
    var chooseThinking: (String) -> Void
    var chooseSpeed: (String) -> Void
}

/// The iPad's model popover (PickerIPad): the Mac's picker at touch sizes, under its chip. New thread's and a thread's: a pick is the
/// caller's (`choose` passes the model as listed).
struct HarnessModelPopover: View {
    @Bindable var picker: MobileHarnessPicker
    let models: HarnessModelPicker?
    let current: String?
    let host: UUID?
    let settings: HarnessPickerSettings
    var modelEnabled = true
    let choose: (String) -> Void
    let openSettings: (AgentEngine) -> Void
    /// Has the host ask for a list that failed again; the answer comes as `models`.
    let retry: @MainActor () async -> Void
    let close: () -> Void
    var resetTitle: String? = nil
    /// What a button of New thread's notice does (`MobileHarnessPicker.notice`).
    var act: (NewThreadReadiness.Action) -> Void = { _ in }

    private var rail: [SHHarnessRailItem] {
        guard let resetTitle, !picker.rail.isEmpty else { return picker.rail }
        var items = picker.rail
        items.insert(.init(id: "reset", title: resetTitle), at: 1)
        return items
    }

    var body: some View {
        SHHarnessModelPicker(
            query: $picker.query, rail: rail, tab: picker.query.isEmpty ? picker.tabID : nil, sections: picker.sections,
            empty: picker.empty, signIn: picker.signIn, failure: picker.failure, notice: picker.notice,
            actOnNotice: { if picker.noticeActions.indices.contains($0) { act(picker.noticeActions[$0]) } }, loading: picker.loading,
            thinking: settings.thinking, currentThinking: settings.currentThinking,
            speeds: settings.speeds, currentSpeed: settings.currentSpeed,
            modelEnabled: modelEnabled, thinkingEnabled: settings.enabled, speedEnabled: settings.enabled,
            chooseTab: { if $0 == "reset" { choose("") } else { picker.choose(tab: $0) } }, chooseModel: choose,
            openSettings: { openSettings(picker.settingsEngine) },
            chooseThinking: settings.chooseThinking, chooseSpeed: settings.chooseSpeed, close: close,
            retry: { Task { await picker.retry(retry) } })
            .onAppear {
                picker.host = host
                picker.open(models, current: current)
            }
            .onChange(of: models) { _, models in picker.update(models, current: current) }
    }
}

/// New thread's popover on iPad: its draft's models, Thinking and Speed.
struct NewThreadModelPopover: View {
    let model: NewThreadModel
    let picker: MobileHarnessPicker

    var body: some View {
        HarnessModelPopover(picker: picker, models: model.shownPicker, current: model.pickerCurrent, host: model.hostID,
                            settings: NewThreadPickerSettings.settings(model),
                            choose: { id in
                                model.setModel(id)
                                model.panel = nil
                            },
                            openSettings: { model.openSettings($0) }, retry: { await model.retryModels() },
                            close: { model.panel = nil }, act: { model.act(on: $0) })
    }
}

/// Thinking and Speed as the picker offers them for the chosen model.
enum NewThreadPickerSettings {
    @MainActor static func thinking(_ model: NewThreadModel) -> [SHThinkingOption] {
        guard model.offersThinking else { return [] }
        return NativeThinkingLevel.levels(model.thinkingLevels.map(\.rawValue)).map { SHThinkingOption(id: $0.id, title: $0.title, note: $0.note) }
    }

    @MainActor static func speeds(_ model: NewThreadModel) -> [SHSpeedOption] {
        guard model.speedOffered else { return [] }
        return model.serviceTiers.map { SHSpeedOption(id: $0.rawValue, title: $0.title, detail: $0.summary, boosted: $0 != .standard) }
    }

    @MainActor static func settings(_ model: NewThreadModel) -> HarnessPickerSettings {
        HarnessPickerSettings(thinking: thinking(model), currentThinking: model.offersThinking ? model.thinking.rawValue : nil,
                              speeds: speeds(model), currentSpeed: model.defaults.serviceTier.rawValue,
                              chooseThinking: { id in if let level = ThinkingLevel(rawValue: id) { model.setThinking(level) } },
                              chooseSpeed: { id in if let tier = ServiceTier(rawValue: id) { model.setServiceTier(tier) } })
    }
}

extension NewThreadModel {
    /// The chosen model as the picker checks it: the one chosen, else the default of a host that doesn't say what can run.
    var pickerCurrent: String? { defaults.model.isEmpty ? (models?.harnessProblems == nil ? hostDefaultModel : nil) : defaults.model }

    /// The host's models with the form's own, when that can't run, and why.
    var shownPicker: HarnessModelPicker? { harnessPicker?.keeping(defaults.model, readiness: readiness) }
}

/// New thread's sheet on iPhone: its draft's models, Thinking and Speed.
struct NewThreadModelSheet: View {
    let model: NewThreadModel
    let picker: MobileHarnessPicker

    var body: some View {
        HarnessModelSheet(picker: picker, models: model.shownPicker, current: model.pickerCurrent, host: model.hostID,
                          settings: NewThreadPickerSettings.settings(model),
                          choose: { id in
                              model.setModel(id)
                              model.panel = nil
                          },
                          openSettings: { model.openSettings($0) }, retry: { await model.retryModels() }, act: { model.act(on: $0) })
    }
}

/// Compact layouts use the same logo rail as the popover, with touch-sized rows.
struct HarnessModelSheet: View {
    @Bindable var picker: MobileHarnessPicker
    let models: HarnessModelPicker?
    let current: String?
    let host: UUID?
    let settings: HarnessPickerSettings
    var modelEnabled = true
    let choose: (String) -> Void
    let openSettings: (AgentEngine) -> Void
    /// As the popover's.
    let retry: @MainActor () async -> Void
    var resetTitle: String? = nil
    /// As the popover's.
    var act: (NewThreadReadiness.Action) -> Void = { _ in }
    @FocusState private var searching: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: SH.Space.m) {
                SHTouchSearchField("Search models", text: $picker.query, focus: $searching)
                Button("Done") { dismiss() }
            }
            // More at the top, to clear the sheet's grabber.
            .padding(EdgeInsets(top: SH.Space.xxl, leading: SH.Space.l, bottom: SH.Space.l, trailing: SH.Space.l))
            if let resetTitle {
                Button(resetTitle) { choose("") }
                    .frame(maxWidth: .infinity, minHeight: SH.Height.touch, alignment: .leading)
                    .padding(.horizontal, SH.Space.l)
            }
            sheetRule
            if picker.rail.isEmpty, let notice = picker.notice {
                ScrollView { noticeView(notice) }
            } else {
            HStack(spacing: 0) {
                SHHarnessRail(items: picker.rail, selected: picker.query.isEmpty ? picker.tabID : nil) {
                    picker.choose(tab: $0)
                }
                SHHairline(.vertical)
                modelList
            }
            }
            if !settings.thinking.isEmpty || !settings.speeds.isEmpty, !short {
                sheetRule
                settingsRows
            }
        }
        // Only this sheet's search makes room for a keyboard. Presented while the one behind it is still coming up (New thread
        // focuses its prompt as it appears), the sheet kept that keyboard's inset after it had gone, leaving the list a sliver.
        .ignoresSafeArea(searching ? [] : .keyboard, edges: .bottom)
        .background(Color.sh.bgRaised)
        .presentationDetents(short ? [.height(280), .large] : [.fraction(0.65), .large])
        .onAppear {
            picker.host = host
            picker.open(models, current: current)
        }
        .onChange(of: models) { _, models in picker.update(models, current: current) }
    }

    /// An empty harness's page alone, with no Thinking or Speed of its own model under it.
    private var short: Bool { picker.query.isEmpty && picker.empty.map { !$0.keepsSettings } ?? false }

    /// A rule across the sheet, on past a trailing safe area (the closed Duo's) that the controls stay inside.
    private var sheetRule: some View {
        SHHairline().ignoresSafeArea(.container, edges: .trailing)
    }

    private var modelList: some View {
        VStack(spacing: 0) {
            if picker.query.isEmpty, let selected = picker.rail.first(where: { $0.id == picker.tabID }) {
                Text(selected.title).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: MobileLayout.modelSheetRowHeight, alignment: .leading)
                    .padding(.horizontal, SH.Space.l)
                    .accessibilityAddTraits(.isHeader)
                sheetRule
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if picker.query.isEmpty, let notice = picker.notice { noticeView(notice) }
                    if let empty = picker.query.isEmpty ? picker.empty : nil {
                        emptyCard(empty)
                    } else {
                        if picker.query.isEmpty, let failure = picker.failure { failureRow(failure) }
                        if picker.tabID == "recent" && picker.query.isEmpty {
                            // Keep Recent separate from the lazy provider list. A current model can
                            // appear in both; reusing its provider row loses the source subtitle.
                            VStack(spacing: 0) {
                                ForEach(picker.sections) { section in
                                    ForEach(section.rows) { row in self.row(row, source: section.title) }
                                }
                            }
                        } else {
                            ForEach(picker.sections) { section in
                                Text(section.title).shText(.caption).foregroundStyle(Color.sh.textSecondary)
                                    .padding(.horizontal, SH.Space.l).padding(.top, SH.Space.l)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(section.rows) { row in self.row(row) }
                            }
                        }
                        // Blank until the first list comes, rather than say there are none.
                        if picker.sections.isEmpty, !picker.loading {
                            Text(picker.query.isEmpty ? "No recent models" : "No model matches “\(picker.query)”.").shText(.caption).foregroundStyle(Color.sh.textTertiary)
                                .padding(.horizontal, SH.Space.s)
                        }
                        if let signIn = picker.signIn {
                            Button { openSettings(picker.settingsEngine) } label: {
                                HStack {
                                    Text(signIn).font(.sh(.ui, weight: .regular))
                                        .foregroundStyle(Color.sh.textSecondary)
                                    Spacer(minLength: SH.Space.m)
                                    NewThreadDisclosure()
                                }
                                .padding(.horizontal, SH.Space.l)
                                .frame(minHeight: MobileLayout.modelSheetRowHeight)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.shRow(selected: false, radius: 0))
                        }
                    }
                }
                .padding(.vertical, SH.Space.s)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .frame(maxWidth: .infinity)
    }

    private func noticeView(_ notice: SHHarnessNotice) -> some View {
        SHHarnessNoticeView(notice) { if picker.noticeActions.indices.contains($0) { act(picker.noticeActions[$0]) } }
            .padding(SH.Space.l)
    }

    private func row(_ row: SHHarnessModelRow, source: String? = nil) -> some View {
        Button { choose(row.id) } label: {
            HStack(spacing: SH.Space.m) {
                Image(systemName: "checkmark").font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.lanternText)
                    .opacity(row.isCurrent ? 1 : 0).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: SH.Space.xxs) {
                    Text(row.title).font(.shMono(MobileLayout.modelSheetNameSize)).foregroundStyle(row.unavailable ? Color.sh.textTertiary : Color.sh.textPrimary)
                        .lineLimit(2).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                    if let source { Text(source).shText(.caption).foregroundStyle(Color.sh.textSecondary) }
                }
                Spacer(minLength: 0)
                HStack(spacing: SH.Space.s) {
                    if row.fast {
                        SHGlyph.fastBolt.image.font(.system(size: MobileLayout.modelSheetBoltSize, weight: .medium))
                            .foregroundStyle(Color.sh.textTertiary)
                    }
                    if let note = row.note { Text(note).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary).monospacedDigit() }
                }
                .fixedSize()
            }
            .padding(.horizontal, SH.Space.l)
            .frame(minHeight: MobileLayout.modelSheetRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(selected: false, radius: 0))
        .disabled(!modelEnabled || row.unavailable)
        .accessibilityLabel(row.spoken + (source.map { ", \($0)" } ?? "") + (row.fast ? ", offers Fast" : "") + (row.note.map { ", \($0)" } ?? ""))
        .accessibilityAddTraits(row.isCurrent ? .isSelected : [])
    }

    /// The list couldn't be read again: over the models it had.
    private func failureRow(_ failure: SHHarnessEmpty) -> some View {
        HStack(spacing: SH.Space.m) {
            Text(failure.message).shText(.caption).foregroundStyle(Color.sh.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(failure.action) { Task { await picker.retry(retry) } }
                .foregroundStyle(failure.busy ? Color.sh.textTertiary : Color.sh.lanternText)
                .frame(minHeight: SH.Height.touch)
                .disabled(failure.busy)
        }
        .padding(.horizontal, SH.Space.l)
        .frame(minHeight: MobileLayout.modelSheetRowHeight)
    }

    private func emptyCard(_ empty: SHHarnessEmpty) -> some View {
        VStack(alignment: .leading, spacing: SH.Space.s) {
            // This sheet omits the empty title that distinguishes a rejection from logout.
            Text(picker.settingsEngine == .muse && !empty.retries ? "\(empty.title). \(empty.message)" : empty.message)
                .shText(.caption).foregroundStyle(Color.sh.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(empty.action) {
                if empty.retries { Task { await picker.retry(retry) } } else { openSettings(picker.settingsEngine) }
            }
            .foregroundStyle(empty.busy ? Color.sh.textTertiary : Color.sh.lanternText)
            .frame(minHeight: SH.Height.touch)
            .disabled(empty.busy)
        }
        .padding(SH.Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var settingsRows: some View {
        SHModelSheetControls(thinking: settings.thinking, currentThinking: settings.currentThinking,
                             speeds: settings.speeds, currentSpeed: settings.currentSpeed, enabled: settings.enabled,
                             chooseThinking: settings.chooseThinking, chooseSpeed: settings.chooseSpeed)
            .padding(.vertical, SH.Space.l)
            .padding(.horizontal, MobileLayout.gutter)
            .background(Color.sh.bgWindow)
    }
}
