import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar
import ShepherdUI

// An Orchestrator's page (Shepherd · Orchestrators): one conversation with the lead, and a Work pane beside it that inspects the
// team's assignments read-only. A person directs work only by writing to the lead ("stop" and "resume" included); the pane
// has no composer and no control that reaches an engineer. One mounted conversation per lead keeps its draft and scroll place
// while the pane opens an assignment, the window resizes or the host is read again.

struct OrchestratorDestination: View {
    var vm: ShepherdViewModel
    var chrome = PageHeaderChrome()

    var body: some View {
        let _ = SHRenderProbe.tick("page.orchestrator")
        VStack(spacing: 0) {
            if let model = vm.orchestrators {
                OrchestratorPage(model: model, chrome: chrome)
                    .id(ObjectIdentifier(model))
            } else {
                PlainHeader(title: "Orchestrator", leadingInset: chrome.leadingInset, showSidebar: chrome.showSidebar)
                SHEmptyState(Text("Orchestrators aren't available"), message: "Shepherd is reconnecting to this Mac's host.") {}
            }
        }
        .background(Color.sh.bgWindow)
    }
}

struct OrchestratorPage: View {
    @Bindable var model: OrchestratorsModel
    let chrome: PageHeaderChrome

    private var client: OrchestratorClient { model.client }

