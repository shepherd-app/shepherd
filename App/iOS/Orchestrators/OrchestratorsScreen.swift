import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Every Orchestrator on every paired host, grouped by its owner: the iPhone's tab, and on an iPad the screen a narrow window shows.
/// When no host serves Orchestrators the empty state says why instead of the entry disappearing.
struct OrchestratorsScreen: View {
    @Environment(MobileOrchestrators.self) private var store
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let owners = store.listed
        let empty = owners.allSatisfy { owner in
            guard let session = store.session(owner.id) else { return true }
            return session.client.leads.isEmpty && session.drafts.isEmpty
        }
        Group {
            if empty {
                SHEmptyState(Text("No Orchestrators"), message: Self.emptyMessage(store.owners)) {
                    if store.serving {
                        Button(OrchestratorLeadRow.blankName, systemImage: "plus") { startNew() }
                            .buttonStyle(.shTouchPill(.primary))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: MobileLayout.settingsSectionSpacing) {
                        SettingsHeading("Orchestrators")
                        ForEach(owners) { owner in
                            if let session = store.session(owner.id) {
                                VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                                    SettingsCaption(owner.name, count: session.client.leads.count + session.drafts.count)
                                    SHListCard {
                                        ForEach(session.drafts) { draft in
                                            Button { open(owner.id, lead: draft.id) } label: {
                                                SettingsRow(OrchestratorLeadRow.blankName, subtitle: draft.preview, subtitleMono: false,
                                                            leading: .symbol("bubble.left.and.bubble.right"), trailing: .meta("Draft"),
                                                            selected: false, dimmed: !owner.connected)
                                            }
                                            .buttonStyle(.shRow(radius: 0))
                                        }
                                        ForEach(OrchestratorLeadRow.ordered(session.client.leads)) { lead in
                                            Button { open(owner.id, lead: lead.id) } label: {
                                                SettingsRow(OrchestratorLeadRow.name(lead),
                                                            subtitle: OrchestratorLeadRow(lead).summary, subtitleMono: false,
                                                            leading: .symbol("bubble.left.and.bubble.right", lead.working > 0 ? .running : nil),
                                                            trailing: owner.connected ? .none : .meta("Offline"),
                                                            dimmed: !owner.connected)
                                            }
                                            .buttonStyle(.shRow(radius: 0))
                                        }
                                    }
                                }
                            }
                        }
                        if let note = Self.unsupportedNote(store.owners) {
                            Text(note).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, MobileLayout.gutter)
                    .padding(.bottom, MobileLayout.sectionSpacing)
                }
            }
        }
        .refreshable { for owner in owners { await store.session(owner.id)?.client.refresh() } }
        .task(id: scenePhase == .active ? store.listed : []) {
            guard scenePhase == .active else { return }
            await store.keepFreshAll()
        }
        .background(Color.sh.bgWindow)
        .navigationTitle("Orchestrators")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        .toolbar {
            if store.serving {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrchestratorLeadRow.blankName, systemImage: "plus") { startNew() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glassProminent)
                        .tint(Color.sh.primary)
                }
            }
        }
        // The tab can stay visible for a second Mac after this one turns off.
        .onChange(of: pushed.map { store.session($0) == nil } ?? false) { _, gone in
            if gone { navigator.projectsPath.removeAll(where: \.isOrchestrator) }
        }
    }

    /// The host whose conversation this stack shows (phone). The lead itself is the client's selection.
    private var pushed: UUID? { NavigationCarry.takeOrchestrator(path: navigator.projectsPath)?.host }

    private func show(_ host: UUID) {
        guard navigator.layout == .phone else { return navigator.openOrchestrator(host: host) }
        // From the list it opens on the chat, whatever record was open when it was last left.
        store.session(host)?.client.inspect(nil)
        navigator.open(.projects(.orchestrator(host: host)))
    }

    private func open(_ host: UUID, lead: OrchestratorID) {
        store.select(lead, host: host)
        show(host)
    }

    private func startNew() {
        guard let host = store.owners.first(where: { $0.connected && $0.supported })?.id else { return }
        store.startNew(host: host)
        show(host)
    }

    /// Why nothing is listed, in the order a person would fix it.
    static func emptyMessage(_ owners: [MobileOrchestrators.Owner]) -> String {
        if owners.isEmpty { return "Orchestrators live on a Mac. Pair one in Settings ▸ Fleet to see its Orchestrators here." }
        if !owners.contains(where: \.connected) { return "No host is connected. Orchestrators show here once their Mac is back online." }
        if !owners.contains(where: { $0.connected && $0.supported }) {
            return "No connected host serves Orchestrators. Update Shepherd on the Mac."
        }
        return "One conversation with a lead who plans the work and brings in engineers. Start one and say what you want done."
    }

    static func unsupportedNote(_ owners: [MobileOrchestrators.Owner]) -> String? {
        let names = owners.filter { $0.connected && !$0.supported }.map(\.name)
        guard !names.isEmpty else { return nil }
        return "\(names.joined(separator: ", ")) doesn't serve Orchestrators. Update Shepherd there."
    }
}
