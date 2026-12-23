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
    @Environment(\.horizontalSizeClass) private var sizeClass

    private static func selectedLead(_ session: MobileOrchestrators.Session) -> OrchestratorSummary? {
        session.client.leads.first { $0.id == session.client.selected }
    }

    var body: some View {
        VerticalBars { bars in content(inlineTitle: bars && sizeClass == .regular) }
    }

    private func content(inlineTitle: Bool) -> some View {
        let session = store.session(host)
        let title = OrchestratorLeadRow.name(session.flatMap(Self.selectedLead))
        let sidebarHidden = navigator.layout == .pad && navigator.padColumns == .detailOnly
            && navigator.padOrchestratorHost == host && navigator.padPath.isEmpty
        // The head is the conversation's own, so the inspector beside it starts at the top edge (OrchestratorComposer).
        let head = OrchestratorHead(title: inlineTitle ? title : nil, sidebarHidden: sidebarHidden)
        return Group {
            if let session {
                OrchestratorLeadContent(host: host, client: session.client, connected: store.owner(host)?.connected == true, head: head)
            } else {
                SHEmptyState(Text("This Orchestrator is gone"), message: "Its host was forgotten, or it no longer serves Orchestrators.") {}
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .modifier(head)
            }
        }
        .background(Color.sh.bgWindow)
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: inlineTitle ? .title : nil)
        .toolbar {
            if !inlineTitle && sidebarHidden {
                ToolbarItem(placement: .topBarLeading) { PadSidebarButton(inBar: true) }
            }
        }
        .modifier(OrchestratorRefresh(host: host))
    }
}

/// The title over the conversation where the bars run down the side (iPhone Duo open); nothing where `title` is nil.
private struct OrchestratorHead: ViewModifier {
    let title: String?
    let sidebarHidden: Bool

    func body(content: Content) -> some View {
        content.safeAreaInset(edge: .top, spacing: 0) {
            if let title {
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
    }
}

private struct OrchestratorLeadContent: View {
    let host: UUID
    let client: OrchestratorClient
    let connected: Bool
    let head: OrchestratorHead
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        GeometryReader { proxy in
            let fold = proxy.verticalFold
            let wide = OrchestratorDrillIn.hasRoom(proxy)
            let working = client.leads.first { $0.id == client.selected }?.working ?? 0
            // One stack either way, the conversation first: it keeps its identity (scroll position, focus) as the inspector comes and goes.
            HStack(spacing: 0) {
                OrchestratorConversation(host: host, client: client, connected: connected)
                    .modifier(head)
                    .paneWidth(wide ? fold?.lowerBound : nil)
                    .padding(.trailing, wide ? (fold.map { $0.upperBound - $0.lowerBound } ?? 0) : 0)
                if wide {
                    SHHairline(.vertical)
                    OrchestratorInspector(host: host, client: client,
                                          headHeight: head.title == nil ? SH.Height.touch : SHPadPaneMetrics.duoHeadHeight)
                        .frame(minWidth: fold == nil ? MobileLayout.orchestratorInspectorWidth : 0,
                               maxWidth: fold == nil ? MobileLayout.orchestratorInspectorWidth : .infinity)
                }
            }
            .toolbar {
                if !wide {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { navigator.open(.projects(.orchestratorWork(host: host))) } label: { Label("Work", systemImage: SHGlyph.reviewQueue.symbolName) }
                            .badge(working)
                            .accessibilityValue(working > 0 ? "\(working) working" : "")
                    }
                }
            }
            .modifier(OrchestratorDrillIn(host: host, client: client))
        }
    }
}

/// Keeps the stack over an Orchestrator's conversation in step with its room and its inspected assignment (`NavigationCarry.drillIn`).
/// Work and a record are routes on the window's stack: destinations of the chat's own, nested in the pushed screen, sent SwiftUI
/// around the covered screens for seconds as one opened. The chat, Work and the record each carry this, since a covered screen
/// hears of no change until it is shown again.
struct OrchestratorDrillIn: ViewModifier {
    let host: UUID
    let client: OrchestratorClient
    @Environment(MobileNavigator.self) private var navigator
    /// Whether Work has room beside the chat; nil until measured.
    @State private var beside: Bool?

    private struct Key: Equatable {
        let beside: Bool?
        let inspecting: AssignmentID?
    }

    static func hasRoom(_ proxy: GeometryProxy) -> Bool {
        proxy.verticalFold != nil || proxy.size.width >= MobileLayout.orchestratorConversationMinWidth + MobileLayout.orchestratorInspectorWidth
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool?.self) { proxy in proxy.size.width > 0 ? Self.hasRoom(proxy) : nil } action: { beside = $0 }
            .onChange(of: Key(beside: beside, inspecting: client.inspecting), initial: true) { _, now in
                guard let beside = now.beside else { return }
                navigator.drillIntoOrchestrator(host: host, beside: beside, inspecting: now.inspecting != nil)
            }
    }
}

/// The lead's conversation, newest at the bottom above the composer.
private struct OrchestratorConversation: View {
    let host: UUID
    let client: OrchestratorClient
    let connected: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var bottomInset: CGFloat = 0

    var body: some View {
        let gutter = sizeClass == .regular ? MobileLayout.padThreadGutter : MobileLayout.gutter
        OrchestratorTranscript(host: host, client: client)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                VStack(spacing: SH.Space.s) {
                    if let error = client.error {
                        SHBanner(.failed, title: OrchestratorWords.unreachable, message: error, stacked: true) {
                            Button("Try again") { Task { await client.retryRead() } }.buttonStyle(.sh(.secondary))
                        }
                    } else if !connected {
                        Text("Offline · showing the last known conversation")
                            .font(.sh(.caption))
                            .foregroundStyle(Color.sh.textTertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, gutter)
                // The thread's own composer, which brings its own gutter and bottom inset. At regular width it sits as high as a
                // thread's (iPadThread); a phone keeps its own gap (OrchestratorComposerPhone).
                VerticalBars { bars in
                    OrchestratorComposerHost(host: host, client: client)
                        .environment(\.composerBottomPadding, sizeClass == .regular
                            ? MobileLayout.composerBottomPadding(compact: false, bottomInset: bottomInset, sideBars: bars) : nil)
                }
            }
            .background(Color.sh.bgWindow)
        }
        // Measured around the composer's inset, which would otherwise shrink what it measures.
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomInset = $0 }
    }
}
