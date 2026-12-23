import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Automations on every host (MobileAutomations, iPadAutomations boards; automations track):
/// the ones running now, then all of them, each with its switch. iPhone opens one on its own
/// screen; iPad lists them beside the chosen one's detail. `+` saves a new one on a host that
/// takes it. A host from before automations over the remote protocol shows its own read-only.
///
/// The Home destination `.home(.automations)` shows this screen (the hook `AutomationsScreen()`).
struct AutomationsScreen: View {
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let store = AutomationsStore.of(hosts)
        let model = store.model
        Group {
            if model.rows.isEmpty {
                SHEmptyState(Text("No loops"),
                             message: "A loop starts a thread on its triggers, or works toward a goal in cycles: suggest, pick, build, reflect. Make one here, or ask an agent on the Mac to.") {
                    if !store.editableHosts.isEmpty {
                        Button("New loop", systemImage: "plus") { AutomationsHooks.create(navigator: navigator) }
                            .buttonStyle(.shTouchPill(.primary))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(AutomationsPhoneBar(store: store))
                .onAppear { navigator.listDrawn(.home(.automations), beside: false) }
            } else if sizeClass == .regular,
                      let selection = store.selection(chosen: navigator.loopWindow.chosen) {
                AutomationsSplit(store: store, model: model, current: selection)
            } else {
                AutomationsPhoneList(store: store, model: model)
            }
        }
        .background(Color.sh.bgWindow)
        .task { await store.watch() }
        .navigationTitle("Loops")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
    }
}

/// The phone's list (MobileAutomations): the 28pt title over Running now and All.
private struct AutomationsPhoneList: View {
    let store: AutomationsStore
    let model: AutomationsModel
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MobileLayout.settingsSectionSpacing) {
                SettingsHeading("Loops")
                LoopsList(store: store, model: model, chosen: nil) { key in AutomationsHooks.open(key, navigator: navigator) }
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.bottom, MobileLayout.sectionSpacing)
        }
        .refreshable { await store.refresh() }
        .modifier(AutomationsPhoneBar(store: store))
    }
}

/// The phone's bar: the ··· menu (Pause all triggers, per host that has triggered automations and takes the
/// change) and New automation as the ink circle (MobileAutomations).
private struct AutomationsPhoneBar: ViewModifier {
    let store: AutomationsStore
    @Environment(MobileNavigator.self) private var navigator

    func body(content: Content) -> some View {
        content.toolbar {
            if !store.pauseAllHosts.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { AutomationsMenu(store: store) }
            }
            if !store.editableHosts.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New loop", systemImage: "plus") { AutomationsHooks.create(navigator: navigator) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glassProminent)
                        .tint(Color.sh.primary)
                }
            }
        }
    }
}

/// ··· : Pause all triggers on each host that takes it.
struct AutomationsMenu: View {
    let store: AutomationsStore
    /// The iPad's own bar draws it as a circle; the system sizes the phone's toolbar item.
    var inPadBar = false

    var body: some View {
        if inPadBar {
            Menu { items } label: { AutomationBarGlyph(systemImage: "ellipsis") }
                .glassEffect(.regular, in: Circle())
                .accessibilityLabel("Pause all triggers")
                .tint(Color.sh.textPrimary)
        } else {
            Menu("Pause all triggers", systemImage: "ellipsis") { items }
                .labelStyle(.iconOnly)
                .tint(Color.sh.textPrimary)
        }
    }

    private var items: some View {
        let paused = store.pauseAllHosts
        return ForEach(paused, id: \.id) { host in
            Toggle(paused.count > 1 ? "Pause all triggers on \(host.name)" : "Pause all triggers",
                   isOn: Binding(get: { store.isAllPaused(host.id) }, set: { store.setAllPaused(host: host.id, $0) }))
                .disabled(!host.enabled)
        }
    }
}

/// iPad: the list beside the chosen automation's detail, each under its own bar (iPadAutomations).
private struct AutomationsSplit: View {
    let store: AutomationsStore
    let model: AutomationsModel
    let current: AutomationKey
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        PadListDetail(listWidth: MobileLayout.automationsListWidth) {
            VStack(spacing: 0) {
                PadColumnBar(title: "Loops", subtitle: Self.loopsSubtitle(store, model: model)) {
                    HStack(spacing: SH.Space.m) {
                        if !store.pauseAllHosts.isEmpty { AutomationsMenu(store: store, inPadBar: true) }
                        if !store.editableHosts.isEmpty {
                            Button { AutomationsHooks.create(navigator: navigator) } label: {
                                AutomationBarGlyph(systemImage: "plus", color: Color.sh.textOnPrimary)
                            }
                            .buttonStyle(.plain)
                            .glassEffect(.regular.tint(Color.sh.primary).interactive(), in: Circle())
                            .accessibilityLabel("New loop")
                        }
                    }
                }
                ScrollView {
                    LoopsList(store: store, model: model, chosen: current) { navigator.loopWindow.chosen = $0 }
                        .padding(SH.Space.m)
                }
                .refreshable { await store.refresh() }
            }
        } detail: {
            if store.isGoalLoop(current) {
                LoopDetailContent(key: current, pad: true)
            } else {
                AutomationDetailContent(key: current, pad: true)
            }
        } single: {
            // Too narrow for both (iPhone Duo): the phone's list, each row pushing its detail.
            ScrollView {
                VStack(alignment: .leading, spacing: MobileLayout.settingsSectionSpacing) {
                    SettingsHeading("Loops")
                    LoopsList(store: store, model: model, chosen: nil) { key in
                        navigator.open(.automations(.detail(host: key.host, automation: key.automation)))
                    }
                }
                .padding(.horizontal, MobileLayout.gutter)
                .padding(.bottom, MobileLayout.sectionSpacing)
            }
            .refreshable { await store.refresh() }
            .modifier(AutomationsPhoneBar(store: store))
        } drawn: {
            navigator.listDrawn(.home(.automations), beside: $0)
        }
        .onChange(of: current, initial: true) { _, key in navigator.loopWindow.shown = key }
    }
}

extension AutomationsSplit {
    /// LoopsPad's "1 asks you · 7 in all".
    static func loopsSubtitle(_ store: AutomationsStore, model: AutomationsModel) -> String {
        let asks = store.loopCycles.values.count { $0.phase == .picking }
        return (asks > 0 ? "\(asks) asks you · " : "") + "\(model.rows.count) in all"
    }
}

/// The hosts that get a Pause all triggers switch: those with a triggered automation.
enum AutomationsPauseAll {
    struct Host: Equatable {
        let id: UUID
        let name: String
        /// It's connected and takes trigger changes.
        let enabled: Bool
    }

    static func hosts(_ rows: [AutomationListRow]) -> [Host] {
        var seen = Set<UUID>()
        return rows.filter(\.triggered).compactMap { row in
            guard seen.insert(row.key.host).inserted else { return nil }
            return Host(id: row.key.host, name: row.hostName, enabled: row.abilities.triggers)
        }
    }
}
