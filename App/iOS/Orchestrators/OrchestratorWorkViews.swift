import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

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
        let groups = OrchestratorPresentation.sections(OrchestratorPresentation.groups(client.thread, query: query, names: ModelNames.shared.lookup))
        let activity = (client.thread?.activity ?? []).filter { $0.kind == (tab == .files ? .file : .usage) }
        ScrollView {
            VStack(alignment: .leading, spacing: MobileLayout.sectionSpacing) {
                if headTab == nil { OrchestratorWorkTabPicker(tab: $pageTab) }
                if tab == .work && client.thread?.assignments.isEmpty == false {
                    OrchestratorScheduleHeader(client: client)
                    SHTouchSearchField("Search work or engineers", text: $query, focus: $searching)
                }
                if tab != .work {
                    if activity.isEmpty {
                        Text(tab == .files ? "No file edits recorded yet." : "No model usage recorded yet.")
                            .font(.sh(.body)).foregroundStyle(Color.sh.textSecondary)
                    }
                    ForEach(activity.reversed()) { entry in
                        let row = OrchestratorPresentation.assignment(entry.assignmentID, in: client.thread)
                        let line = OrchestratorLine(id: entry.id, kind: entry.kind, text: entry.text,
                                                    engineer: row?.engineer, assignment: entry.assignmentID)
                        OrchestratorLineView(line: line, selected: false) { client.inspect($0) }
                    }
                } else if groups.isEmpty && !query.isEmpty {
                    SHEmptyState(Text("No matching work"), message: "Try a different name or task.") {}
                        .frame(maxWidth: .infinity)
                } else if groups.isEmpty {
                    SHEmptyState(Text("No work yet"), message: "When the lead brings in engineers, their work shows here.") {}
                        .frame(maxWidth: .infinity)
                        .padding(.top, SH.Space.xxl)
                }
                ForEach(tab == .work ? OrchestratorPresentation.Section.allCases : []) { section in
                    if let rows = groups[section] {
                        VStack(alignment: .leading, spacing: MobileLayout.headerSpacing) {
                            SettingsCaption(section.rawValue, count: rows.count)
                            SHListCard {
                                ForEach(client.orderedWork(rows)) { row in
                                    OrchestratorScheduledRow(client: client, id: row.id, open: { client.inspect(row.id) }) { open in
                                        Button(action: open) {
                                            SettingsRow(row.title, subtitle: row.line, subtitleMono: false, leading: .state(row.tone.state),
                                                        selected: client.inspecting == row.id, wrapsText: true)
                                        }
                                        .buttonStyle(.shRow(radius: 0))
                                        .accessibilityLabel("\(row.title), \(row.line)")
                                    }
                                }
                            }
                        }
                    }
                }
                if let error = client.error {
                    SHBanner(.failed, title: "Couldn't read the work", message: error, stacked: true) {
                        Button("Retry") { Task { await client.retryRead() } }.buttonStyle(.sh(.secondary))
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
    let host: UUID
    let client: OrchestratorClient

    var body: some View {
        if let assignment = client.inspecting {
            OrchestratorTranscript(host: host, client: client, assignment: assignment)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if let error = client.error {
                        SHBanner(.failed, title: "Couldn't read the record", message: error, stacked: true) {
                            Button("Retry") { Task { await client.retryRead() } }.buttonStyle(.sh(.secondary))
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
    let row: OrchestratorWorkRow?

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.xs) {
            if let row {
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
                .navigationTitle(OrchestratorPresentation.assignment(client.inspecting, in: client.thread)?.title ?? "Record")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(.hidden, for: .tabBar)
        }
    }
}
