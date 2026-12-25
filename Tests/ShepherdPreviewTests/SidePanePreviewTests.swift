import AppKit
import ShepherdProtocol
import ShepherdRemote
import ShepherdCore
import ShepherdUI
import SwiftUI
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// The thread's side pane as a card beside the thread, its toolbar ending where the card begins (GXSidePane), in light and dark:
///
///     SHEPHERD_PREVIEW_DIR=/tmp/previews swift test --filter SidePanePreviewTests
@Suite("Side pane previews", .serialized, .mainActorExclusive,
       .enabled(if: Preview.enabled && !Preview.liveModel, "set SHEPHERD_PREVIEW_DIR (without SHEPHERD_LIVE_MODEL) to render previews"))
@MainActor
struct SidePanePreviewTests {
    /// The boards' workspace column: a 1600pt window less its sidebar (8 + 248) and the sidebar's 8 more.
    static let column = CGSize(width: 1344, height: 900)

    /// The workspace column as the shell composes it: the thread under the toolbar, the pane card beside both.
    struct PaneWindow<Pane: View>: View {
        let fixture: ThreadFixture
        /// A subagent run's inspector in the pane (GXSubagents): a card under the toolbar, the thread's tray showing it chosen.
        var inspected: String?
        @State private var panes = RightPaneState()
        @ViewBuilder let pane: () -> Pane

        var body: some View {
            ZStack(alignment: .top) {
                RightPaneSplit(state: panes, showPane: true, card: true, inspector: inspected != nil, publishesReserve: true) {
                    ThreadView(store: fixture.store, active: true, isFocused: false, request: fixture.request, commandKey: "preview",
                               agentName: "Investigate", workingDirectory: "~/Developer/Shepherd", inspectSubagent: { _ in },
                               inspectedRunID: inspected, review: { _ in },
                               turnActions: TurnChangesActions(review: { _, _ in }, undo: { _ in nil }, redo: { _ in nil }), listModels: nil,
                               restartPi: { _ in }, authNotice: nil,
                               authActions: ThreadAuthActions(signIn: { _ in }, useModel: { _ in }, models: { ["openai/gpt-5.3-codex"] }),
                               slashLogin: nil, contextDetailsOpen: false)
                        .environment(\.threadCommands, fixture.commands)
                        .environment(\.composerModelDefaults, fixture.modelDefaults)
                } pane: {
                    pane()
                }
                .environment(\.workspaceTopInset, AppLayout.headerHeight)
                ThreadHeader(store: fixture.store, project: "Shepherd", title: "Investigate SwiftUI live preview capabilities",
                             paneOpen: true, paneShortcut: "⇧⌘B", togglePane: {}, rename: {})
                    .padding(.trailing, inspected != nil ? 0 : panes.reserved > 0 ? panes.reserved : panes.defaultWidth + AppLayout.paneCardEdge)
            }
            .background(Color.sh.bgWindow)
        }
    }

    private func tabs(_ selected: SidePaneTab, pullRequest: Int? = 412, browser: Bool = false, files: Int = 7) -> some View {
        SHSidePaneTabs(SidePaneTabs.items(news: [], changedFiles: files, browser: browser,
                                          subagents: (5, .done), pullRequest: pullRequest),
                       selection: selected.rawValue, select: { _ in }, closeShortcut: "⇧⌘B", close: {}) {
            Button("Reset Width") {}
        }
    }

    /// GXSidePane: Changes, with Pull request, Files and Subagents beside it.
    func gxSidePane() async throws {
        let fixture = ThreadFixture(Threads.idle)
        defer { fixture.store.stop() }
        let session = ChangesBoard.session(comment: false)
        try await Preview.render("gx-side-pane", size: Self.column, ready: { fixture.store.ready }) {
            PaneWindow(fixture: fixture) {
                VStack(spacing: 0) {
                    tabs(.changes)
                    ReviewPane(session: session, actions: Reviews.actions, compact: true)
                }
            }
            .task { await fixture.store.run(request: fixture.request) }
        }
    }

