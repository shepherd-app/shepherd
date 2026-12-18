import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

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
                        SHEmptyState(Text("New Orchestrator"),
                                     message: "Say what you want done. The lead replies, or brings in engineers and plans the work as it goes.") {}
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
            OrchestratorEvidenceHeader(row: OrchestratorPresentation.assignment(assignment, in: client.thread))
            if let page = client.inspection, page.entries.isEmpty, page.stream == nil, client.error == nil {
                Text("Nothing recorded yet.").font(.sh(.body)).foregroundStyle(Color.sh.textSecondary)
            }
        }
    }

    @MainActor func card(_ entryID: UUID) -> OrchestratorLine? {
        let page = assignment == nil ? client.thread : client.inspection
        guard let entry = page?.entries.first(where: { $0.id == entryID })
                ?? client.thread?.activity?.first(where: { $0.id == entryID }) else { return nil }
        let engineerID = client.thread?.assignments.first { $0.id == entry.assignmentID }?.engineerID
        let engineer = client.thread?.engineers.first { $0.id == engineerID }?.name
        return OrchestratorLine(id: entry.id, kind: entry.kind, text: entry.text, engineer: engineer, assignment: entry.assignmentID)
    }

    @MainActor func view(for line: OrchestratorLine) -> some View {
        OrchestratorLineView(line: line, selected: assignment == nil && line.assignment != nil && line.assignment == client.inspecting,
                             open: assignment == nil ? { id in
                                 guard client.selected == lead else { return }
                                 client.inspect(id)
                             } : nil)
    }
}
