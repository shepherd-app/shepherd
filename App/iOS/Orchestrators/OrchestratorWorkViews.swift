import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

/// What the Work screen and the inspector show.
enum OrchestratorWorkTab: String, CaseIterable { case work = "Work", files = "Files", usage = "Usage" }

/// The control that chooses between them.
private struct OrchestratorWorkTabPicker: View {
    @Binding var tab: OrchestratorWorkTab

    var body: some View {
        Picker("Inspector", selection: $tab) {
            ForEach(OrchestratorWorkTab.allCases, id: \.self) { option in Text(option.rawValue).tag(option) }
        }
        .pickerStyle(.segmented)
    }
}

/// The team's work, grouped by status: who has what, and where it stands. Choosing a row opens that assignment's record.
struct OrchestratorWorkList: View {
    let client: OrchestratorClient
    /// The inspector's choice, whose control is in its head (OrchestratorComposer); nil keeps the control in the page (iPhone).
    var headTab: Binding<OrchestratorWorkTab>?
    @State private var pageTab: OrchestratorWorkTab = .work
    @State private var query = ""
    @FocusState private var searching: Bool

    var body: some View {
        let tab = headTab?.wrappedValue ?? pageTab
        let work = OrchestratorWork(client.thread, query: query, names: ModelNames.shared.lookup)
        let activity = (client.thread?.activity ?? []).filter { $0.kind == (tab == .files ? .file : .usage) }
        ScrollView {
            VStack(alignment: .leading, spacing: MobileLayout.sectionSpacing) {
                if headTab == nil { OrchestratorWorkTabPicker(tab: $pageTab) }
                if tab == .work && client.thread?.assignments.isEmpty == false {
                    OrchestratorScheduleHeader(client: client)
                    SHTouchSearchField(OrchestratorWork.searchPrompt, text: $query, focus: $searching)
                }
                if tab != .work {
                    VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                        SettingsCaption(tab == .files ? OrchestratorWords.filesTitle : OrchestratorWords.usageTitle)
                        if activity.isEmpty {
                            Text(tab == .files ? OrchestratorWords.noFiles : OrchestratorWords.noUsage)
                                .font(.sh(.body)).foregroundStyle(Color.sh.textSecondary)
                        } else {
                            SHListCard { ForEach(activity) { entry in activityRow(entry) } }
                        }
                    }
                } else if work.total == 0 {
                    SHEmptyState(Text("No work yet"), message: OrchestratorWork.empty) {}
                        .frame(maxWidth: .infinity)
                        .padding(.top, SH.Space.xxl)
                } else if work.isEmpty {
                    Text(OrchestratorWork.noMatches).font(.sh(.body)).foregroundStyle(Color.sh.textSecondary)
                } else {
                    ForEach(work.statusGroups) { group in section(group) }
                }
                if let error = client.error {
                    SHBanner(.failed, title: "Couldn't read the work", message: error, stacked: true) {
                        Button("Try again") { Task { await client.retryRead() } }.buttonStyle(.sh(.secondary))
                    }
                }
            }
            .padding(.horizontal, MobileLayout.gutter)
            .padding(.vertical, SH.Space.l)
        }
        .background(Color.sh.bgWindow)
    }

    private func section(_ group: OrchestratorWork.Group) -> some View {
        VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
            SettingsCaption(group.title, count: group.rows.count)
            SHListCard {
                ForEach(client.orderedWork(group.rows)) { row in
                    OrchestratorScheduledRow(client: client, id: row.id, open: { client.inspect(row.id) }) { open in workRow(row, open: open) }
                }
            }
        }
    }

    private func workRow(_ row: OrchestratorWork.Row, open: @escaping () -> Void) -> some View {
        let selected = client.inspecting == row.id
        return Button(action: open) {
            OrchestratorWorkRow(row: row, wraps: true)
                .padding(.horizontal, MobileLayout.settingsRowInset)
                .background(selected ? Color.sh.bgSelected : .clear)
        }
        .buttonStyle(.shRow(radius: 0))
        .accessibilityLabel(row.spoken)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// A file written or a model call, over the work it was for; the lead's own opens nothing.
    @ViewBuilder private func activityRow(_ entry: OrchestratorEntry) -> some View {
        let assignment = client.thread?.assignments.first { $0.id == entry.assignmentID }
        let row = SettingsRow(entry.text, subtitle: assignment?.title ?? "Orchestrator", chevron: assignment != nil, wrapsText: true)
        if let assignment {
            Button { client.inspect(assignment.id) } label: { row }.buttonStyle(.shRow(radius: 0))
        } else {
            row
        }
    }
}

