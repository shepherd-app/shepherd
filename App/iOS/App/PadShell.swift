import SwiftUI
import ShepherdUI
import ShepherdRemote

/// iPad (iPadThread, iPadSidebar, iPadPortrait boards) and iPhone Duo's inner display (DuoOpenThread, DuoBook): the Mac's sidebar as the
/// boards' floating glass card beside the selected thread in landscape; in portrait the thread takes the width and the card slides over
/// it. The sidebar is the home track's `PadSidebar`; with no thread selected the detail shows its `PadOverview`. Other screens are pushed
/// over the detail. The thread's side pane docks beside it (`ThreadWithSidePane`), by the Mac's rule: where it leaves the thread too
/// little beside the sidebar, the sidebar slides over the thread instead (`PadSplitLayout.sidebarFitsBesidePane`). Half open (the book
/// pose) the card takes the display on the fold's left and the thread the right. In the laptop pose the thread takes the window as an
/// arrangement (DuoLaptop, `PadArrangedThread`).
///
/// The card is ours, not a split view's system sidebar (which left an empty blurred column behind the card when its own Show sidebar
/// was pressed): the detail is one stack, its root offers Show sidebar (`PadSidebarButton`), and `navigator.padColumns` says whether
/// the card shows (`.detailOnly` hides it).
struct PadShell: View {
    @Environment(MobileNavigator.self) private var navigator
    @Environment(MobileHosts.self) private var hosts

    /// False until the first pass has measured the window: the columns are then worked out from the window's shape here, in the
    /// first frame, instead of read from the navigator, which was told nothing yet. The sidebar is never drawn in the wrong place
    /// and slid to the right one.
    @State private var measured = false

    var body: some View {
        @Bindable var navigator = navigator
        GeometryReader { proxy in
            // The sidebar slides over the thread in portrait, and beside an open pane that leaves
            // the thread too little (iPhone Duo's inner display).
            // A device with a hinge is an iPhone Duo, whose flat display has a narrower column than an iPad's.
            let docked = navigator.hingeClosed == nil ? MobileLayout.sidebarWidth : MobileLayout.duoSidebarWidth
            let overlays = navigator.padOverlays(window: proxy.size)
            let laptop = proxy.horizontalFold != nil
            let fold = proxy.verticalFold
            // Half open (iPhone Duo): the card fills the display on the fold's left and the thread starts on its right.
            let column = fold?.lowerBound ?? (overlays ? MobileLayout.sidebarOverlayWidth : docked)
            let detailLeading = fold?.upperBound ?? column
            let noHosts = hosts.hosts.isEmpty
            let shown = (measured ? navigator.padColumns : navigator.desiredPadColumns(overlays: overlays, noHosts: noHosts)) != .detailOnly
            let beside = shown && !overlays
            // Only over the detail's root, where no Back swipe starts at the same edge.
            let swipes = overlays && navigator.padPath.isEmpty && !navigator.padShowsDesign && !navigator.padShowsForgeWide
                && !navigator.padShowsFullReview
            // The sidebar beside a screen it opened (iPadAutomations, iPadFleet, iPadHooks): no Back; the sidebar is the way out.
            let hidesBack = navigator.hingeClosed == nil && beside && navigator.padSelection == nil && navigator.padOrchestratorHost == nil && navigator.padPath.count <= 1
            Group {
                if let arranged = navigator.sidePane.arranged, arranged == navigator.padSelection {
                    PadArrangedThread(ref: arranged)
                } else {
                    ZStack(alignment: .leading) {
                        NavigationStack(path: $navigator.padPath) {
                            PadDetailRoot().modifier(DuoTopEdge())
                                .gesture(PadSidebarSwipe(opening: true, enabled: swipes && !shown) {
                                    withSHAnimation(.pane) { navigator.padColumns = .all }
                                })
                                .mobileDestinations(hidesBack: hidesBack)
                        }
                        // Under the sidebar's scrim: VoiceOver stays out of the thread it covers.
                        .accessibilityHidden(overlays && shown)
                        // The detail is laid out at the width it will have, at once, and slides to its place: its text wraps once, not on
                        // every frame of the slide as a padding that animated would make it (the side pane opening or closing).
                        .frame(width: proxy.size.width - (beside ? detailLeading : 0), alignment: .leading)
                        .animation(nil, value: beside)
                        .offset(x: beside ? detailLeading : 0)
                        if overlays, shown {
                            Color.sh.scrim
                                .ignoresSafeArea()
                                .onTapGesture { withSHAnimation(.pane) { navigator.padColumns = .detailOnly } }
                                .gesture(PadSidebarSwipe(opening: false, enabled: swipes) {
                                    withSHAnimation(.pane) { navigator.padColumns = .detailOnly }
                                })
                                .accessibilityHidden(true)
                                .transition(.opacity)
                        }
                        PadSidebar(overlays: overlays, topInset: navigator.hingeClosed == nil ? max(proxy.safeAreaInsets.top, MobileLayout.padSidebarBarTop) : proxy.safeAreaInsets.top)
                            .frame(width: column)
                            .gesture(PadSidebarSwipe(opening: false, enabled: swipes && shown) {
                                withSHAnimation(.pane) { navigator.padColumns = .detailOnly }
                            })
                            .offset(x: shown ? 0 : -(column + SHSidebarMetrics.panelInset * 2))
                            .allowsHitTesting(shown)
                            .accessibilityElement(children: .contain)
                            // Modal while it covers, so the detail's bar items are out of reach too.
                            .accessibilityAddTraits(overlays && shown ? .isModal : [])
                            // VoiceOver's two-finger scrub does what a tap on the scrim does; a docked sidebar stays.
                            .accessibilityAction(.escape) {
                                guard overlays else { return }
                                withSHAnimation(.pane) { navigator.padColumns = .detailOnly }
                            }
                            .accessibilityHidden(!shown)
                    }
                    // The detail is narrower than the window now (its offset takes the rest): the base still fills all of it.
                    .frame(width: proxy.size.width, alignment: .leading)
                    .background(Color.sh.bgBase)
                    .shAnimation(.pane, value: shown)
                }
            }
            .onChange(of: overlays, initial: true) { _, overlays in
                navigator.padWindow = proxy.size
                navigator.padSidebarOverlays = overlays
                navigator.padHasNoHosts = noHosts
                navigator.layOutPadColumns(navigator.desiredPadColumns(overlays: overlays))
                measured = true
            }
            // Folding into the laptop pose with a thread open, or opening one in it, arranges it
            // (DuoLaptop); laid flat it stays so, its composer a card (DuoLaptopOpen), until Back.
            .onChange(of: laptop, initial: true) { _, laptop in navigator.poseLaptop(laptop) }
            .onChange(of: navigator.padSelection) { _, _ in navigator.arrangeLaptop() }
            // The book pose is the list beside the thread (DuoBook), so it ends the arrangement; turned back to the laptop pose
            // the thread arranges again. The system's fold alone: a remembered one from the last launch must not end it.
            .onChange(of: proxy.systemVerticalFold != nil, initial: true) { _, book in
                if book { navigator.endArrangementForBook() }
            }
            .onChange(of: proxy.size) { _, size in navigator.padWindow = size }
            // The first Mac added, or the last removed.
            .onChange(of: noHosts) { _, noHosts in
                navigator.padHasNoHosts = noHosts
                navigator.syncPadColumns()
            }
            // Kept for the next launch's first frame (`FoldMemory`).
            .onChange(of: proxy.systemVerticalFold, initial: true) { _, fold in FoldMemory.shared.remember(fold, width: proxy.size.width) }
            .onChange(of: FoldMemory.shared.partiallyOpen) { _, open in
                if open == false { navigator.forgetBookReturn() }
                FoldMemory.shared.remember(proxy.systemVerticalFold, width: proxy.size.width)
            }
            .onChange(of: navigator.padPath.isEmpty) { _, _ in navigator.syncPadColumns() }
            .onChange(of: navigator.padShowsDesign) { _, _ in navigator.syncPadColumns() }
            .onChange(of: proxy.verticalFold != nil, initial: true) { was, folded in
                navigator.padFolded = folded
                // Only the act of folding brings the sidebar back, so Hide sidebar while already half open stays.
                if !folded || !was { navigator.padFoldChanged(folded) }
                // Laid flat, what half open pushed over the thread is the pane's tab again.
                if !folded { navigator.takePaneScreens() }
            }
            .onChange(of: navigator.padShowsForgeWide) { _, _ in navigator.syncPadColumns() }
            .onChange(of: navigator.padShowsFullReview) { _, _ in navigator.syncPadColumns() }
        }
        // The window's shape, not what the keyboard leaves of it (`PadSplitLayout`).
        .ignoresSafeArea(.keyboard)
    }
}

