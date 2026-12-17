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
    /// The host whose conversation this stack shows (phone). The lead itself is the client's selection.
    @State private var pushed: UUID?

    var body: some View {
        let owners = store.listed
        let blank = owners.contains { Self.blank($0, store: store) != nil }
        let empty = owners.allSatisfy { store.session($0.id)?.client.leads.isEmpty != false } && !blank
        Group {
            if empty {
                SHEmptyState(Text("No Orchestrators"), message: Self.emptyMessage(store.owners)) {
                    if store.serving {
                        Button("New Orchestrator", systemImage: "plus") { startNew() }
                            .buttonStyle(.settingsPill(.dark))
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
                                    SettingsCaption(owner.name, count: session.client.leads.count)
                                    SettingsCard {
                                        if let draft = Self.blank(owner, store: store) {
                                            Button { open(owner.id, lead: nil) } label: {
                                                SettingsRow("New Orchestrator", subtitle: draft, subtitleMono: false,
                                                            leading: .symbol("bubble.left.and.bubble.right"), trailing: .meta("Draft"),
                                                            selected: false, dimmed: !owner.connected)
                                            }
                                            .buttonStyle(.shRow(radius: 0))
                                        }
                                        ForEach(Self.ordered(session.client.leads)) { lead in
                                            Button { open(owner.id, lead: lead.id) } label: {
                                                SettingsRow(OrchestratorPresentation.name(lead),
                                                            subtitle: OrchestratorPresentation.summary(lead), subtitleMono: false,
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
                    Button("New Orchestrator", systemImage: "plus") { startNew() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glassProminent)
                        .tint(Color.sh.primary)
                }
            }
        }
        // The tab can stay visible for a second Mac after this one turns off.
        .onChange(of: pushed.map { store.session($0) == nil } ?? false) { _, gone in
            if gone { pushed = nil }
        }
        .navigationDestination(item: $pushed) { host in
            OrchestratorLeadScreen(host: host).modifier(DuoTopEdge()).modifier(DuoClosedColumn())
        }
    }

    /// A blank conversation holding words the person has not sent yet, so a draft is never out of reach.
    private static func blank(_ owner: MobileOrchestrators.Owner, store: MobileOrchestrators) -> String? {
        guard let client = store.session(owner.id)?.client, client.selected != nil || !client.draft.isEmpty,
              !client.leads.contains(where: { $0.id == client.selected }) else { return nil }
        let text = client.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func ordered(_ leads: [OrchestratorSummary]) -> [OrchestratorSummary] {
        leads.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func open(_ host: UUID, lead: OrchestratorID?) {
        // The blank conversation is already the client's selection: opening it changes nothing.
        if let lead { store.select(lead, host: host) }
        if navigator.layout == .pad { navigator.openOrchestrator(host: host) } else { pushed = host }
    }

    private func startNew() {
        guard let host = store.owners.first(where: { $0.connected && $0.supported })?.id else { return }
        store.startNew(host: host)
        if navigator.layout == .pad { navigator.openOrchestrator(host: host) } else { pushed = host }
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
