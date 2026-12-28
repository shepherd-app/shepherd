import SwiftUI
import ShepherdCore
import ShepherdSidebar
import ShepherdUI

/// Stop All Work and Resume Work in an Orchestrator's row menu. Nothing on any other thread's.
struct OrchestratorMenuItems: View {
    var vm: ShepherdViewModel
    let row: SidebarRowID

    var body: some View {
        if let orchestrator = vm.orchestrator(row) {
            if orchestrator.stopped {
                Button("Resume Work") { vm.setOrchestratorStopped(row, false) }
            } else {
                Button("Stop All Work") { vm.setOrchestratorStopped(row, true) }.disabled(!orchestrator.isBusy)
            }
            Button("Clear Past Work") { vm.clearOrchestratorPastWork(row) }.disabled(orchestrator.clearablePastWork.isEmpty)
        }
    }
}

/// The stopped Orchestrator whose page this is. It comes down as a value, so no composer reads the workspace's state for it: a hidden
/// one that did would redraw for every other thread's turn.
struct OrchestratorPage: Equatable {
    let vm: ShepherdViewModel
    let row: SidebarRowID

    static func == (a: Self, b: Self) -> Bool { a.row == b.row && a.vm === b.vm }
}

extension EnvironmentValues {
    /// Nil unless the thread is an Orchestrator the person stopped.
    @Entry var stoppedOrchestrator: OrchestratorPage? = nil
}

/// Above a stopped Orchestrator's composer: without it only its sidebar row says so.
struct OrchestratorStoppedBanner: View {
    @Environment(\.stoppedOrchestrator) private var page

    var body: some View {
        if let page {
            SHBanner(.idle, title: "Work stopped", message: "Resume to pick it back up, or send a new request.", systemImage: "stop.circle") {
                Button("Resume work") { page.vm.setOrchestratorStopped(page.row, false) }
                    .buttonStyle(.sh(.secondary, size: .s))
            }
            .shTransition(.list, edge: .bottom)
        }
    }
}