    /// `/btw why retry there?` while the thread works: the pane opens on Side chat, last in the strip, with its read-only head
    /// and End over the side chat's own thread (the fork's turns, then the question and its answer) and composer.
    func sideChatTab() async throws {
        let fixture = ThreadFixture(Threads.running)
        var side = Threads.idle
        side.messages += [
            NativeThreadMessage(entryID: "q", role: "user", blocks: [NativeThreadBlock(kind: .text, text: "why retry there?")], truncated: false),
            NativeThreadMessage(entryID: "r", role: "assistant", blocks: [NativeThreadBlock(kind: .text, text:
                "Because the presentation reads `isNative(agent.id)` once per render. Retrying in the view would re-read it on every frame; "
                + "the store keeps the answer, so the thread view stays a pure function of it.")], truncated: false),
        ]
        side.supportedActions = ["send", "abort", "setModel", "setThinking"]
        // The fork's turns are the thread's, but their changes are recorded for the thread only.
        side.turnChanges = nil
        let sideChat = ThreadFixture(side)
        defer { fixture.store.stop(); sideChat.store.stop() }
        try await Preview.render("side-chat-tab", size: Self.column, ready: { fixture.store.ready && sideChat.store.ready }) {
            PaneWindow(fixture: fixture) {
                VStack(spacing: 0) {
                    SHSidePaneTabs(SidePaneTabs.items(news: [], changedFiles: 3, sideChat: true),
                                   selection: SidePaneTab.sideChat.rawValue, select: { _ in }, closeShortcut: "⇧⌘B", close: {}) {
                        Button("Reset Width") {}
                    }
                    SideChatHead(end: {})
                    SHHairline()
                    ThreadView(store: sideChat.store, active: true, isFocused: false, request: sideChat.request, agentName: "Side chat",
                               workingDirectory: "~/Developer/Shepherd", restartPi: { _ in })
                        .environment(\.composerModelDefaults, sideChat.modelDefaults)
                }
                .background(Color.sh.bgRaised)
            }
            .task { await fixture.store.run(request: fixture.request) }
            .task { await sideChat.store.run(request: sideChat.request) }
        }
    }

    /// Every tab the app has, restyled the same way: Browser and Design join the four of the board.
    func gxSidePaneTabs() async throws {
        try await Preview.render("gx-side-pane-tabs", size: CGSize(width: AppLayout.paneDefaultWidth, height: 200)) {
            VStack(spacing: 0) {
                tabs(.changes, browser: true)
                tabs(.pullRequest, browser: true)
                SHSidePaneTabs(SidePaneTabs.items(news: [.browser], changedFiles: 7, browser: true, subagents: (5, .running), pullRequest: 412, design: true),
                               selection: SidePaneTab.files.rawValue, select: { _ in }, closeShortcut: "⇧⌘B", close: {},
                               restore: {}) { Button("Reset Width") {} }
                Spacer()
            }
            .background(Color.sh.bgRaised)
        }
    }

    /// GXSubagents in the whole window: the real shell (sidebar, toolbar, workspace) with a thread whose store a fixture feeds, a tray row clicked
    /// (`toggleSubagentInspector`, which the row calls), and the inspector a card under the toolbar beside the thread.
    func gxSubagentInspectorInTheWindow() async throws {
        _ = try await renderInspectorWindow("gx-subagent-inspector-window", width: 1440)
    }

    /// The toolbar's pill (side-pane button and •••) stays at the window's top right while the inspector card is open, as GXSubagents
    /// draws it: as far from the window's trailing edge as with no pane at all, at every width, with the sidebar shown or hidden, the
    /// branch card shown or hidden, and the side pane open under the inspector too. Every pair of width, sidebar and branch card
    /// is drawn; all twelve combinations took a minute and a half.
    @Test func theToolbarPillStaysAtTheWindowsTopRightWithTheInspectorOpen() async throws {
        var closedWithBranch: [(Appearance, CGFloat)] = []
        for (width, sidebar, branch) in [(AppLayout.windowMinWidth, true, true), (AppLayout.windowMinWidth, false, false),
                                         (1440, true, false), (1440, false, true), (1715, true, true), (1715, false, false)] {
            let name = "pill-\(Int(width))\(sidebar ? "" : "-nosidebar")\(branch ? "-branch" : "")"
            let rest = try await renderInspectorWindow("\(name)-closed", width: width, sidebar: sidebar, branch: branch, inspector: false)
            let open = try await renderInspectorWindow("\(name)-inspector", width: width, sidebar: sidebar, branch: branch)
            if width == 1715, branch { closedWithBranch = rest }
            for (closed, inspected) in zip(rest, open) {
                #expect(closed.1 > 0 && closed.1 < 80, "\(name) \(closed.0): the pill is found at the window's right edge, \(closed.1)pt in")
                #expect(abs(inspected.1 - closed.1) < 1, "\(name) \(inspected.0): with the inspector open the pill ends \(inspected.1)pt from the window's right edge, not \(closed.1)pt")
            }
        }
        let sideAlone = try await renderInspectorWindow("pill-1715-sidepane", width: 1715, branch: true, inspector: false, sidePane: true)
        let both = try await renderInspectorWindow("pill-1715-sidepane-inspector", width: 1715, branch: true, sidePane: true)
        #expect(closedWithBranch.count == sideAlone.count && !sideAlone.isEmpty)
        for (alone, inspected, closed) in zip(zip(sideAlone, both), closedWithBranch).map({ ($0.0.0, $0.0.1, $0.1) }) {
            // With the card alone beside the toolbar, the last column that differs is the card's own (and its lift's), nearer the window's edge
            // than the pill, which stands 8pt in from the edge with no pane (the boards' window padding) and ends left of the card.
            #expect(alone.1 < closed.1, "\(alone.0): the side pane alone ends \(alone.1)pt from the window's right edge, the pill \(closed.1)pt with no pane")
            #expect(abs(inspected.1 - closed.1) < 1, "\(inspected.0): inspector over the side pane, the pill is \(inspected.1)pt in, not \(closed.1)pt")
        }
    }

