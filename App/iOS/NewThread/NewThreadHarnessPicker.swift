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
    var explicitPi = false
    var hostID: UUID? = nil

    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.settingsColumn) private var inColumn
    @Environment(\.horizontalSizeClass) private var size
    @State private var picker = MobileHarnessPicker()
    @State private var presented = false

    private var label: String {
        guard !selection.isEmpty else { return resetTitle }
        let (engine, model) = AgentEngine.parse(selection)
        return HarnessModelPicker.name(of: engine) + " · " + (listing.names?[engine.qualified(model)] ?? model)
    }

    static func choices(_ listing: ModelListing, imagesOnly: Bool) -> HarnessModelPicker {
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
        if inColumn, page != .muse || hostID == nil { navigator.settingsSelection.page = page }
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
        let choices = Self.choices(listing, imagesOnly: imagesOnly)
        let current = selection.hasPrefix("pi:") ? String(selection.dropFirst(3)) : selection
        let settings = HarnessPickerSettings(thinking: [], currentThinking: nil, speeds: [], currentSpeed: "",
                                             chooseThinking: { _ in }, chooseSpeed: { _ in })
        if regular {
            HarnessModelPopover(picker: picker, models: choices, current: current, host: hostID, settings: settings,
                                choose: choose, openSettings: openSettings, close: { presented = false }, resetTitle: resetTitle)
        } else {
            HarnessModelSheet(picker: picker, models: choices, current: current, host: hostID, settings: settings,
                              choose: choose, openSettings: openSettings, resetTitle: resetTitle)
        }
    }
}

extension MobileLayout {
    /// The phone's model sheet (PickerPhone): mono names at 15, 52pt rows, the harness tabs and the pinned settings' segments 36pt.
    static let modelSheetNameSize: CGFloat = 15
    static let modelSheetRowHeight: CGFloat = 52
    static let modelSheetSegmentHeight: CGFloat = 36
    static let modelSheetLabelSize: CGFloat = 13
    static let modelSheetBoltSize: CGFloat = 11
    /// The harness tabs are segments up to this many harnesses; past it, a menu.
    static let modelSheetMaxSegments = 4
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
    private(set) var loading = true
    @ObservationIgnored private(set) var picker: HarnessModelPicker?
    @ObservationIgnored private(set) var current: String?
    /// The host the picker's models are of: Recent is what threads there started with from this device.
    @ObservationIgnored var host: UUID?

