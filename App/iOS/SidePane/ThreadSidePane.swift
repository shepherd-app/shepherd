import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdRemote

/// The thread with its side pane on regular width (DuoOpenSidePane, DuoBookSidePane; the Mac's right sidebar). The pane docks by
/// `PadSplitLayout.pane`: beside the thread while the thread keeps 400pt and the pane 380pt, else over the thread's column. Half open
/// (iPhone Duo), the thread ends at the fold and the pane starts after it. The thread stays mounted either way, so its poll, draft,
/// scroll and toolbar (the side-pane button among it) stay.
struct ThreadWithSidePane: View {
    let ref: AgentRef
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// False for a thread kept mounted behind the selected one (`PadDetailRoot`): the pane is the
    /// selected thread's alone, and its thread keeps its place in the view.
    @Environment(\.threadDetailActive) private var active

    var body: some View {
        let pane = navigator.sidePane
        let open = pane.isOpen && active
        if open, pane.tab == .changes, navigator.reviewPresentation.state(for: ref).padLayout == .full {
            PadChangesFull(ref: ref)
        } else {
            GeometryReader { proxy in
                // iPhone Duo's inner display has two halves, the hinge between them: half open it reports the fold, flat it
                // reports none, but the halves are there and the board splits at the middle either way (DuoOpenSidePane), where the
                // column is wide enough for both (`splitsAtMiddle`).
                let hinged = navigator.hingeClosed != nil
                let measured = proxy.size.width
                let column = open && PadSplitLayout.pane(column: measured) == .alone ? navigator.paneColumn(measured: measured) : measured
                let seam = proxy.verticalFold ?? (hinged && PadSplitLayout.splitsAtMiddle(column: column) ? proxy.seam : nil)
                let dock = PadSplitLayout.pane(column: column)
                let alone = open && seam == nil && dock == .alone
                // Covering the thread on the Duo, the pane is flat under the bar: pulled up as a card it would sit under the
                // thread's title and buttons, which still span that bar.
                let floating = seam == nil && !(alone && hinged)
                let _ = open ? SHRenderProbe.tick(alone ? "sidePane.covers" : "sidePane.beside") : ()
                let threadWidth = seam?.lowerBound ?? dock.width.map { column - $0 - PadSplitLayout.dividerWidth }
                HStack(spacing: 0) {
                    ThreadScreen(ref: ref)
                        .environment(\.composerCovered, alone)
                        .paneWidth(open ? (alone ? 0 : seam?.lowerBound) : nil)
                        .padding(.trailing, open ? seam.map { $0.upperBound - $0.lowerBound } ?? 0 : 0)
                        // The thread takes its final width at once while the pane slides in or out over the freed room, as the Mac's
                        // does (`RightPaneSplit`): its text wraps once, never on every frame of the slide. A pane that covers the
                        // thread (`alone`) fades it instead.
                        .transaction(value: open) { if !alone { $0.animation = nil } }
                        .opacity(alone ? 0 : 1)
                        .accessibilityHidden(alone)
                    if open {
                        // Across the hinge the pane is the screen's flat second half; otherwise a card.
                        if !alone, seam != nil { SHHairline(.vertical, color: Color.sh.lineStrong).ignoresSafeArea(.container, edges: .vertical) }
                        ThreadSidePane(ref: ref, floating: floating)
                            .modifier(FloatingPaneEdges(floating: floating, containerTop: proxy.frame(in: .global).minY))
                            .paneWidth(seam != nil || alone ? nil : dock.width)
                            .shTransition(.pane, edge: .trailing)
                    }
                }
                // The room the pane slides into is the thread's own colour: the navigation stack's backing is black there.
                .background(Color.sh.bgWindow.ignoresSafeArea())
                .environment(\.threadTitleMaxWidth, open && !alone ? threadWidth : nil)
                // The thread's title leads its bar instead of centering across it (iPadThread, DuoOpenSidePane).
                .toolbarRole(sizeClass == .regular ? .editor : .automatic)
                .shAnimation(.pane, value: open)
            }
        }
    }
}

/// The card pane runs the screen's full height as the boards draw it (iPadPaneFiles: 30pt from the top, 8pt from the bottom), beside
/// the thread's bar rather than below it. The bar's room is the container's own top (`containerTop` below the screen's), not a safe area
/// the pane can ignore, so the pane is pulled up by it; the home indicator's is ignored.
private struct FloatingPaneEdges: ViewModifier {
    let floating: Bool
    let containerTop: CGFloat

    @ViewBuilder func body(content: Content) -> some View {
        if floating {
            content
                .ignoresSafeArea(.container, edges: .bottom)
                .padding(.top, MobileLayout.sidePaneTop - MobileLayout.sidePaneInset - containerTop)
        } else {
            content
        }
    }
}

