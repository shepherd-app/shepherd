import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions

/// The side pane's tab strip over the current tab (PaneStates, Review, SubagentList, FilesTab): Changes, with
/// its count of changed files, the branch's Pull request, a local thread's Browser, Files with the space's file browser,
/// and Subagents with its count of runs.
/// The subagent inspector is not a tab: it takes the
/// whole pane over while a run is inspected (`AgentLayoutView`), and the Subagents tab is the list
/// that opens it.
struct SidePaneView: View {
    var vm: ShepherdViewModel
    let owner: SidePaneOwner
    let tab: SidePaneTab
    let news: Set<SidePaneTab>
    let review: ReviewSession?
    let store: NativeThreadStore
    var maximized = false
    /// The layout is on screen: the Browser answers its chords.
    var active = true
    /// Opens a run in the inspector over the pane (the Subagents tab).
    var inspect: (ChildRun) -> Void = { _ in }

    var body: some View {
        VStack(spacing: 0) {
            SidePaneTabBar(vm: vm, owner: owner, tab: tab, news: news, review: review, store: store, maximized: maximized)
                // The tab's brief tip hangs below the strip, over the tab's page.
                .zIndex(1)
            ZStack {
                switch tab {
                case .changes:
                    if let review {
                        VStack(spacing: 0) {
                            // The branch card sits at the top of Changes, inside the pane (GXSidePane), never over the transcript.
                            if !maximized { branchCard }
                            ReviewPaneHost(session: review, actions: vm.reviewActions(for: review, remote: owner.isRemote), store: store,
                                           maximized: maximized, compact: !maximized)
                                .id(review.id)
                        }
                        .shTransition(.content)
                    }
                case .browser:
                    switch owner {
                    case .local(let agentID):
                        BrowserPane(vm: vm, session: vm.browsers.session(for: agentID), store: store, active: active)
                            .shTransition(.content)
                    case .remote(let ref):
                        // A remote thread's page renders here and reaches its host through the tunnel.
                        BrowserPane(vm: vm, session: vm.browsers.session(for: ref, hosts: vm.remoteHosts), store: store, active: active)
                            .shTransition(.content)
                    }
                case .pullRequest:
                    pullRequestContent
                        .shTransition(.content)
                case .subagents:
                    SubagentListTab(store: store, inspect: inspect)
                        .shTransition(.content)
                case .files:
                    filesContent
                        .shTransition(.content)
                case .sideChat:
                    switch vm.sideChat(of: owner) {
                    case .local(let sideChat)?:
                        SideChatTab(vm: vm, owner: owner, sideChatID: sideChat, active: active)
                            .id(sideChat)
                            .shTransition(.content)
                    case .remote(let sideChat)?:
                        // Another Mac's thread: its side chat runs there, and reads and answers as its thread does here.
                        VStack(spacing: 0) {
                            SideChatHead(end: { [vm, owner] in vm.endSideChat(of: owner) })
                            SHHairline()
                            RemoteAgentThreadPane(vm: vm, ref: sideChat, agentName: "Side chat", isFocused: false, active: active,
                                                  engine: vm.remoteAgent(sideChat)?.engine)
                        }
                        .id(sideChat)
                        .shTransition(.content)
                    case nil:
                        EmptyView()
                    }
                case .design:
                    if let board = vm.paneBoard(owner) {
                        BoardPane(board: board, references: vm.paneReferences(owner), open: { vm.openBoardReference(owner, board.reference.unpinned) },
                                  expand: maximized ? nil : { vm.toggleSidePaneMaximized(owner) },
                                  fullscreen: maximized, active: active,
                                  settle: { accept in vm.settlePaneBoard(owner, board, accept: accept) })
                            .id(board.copy?.uuidString ?? board.reference.string)
                            .shTransition(.content)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.sh.bgRaised)
    }

    @ViewBuilder
    private var branchCard: some View {
        switch owner {
        case .local(let agentID):
            BranchCardPaneHost(store: vm.branchCardStore(for: agentID))
        case .remote(let ref):
            BranchCardPaneHost(store: vm.remoteBranchCardStore(for: ref),
                               runsOn: vm.remoteHosts.allConnections.first { $0.id == ref.hostID }?.config.name)
        }
    }

    @ViewBuilder
    private var pullRequestContent: some View {
        if case .local(let agentID) = owner, let pullRequest = vm.branchPullRequests[agentID] {
            PullRequestTab(vm: vm, store: pullRequest, agentID: agentID)
        } else {
            SHEmptyState(Text("No pull request"), message: "This thread's branch has no pull request on GitHub.", showsMark: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var filesContent: some View {
        switch owner {
        case .local(let agentID):
            if let model = vm.fileTree(for: agentID) {
                FilesTab(model: model, agentPath: vm.threadStores.existing(for: agentID)?.editingPath, changes: review?.fileChanges(), active: active)
                    .id(model.rootPath)
            } else {
                Text("Loading files…")
                    .font(.sh(.caption))
                    .foregroundStyle(Color.sh.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task { vm.ensureFileTree(owner) }
            }
        case .remote(let ref):
            if let model = vm.fileTree(for: ref) {
                FilesTab(model: model, agentPath: vm.remoteThreadStores.existing(for: ref)?.editingPath,
                         changes: review?.fileChanges(host: vm.remoteHosts.allConnections.first { $0.id == ref.hostID }?.config.name ?? "the host"),
                         active: active)
                    .id(model.rootPath)
                    .task { vm.ensureFileTree(owner) }
            } else {
                FilesUnavailableView(host: vm.remoteHosts.allConnections.first { $0.id == ref.hostID }?.config.name)
                    .task { vm.ensureFileTree(owner) }
            }
        }
    }
}

/// The strip, in a view of its own: a count that changes redraws it, not the tab under it.
private struct SidePaneTabBar: View {
    var vm: ShepherdViewModel
    let owner: SidePaneOwner
    let tab: SidePaneTab
    let news: Set<SidePaneTab>
    let review: ReviewSession?
    let store: NativeThreadStore
    let maximized: Bool

    var body: some View {
        let tabs = vm.sidePaneTabs(for: owner)
        SHSidePaneTabs(SidePaneTabs.items(news: news, changedFiles: review.flatMap { $0.isLoading ? nil : $0.files.count },
                                          browser: tabs.contains(.browser),
                                          subagents: SidePaneTabs.subagents(store.subagents),
                                          pullRequest: tabs.contains(.pullRequest) ? pullRequest?.selection?.number : nil,
                                          design: tabs.contains(.design), sideChat: tabs.contains(.sideChat)),
                       selection: tab.rawValue,
                       select: { id in SidePaneTab(rawValue: id).map { vm.showSidePane(owner, tab: $0) } },
                       closeShortcut: vm.keybindings.display(.toggleRightPane),
                       close: { vm.hideSidePane(owner) },
                       restore: maximized ? { vm.toggleSidePaneMaximized(owner) } : nil) {
            // The pane's ⋯ menu: what the tab on screen offers, then the pane's own. Split below,
            // Open in its own window and Show tabs wait for the tabs that need them.
            if tab == .changes, let review {
                ReviewOptionItems(session: review, maximized: maximized, compact: !maximized, toggleMaximized: { vm.toggleSidePaneMaximized(owner) })
                Divider()
            }
            if tab == .pullRequest, let ref = pullRequest?.selection {
                Button("Copy Link") { ShepherdViewModel.copyForgeLink(ref) }
                Button("Open on GitHub") { ShepherdViewModel.openForgeURL(ref) }
                Divider()
            }
            Button("Reset Width") { vm.subagentInspector.width = 0 }
                .disabled(vm.subagentInspector.width == 0)
        }
        // The branch's pull request is looked up as the pane opens and again after each turn,
        // which is when the agent may have opened one.
        .task(id: store.running) {
            if case .local(let agentID) = owner, !store.running { vm.refreshBranchPullRequest(agentID) }
        }
    }

    private var pullRequest: ForgeStore? {
        if case .local(let agentID) = owner { vm.branchPullRequests[agentID] } else { nil }
    }
}

/// The strip's tabs, from what each one holds.
enum SidePaneTabs {
    /// `subagents` is the thread's run count and status; nil while it has none (no tab).
    /// `pullRequest` is the branch's pull request's number; nil while it has none (no tab).
    static func items(news: Set<SidePaneTab>, changedFiles: Int?, browser: Bool = true,
                      subagents: (count: Int, status: AgentState)? = nil, pullRequest: Int? = nil, design: Bool = false,
                      sideChat: Bool = false) -> [SHSidePaneTab] {
        SidePaneTab.tabs(browser: browser, pullRequest: pullRequest != nil, design: design, sideChat: sideChat).compactMap { tab in
            let count: Int? = switch tab {
            case .changes: changedFiles
            case .browser, .pullRequest, .design, .sideChat: nil
            case .files: nil
            case .subagents: subagents?.count
            }
            if tab == .subagents, subagents == nil { return nil }
            return SHSidePaneTab(id: tab.rawValue, title: tab.title, systemImage: tab.systemImage, count: count,
                                 badge: tab == .pullRequest ? pullRequest.map { "#\($0)" } : nil, news: news.contains(tab), status: tab == .subagents ? subagents?.status : nil, shortcut: tab.shortcutDisplay)
        }
    }
}

/// The Side chat tab (`/btw`): a head row like Pull request's (GXPanePR `.prh`), saying the side chat is a read-only fork,
/// with End, then the side chat's own thread and composer, as a thread draws them. Its composer keeps the conversation going;
/// End deletes it.
struct SideChatTab: View {
    var vm: ShepherdViewModel
    let owner: SidePaneOwner
    let sideChatID: AgentID
    let active: Bool

    var body: some View {
        VStack(spacing: 0) {
            SideChatHead(end: { [vm, owner] in vm.endSideChat(of: owner) })
            SHHairline()
            AgentThreadPane(
                store: vm.threadStores.store(for: sideChatID),
                input: vm.threadStores.input(for: sideChatID),
                active: active,
                isFocused: false,
                request: { [vm, sideChatID] in try await vm.nativeThread(sideChatID, request: $0) },
                preview: piSessionID.map { [vm, cwd] in PiSessionFile.previewLoader(sessionID: $0, cwd: cwd ?? "", sessionsRoot: vm.pi.sessionsRoot) },
                agentName: "Side chat",
                workingDirectory: cwd,
                restartPi: { [vm, sideChatID] in vm.retryAgentStart(sideChatID, newConversation: $0) })
            // A side chat is never the selection: the person is on it while they watch its owner and its tab shows.
            .announcesUnsentMessages(of: vm.threadStores.store(for: sideChatID)) { [vm, owner, active] in
                guard active else { return false }
                return switch owner {
                case .local(let id): vm.isWatching(.agent(id))
                case .remote(let ref): vm.isWatching(.remote(ref))
                }
            }
            .environment(\.threadHarness, record?.engine ?? .pi)
        }
    }

    /// Read without observing the side chat's later changes, as a mounted thread keeps its store (`WorkerThread`).
    private var record: Agent? { vm.state.agents.first { $0.id == sideChatID } }
    private var piSessionID: String? { record?.effectivePiSessionID }
    private var cwd: String? {
        guard let record, let pane = record.paneID else { return nil }
        return vm.state.tabs.first { $0.id == record.tabID }?.layout.leaf(withID: pane)?.cwd
    }
}

/// The Side chat tab's head: "Read-only" in Pull request's quiet pill, what it is, and End.
struct SideChatHead: View {
    let end: () -> Void

    var body: some View {
        HStack(spacing: SH.Space.m) {
            Text("Read-only")
                .font(.sh(.caption, weight: .medium))
                .foregroundStyle(Color.sh.textPrimary)
                .padding(.horizontal, SH.Space.m)
                .padding(.vertical, SH.Space.xxs)
                .background(Color.sh.bgSelected, in: RoundedRectangle(cornerRadius: AppLayout.prPaneBoxRadius))
            Text("A fork of this thread")
                .font(.sh(.ui, weight: .regular))
                .foregroundStyle(Color.sh.textTertiary)
                .lineLimit(1)
            Spacer(minLength: SH.Space.m)
            Button("End", action: end)
                .buttonStyle(PaneWordButtonStyle(emphasis: false))
                .help("End the side chat and delete it")
        }
        .padding(.leading, AppLayout.prPaneColumnLeading)
        .padding(.trailing, SH.Space.m)
        .frame(height: AppLayout.prPaneHeadHeight)
        .accessibilityElement(children: .contain)
    }
}

/// A pane action as words (GXPanePR `.lk`, GXPaneFilesEdit's Revert and Save): the lead one in `textPrimary` medium, the other quiet; dimmer while it can't act.
struct PaneWordButtonStyle: ButtonStyle {
    let emphasis: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.sh(.ui, weight: emphasis ? .medium : .regular))
            .foregroundStyle(emphasis ? Color.sh.textPrimary : Color.sh.textSecondary)
            .opacity(enabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
            .padding(.horizontal, SH.Space.s)
            .frame(minHeight: SH.Height.controlM)
            .contentShape(Rectangle())
    }
}