    func open(_ picker: HarnessModelPicker?, current: String?) {
        Self.active = self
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
            (rail, sections, empty, signIn, loading) = ([], [], nil, nil, true)
            return
        }
        loading = false
        rail = picker.rail(query: query).map {
            SHHarnessRailItem(id: Self.id($0.tab), title: $0.title, count: $0.count, signIn: $0.signIn)
        }
        // Recent is the models new threads on the host started with from this device, newest first.
        let recent = LastNewThreadModel.recent(host: host)
        sections = picker.sections(tab: tab, query: query, recent: recent, current: current).map { section in
            SHHarnessModelSection(id: section.id, title: section.title, rows: section.rows.map {
                SHHarnessModelRow(id: $0.id, title: $0.title, note: $0.context, fast: $0.fast, isCurrent: $0.isCurrent,
                                  name: $0.name)
            })
        }
        if case .harness(let engine) = tab, !picker.offersModels(engine) {
            let name = picker.name(of: engine)
            empty = SHHarnessEmpty(title: HarnessModelPicker.emptyTitle(name), message: HarnessModelPicker.emptyMessage(engine, name: name),
                                   action: HarnessModelPicker.settingsTitle(name))
            signIn = nil
        } else {
            empty = nil
            if case .harness(let engine) = tab, engine != .muse, query.isEmpty { signIn = HarnessModelPicker.signInRow } else { signIn = nil }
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
    let close: () -> Void
    var resetTitle: String? = nil

    private var rail: [SHHarnessRailItem] {
        guard let resetTitle, !picker.rail.isEmpty else { return picker.rail }
        var items = picker.rail
        items.insert(.init(id: "reset", title: resetTitle), at: 1)
        return items
    }

    var body: some View {
        SHHarnessModelPicker(
            query: $picker.query, rail: rail, tab: picker.query.isEmpty ? picker.tabID : nil, sections: picker.sections,
            empty: picker.empty, signIn: picker.signIn, loading: picker.loading,
            thinking: settings.thinking, currentThinking: settings.currentThinking,
            speeds: settings.speeds, currentSpeed: settings.currentSpeed,
            modelEnabled: modelEnabled, thinkingEnabled: settings.enabled, speedEnabled: settings.enabled,
            chooseTab: { if $0 == "reset" { choose("") } else { picker.choose(tab: $0) } }, chooseModel: choose,
            openSettings: { openSettings(picker.settingsEngine) },
            chooseThinking: settings.chooseThinking, chooseSpeed: settings.chooseSpeed, close: close)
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
        HarnessModelPopover(picker: picker, models: model.harnessPicker, current: model.pickerCurrent, host: model.hostID,
                            settings: NewThreadPickerSettings.settings(model),
                            choose: { id in
                                model.setModel(id)
                                model.panel = nil
                            },
                            openSettings: { model.openSettings($0) }, close: { model.panel = nil })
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
    /// The chosen model as the picker checks it: the one chosen, else the host's default.
    var pickerCurrent: String? { defaults.model.isEmpty ? hostDefaultModel : defaults.model }
}

/// New thread's sheet on iPhone: its draft's models, Thinking and Speed.
struct NewThreadModelSheet: View {
    let model: NewThreadModel
    let picker: MobileHarnessPicker

    var body: some View {
        HarnessModelSheet(picker: picker, models: model.harnessPicker, current: model.pickerCurrent, host: model.hostID,
                          settings: NewThreadPickerSettings.settings(model),
                          choose: { id in
                              model.setModel(id)
                              model.panel = nil
                          },
                          openSettings: { model.openSettings($0) })
    }
}

/// The phone's model sheet (PickerPhone): a search, Recent and each harness as segments (a menu past four harnesses), the
/// harness's models by provider in cards, "Sign in to another provider", and Thinking and Speed pinned under the list. New
/// thread's and a thread's: a pick is the caller's (`choose` passes the model as listed).
struct HarnessModelSheet: View {
    @Bindable var picker: MobileHarnessPicker
    let models: HarnessModelPicker?
    let current: String?
    let host: UUID?
    let settings: HarnessPickerSettings
    var modelEnabled = true
    let choose: (String) -> Void
    let openSettings: (AgentEngine) -> Void
    var resetTitle: String? = nil
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: SH.Space.xl) {
                    VStack(spacing: SH.Space.l) {
                        SHTouchSearchField("Search models", text: $picker.query, focus: $searching)
                        harnesses
                        if let resetTitle {
                            Button(resetTitle) { choose("") }
                                .frame(maxWidth: .infinity, minHeight: MobileLayout.modelSheetSegmentHeight, alignment: .leading)
                                .padding(.horizontal, SH.Space.s)
                        }
                    }
                    if picker.loading {
                        SHBusyLabel("Loading models…").padding(.horizontal, SH.Space.s)
                    } else if let empty = picker.query.isEmpty ? picker.empty : nil {
                        emptyCard(empty)
                    } else {
                        ForEach(picker.sections) { section in
                            NewThreadSection(section.title) {
                                SHGroupCard(lazy: section.rows.count > 20) {
                                    ForEach(section.rows) { row in self.row(row) }
                                }
                            }
                        }
                        if !picker.query.isEmpty, picker.sections.isEmpty {
                            Text("No model matches “\(picker.query)”.").shText(.caption).foregroundStyle(Color.sh.textTertiary)
                                .padding(.horizontal, SH.Space.s)
                        }
                        if let signIn = picker.signIn {
                            SHGroupCard {
                                Button { openSettings(picker.settingsEngine) } label: {
                                    HStack {
                                        Text(signIn.replacingOccurrences(of: "…", with: "")).font(.sh(.ui, weight: .regular))
                                            .foregroundStyle(Color.sh.textPrimary)
                                        Spacer(minLength: SH.Space.m)
                                        NewThreadDisclosure()
                                    }
                                    .padding(.horizontal, SH.Space.xl)
                                    .frame(minHeight: MobileLayout.modelSheetRowHeight)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.shRow(selected: false, radius: 0))
                            }
                        }
                    }
                }
                .padding(.horizontal, MobileLayout.gutter)
                .padding(.vertical, SH.Space.l)
            }
            .scrollDismissesKeyboard(.interactively)
            if !settings.thinking.isEmpty || !settings.speeds.isEmpty, picker.empty == nil || !picker.query.isEmpty {
                SHHairline()
                settingsRows
            }
        }
        .background(Color.sh.bgWindow)
        .onAppear {
            picker.host = host
            picker.open(models, current: current)
        }
        .onChange(of: models) { _, models in picker.update(models, current: current) }
    }

    /// Recent and the harnesses, or a menu when the full names don't fit.
    @ViewBuilder private var harnesses: some View {
        let items = picker.rail
        let selected = picker.query.isEmpty ? picker.tabID : nil
        ViewThatFits(in: .horizontal) {
            if items.count - 1 <= MobileLayout.modelSheetMaxSegments {
                NewThreadSegments("Harness", selected: selected, options: items.map { ($0.id, $0.title + ($0.count.map { " \($0)" } ?? ""), false) }) {
                    picker.choose(tab: $0)
                }
            }
            Menu {
                Picker("Harness", selection: Binding(get: { selected ?? "" }, set: { picker.choose(tab: $0) })) {
                    ForEach(items) { item in Text(item.title + (item.signIn ? " · Sign in" : "")).tag(item.id) }
                }
            } label: {
                HStack(spacing: SH.Space.xs) {
                    Text(items.first { $0.id == selected }?.title ?? "Harness").font(.sh(.ui)).foregroundStyle(Color.sh.textPrimary)
                    Image(systemName: SHGlyph.popupChevrons.symbolName).font(.sh(.caption, weight: .semibold))
                        .foregroundStyle(Color.sh.textTertiary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, SH.Space.xl)
                .frame(maxWidth: .infinity, minHeight: MobileLayout.modelSheetSegmentHeight, alignment: .leading)
                .background(Color.sh.bgSelected, in: Capsule())
            }
            .accessibilityLabel("Harness, \(items.first { $0.id == selected }?.title ?? "none")")
        }
    }

    private func row(_ row: SHHarnessModelRow) -> some View {
        Button { choose(row.id) } label: {
            HStack(spacing: SH.Space.m) {
                Text(row.title).font(.shMono(MobileLayout.modelSheetNameSize)).foregroundStyle(Color.sh.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: SH.Space.m)
                HStack(spacing: SH.Space.s) {
                    if row.fast {
                        SHGlyph.fastBolt.image.font(.system(size: MobileLayout.modelSheetBoltSize, weight: .medium))
                            .foregroundStyle(Color.sh.textTertiary)
                    }
                    if let note = row.note { Text(note).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary).monospacedDigit() }
                }
                .fixedSize()
                if row.isCurrent {
                    Image(systemName: "checkmark").font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, SH.Space.xl)
            .frame(minHeight: MobileLayout.modelSheetRowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(selected: false, radius: 0))
        .disabled(!modelEnabled)
        .accessibilityLabel(row.title + (row.fast ? ", offers Fast" : "") + (row.note.map { ", \($0)" } ?? ""))
        .accessibilityAddTraits(row.isCurrent ? .isSelected : [])
    }

    private func emptyCard(_ empty: SHHarnessEmpty) -> some View {
        SHGroupCard {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                Text(empty.title).font(.sh(.ui)).foregroundStyle(Color.sh.textPrimary).accessibilityAddTraits(.isHeader)
                Text(empty.message).shText(.caption).foregroundStyle(Color.sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(empty.action) { openSettings(picker.settingsEngine) }
                    .buttonStyle(.sh(.secondary, size: .m))
                    .padding(.top, SH.Space.xs)
            }
            .padding(SH.Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Thinking and Speed pinned under the list, each label over its segments.
    private var settingsRows: some View {
        VStack(alignment: .leading, spacing: SH.Space.m) {
            if !settings.thinking.isEmpty {
                label("Thinking")
                NewThreadSegments("Thinking", selected: settings.currentThinking, options: settings.thinking.map { ($0.id, $0.title, false) },
                                  choose: settings.chooseThinking)
                    .disabled(!settings.enabled)
            }
            if !settings.speeds.isEmpty {
                label("Speed")
                NewThreadSegments("Speed", selected: settings.currentSpeed, options: settings.speeds.map { ($0.id, $0.title, $0.boosted) },
                                  choose: settings.chooseSpeed)
                    .disabled(!settings.enabled)
            }
        }
        .padding(EdgeInsets(top: SH.Space.l, leading: MobileLayout.gutter, bottom: SH.Space.l, trailing: MobileLayout.gutter))
        .background(Color.sh.bgWindow)
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.shSans(MobileLayout.modelSheetLabelSize, .medium)).foregroundStyle(Color.sh.textSecondary)
            .padding(.horizontal, SH.Space.xs)
            .accessibilityHidden(true)
    }
}

/// A row of choices as a pill (the boards' `gt-seg`): 36pt on `bgSelected`, the chosen one a lifted card. A segment may wear
/// the Fast bolt.
struct NewThreadSegments: View {
    let label: String
    let selected: String?
    let options: [(id: String, title: String, bolt: Bool)]
    let choose: (String) -> Void

    init(_ label: String, selected: String?, options: [(String, String, Bool)], choose: @escaping (String) -> Void) {
        self.label = label
        self.selected = selected
        self.options = options.map { (id: $0.0, title: $0.1, bolt: $0.2) }
        self.choose = choose
    }

    var body: some View {
        let sh = Color.sh
        HStack(spacing: 0) {
            ForEach(options, id: \.id) { option in
                let on = option.id == selected
                Button { choose(option.id) } label: {
                    HStack(spacing: SH.Space.xs) {
                        if option.id.hasPrefix("harness:") {
                            SHHarnessLogo(id: String(option.id.dropFirst("harness:".count)))
                                .frame(width: MobileLayout.modelSheetNameSize, height: MobileLayout.modelSheetNameSize)
                                .accessibilityHidden(true)
                        }
                        if option.bolt {
                            SHGlyph.fastBolt.image.font(.system(size: MobileLayout.modelSheetBoltSize, weight: .medium))
                        }
                        Text(option.title).lineLimit(1)
                    }
                    .font(.sh(.ui, weight: on ? .medium : .regular))
                    .foregroundStyle(on ? sh.textPrimary : sh.textSecondary)
                    .fixedSize(horizontal: option.id.hasPrefix("harness:"), vertical: false)
                    .frame(maxWidth: .infinity, minHeight: MobileLayout.modelSheetSegmentHeight - 2 * SH.Space.xxs)
                    .background { Color.clear.shLift(Capsule(), fill: sh.bgRaised).opacity(on ? 1 : 0) }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(SH.Space.xxs)
        .background(sh.bgSelected, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}