/// A thread pushed over a stack: with its side pane on regular width, alone on a phone.
struct ThreadDestination: View {
    let ref: AgentRef
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        if navigator.layout == .pad {
            ThreadWithSidePane(ref: ref)
        } else {
            // One screen per thread: a walk that swaps the stack's top (`MobileCommandTarget`) never reuses another's.
            ThreadScreen(ref: ref).id(ref)
        }
    }
}

private extension PadSplitLayout.PaneDock {
    var width: CGFloat? {
        if case .beside(let width) = self { width } else { nil }
    }
}

/// The side pane (DuoSidePaneTabs): its tabs, then the open tab. Changes, Terminal and Subagents host the screens iOS already has;
/// Files (`ThreadFilesPane`, files.v1) and Browser (`ThreadBrowserPane`, browser.tunnel.v1) are their own views.
struct ThreadSidePane: View {
    let ref: AgentRef
    /// A card on the lift, 8pt in from its edges (iPadPaneFiles); false is the flat half of a Duo
    /// (DuoOpenSidePane).
    var floating = false
    @Environment(MobileNavigator.self) private var navigator
    @Environment(ThreadStores.self) private var threads
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        let pane = navigator.sidePane
        let store = threads.store(for: ref)
        let review = ReviewStores.shared.store(for: ref)
        // Side chat while the thread has one (`/btw`); one ended elsewhere leaves the pane on Changes.
        let sideChat = SideChats.of(ref, hosts: hosts) != nil
        let shown = PadSidePaneTab.allCases.filter { $0 != .sideChat || sideChat }
        let tab = shown.contains(pane.tab) ? pane.tab : .changes
        VStack(spacing: 0) {
            SHPadPaneHead(SidePaneTabs.items(shown, review: review, thread: store, terminals: runningTerminals(ref)),
                          selection: tab.rawValue, select: { id in PadSidePaneTab(rawValue: id).map(pane.show) },
                          height: floating ? SHPadPaneMetrics.headHeight : SHPadPaneMetrics.duoHeadHeight) {
                SidePaneOptions(ref: ref, tab: tab)
            }
            Group {
                switch tab {
                case .changes: SidePaneChanges(ref: ref)
                case .files: ThreadFilesPane(thread: ref)
                case .terminal: TerminalScreen(ref: ref, embedded: true)
                case .subagents: PadSubagentInspector(ref: ref)
                case .browser: ThreadBrowserPane(thread: ref)
                case .sideChat: SideChatPane(thread: ref)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(floating ? Color.sh.bgRaised : Color.sh.bgWindow)
        .modifier(SidePaneCard(floating: floating))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Side pane")
    }
}

/// The pane as a card at radius 20 on the lift with 8pt around it, or as it is.
private struct SidePaneCard: ViewModifier {
    let floating: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if floating {
            content
                .shCard(radius: MobileLayout.sidePaneRadius, fill: Color.sh.bgRaised, line: Color.sh.lineSubtle, lift: true)
                .padding(MobileLayout.sidePaneInset)
        } else {
            content
        }
    }
}

/// The pane's ⋯: the open tab's options, then Hide side pane.
private struct SidePaneOptions: View {
    let ref: AgentRef
    let tab: PadSidePaneTab
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        if tab == .changes {
            SidePaneChangesOptions(ref: ref)
        }
        Button("Hide side pane", systemImage: "sidebar.right") { navigator.sidePane.isOpen = false }
    }
}

/// The pane's tabs and the thread menu's rows: one glyph and name per tab, with what each says of its work.
@MainActor
enum SidePaneTabs {
    static func systemImage(_ tab: PadSidePaneTab) -> String {
        switch tab {
        case .changes: "plus.forwardslash.minus"
        case .files: "folder"
        case .terminal: "apple.terminal"
        case .subagents: SHGlyph.gitBranch.symbolName
        case .browser: "globe"
        case .sideChat: "bubble.left.and.bubble.right"
        }
    }

    static func items(_ tabs: [PadSidePaneTab], review: ReviewStore, thread: NativeThreadStore, terminals: Int) -> [SHPadPaneTab] {
        let subagentsRun = nativeRunTally(thread.subagents).map { AgentState($0.phase) } == .running
        return tabs.map { tab in
            let count: Int? = switch tab {
            case .changes: review.loaded ? review.entries.count : nil
            default: nil
            }
            let status: AgentState? = switch tab {
            case .terminal: terminals > 0 ? .running : nil
            case .subagents: subagentsRun ? .running : nil
            default: nil
            }
            return SHPadPaneTab(id: tab.rawValue, title: tab.title, systemImage: systemImage(tab), count: count, status: status)
        }
    }
}
