import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// The sidebar's Orchestrators (iPad, iPhone Duo open): where Projects were. Each row is a lead with how many engineers are working
/// for it; New Orchestrator opens a blank conversation that starts nothing until it is sent.
struct OrchestratorSidebarSection: View {
    @Environment(MobileOrchestrators.self) private var store
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.scenePhase) private var scenePhase
    @State private var collapsed = false

    private struct Row: Identifiable, Equatable {
        let host: UUID
        let lead: OrchestratorSummary
        let selected: Bool
        var id: String { "\(host.uuidString)/\(lead.id.rawValue)" }
    }

    var body: some View {
        let rows: [Row] = store.listed.flatMap { owner -> [Row] in
            guard let client = store.session(owner.id)?.client else { return [] }
            let shown = navigator.padSelection == nil && navigator.padOrchestratorHost == owner.id
            return client.leads.sorted { $0.updatedAt > $1.updatedAt }.map {
                Row(host: owner.id, lead: $0, selected: shown && client.selected == $0.id)
            }
        }
        VStack(alignment: .leading, spacing: 0) {
            SHSidebarSectionHeader("Orchestrators", count: rows.count, isExpanded: !collapsed,
                                   toggle: { collapsed.toggle() },
                                   chip: store.serving ? ("New Orchestrator", { startNew() }) : nil)
            if !collapsed {
                ForEach(rows) { row in
                    Button {
                        store.select(row.lead.id, host: row.host)
                        navigator.openOrchestrator(host: row.host)
                    } label: {
                        SHLeadProjectRow(OrchestratorPresentation.name(row.lead), selected: row.selected,
                                         summary: OrchestratorPresentation.summary(row.lead))
                            .equatable()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel([OrchestratorPresentation.name(row.lead), "Orchestrator", OrchestratorPresentation.summary(row.lead)]
                        .compactMap { $0 }.joined(separator: ", "))
                    .accessibilityAddTraits(row.selected ? .isSelected : [])
                }
            }
        }
        .task(id: scenePhase == .active ? store.listed : []) {
            guard scenePhase == .active else { return }
            await store.keepFreshAll()
        }
    }

    private func startNew() {
        guard let host = store.owners.first(where: { $0.connected && $0.supported })?.id else { return }
        store.startNew(host: host)
        navigator.openOrchestrator(host: host)
    }
}
