import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

/// Both the lead and the engineer use the normal transcript. Only the source of snapshots,
/// the record heading and the Work events differ. No synthetic key is sent to an agent.
struct OrchestratorTranscript: View {
    let host: UUID
    let client: OrchestratorClient
    var assignment: AssignmentID?
    @Environment(MobileOrchestrators.self) private var orchestrators
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        if let session = orchestrators.session(host), session.client === client, let lead = client.selected {
            let store = client.threadStore(for: lead, assignmentID: assignment)
            let page = assignment == nil ? client.thread : client.inspection
            let ref = AgentRef(host: host, agent: OrchestratorComposerPolicy.agent(lead, assignment: assignment))
            let connection = orchestrators.owner(host)?.connection
            // Don't replace a returning reader's history with an empty snapshot before the initial read lands.
            let run = scenePhase == .active && page != nil ? connection : nil
            Group {
                if assignment == nil && page == nil && store.snapshot == nil {
                    if client.leads.contains(where: { $0.id == lead }) {
                        if client.error == nil { SHBusyLabel("Loading conversation…") }
                    } else {
                        SHEmptyState(Text(OrchestratorLeadRow.blankName), message: OrchestratorWords.blankMessage) {}
                    }
                } else {
                    ThreadTranscript(ref: ref, store: store, banner: store.loadError,
                                     awaitsHistory: connection != nil && client.error == nil,
                                     conversationSends: assignment == nil ? session.sent[lead, default: 0] : nil)
                        .environment(\.orchestratorTranscript, OrchestratorTranscriptContext(client: client, lead: lead, assignment: assignment))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: connection, initial: true) { _, value in store.offline = value == nil }
            .task(id: run) {
                guard let run else { return }
                await session.run(store, connection: run, request: client.threadRequest(for: lead, assignmentID: assignment))
            }
            .id(ref)
        }
    }
}

extension EnvironmentValues {
    @Entry var orchestratorTranscript: OrchestratorTranscriptContext?
}

struct OrchestratorTranscriptContext {
    let client: OrchestratorClient
    let lead: OrchestratorID
    let assignment: AssignmentID?

    @MainActor @ViewBuilder var header: some View {
        if let assignment {
            OrchestratorEvidenceHeader(row: OrchestratorWork.row(assignment, in: client.inspection, client.thread))
            if let page = client.inspection, page.entries.isEmpty, page.stream == nil, client.error == nil {
                Text("Nothing recorded yet.").font(.sh(.body)).foregroundStyle(Color.sh.textSecondary)
            }
        }
    }

    /// The work event a turn's note stands for; nil for one that isn't the team's.
    @MainActor func event(_ entryID: UUID) -> OrchestratorEntry? {
        client.threadEntry(entryID, for: lead, assignmentID: assignment)
    }

    @MainActor func view(for entry: OrchestratorEntry) -> some View {
        OrchestratorEntryView(entry: entry, work: client.thread,
                              selected: assignment == nil && entry.assignmentID != nil && entry.assignmentID == client.inspecting,
                              open: assignment == nil ? { id in
                                  guard client.selected == lead else { return }
                                  client.inspect(id)
                              } : nil)
    }
}
