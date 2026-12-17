import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// The Orchestrators list at the top of the sidebar, drawn only where the host offers them. A row opens its conversation;
/// + opens a blank one. Both sidebar styles show it, and the old Projects rows are not drawn then.
struct OrchestratorSidebarSection: View {
    var vm: ShepherdViewModel

    var body: some View {
        if let model = vm.orchestrators {
            OrchestratorLeadList(vm: vm, model: model)
        }
    }
}

private struct OrchestratorLeadList: View {
    var vm: ShepherdViewModel
    var model: OrchestratorsModel

    var body: some View {
        let rows = OrchestratorLeadRow.rows(leads: model.client.leads, selected: model.client.selected,
                                            showing: vm.shownDestination == .project)
        VStack(alignment: .leading, spacing: 0) {
            SHProjectsHeader("Orchestrators", addLabel: "New Orchestrator", add: { vm.newOrchestrator() })
            ForEach(rows) { row in
                SHLeadProjectRow(row.name, selected: row.selected, summary: row.summary)
                    .equatable()
                    .sidebarTapRow { vm.openOrchestrator(row.id) }
                    .accessibilityLabel([row.name, "Orchestrator", row.summary].compactMap { $0 }.joined(separator: ", "))
                    .accessibilityAddTraits(row.selected ? .isSelected : [])
            }
        }
        // The list is read while the sidebar shows it, so a lead started elsewhere appears here.
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }
}
