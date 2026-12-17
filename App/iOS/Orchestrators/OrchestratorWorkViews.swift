import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension OrchestratorTone {
    var state: AgentState {
        switch self {
        case .working: .running
        case .waiting: .queued
        case .done: .done
        case .failed: .failed
        case .stopped, .idle: .idle
        }
    }
}

/// The team's work, grouped by initiative: who has what, and where it stands. Choosing a row opens that assignment's record.
struct OrchestratorWorkList: View {
    let client: OrchestratorClient
    @State private var query = ""
    @FocusState private var searching: Bool

    var body: some View {
        let groups = OrchestratorPresentation.groups(client.thread, query: query)
        ScrollView {
            VStack(alignment: .leading, spacing: MobileLayout.sectionSpacing) {
                if client.thread?.assignments.isEmpty == false {
                    SHTouchSearchField("Search work or engineers", text: $query, focus: $searching)
                }
                if groups.isEmpty && !query.isEmpty {
                    SHEmptyState(Text("No matching work"), message: "Try a different name or task.") {}
                        .frame(maxWidth: .infinity)
                } else if groups.isEmpty {
                    SHEmptyState(Text("No work yet"), message: "When the lead brings in engineers, their work shows here.") {}
                        .frame(maxWidth: .infinity)
                        .padding(.top, SH.Space.xxl)
                }
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                        SettingsCaption(group.stopped ? "\(group.title) · Stopped" : group.title, count: group.rows.count)
                        SettingsCard {
                            ForEach(group.rows) { row in
                                Button { client.inspect(row.id) } label: {
                                    SettingsRow(row.title, subtitle: row.line, subtitleMono: false, leading: .state(row.tone.state),
                                                selected: client.inspecting == row.id)
                                }
                                .buttonStyle(.shRow(radius: 0))
                                .accessibilityLabel("\(row.title), \(row.line)")
                            }
                        }
                    }
                }
                if let error = client.error {
                    SHBanner(.failed, title: "Couldn't read the work", message: error, stacked: true) {
                        Button("Retry") { Task { await client.refresh() } }.buttonStyle(.sh(.secondary))
                    }
                }
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.vertical, SH.Space.l)
        }
        .background(Color.sh.bgWindow)
    }
}

/// One assignment's own record, as it was written: read-only. Nothing here sends, edits or steers; direction goes through the lead.
struct OrchestratorEvidence: View {
    let client: OrchestratorClient

    var body: some View {
        let row = OrchestratorPresentation.assignment(client.inspecting, in: client.thread)
        let lines = OrchestratorPresentation.evidence(client.inspection, context: client.thread)
        ScrollView {
            VStack(alignment: .leading, spacing: SH.Space.l) {
                if let row {
                    VStack(alignment: .leading, spacing: SH.Space.xs) {
                        HStack(spacing: SH.Space.s) {
                            SHStatusDot(row.tone.state)
                            Text(row.line).font(.sh(.caption, weight: .medium)).foregroundStyle(Color.sh.textSecondary)
                        }
                        Text(row.title).font(.sh(.title, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                            .accessibilityAddTraits(.isHeader)
                        if !row.detail.isEmpty {
                            Text(row.detail).font(.sh(.body)).foregroundStyle(Color.sh.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text("Read-only. To change this work, tell the lead.")
                    .font(.sh(.caption))
                    .foregroundStyle(Color.sh.textTertiary)
                if client.inspection?.before != nil {
                    Button("Earlier") { Task { await client.earlier(inspection: true) } }
                        .buttonStyle(.sh(.secondary))
                }
                if lines.isEmpty {
                    if client.loading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if client.error == nil {
                        Text("Nothing recorded yet.").font(.sh(.body)).foregroundStyle(Color.sh.textSecondary)
                    }
                }
                ForEach(lines) { OrchestratorLineView(line: $0, selected: false, open: nil) }
                if let error = client.error {
                    SHBanner(.failed, title: "Couldn't read the record", message: error, stacked: true) {
                        Button("Retry") { Task { await client.refresh() } }.buttonStyle(.sh(.secondary))
                    }
                }
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.vertical, SH.Space.l)
        }
        .background(Color.sh.bgWindow)
    }
}

/// The inspector beside the conversation: the work list, or the record of the assignment chosen from it.
struct OrchestratorInspector: View {
    let client: OrchestratorClient

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if client.inspecting != nil {
                    Button { client.inspect(nil) } label: { Label("Work", systemImage: "chevron.left") }
                        .buttonStyle(.sh(.secondary))
                } else {
                    Text("Work").font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                        .accessibilityAddTraits(.isHeader)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, MobileLayout.gutter)
            .frame(minHeight: SH.Height.touch)
            SHHairline(.horizontal)
            if client.inspecting != nil { OrchestratorEvidence(client: client) } else { OrchestratorWorkList(client: client) }
        }
        .background(Color.sh.bgWindow)
    }
}

/// Work, full screen from the conversation (the phone's drill-in).
struct OrchestratorWorkScreen: View {
    let client: OrchestratorClient

    var body: some View {
        OrchestratorWorkList(client: client)
            .navigationTitle("Work")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
    }
}

/// One assignment's record, over the conversation or over Work. Back returns to where it was opened from.
struct OrchestratorEvidenceScreen: View {
    let client: OrchestratorClient

    var body: some View {
        OrchestratorEvidence(client: client)
            .navigationTitle(OrchestratorPresentation.assignment(client.inspecting, in: client.thread)?.title ?? "Record")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
    }
}