/// One assignment's own record, as it was written: read-only. Nothing here sends, edits or steers; direction goes through the lead.
struct OrchestratorEvidence: View {
    let host: UUID
    let client: OrchestratorClient

    var body: some View {
        if let assignment = client.inspecting {
            OrchestratorTranscript(host: host, client: client, assignment: assignment)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let error = client.error {
                        SHBanner(.failed, title: "Couldn't read the record", message: error, stacked: true) {
                            Button("Try again") { Task { await client.retryRead() } }.buttonStyle(.sh(.secondary))
                        }
                        .padding(MobileLayout.gutter)
                    }
                }
                .background(Color.sh.bgWindow)
        }
    }
}

/// Scrolls with the evidence so that even a long assignment leaves room to read the conversation.
struct OrchestratorEvidenceHeader: View {
    let row: OrchestratorWork.Row?

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.xs) {
            if let row {
                HStack(spacing: SH.Space.s) {
                    OrchestratorToneDot(row.tone)
                    Text(row.heading(names: ModelNames.shared.lookup)).font(.sh(.caption, weight: .medium)).foregroundStyle(Color.sh.textSecondary)
                }
                Text(row.title).font(.sh(.title, weight: .semibold)).foregroundStyle(Color.sh.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if !row.detail.isEmpty {
                    Text(row.detail).font(.sh(.body)).foregroundStyle(Color.sh.textSecondary)
                }
            }
            Text("Read-only. To change this work, tell the lead.")
                .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The inspector beside the conversation: the work list, or the record of the assignment chosen from it.
struct OrchestratorInspector: View {
    let host: UUID
    let client: OrchestratorClient
    /// The head's height: the conversation's where the two heads stand side by side.
    var headHeight: CGFloat = SH.Height.touch
    @State private var tab: OrchestratorWorkTab = .work

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if client.inspecting != nil {
                    Button { client.inspect(nil) } label: { Label("Work", systemImage: "chevron.left") }
                        .buttonStyle(.sh(.secondary))
                    Spacer(minLength: 0)
                } else {
                    OrchestratorWorkTabPicker(tab: $tab)
                }
            }
            .padding(.horizontal, MobileLayout.gutter)
            .frame(minHeight: headHeight)
            SHHairline(.horizontal)
            if client.inspecting != nil {
                OrchestratorEvidence(host: host, client: client)
            } else {
                OrchestratorWorkList(client: client, headTab: $tab)
            }
        }
        .background(Color.sh.bgWindow)
    }
}

/// Pushing a destination cancels the covered chat's refresh task. The visible screen must
/// read the selection itself, including the first page of an engineer's evidence.
struct OrchestratorRefresh: ViewModifier {
    let host: UUID
    @Environment(\.scenePhase) private var scenePhase
    @Environment(MobileOrchestrators.self) private var store

    func body(content: Content) -> some View {
        let read = scenePhase == .active ? store.read(host) : nil
        content.task(id: read) {
            guard read != nil else { return }
            await store.keepFresh(host: host)
        }
    }
}

/// Work, full screen from the conversation (the phone's drill-in).
struct OrchestratorWorkScreen: View {
    let host: UUID
    @Environment(MobileOrchestrators.self) private var store
    /// Whether this screen is still the one pushed from the chat: false once Back (or a widening) takes it away.
    @Binding var presented: Bool

    var body: some View {
        if let client = store.session(host)?.client {
            OrchestratorWorkList(client: client)
                .modifier(OrchestratorRefresh(host: host))
                // A record chosen here opens over this list, and its Back returns here with the search and tab as they were.
                .navigationDestination(isPresented: Binding(
                    get: { presented && client.inspecting != nil },
                    set: { if !$0, presented { client.inspect(nil) } }
                )) {
                    OrchestratorEvidenceScreen(host: host).modifier(DuoTopEdge()).modifier(DuoClosedColumn())
                }
                .navigationTitle("Work")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .tabBar)
        }
    }
}

/// One assignment's record, over the conversation or over Work. Back returns to where it was opened from.
struct OrchestratorEvidenceScreen: View {
    let host: UUID
    @Environment(MobileOrchestrators.self) private var store

    var body: some View {
        if let client = store.session(host)?.client {
            OrchestratorEvidence(host: host, client: client)
                .modifier(OrchestratorRefresh(host: host))
                .navigationTitle(OrchestratorWork.row(client.inspecting, in: client.inspection, client.thread)?.title ?? "Record")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .tabBar)
        }
    }
}