    enum Appearance: String { case light, dark }

    /// The real shell with a thread's subagent inspector open (`sidePane` also opens its tabs underneath), at `width`; returns, per appearance, how far
    /// the toolbar's pill ends from the window's trailing edge.
    private func renderInspectorWindow(_ name: String, width: CGFloat, sidebar: Bool = true, branch: Bool = false,
                                       inspector: Bool = true, sidePane: Bool = false) async throws -> [(Appearance, CGFloat)] {
        let workspace = try PreviewWorkspace()
        defer { workspace.stop() }
        let space = Space(name: "Shepherd", path: workspace.dir.path)
        var agent = Agent(name: "Investigate SwiftUI live preview capabilities", spaceID: space.id, tabID: TabID(), status: .working, nameIsFinal: true)
        if branch { agent.worktreeBranch = "pi/restyle-native-ui" }
        let pane = LeafPane(cwd: space.path, agentID: agent.id)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        agent.tabID = tab.id
        agent.paneID = pane.id
        try await workspace.seed(ShepherdState(spaces: [space], tabs: [tab], agents: [agent]))
        let vm = workspace.vm
        vm.selectAgent(agent.id)
        if !sidebar { vm.toggleSidebar() }
        if sidePane { vm.showSidePane(.local(agent.id)) }
        let fixture = ThreadFixture(Threads.subagents(Array(Threads.liveRuns.prefix(3)), running: true))
        fixture.transcripts["native-worker"] = Threads.workerTranscript
        defer { fixture.store.stop() }
        let store = vm.threadStores.store(for: agent.id)
        var pass: (began: Date, fed: Date?)?
        var gaps: [(Appearance, CGFloat)] = []
        try await Preview.render(name, size: CGSize(width: width, height: 900), ready: {
            // Each pass mounts the thread again, and its own request (nothing to say in a scratch app) takes the store: once it has,
            // the fixture's takes it back, and the pass is ready when that has held for a moment.
            let now = Date()
            let began = pass?.began ?? now
            if let fed = pass?.fed {
                guard store.ready, store.tray != nil, now.timeIntervalSince(fed) > 0.5 else { return false }
            } else if now.timeIntervalSince(began) > 0.5 {
                pass = (began, now)
                Task { await store.run(request: fixture.request) }
                return false
            } else {
                pass = (began, nil)
                return false
            }
            guard inspector else { pass = nil; return true }
            if vm.subagentInspector.runByAgent[agent.id] == nil { vm.toggleSubagentInspector(agentID: agent.id, runID: "native-worker") }
            guard vm.subagentInspector.runByAgent[agent.id] == "native-worker" else { return false }
            pass = nil
            return true
        }, afterReady: {
            // The preview's window sits off screen. The toolbar is the band across the window's top: the pill is the rightmost thing
            // drawn in it, so its trailing edge is the last column, scanning in from the right, that differs from the window's fill.
            // This pass's window, by its size: a popover, menu or tooltip window another test left off screen is smaller.
            guard let host = NSApplication.shared.windows.first(where: {
                $0.frame.origin.x <= -29_000 && $0.frame.size == CGSize(width: width, height: 900) && $0.contentView != nil
            })?.contentView,
                  let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                gaps.append((gaps.count % 2 == 0 ? .light : .dark, .nan))
                return
            }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let fill = bitmap.colorAt(x: bitmap.pixelsWide - 1, y: 0)?.usingColorSpace(.deviceRGB)
            func differs(_ x: Int) -> Bool {
                (0..<Int(AppLayout.toolbarTop + AppLayout.headerHeight)).contains { y in
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), let fill else { return false }
                    return abs(c.redComponent - fill.redComponent) + abs(c.greenComponent - fill.greenComponent) + abs(c.blueComponent - fill.blueComponent) > 0.02
                }
            }
            let edge = (0..<bitmap.pixelsWide).reversed().first(where: differs)
            gaps.append((gaps.count % 2 == 0 ? .light : .dark, edge.map { CGFloat(bitmap.pixelsWide - 1 - $0) } ?? .nan))
        }) {
            RootView(vm: vm)
        }
        return gaps
    }
}