    var body: some View {
        let work = OrchestratorWork(client.thread, query: "")
        RightPaneSplit(state: model.pane, showPane: model.paneOpen) {
            VStack(spacing: 0) {
                SHLeadToolbar(leadName, leadingInset: chrome.leadingInset, sidebar: chrome.showSidebar) {
                    if work.working > 0 {
                        HStack(spacing: SH.Space.s) {
                            Circle().fill(Color.sh.running).frame(width: SHLeadMetrics.toolbarDot, height: SHLeadMetrics.toolbarDot)
                            Text("\(work.working) working").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary)
                        }
                    }
                    Button { model.paneOpen.toggle() } label: { Image(systemName: "sidebar.right") }
                        .buttonStyle(.shIcon)
                        .accessibilityLabel(model.paneOpen ? "Hide work" : "Show work")
                }
                OrchestratorConversation(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } pane: {
            OrchestratorWorkPane(model: model)
        }
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    private var leadName: String {
        client.leads.first { $0.id == client.selected }.map { $0.name.isEmpty ? OrchestratorLeadRow.blankName : $0.name }
            ?? OrchestratorLeadRow.blankName
    }
}

// MARK: Conversation

private struct OrchestratorConversation: View {
    @Bindable var model: OrchestratorsModel

    private var client: OrchestratorClient { model.client }

    var body: some View {
        VStack(spacing: 0) {
            if let error = client.error {
                SHBanner(.failed, title: "Couldn't reach the Orchestrator", message: error, stacked: true) {
                    Button("Try again") { Task { await client.retryRead() } }.buttonStyle(.sh(.secondary, size: .s))
                }
                .padding(.horizontal, SHLeadMetrics.columnSidePadding)
                .padding(.bottom, SH.Space.m)
            }
            if let lead = client.selected {
                // Don't replace a returning reader's paged history with an empty bootstrap snapshot.
                if client.thread == nil, client.error == nil, client.leads.contains(where: { $0.id == lead }) {
                    SHBusyLabel("Loading conversation…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    OrchestratorNativeThread(model: model, lead: lead, assignment: nil)
                }
            }
        }
    }
}

/// Both columns use the real native thread. Only the lead installs a composer, with its own inbox and retained input.
private struct OrchestratorNativeThread: View {
    let model: OrchestratorsModel
    let lead: OrchestratorID
    let assignment: AssignmentID?
    private var client: OrchestratorClient { model.client }

    var body: some View {
        let store = client.threadStore(for: lead, assignmentID: assignment)
        let conversation = OrchestratorsModel.Conversation(lead: lead, assignment: assignment)
        let bookmark = model.bookmark(for: conversation)
        ThreadView(store: store, active: true, isFocused: assignment == nil,
                   request: client.threadRequest(for: lead, assignmentID: assignment),
                   listModels: assignment == nil ? models : nil,
                   retainedInput: assignment == nil ? model.input(for: lead) : nil,
                   bookmark: bookmark)
            .environment(\.orchestratorThread, OrchestratorThreadStyle(model: model, conversation: conversation))
            .environment(\.projectComposerSend, assignment == nil ? OrchestratorComposer.wiring(client: client, lead: lead, bookmark: bookmark) : nil)
            .id(ObjectIdentifier(store))
    }

    /// The host's own models and reasoning levels, as another host's thread lists them.
    private var models: () async -> ModelCatalog {
        { [client, host = model.host] in
            await client.loadCatalog()
            guard let listing = client.catalog else { return .empty }
            return await ModelCatalog.derive(listing, hostTakesAllLevels: host.supports(.thinkingLevels))
        }
    }
}

@MainActor enum OrchestratorComposer {
    /// What the shared composer is given for one lead. Every closure names `lead`, never the client's current selection.
    static func wiring(client: OrchestratorClient, lead: OrchestratorID, bookmark: ThreadBookmark? = nil) -> ProjectComposerSend {
        // A host without the composer takes words only: no images, and no model or reasoning chip that would not reach it.
        var send = ProjectComposerSend(
            placeholder: "Message the Orchestrator", carriesImages: client.supportsComposer && client.acceptsImages,
            inboxOnly: true,
            send: { text, images in
                guard await client.send(to: lead, text: text, images: images) else { return false }
                bookmark?.sentCount &+= 1
                return true
            },
            refusal: { client.error },
            emptyState: {
                AnyView(SHEmptyState(Text(OrchestratorLeadRow.blankName),
                                     message: "Say what you want done. The lead answers, or brings in engineers and reports back here.") {})
            }, columnWidth: AppLayout.threadMaxWidth)
        if client.supportsComposer {
            if client.canStop {
                send.stopTeam = { Task { await client.send(to: lead, text: "stop", images: []) } }
            }
            send.model = ProjectConversationModel(
                current: client.composerModel, thinking: client.composerThinking,
                // A pick that finishes after another lead was opened is not that lead's: it changes nothing there.
                choose: { model, level in client.selected == lead && client.chooseModel(model, thinking: level) },
                chooseThinking: { level in client.selected == lead && client.chooseThinking(level) },
                speed: ProjectConversationSpeed(
                    current: client.composerServiceTier, offered: client.offeredServiceTiers,
                    choose: { tier in client.selected == lead && client.chooseServiceTier(tier) }))
        }
        return send
    }
}

extension EnvironmentValues {
    @Entry var orchestratorThread: OrchestratorThreadStyle? = nil
}

/// Viewer log notes have one block each. Associate native note items with their source IDs in order, never by matching prose.
struct OrchestratorThreadStyle {
    let model: OrchestratorsModel
    let conversation: OrchestratorsModel.Conversation
    var inspecting: Bool { conversation.assignment != nil }

    static func noteIDs(_ row: NativeThreadRow) -> [String: String] {
        guard let items = row.presentation?.items else { return [:] }
        let notes = items.compactMap { item -> String? in
            guard case .note(let id, _) = item else { return nil }
            return id
        }
        let entries = row.turn.messages.lazy.filter { $0.role == "custom" }.map(\.entryID)
        return Dictionary(uniqueKeysWithValues: zip(notes, entries))
    }

    @MainActor func entry(_ id: String) -> OrchestratorEntry? {
        guard let entryID = UUID(uuidString: id) else { return nil }
        return model.client.threadEntry(entryID, for: conversation.lead, assignmentID: conversation.assignment)
    }
}

/// Only typed team notes override a native turn's default note. Prose, bubbles and streaming code stay native.
struct OrchestratorEntryView: View {
    let entry: OrchestratorEntry
    let work: OrchestratorResult?
    let open: (AssignmentID) -> Void

    private var engineer: String? {
        guard let work, let id = entry.assignmentID,
              let assignment = work.assignments.first(where: { $0.id == id }) else { return nil }
        return work.engineers.first { $0.id == assignment.engineerID }?.name
    }

    var body: some View {
        switch entry.kind {
        case .failure:
            linked(symbol: "exclamationmark.triangle", label: engineer.map { "\($0) failed" } ?? "Failed", emphasis: true)
        case .evidence, .file:
            card(symbol: entry.kind == .file ? SHGlyph.document.symbolName : "checkmark.seal")
        default:
            linked(symbol: entry.kind == .usage ? "chart.bar" : "person", label: engineer, emphasis: false)
        }
    }

    private func linked(symbol: String, label: String?, emphasis: Bool) -> some View {
        let line = HStack(alignment: .firstTextBaseline, spacing: SH.Space.s) {
            Image(systemName: symbol).font(.system(size: SHLeadMetrics.toolbarGlyph - 2)).accessibilityHidden(true)
            Text([label, entry.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.sh(.caption)).lineLimit(3).multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .foregroundStyle(emphasis ? Color.sh.lantern : Color.sh.textSecondary)
        return opening(line)
    }

    private func card(symbol: String) -> some View {
        opening(
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                Label(engineer.map { "Evidence from \($0)" } ?? "Evidence", systemImage: symbol)
                    .font(.sh(.caption, weight: .medium)).foregroundStyle(Color.sh.textSecondary)
                Text(entry.text).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textPrimary).lineLimit(6)
                    .multilineTextAlignment(.leading)
            }
            .padding(SH.Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.l))
            .shBorder(Color.sh.lineStrong, radius: SH.Radius.l))
    }

    @ViewBuilder private func opening(_ content: some View) -> some View {
        if OrchestratorTranscript.opensWork(entry), let id = entry.assignmentID {
            Button { open(id) } label: { content.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityHint("Opens this work")
        } else {
            content
        }
    }
}

// MARK: Work pane

/// The Work pane: the team's assignments grouped by initiative, or one assignment's own history. The one inspector for the page.
private struct OrchestratorWorkPane: View {
    @Bindable var model: OrchestratorsModel
    @State private var activity: OrchestratorEntry.Kind?

    private var client: OrchestratorClient { model.client }

    var body: some View {
        VStack(spacing: 0) {
            if let inspecting = client.inspecting {
                OrchestratorAssignmentDetail(model: model, id: inspecting)
            } else {
                header
                if let activity {
                    activityList(activity)
                } else {
                    OrchestratorScheduleHeader(client: client)
                        .padding(.horizontal, SHLeadMetrics.paneHeaderInset)
                    SHSearchField("Find work or an engineer", text: $model.query)
                        .padding(.horizontal, SHLeadMetrics.paneHeaderInset)
                        .padding(.vertical, SH.Space.m)
                    list
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.sh.bgWindow)
    }

    private var header: some View {
        HStack(spacing: SHLeadMetrics.paneTabGap) {
            tab("Work", nil)
            tab("Files", .file)
            tab("Usage", .usage)
            Spacer(minLength: SH.Space.m)
            Button { model.paneOpen = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.shIcon(size: SHLeadMetrics.paneHeaderButton))
                .shHelp("Close")
                .accessibilityLabel("Close")
        }
        .padding(.horizontal, SHLeadMetrics.paneHeaderInset)
        .frame(height: SHLeadMetrics.toolbarHeight)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func tab(_ title: String, _ kind: OrchestratorEntry.Kind?) -> some View {
        Button(title) { activity = kind }
            .font(.sh(.ui, weight: .medium))
            .foregroundStyle(activity == kind ? Color.sh.textPrimary : Color.sh.textSecondary)
            .padding(.horizontal, SH.Space.m)
            .frame(height: SHLeadMetrics.toolbarButtonHeight)
            .background(activity == kind ? Color.sh.lineSubtle : Color.clear, in: RoundedRectangle(cornerRadius: SH.Radius.s))
            .buttonStyle(.plain)
            .accessibilityAddTraits(activity == kind ? .isSelected : [])
    }

    private func activityList(_ kind: OrchestratorEntry.Kind) -> some View {
        let entries = client.thread?.activity?.filter { $0.kind == kind } ?? []
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: SH.Space.l) {
                Text(kind == .file ? "Recent edits and writes" : "Recent model calls · tokens")
                    .font(.sh(.caption, weight: .medium)).foregroundStyle(Color.sh.textSecondary)
                if entries.isEmpty {
                    Text(kind == .file ? "No file edits recorded." : "No token counts reported.")
                        .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary)
                }
                ForEach(entries) { entry in
                    let assignment = client.thread?.assignments.first { $0.id == entry.assignmentID }
                    Button {
                        if let assignment { model.inspect(assignment.id) }
                    } label: {
                        VStack(alignment: .leading, spacing: SH.Space.s) {
                            Text(entry.text).font(.sh(.ui, weight: .medium)).multilineTextAlignment(.leading)
                            Text(assignment?.title ?? "Orchestrator").font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .disabled(assignment == nil)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(SH.Space.l)
        }
    }

    @ViewBuilder private var list: some View {
        let work = OrchestratorWork(client.thread, query: model.query)
        if work.total == 0 {
            Text(client.thread == nil && client.loading ? "Reading the team…"
                 : "Engineers the Orchestrator brings in show here, grouped by what they're working on.")
                .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, SHLeadMetrics.paneHeaderInset)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if work.isEmpty {
            Text("No work matches.").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                .padding(.horizontal, SHLeadMetrics.paneHeaderInset)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ScrollView(.vertical) {
                // Moving assignments between sections must replace the accessible rows as
                // well as their headers. A lazy section can retain the pre-stop status.
                VStack(alignment: .leading, spacing: SH.Space.m) {
                    ForEach(work.statusGroups) { group in
                        Section {
                            if !model.folded.contains(group.id) {
                                ForEach(client.orderedWork(group.rows)) { row in
                                    OrchestratorScheduledRow(client: client, id: row.id, open: { model.inspect(row.id) }) { open in
                                        Button(action: open) { OrchestratorWorkRow(row: row) }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("\(row.title), \(row.engineer), \(row.phaseWord)")
                                    }
                                }
                            }
                        } header: {
                            groupHeader(group)
                        }
                    }
                }
                .padding(.horizontal, SHLeadMetrics.paneHeaderInset)
                .padding(.bottom, SH.Space.l)
            }
        }
    }

    private func groupHeader(_ group: OrchestratorWork.Group) -> some View {
        let open = !model.folded.contains(group.id)
        return Button {
            if open { model.folded.insert(group.id) } else { model.folded.remove(group.id) }
        } label: {
            HStack(spacing: SH.Space.s) {
                Text(group.title).font(.sh(.caption, weight: .medium)).lineLimit(1)
                Text("\(group.rows.count)").font(.sh(.caption))
                Spacer(minLength: 0)
                SHTurningChevron(isOpen: open)
                    .font(.sh(.caption, weight: .medium)).accessibilityHidden(true)
            }
            .foregroundStyle(Color.sh.textSecondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, SH.Space.s)
        .accessibilityLabel("\(group.title), \(group.rows.count) assignments, \(open ? "open" : "folded")")
    }
}

private struct OrchestratorWorkRow: View {
    let row: OrchestratorWork.Row

    private var tint: Color {
        switch row.phase {
        case .verified: Color.sh.done
        case .running, .reported: Color.sh.running
        case .stopped: Color.sh.textTertiary
        default: Color.sh.lantern
        }
    }

    var body: some View {
        HStack(spacing: SH.Space.m) {
            VStack(alignment: .leading, spacing: SH.Space.s) {
                Text(row.title).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary).lineLimit(2)
                HStack(spacing: SH.Space.s) {
                    Circle().fill(tint).frame(width: SHLeadMetrics.toolbarDot, height: SHLeadMetrics.toolbarDot)
                    Text([row.detail.isEmpty ? row.phaseWord.capitalized : row.detail, row.engineer].joined(separator: " · "))
                        .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Text(row.updatedAt, style: .relative).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).lineLimit(1)
            Image(systemName: "chevron.right").font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
        }
        .padding(.vertical, SH.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// One assignment's history, newest at the bottom, with its evidence in full. Read-only: nothing here writes to the engineer.
private struct OrchestratorAssignmentDetail: View {
    @Bindable var model: OrchestratorsModel
    let id: AssignmentID

    private var client: OrchestratorClient { model.client }

    private var assignment: OrchestratorAssignment? {
        client.inspection?.assignments.first { $0.id == id } ?? client.thread?.assignments.first { $0.id == id }
    }

    private var engineer: String? {
        guard let assignment else { return nil }
        return client.inspection?.engineers.first { $0.id == assignment.engineerID }?.name
            ?? client.thread?.engineers.first { $0.id == assignment.engineerID }?.name
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: SHLeadMetrics.paneTabGap) {
                Button { model.closeInspection() } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.shIcon(size: SHLeadMetrics.paneHeaderButton))
                    .shHelp("Back to work")
                    .accessibilityLabel("Back to work")
                Text(assignment?.title ?? "Work").font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
                Spacer(minLength: SH.Space.m)
                Button { model.paneOpen = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.shIcon(size: SHLeadMetrics.paneHeaderButton))
                    .shHelp("Close")
                    .accessibilityLabel("Close")
            }
            .padding(.horizontal, SHLeadMetrics.paneHeaderInset)
            .frame(height: SHLeadMetrics.toolbarHeight)
            if let assignment {
                Text([engineer, OrchestratorWork.word(assignment.phase), assignment.model.map { ModelNames.shared.name(of: $0) ?? $0 }]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                    .padding(.horizontal, SHLeadMetrics.paneHeaderInset)
                    .padding(.bottom, SH.Space.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let lead = client.selected, client.inspection != nil {
                OrchestratorNativeThread(model: model, lead: lead, assignment: id)
            } else if client.error == nil {
                SHBusyLabel("Reading this work…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}
