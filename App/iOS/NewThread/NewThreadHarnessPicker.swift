import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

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
/// models change (the Mac's `HarnessPickerState`).
@MainActor @Observable
final class NewThreadHarnessPicker {
    /// The picker on screen, for the screenshot fixtures' `prepare`.
    @ObservationIgnored static weak var active: NewThreadHarnessPicker?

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
    /// The host whose New thread this is: Recent is what threads there started with.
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
            SHHarnessRailItem(id: Self.id($0.tab), title: $0.title, count: $0.count, signIn: $0.signIn, locked: $0.locked, help: $0.help)
        }
        // Recent is the models new threads on the host started with from this device, newest first.
        let recent = LastNewThreadModel.recent(host: host)
        sections = picker.sections(tab: tab, query: query, recent: recent, current: current).map { section in
            SHHarnessModelSection(id: section.id, title: section.title, rows: section.rows.map {
                SHHarnessModelRow(id: $0.id, title: $0.title, note: $0.context, fast: $0.fast, isCurrent: $0.isCurrent,
                                  name: AgentEngine.parse($0.id).model)
            })
        }
        if case .harness(let engine) = tab, !picker.offersModels(engine) {
            let name = picker.name(of: engine)
            empty = SHHarnessEmpty(title: HarnessModelPicker.emptyTitle(name), message: HarnessModelPicker.emptyMessage(engine, name: name),
                                   action: HarnessModelPicker.settingsTitle(name))
            signIn = nil
        } else {
            empty = nil
            if case .harness = tab, query.isEmpty { signIn = HarnessModelPicker.signInRow } else { signIn = nil }
        }
    }
}

/// The iPad's model popover (PickerIPad): the Mac's picker at touch sizes, under the model chip.
struct NewThreadModelPopover: View {
    let model: NewThreadModel
    @Bindable var picker: NewThreadHarnessPicker

    var body: some View {
        SHHarnessModelPicker(
            query: $picker.query, rail: picker.rail, tab: picker.query.isEmpty ? picker.tabID : nil, sections: picker.sections,
            empty: picker.empty, signIn: picker.signIn, loading: picker.loading,
            thinking: NewThreadPickerSettings.thinking(model), currentThinking: model.offersThinking ? model.thinking.rawValue : nil,
            speeds: NewThreadPickerSettings.speeds(model), currentSpeed: model.defaults.serviceTier.rawValue,
            chooseTab: { picker.choose(tab: $0) },
            chooseModel: { id in
                model.setModel(id)
                model.panel = nil
            },
            openSettings: { model.openSettings(picker.settingsEngine) },
            chooseThinking: { id in if let level = ThinkingLevel(rawValue: id) { model.setThinking(level) } },
            chooseSpeed: { id in if let tier = ServiceTier(rawValue: id) { model.setServiceTier(tier) } },
            close: { model.panel = nil })
            .onAppear {
                picker.host = model.hostID
                picker.open(model.harnessPicker, current: model.pickerCurrent)
            }
            .onChange(of: model.harnessPicker) { _, models in picker.update(models, current: model.pickerCurrent) }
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
}

extension NewThreadModel {
    /// The chosen model as the picker checks it: the one chosen, else the host's default.
    var pickerCurrent: String? { defaults.model.isEmpty ? hostDefaultModel : defaults.model }
}

/// The phone's model sheet (PickerPhone): a search, Recent and each harness as segments (a menu past four harnesses), the
/// harness's models by provider in cards, "Sign in to another provider", and Thinking and Speed pinned under the list.
struct NewThreadModelSheet: View {
    let model: NewThreadModel
    @Bindable var picker: NewThreadHarnessPicker
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: SH.Space.xl) {
                    VStack(spacing: SH.Space.l) {
                        SHTouchSearchField("Search models", text: $picker.query, focus: $searching)
                        harnesses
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
                                Button { model.openSettings(picker.settingsEngine) } label: {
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
            if !NewThreadPickerSettings.thinking(model).isEmpty || !NewThreadPickerSettings.speeds(model).isEmpty, picker.empty == nil || !picker.query.isEmpty {
                SHHairline()
                settings
            }
        }
        .background(Color.sh.bgWindow)
        .onAppear {
            picker.host = model.hostID
            picker.open(model.harnessPicker, current: model.pickerCurrent)
        }
        .onChange(of: model.harnessPicker) { _, models in picker.update(models, current: model.pickerCurrent) }
    }

    /// Recent | Pi | Kestrel, or past four harnesses, a menu of them.
    @ViewBuilder private var harnesses: some View {
        let items = picker.rail.filter { !$0.locked }
        let selected = picker.query.isEmpty ? picker.tabID : nil
        if items.count - 1 > MobileLayout.modelSheetMaxSegments {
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
        } else {
            NewThreadSegments("Harness", selected: selected, options: items.map { ($0.id, $0.title + ($0.count.map { " \($0)" } ?? ""), false) }) {
                picker.choose(tab: $0)
            }
        }
    }

    private func row(_ row: SHHarnessModelRow) -> some View {
        Button {
            model.setModel(row.id)
            model.panel = nil
        } label: {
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
        .accessibilityLabel(row.title + (row.fast ? ", offers Fast" : "") + (row.note.map { ", \($0)" } ?? ""))
        .accessibilityAddTraits(row.isCurrent ? .isSelected : [])
    }

    private func emptyCard(_ empty: SHHarnessEmpty) -> some View {
        SHGroupCard {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                Text(empty.title).font(.sh(.ui)).foregroundStyle(Color.sh.textPrimary).accessibilityAddTraits(.isHeader)
                Text(empty.message).shText(.caption).foregroundStyle(Color.sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(empty.action) { model.openSettings(picker.settingsEngine) }
                    .buttonStyle(.sh(.secondary, size: .m))
                    .padding(.top, SH.Space.xs)
            }
            .padding(SH.Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Thinking and Speed pinned under the list, each label over its segments.
    private var settings: some View {
        let thinking = NewThreadPickerSettings.thinking(model)
        let speeds = NewThreadPickerSettings.speeds(model)
        return VStack(alignment: .leading, spacing: SH.Space.m) {
            if !thinking.isEmpty {
                label("Thinking")
                NewThreadSegments("Thinking", selected: model.thinking.rawValue, options: thinking.map { ($0.id, $0.title, false) }) { id in
                    if let level = ThinkingLevel(rawValue: id) { model.setThinking(level) }
                }
            }
            if !speeds.isEmpty {
                label("Speed")
                NewThreadSegments("Speed", selected: model.defaults.serviceTier.rawValue, options: speeds.map { ($0.id, $0.title, $0.boosted) }) { id in
                    if let tier = ServiceTier(rawValue: id) { model.setServiceTier(tier) }
                }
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
                        if option.bolt {
                            SHGlyph.fastBolt.image.font(.system(size: MobileLayout.modelSheetBoltSize, weight: .medium))
                        }
                        Text(option.title).lineLimit(1)
                    }
                    .font(.sh(.ui, weight: on ? .medium : .regular))
                    .foregroundStyle(on ? sh.textPrimary : sh.textSecondary)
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
