import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// One Orchestrator: the conversation with its lead, and the team's work behind it.
///
/// Room for both (iPad, an open iPhone Duo, a wide window) puts the work inspector beside the conversation. Without room it is
/// the phone's drill-in: Work opens full screen from the toolbar, a piece of evidence opens over it, and Back returns to the chat. The
/// conversation is the same view in both, so its scroll position, draft and focus survive a resize or a fold; the inspected
/// assignment lives in the host's read model, so it survives too.
struct OrchestratorLeadScreen: View {
    let host: UUID
    @Environment(MobileOrchestrators.self) private var store
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showsWork = false

    private struct Refresh: Equatable {
        var active: Bool
        var transport: ObjectIdentifier?
    }

    private static func selectedLead(_ session: MobileOrchestrators.Session) -> OrchestratorSummary? {
        session.client.leads.first { $0.id == session.client.selected }
    }

    var body: some View {
        VerticalBars { bars in content(inlineTitle: bars && sizeClass == .regular) }
    }

    private func content(inlineTitle: Bool) -> some View {
        let session = store.session(host)
        let title = OrchestratorPresentation.name(session.flatMap(Self.selectedLead))
        let sidebarHidden = navigator.layout == .pad && navigator.padColumns == .detailOnly
            && navigator.padOrchestratorHost == host && navigator.padPath.isEmpty
        return Group {
            if let session {
                OrchestratorLeadContent(client: session.client, connected: store.owner(host)?.connected == true, showsWork: $showsWork)
            } else {
                SHEmptyState(Text("This Orchestrator is gone"), message: "Its host was forgotten, or it no longer serves Orchestrators.") {}
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color.sh.bgWindow)
        .safeAreaInset(edge: .top, spacing: 0) {
            if inlineTitle {
                HStack(spacing: SH.Space.m) {
                    if sidebarHidden { PadSidebarButton() }
                    Text(title).font(.sh(.ui, weight: .semibold)).lineLimit(1)
                }
                .padding(.horizontal, MobileLayout.padThreadGutter)
                .frame(maxWidth: .infinity, minHeight: SHPadPaneMetrics.duoHeadHeight, alignment: .leading)
                .background(Color.sh.bgWindow)
                .accessibilityAddTraits(.isHeader)
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: inlineTitle ? .title : nil)
        .toolbar {
            if !inlineTitle && sidebarHidden {
                ToolbarItem(placement: .topBarLeading) { PadSidebarButton(inBar: true) }
            }
        }
        // Read again while the screen is up and the app is in front, and not otherwise.
        .task(id: Refresh(active: scenePhase == .active, transport: session?.transport)) {
            guard scenePhase == .active else { return }
            await store.keepFresh(host: host)
        }
    }
}

private struct OrchestratorLeadContent: View {
    let client: OrchestratorClient
    let connected: Bool
    @Binding var showsWork: Bool

    var body: some View {
        GeometryReader { proxy in
            let fold = proxy.verticalFold
            let wide = fold != nil
                || proxy.size.width >= MobileLayout.orchestratorConversationMinWidth + MobileLayout.orchestratorInspectorWidth
            let working = client.leads.first { $0.id == client.selected }?.working ?? 0
            // One stack either way, the conversation first: it keeps its identity (scroll position, focus) as the inspector comes and goes.
            HStack(spacing: 0) {
                OrchestratorConversation(client: client, connected: connected)
                    .paneWidth(wide ? fold?.lowerBound : nil)
                    .padding(.trailing, wide ? (fold.map { $0.upperBound - $0.lowerBound } ?? 0) : 0)
                if wide {
                    SHHairline(.vertical)
                    OrchestratorInspector(client: client)
                        .frame(minWidth: fold == nil ? MobileLayout.orchestratorInspectorWidth : 0,
                               maxWidth: fold == nil ? MobileLayout.orchestratorInspectorWidth : .infinity)
                }
            }
            .toolbar {
                if !wide {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { showsWork = true } label: { Label("Work", systemImage: SHGlyph.reviewQueue.symbolName) }
                            .badge(working)
                            .accessibilityValue(working > 0 ? "\(working) working" : "")
                    }
                }
            }
            .navigationDestination(isPresented: $showsWork) {
                OrchestratorWorkScreen(client: client, presented: $showsWork).modifier(DuoTopEdge()).modifier(DuoClosedColumn())
            }
            // A piece of evidence opened from the chat drills in only where the inspector has no room beside it; widening shows it
            // there instead. One opened from Work is pushed by Work itself, so Back returns to the screen that opened it.
            .navigationDestination(isPresented: Binding(
                get: { !wide && !showsWork && client.inspecting != nil },
                set: { if !$0, !wide, !showsWork { client.inspect(nil) } }
            )) {
                OrchestratorEvidenceScreen(client: client).modifier(DuoTopEdge()).modifier(DuoClosedColumn())
            }
            .onChange(of: wide) { _, wide in if wide { showsWork = false } }
        }
    }
}

/// The lead's conversation, newest at the bottom above the composer.
private struct OrchestratorConversation: View {
    let client: OrchestratorClient
    let connected: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let lines = OrchestratorPresentation.lines(client.thread)
        let gutter = sizeClass == .regular ? MobileLayout.padThreadGutter : MobileLayout.gutter
        Group {
            if lines.isEmpty {
                if client.loading, client.selected != nil, client.thread == nil {
                    SHBusyLabel("Loading conversation…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    SHEmptyState(Text("New Orchestrator"),
                                 message: "Say what you want done. The lead replies, or brings in engineers and plans the work as it goes.") {}
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: MobileLayout.turnItemSpacing) {
                        if client.thread?.before != nil {
                            Button("Earlier messages") { Task { await client.earlier(inspection: false) } }
                                .buttonStyle(.sh(.secondary))
                                .frame(maxWidth: .infinity)
                        }
                        ForEach(lines) { line in
                            OrchestratorLineView(line: line, selected: line.assignment != nil && line.assignment == client.inspecting) {
                                client.inspect($0)
                            }
                        }
                    }
                    .padding(.horizontal, gutter)
                    .padding(.vertical, SH.Space.l)
                    .frame(maxWidth: MobileLayout.threadMaxWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .alignment)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: SH.Space.s) {
                if let error = client.error {
                    SHBanner(.failed, title: "Couldn't reach the lead", message: error, stacked: true) {
                        Button("Retry") { Task { await client.refresh() } }.buttonStyle(.sh(.secondary))
                    }
                } else if !connected {
                    Text("Offline · showing the last known conversation")
                        .font(.sh(.caption))
                        .foregroundStyle(Color.sh.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                OrchestratorComposer(client: client, connected: connected)
            }
            .padding(.horizontal, gutter)
            .padding(.bottom, SH.Space.s)
            .background(Color.sh.bgWindow)
        }
    }
}

/// One text field. Direction goes through the lead: "stop" and "resume" are words to it, and there is no way to message an engineer.
private struct OrchestratorComposer: View {
    @Bindable var client: OrchestratorClient
    let connected: Bool