/// The laptop pose's thread (DuoLaptop): the whole window, its own stack, no split view around it (HIG: never an arrangement view
/// inside a split view). Back returns to the split view (from a file's diff above the fold, to the list of changes first); the thread, its draft and scroll are
/// the navigator's, so nothing is lost.
private struct PadArrangedThread: View {
    let ref: AgentRef
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        @Bindable var navigator = navigator
        NavigationStack(path: $navigator.padPath) {
            ThreadScreen(ref: ref)
                .id(ref)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Back", systemImage: "chevron.left") { navigator.arrangedBack() }
                    }
                }
                .mobileDestinations()
        }
    }
}

/// The detail column's root: the selected thread with its side pane, or the overview.
///
/// Switching threads is a visibility flip, not a remount: the `retainedDetails` threads shown
/// most recently stay mounted, one screen per thread (its own identity, never reused for
/// another), and only the selected one is active (`threadDetailActive`). A hidden one is
/// transparent, untouchable, out of accessibility, contributes no toolbar, and runs no poll,
/// terminal watch or side pane; its turns, scroll and layout wait for it to be shown again.
private struct PadDetailRoot: View {
    @Environment(MobileNavigator.self) private var navigator
    @Environment(MobileHosts.self) private var hosts
    /// Threads shown here, most recent last.
    @State private var mounted: [AgentRef] = []

    /// How many thread screens stay mounted, the selected one among them.
    static let retainedDetails = 3

    var body: some View {
        let selected = navigator.padSelection
        // A thread its host forgot or no longer has is not kept: it would ask for a store again.
        let pages = (mounted.filter { $0 != selected && hosts.agent($0) != nil } + (selected.map { [$0] } ?? []))
        ZStack {
            // The selected one last, so its title and toolbar are the ones the bar takes.
            ForEach(pages, id: \.self) { ref in
                let active = ref == selected
                ThreadWithSidePane(ref: ref)
                    .environment(\.threadDetailActive, active)
                    .opacity(active ? 1 : 0)
                    .allowsHitTesting(active)
                    .accessibilityHidden(!active)
                    .disabled(!active)
            }
            if selected == nil {
                // An Orchestrator's conversation, when the sidebar chose one; else the overview.
                if let host = navigator.padOrchestratorHost { OrchestratorLeadScreen(host: host) } else { PadOverview() }
            }
        }
        .onChange(of: selected, initial: true) { _, ref in
            guard let ref else { return }
            MobileSignposts.threadSwitch(retained: mounted.contains(ref))
            mounted.removeAll { $0 == ref }
            mounted.append(ref)
            if mounted.count > Self.retainedDetails { mounted.removeFirst(mounted.count - Self.retainedDetails) }
        }
    }
}
