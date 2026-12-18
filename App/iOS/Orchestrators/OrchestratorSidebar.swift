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
        let lead: OrchestratorID
        let name: String
        let summary: String?
        let selected: Bool
        var id: String { "\(host.uuidString)/\(lead.rawValue)" }
    }

    var body: some View {
        let rows: [Row] = store.listed.flatMap { owner -> [Row] in
            guard let session = store.session(owner.id) else { return [] }
            let client = session.client
            let shown = navigator.padSelection == nil && navigator.padOrchestratorHost == owner.id
            let drafts = session.drafts.map {
                Row(host: owner.id, lead: $0.id, name: $0.preview, summary: "Draft", selected: shown && client.selected == $0.id)
            }
            return drafts + client.leads.sorted { $0.updatedAt > $1.updatedAt }.map {
                Row(host: owner.id, lead: $0.id, name: OrchestratorPresentation.name($0),
                    summary: OrchestratorPresentation.summary($0), selected: shown && client.selected == $0.id)
            }
        }
        VStack(alignment: .leading, spacing: 0) {
            SHSidebarSectionHeader("Orchestrators", count: rows.count, isExpanded: !collapsed,
                                   toggle: { collapsed.toggle() },
                                   chip: store.serving ? ("New Orchestrator", { startNew() }) : nil)
            if !collapsed {
                ForEach(rows) { row in
                    Button {
                        store.select(row.lead, host: row.host)
                        navigator.openOrchestrator(host: row.host)
                    } label: {
                        SHLeadProjectRow(row.name, selected: row.selected, summary: row.summary)
                            .equatable()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel([row.name, "Orchestrator", row.summary]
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