    var body: some View {
        let empty = client.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(alignment: .bottom, spacing: SH.Space.s) {
            TextField("Message the Orchestrator", text: $client.draft, axis: .vertical)
                .font(.sh(.body))
                .foregroundStyle(Color.sh.textPrimary)
                .lineLimit(1...6)
                .padding(.horizontal, SH.Space.l)
                .padding(.vertical, SH.Space.m)
                .frame(minHeight: SH.Height.touch)
                .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.xxl))
                .accessibilityLabel("Message")
            Button { Task { await client.send() } } label: {
                Image(systemName: "arrow.up").font(.sh(.body, weight: .semibold))
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .tint(Color.sh.primary)
            .controlSize(.large)
            .disabled(empty || !connected)
            .keyboardShortcut(.return, modifiers: .command)
            .accessibilityLabel("Send")
        }
    }
}

/// A line of the conversation or of one assignment's record. A line about an assignment opens that assignment's actual record.
struct OrchestratorLineView: View {
    let line: OrchestratorLine
    let selected: Bool
    /// nil where the line cannot open anything (inside the record itself).
    var open: ((AssignmentID) -> Void)?

    var body: some View {
        switch line.kind {
        case .person:
            Text(line.text)
                .font(.sh(.body))
                .foregroundStyle(Color.sh.textPrimary)
                .textSelection(.enabled)
                .padding(.horizontal, SH.Space.l)
                .padding(.vertical, SH.Space.m)
                .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.l))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, SH.Space.xxl)
        case .lead:
            Text(line.text)
                .font(.sh(.body))
                .foregroundStyle(Color.sh.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .instruction:
            note(symbol: "arrow.turn.down.right", title: line.engineer.map { "Asked \($0)" } ?? "Instruction")
        case .engineer:
            note(symbol: "person", title: line.engineer ?? "Engineer")
        case .progress:
            card(symbol: "ellipsis.circle", title: line.engineer.map { "\($0) · Progress" } ?? "Progress", state: .running)
        case .evidence:
            card(symbol: "checkmark.seal", title: line.engineer.map { "\($0) · Evidence" } ?? "Evidence", state: .done)
        case .file:
            card(symbol: "doc", title: line.engineer.map { "\($0) · File" } ?? "File", state: .idle)
        case .usage:
            card(symbol: "chart.bar", title: line.engineer.map { "\($0) · Usage" } ?? "Usage", state: .idle)
        case .failure:
            card(symbol: "exclamationmark.triangle", title: line.engineer.map { "\($0) · Failed" } ?? "Failed", state: .failed)
        }
    }

    private func note(symbol: String, title: String) -> some View {
        VStack(alignment: .leading, spacing: SH.Space.xxs) {
            Label(title, systemImage: symbol)
                .font(.sh(.caption, weight: .medium))
                .foregroundStyle(Color.sh.textTertiary)
            Text(line.text)
                .font(.sh(.body))
                .foregroundStyle(Color.sh.textSecondary)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func card(symbol: String, title: String, state: AgentState) -> some View {
        let content = HStack(alignment: .top, spacing: SH.Space.m) {
            Image(systemName: symbol)
                .foregroundStyle(state.color)
                .frame(width: SH.Space.xl)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(title).font(.sh(.caption, weight: .medium)).foregroundStyle(Color.sh.textTertiary)
                Text(line.text).font(.sh(.body)).foregroundStyle(Color.sh.textPrimary)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if open != nil, line.opensEvidence { SettingsChevron() }
        }
        .padding(SH.Space.m)
        .background(selected ? Color.sh.bgSelected : Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.m))
        if let open, let assignment = line.assignment, line.opensEvidence {
            Button { open(assignment) } label: { content }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title). \(line.text)")
                .accessibilityHint("Opens the record")
                .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            content.accessibilityElement(children: .combine)
        }
    }
}
