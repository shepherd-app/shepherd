import SwiftUI
import ShepherdUI
import ShepherdViews
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// One agent's thread (MobileThread, iPadThread boards), on iPhone and iPad alike: the title and
/// status line, the turns, and the composer (`ThreadComposer`, Composer/) at the bottom. The
/// thread polls its host only while it is on screen and the app is active.
///
/// Hooks other tracks fill: `SubagentTraySection` (Subagents/) above the composer,
/// `SubagentHooks.list` for the footer's "N subagents" and a turn's subagent lines, `ReviewHooks.open` for the changes card
/// and edit lines, `AgentActionsMenu` (Search/) in the options menu, the windows' hooks
/// (Windows/): Open in new window, a turn's Send to… and drag,
/// and the terminal (Terminal/): `watchesTerminals` for what its terminals run. The thread's
/// menu (`ThreadOptionsItems`) lists the side pane's tabs: on regular width they open in the
/// pane beside the thread (`ThreadWithSidePane`), on a phone each is pushed. In iPhone Duo's
/// laptop pose the thread is an arrangement, the composer under the fold (`ThreadArrangement`)
/// and the transcript, Changes or the terminal above it.
struct ThreadScreen: View {
    let ref: AgentRef
    @Environment(MobileHosts.self) private var hosts
    @Environment(ThreadStores.self) private var threads
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.threadTitleMaxWidth) private var titleMaxWidth
    /// False while iPad keeps this thread mounted behind the selected one (`PadDetailRoot`).
    @Environment(\.threadDetailActive) private var detailActive
    @Environment(\.mobileApp) private var app
    @State private var visible = false
    /// The thread's Mac has been away long enough to say so (`HostLink`).
    @State private var awayShown = false
    /// The thread's height: the composer may take a share of it (`composerMaxHeight`).
    @State private var height: CGFloat = 0
    /// The thread's width: wide enough, the details card docks at its right (`MobileLayout.detailsDockWidth`).
    @State private var width: CGFloat = 0
    /// iPhone Duo open: the details card is floating over the conversation, from the bar's side pane button.
    @State private var inspecting = false
    /// The screen's bottom safe-area inset around the composer: the home indicator's, or the keyboard's while it is up.
    @State private var bottomInset: CGFloat = 0
    /// The space's apps, for the header's Run (`ThreadAppsMenu`).
    @State private var apps = ThreadApps()
    /// The threads its links name, on its own host (`ThreadLinksSync`).
    @State private var threadLinks = SHThreadLinks()

    /// The poll loop's identity: another thread in the same view, a new connection, or the
    /// thread leaving the screen restarts it.
    private struct AppsKey: Equatable {
        var session: UUID?
        var space: SpaceID?
    }

    private struct RunKey: Equatable {
        var ref: AgentRef
        var session: UUID?
        var active: Bool
    }

    var body: some View {
        VerticalBars { verticalBars in content(verticalBars: verticalBars) }
    }

    @ViewBuilder private func content(verticalBars: Bool) -> some View {
        let host = hosts.host(ref.host)
        let agent = host?.agent(ref.agent)
        let store = threads.store(for: ref)
        let supported = host?.supports(RemoteProtocol.nativeThreadCapability) == true
        let key = RunKey(ref: ref, session: supported && agent != nil ? host?.session : nil, active: visible && detailActive && scenePhase == .active)
        let refusal = agent == nil ? nil : Self.refusal(host)
        // Coming back to the app reconnects every Mac, and most answer at once: the title and the bar call this one away only once a try
        // has failed or taken a moment, and then hold through every try.
        let link = agent == nil || refusal != nil ? HostLink.up : HostLink(host)
        // Read on every pass: a view that skipped it while the link was down would try again on the value from before.
        let held = awayShown
        let away = link == .down || (link == .trying && held) ? host.map(Self.awayBanner) : nil
        let status = ThreadTitle.Status(store: store, agent: agent, away: away != nil || refusal != nil)
        // Where the agent works (the branch chip); the host is named once there is more than one.
        let branch = agent.flatMap { AgentBranchLabel(agent: $0, host: hosts.hosts.count > 1 ? host?.name : nil) }
        let transcript = ThreadTranscript(ref: ref, store: store, banner: banner(host: host, agent: agent, store: store, supported: supported),
                                          awaitsHistory: awaitsHistory(host: host, agent: agent, supported: supported))
        let arranged = navigator.sidePane.arranged == ref
        // A file open in the arrangement's Changes: its bar takes the thread's (DuoLaptopChangesDiff).
        let openDiff = arranged && navigator.sidePane.arrangedTab == .changes ? navigator.sidePane.arrangedDiff : nil
        let reviewing = arranged && navigator.sidePane.arrangedTab == .changes
        // The laptop arrangement's bar names the thread alone, beside its capsule (DuoLaptop).
        // A thread another thread started names it in its title, a link where a host of this device has it (SubThreadPhone, SubThreadPad).
        let parent: ThreadTitle.Parent? = arranged ? nil : agent?.startedBy.map { started in
            // A thread keeps its id when it moves to another Mac, so the starter is looked up everywhere.
            let found = hosts.hosts.lazy.compactMap { host in host.agent(started.agentID).map { (host.id, $0.name) } }.first
            return ThreadTitle.Parent(name: found?.1 ?? started.agentTitle,
                                      open: found.map { found in { navigator.open(.thread(AgentRef(host: found.0, agent: started.agentID))) } })
        }
        let title = ThreadTitle(name: agent?.name ?? "Thread", status: status, branch: arranged ? nil : branch, parent: parent,
                                wide: sizeClass == .regular && !arranged, goalStore: store)
        // Where the bars run down the side on regular width (iPhone Duo open), the title heads the
        // thread's column, level with the side pane's tabs (DuoOpenThread, DuoOpenSidePane); else
        // it is the bar's.
        let inlineTitle = verticalBars && sizeClass == .regular && openDiff == nil
        // On the Duo's outer display the title is in the column too, centred over it: the system centres the bar's on more.
        let closedTitle = verticalBars && sizeClass == .compact && openDiff == nil
        // The sidebar card away (the thread alone, or the pane open beside it on the Duo): the thread's own bar offers it back, as the
        // thread is the detail's root. A thread pushed over another screen has Back there instead.
        // The side pane open beside the thread on an iPad: the bar's right side belongs to the pane's card, so the thread's buttons move.
        let besidePane = titleMaxWidth != nil && !verticalBars && sizeClass == .regular && !arranged
        let sidebarHidden = navigator.layout == .pad && navigator.padColumns == .detailOnly && navigator.padPath.isEmpty
            && navigator.sidePane.arranged != ref
        // The thread details card (TDPhoneB, TDPad, TDDuo): docked at a wide thread's right, else a pill under the bar. On iPhone
        // Duo's inner display the thread has the whole width and the side pane button floats the card. The laptop pose keeps the
        // composer's own tray under the fold.
        let details = ThreadDetailsSource(ref: ref, store: store, host: host,
                                          branch: agent.flatMap { AgentBranchLabel(agent: $0) })
        let placement = ThreadDetailsPlacement(shows: agent != nil && !arranged && details.shows,
                                               innerDisplay: navigator.hingeClosed == false && sizeClass == .regular,
                                               width: width, dockWidth: MobileLayout.detailsDockWidth)
        Group {
            if arranged {
                // The laptop pose (DuoLaptop): the transcript, Changes or the terminal above the fold; the composer under it.
                ThreadArrangement {
                    switch navigator.sidePane.arrangedTab {
                    case .transcript: transcript
                    case .changes: ArrangedChanges(ref: ref)
                    case .terminal: TerminalScreen(ref: ref, embedded: true)
                    }
                } composer: { room in
                    if agent != nil { composer(verticalBars: verticalBars, room: room) }
                }
            } else {
                transcript
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if agent != nil {
                            composer(verticalBars: verticalBars)
                                // iPad: as wide as the thread's column, a question's card too (iPadQuestion).
                                .frame(maxWidth: sizeClass == .regular ? MobileLayout.padThreadColumn + 2 * MobileLayout.padThreadGutter : .infinity)
                                .frame(maxWidth: .infinity)
                                .background(Color.sh.bgWindow)
                        }
                    }
            }
        }
        .safeAreaInset(edge: .trailing, spacing: 0) {
            if placement == .dock { ThreadDetailsDock(source: details).shTransition(.content) }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if placement == .pill { ThreadDetailsPill(source: details).equatable().shTransition(.content) }
        }
        .environment(\.subagentsInDetailsCard, agent != nil && !arranged)
        // Shut, or behind another thread, the card has nothing to float from.
        .onChange(of: placement == .inspector && detailActive) { _, offered in if !offered { inspecting = false } }
        .onChange(of: navigator.sidePane.isOpen) { _, open in if open { inspecting = false } }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // Over the thread and its details, as on the Mac: a line at the top of the transcript is off screen for a reader at its tail.
        .safeAreaInset(edge: .top, spacing: 0) {
            if let away { HostAwayBar(banner: away, connecting: host?.phase == .connecting) { hosts.retry(ref.host) } }
        }
        .task(id: LinkKey(link: link, active: scenePhase == .active)) {
            // The app in the background drops every connection itself, which says nothing about the Mac.
            guard scenePhase == .active || link == .up else { return }
            if link == .trying, !awayShown { try? await Task.sleep(for: .seconds(1)) }
            if !Task.isCancelled { awayShown = link != .up }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if inlineTitle {
                HStack(spacing: SH.Space.m) {
                    // It fades in as the sidebar leaves and is gone at once as it returns, so it does not ghost over the title that slides into its place.
                            if sidebarHidden { PadSidebarButton().transition(.asymmetric(insertion: .opacity, removal: .identity)) }
                    title
                }
                .padding(.horizontal, MobileLayout.padThreadGutter)
                .frame(maxWidth: .infinity, minHeight: SHPadPaneMetrics.duoHeadHeight, alignment: .leading)
                .background(Color.sh.bgWindow)
                .accessibilityAddTraits(.isHeader)
            }
        }
        // The bar has nothing at the top where it runs down the side: the head starts at the top edge (DuoOpenThread).
        .ignoresSafeArea(.container, edges: inlineTitle ? .top : [])
        // Beside the bar's column, so the button that opened it stays in reach (a system popover grows out of the column and
        // takes it away).
        .overlay {
            if inspecting && placement == .inspector {
                ThreadDetailsInspector(source: details) { withSHAnimation(.content) { inspecting = false } }
                    .shTransition(.content)
            }
        }
        .modifier(DuoColumnHead(shown: closedTitle) { title.accessibilityAddTraits(.isHeader) })
        .background(Color.sh.bgWindow)
        // Thread links in its prose and its @ picker resolve on its own host (ThreadLinkA).
        .environment(\.shThreadLinks, threadLinks)
        .environment(\.turnErrorSignIn, signInAgain(agent))
        .environment(\.workReportPullRequests, workReportPullRequests)
        .environment(\.workReportLead, hosts.agent(ref)?.orchestrator)
        .background { ThreadLinksSync(host: ref.host, links: threadLinks) }
        // The pictures in its turns, fetched from its host as they come on screen, and the viewer a tap on one opens.
        .modifier(ThreadImagesHost(ref: ref, store: store))
        .modifier(ThreadAnnouncements(store: store, watched: key.active))
        // Measured around the composer's inset, which would otherwise shrink what it measures.
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { bottomInset = $0 }
        // The side pane's Terminal tab dot and the menu's "1 running".
        .watchesTerminals(ref)
        .turnUndoAlert()
        // A thread takes the whole screen on iPhone (MobileThread board): no tab bar under the composer;
        // where the bars run down the side (iPhone Duo closed) the tab bar stays (DuoClosedThreadMenu).
        .toolbar(verticalBars ? .automatic : .hidden, for: .tabBar)
        // A thread kept mounted behind the selected one gives none: the bar would go on naming it to VoiceOver.
        .navigationTitle(detailActive ? openDiff.map { reviewPathParts(navigator.diffReached(ref, from: $0)).name } ?? agent?.name ?? "Thread" : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(removing: verticalBars ? .title : nil)
        .toolbar {
            // A thread kept mounted behind the selected one adds nothing to the bar.
            if detailActive && openDiff == nil {
                if !verticalBars {
                    ToolbarItem(placement: .principal) { Group {
                        // Beside the side pane, the title keeps to the thread's column (`ThreadWithSidePane`), and the column's own
                        // buttons end its row (iPadReview, iPadThread) instead of sitting at the window's edge above the pane.
                        HStack(spacing: SH.Space.m) {
                            // Show sidebar leads the title in the one bar item, so the sidebar's coming and going moves the title with the
                            // window's own animation; a bar item of its own was laid out by UIKit on its own timing, and the title
                            // overshot its place by up to 10pt as the sidebar slid.
                            // It fades in as the sidebar leaves and is gone at once as it returns, so it does not ghost over the title that slides into its place.
                            if sidebarHidden { PadSidebarButton().transition(.asymmetric(insertion: .opacity, removal: .identity)) }
                            title
                            if besidePane, agent != nil {
                                Spacer(minLength: SH.Space.m)
                                HStack(spacing: SH.Space.xs) {
                                    barButtons(agent: agent, store: store, host: host, key: key, arranged: arranged, verticalBars: verticalBars,
                                               inspector: placement == .inspector ? details : nil)
                                    Menu("More", systemImage: "ellipsis") {
                                        ThreadOptionsItems(ref: ref, store: store, branch: branch, enabled: key.session != nil) { navigator.present(.review(.branch(ref))) }
                                    }
                                }
                                .labelStyle(.iconOnly)
                                .tint(Color.sh.textPrimary)
                                .padding(.horizontal, SH.Space.s)
                                .glassEffect(.regular.interactive(), in: Capsule())
                            }
                        }
                        // The bar sizes the title to what it holds, so the column's width is asked for to carry the buttons to its end.
                        .frame(minWidth: besidePane ? titleMaxWidth.map { $0 - 2 * MobileLayout.padThreadGutter } : nil,
                               maxWidth: titleMaxWidth ?? (sizeClass == .regular ? .infinity : nil), alignment: .leading)
                    }.shBarTitleType() }
                }
                if !besidePane || inlineTitle {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if agent != nil {
                            barButtons(agent: agent, store: store, host: host, key: key, arranged: arranged, verticalBars: verticalBars,
                                       inspector: placement == .inspector ? details : nil)
                        }
                    }
                    // The system's ••• menu, so it overflows with the bar's items where the bar runs
                    // down the side (iPhone Duo).
                    if agent != nil {
                        ToolbarOverflowMenu {
                            // Changes above the fold has no bar of its own: its options head the thread's menu.
                            if reviewing { ArrangedReviewOptions(ref: ref) }
                            ThreadOptionsItems(ref: ref, store: store, branch: branch, enabled: key.session != nil) { navigator.present(.review(.branch(ref))) }
                        }
                    }
                }
            }
        }
        .onAppear {
            visible = true
            SHRenderProbe.tick("thread.appear")
        }
        .onDisappear { visible = false }
        .task(id: AppsKey(session: key.active ? key.session : nil, space: agent?.spaceID)) {
            await apps.watch(key.active && key.session != nil ? host?.connectedClient : nil, space: agent?.spaceID)
        }
        .task(id: key.active && agent.flatMap { AgentBranchLabel(agent: $0) } != nil ? key : nil) {
            // The card's git: read while the thread is on screen, again each `BranchStatusStore.interval`.
            guard key.active, agent.flatMap({ AgentBranchLabel(agent: $0) }) != nil else { return }
            let status = BranchStatusStore.of(ref)
            while !Task.isCancelled {
                await status.load(host)
                try? await Task.sleep(for: BranchStatusStore.interval)
            }
        }
        .task(id: key) {
            // Through the thread's viewers: the same thread may be on screen in another window.
            let viewers = threads.viewers(for: ref)
            guard key.active, let session = key.session, let client = host?.connectedClient else {
                viewers.rest(detached: key.session == nil)
                return
            }
            let agentID = ref.agent
            // On screen and live until the run is cancelled: its pushes are read.
            await DeliveredPushes.read(ref, in: app?.deliveredPushes) {
                await viewers.run(connection: session) { request in try await client.nativeThread(agentID: agentID, request: request) }
            }
        }
    }

    /// An error card's Sign in again: the page with this thread's harness's accounts. Settings changes one Mac's sign-ins, so the
    /// card offers it only where that Mac is this thread's.
    private func signInAgain(_ agent: Agent?) -> (() -> Void)? {
        guard let agent, SettingsStore.of(hosts).settingsHost?.id == ref.host else { return nil }
        return { navigator.open(.settings(SettingsPage.harness(agent.engine ?? .pi).route(host: ref.host))) }
    }

    /// Opens the pull request a worker's report names, in Issues & PRs where its host has them. It reads the host only as an open card asks.
    private var workReportPullRequests: WorkReportPullRequests {
        WorkReportPullRequests(key: ref) { [hosts, navigator, ref] work, number in
            guard let pull = hosts.agent(ref)?.orchestrator?[work]?.pullRequest, pull.number == number else { return nil }
            if let item = ForgeItemRef(link: pull.url), hosts.host(ref.host)?.supports(RemoteProtocol.forgeCapability) == true {
                return { navigator.open(.forge(.pullRequest(host: ref.host, ref: item))) }
            }
            return URL(string: pull.url).map { url in { UIApplication.shared.open(url) } }
        }
    }

    /// The bar's buttons ahead of the ••• menu: the side pane's, Stop, and the space's apps. In the bar's trailing group,
    /// or at the end of the thread column's title row beside an open side pane. With `inspector`, the side pane's button floats
    /// the thread's details card while the pane is closed.
    @ViewBuilder private func barButtons(agent: Agent?, store: NativeThreadStore, host: MobileHost?, key: RunKey, arranged: Bool,
                                         verticalBars: Bool, inspector: ThreadDetailsSource?) -> some View {
        if arranged {
            // What sits above the composer in the laptop pose (DuoLaptop's capsule).
            ThreadArrangedPicker(selection: navigator.sidePane.arrangedTab) {
                navigator.sidePane.arrangedTab = $0
            }
        } else if sizeClass == .regular {
            // The side pane's one button, lit while it is open (DuoOpenSidePane).
            if let inspector, !navigator.sidePane.isOpen {
                inspectorButton(inspector)
            } else {
                ThreadSidePaneButton(isOn: navigator.sidePane.isOpen) {
                    withSHAnimation(.pane) { navigator.sidePane.isOpen.toggle() }
                }
            }
        }
        // DuoClosedQuestion, iPadQuestion, DuoOpenThread, DuoBook (`barShowsStop`). A Duo shut from the laptop pose keeps the
        // thread arranged for reopening, but its closed screen still needs Stop.
        if !(arranged && sizeClass == .regular), NativeSendChoice.barShowsStop(regularWidth: sizeClass == .regular, foldable: navigator.hingeClosed != nil,
                                                    sideBars: verticalBars, running: store.running, questionWaiting: !store.dialogs.isEmpty) {
            Button("Stop agent", systemImage: "stop.fill") { Task { await store.abort() } }
                .tint(Color.sh.textPrimary)
                .disabled(key.session == nil || !store.supports("abort"))
        }
        if !arranged, let quick = apps.apps {
            ThreadAppsMenu(apps: quick, problem: apps.problem) { item in
                Task { await apps.act(on: item, client: host?.connectedClient, space: agent?.spaceID, agent: ref.agent) }
            }
        }
    }

    /// iPhone Duo open: the side pane's button floats the details card over the conversation (`ThreadDetailsInspector`); a
    /// second tap, or one outside, puts it away. The card's Changes row opens the side pane.
    private func inspectorButton(_ source: ThreadDetailsSource) -> some View {
        let status = BranchStatusStore.of(ref).status
        let changed = ThreadDetailsPlacement.marksChanges(additions: status?.additions ?? 0, deletions: status?.deletions ?? 0,
                                                          changedFiles: source.branch?.changedFiles ?? 0)
        return ThreadSidePaneButton(isOn: inspecting, marked: changed, names: ("Show thread details", "Hide thread details")) {
            withSHAnimation(.content) { inspecting.toggle() }
        }
    }

    /// The thread's composer, its height capped at a share of the thread, or at `room` where it has only that (the laptop pose's
    /// lower half), its scrolling parts giving way to what it cannot scroll.
    private func composer(verticalBars: Bool, room: CGFloat? = nil) -> some View {
        ThreadComposer(ref: ref)
            .environment(\.composerMaxHeight, room ?? (height > 0 ? height * MobileLayout.composerShare : .infinity))
            // A phone on its side has little height, less with the keyboard up: there too the scrolling parts give way.
            .environment(\.composerFitsRoom, room != nil || verticalSizeClass == .compact)
            .environment(\.composerBottomPadding, MobileLayout.composerBottomPadding(compact: sizeClass != .regular,
                                                                                     bottomInset: bottomInset, sideBars: verticalBars))
    }

    /// Whether the thread's history is on its way: the host has yet to answer since launch (the thread is drawn from what it last said,
    /// `HostStateCache`), or it has and the thread's poll is about to start.
    private func awaitsHistory(host: MobileHost?, agent: Agent?, supported: Bool) -> Bool {
        guard let host, agent != nil else { return false }
        return host.phase.isConnected ? supported : !host.answered
    }

    /// How this thread's Mac stands: `up` also while the first answer of this launch is awaited, which says nothing; `down` only once
    /// a try failed. `trying` covers a connection this app closed (the background), which a try follows.
    private enum HostLink {
        case up, trying, down

        @MainActor init(_ host: MobileHost?) {
            guard let host, !host.phase.isConnected, host.answeredSinceLaunch else { self = .up; return }
            if case .failed = host.phase { self = .down } else { self = .trying }
        }
    }

    /// Why the thread's Mac isn't coming back by itself (a refused token, another version), from a try of this launch until one succeeds:
    /// it answered, so the thread gives the reason in place of the bar.
    private static func refusal(_ host: MobileHost?) -> RemoteHostFailure? {
        guard let host, !host.phase.isConnected, host.answeredSinceLaunch, let failure = host.lastFailure, !failure.readsAsAway else { return nil }
        return failure
    }

    private struct LinkKey: Equatable {
        let link: HostLink
        let active: Bool
    }

    /// The bar over a thread this device has while its Mac is away.
    private static func awayBanner(_ host: MobileHost) -> FleetOfflineBanner {
        FleetOfflineBanner(host: host.name, lastSeen: (host.lastSeen ?? .now).timeIntervalSince1970 * 1000)
    }

    /// One short line for the states that matter; the store keeps the full reason.
    private func banner(host: MobileHost?, agent: Agent?, store: NativeThreadStore, supported: Bool) -> String? {
        guard let host else { return "This host was forgotten." }
        // Waiting for the first answer of this launch is not a failure and says nothing: the body's "Loading…" is the state, and the line
        // below (offline, no longer there) comes only if the host answers that way.
        // A known thread of a Mac that is away has the bar over it (`awayBanner`); one whose Mac refuses says why.
        if agent != nil, !host.phase.isConnected { return Self.refusal(host)?.message(host: host.name) }
        // Trying now (a foreground's reconnect, a retry after a drop) is not a failure; between
        // tries, and once a host refuses, it is offline. Same line either way: nothing moves.
        if host.phase == .connecting { return "Connecting to \(host.name)…" }
        if !host.phase.isConnected { return "\(host.name) is offline · connect to load this thread" }
        if agent == nil { return "This agent is no longer on \(host.name)." }
        if !supported { return "Update Shepherd on \(host.name) to open threads here." }
        // A stopped pi's problem is the composer's banner (`StartProblemBanner`), with Retry where the host takes it.
        return store.loadErrorLine
    }
}

extension EnvironmentValues {
    /// Whether this thread is the one shown: false for one iPad keeps mounted behind the selected
    /// thread (`PadDetailRoot`), which polls, watches terminals and presents nothing.
    @Entry var threadDetailActive = true
}

extension Binding where Value == Bool {
    /// Presents only while `active`: a thread kept mounted behind the selected one keeps its
    /// sheet's state but shows nothing until it is shown again.
    func whenActive(_ active: Bool) -> Binding<Bool> {
        Binding(get: { active && wrappedValue }, set: { wrappedValue = $0 })
    }
}

extension Binding {
    /// An item presented only while `active` (see `Binding<Bool>.whenActive`).
    func whenActive<Item>(_ active: Bool) -> Binding<Item?> where Value == Item? {
        Binding<Item?>(get: { active ? wrappedValue : nil }, set: { wrappedValue = $0 })
    }
}

/// iPhone Duo open: the side pane takes half of a full-width thread, and as it gives it back iOS 27's lazy stack can leave a
/// reader who scrolled up past every row it placed, drawing nothing. Their turn is put back once the width has settled
/// (`ThreadTailGuard` repairs a following view only).
private struct TurnKeptThroughPane: ViewModifier {
    let proxy: ScrollViewProxy
    let presentation: ComposerPresentation
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.threadDetailActive) private var active

    func body(content: Content) -> some View {
        content.onChange(of: navigator.sidePane.isOpen) { _, open in
            guard !open, navigator.hingeClosed == false, active, !presentation.follows, let turn = presentation.visibleTurn else { return }
            Task { @MainActor in
                try? await Task.sleep(for: MobileLayout.tailHoldWait)
                if !presentation.follows { proxy.scrollTo(turn, anchor: .top) }
            }
        }
    }
}

/// The scrolling turns. It lists the store's stable rows (`listRows`: the streaming reply as a shell), so a streamed chunk
/// redraws only the live row's own view, which reads the reply (`LiveTurnRow`) — as on the Mac. The context sheet's Largest
/// and Show summary bring an entry into view here.
/// A design's chat (`composerDesignChat`, DesignPad/) shows it in its 360pt pane.
struct ThreadTranscript: View {
    let ref: AgentRef
    let store: NativeThreadStore
    let banner: String?
    /// The host is about to send the thread (it has not answered since launch, or has and the thread is loading): the body says so from the
    /// first frame, as it does once the thread is live, instead of drawing nothing until then.
    var awaitsHistory = false
    /// A lead's sends go through the inbox, not the store's ordinary agent actions.
    var conversationSends: Int?
    @Environment(MobileNavigator.self) private var navigator
    @Environment(MobileHosts.self) private var hosts
    @Environment(ThreadStores.self) private var threads
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.threadDetailActive) private var detailActive
    @Environment(\.composerDesignChat) private var designChat
    @Environment(\.designMarkupCanvas) private var markupCanvas
    /// A Project's coordinator or worker: its key is no agent's, so no ordinary-thread action is offered.
    @Environment(\.projectTranscript) private var projectTranscript
    @Environment(\.projectWakeups) private var projectWakeups
    /// Follows the tail until the reader drags away from it. The body reads only the parts of it that it draws
    /// (`follows`, `unseen`, `restoresTurn`, `visibleTurn`): the follower itself changes with every scroll frame.
    private var presentation: ComposerPresentation { navigator.composerPresentation.state(for: ref) }
    @State private var historyPaging = NativeHistoryPaging()
    /// The thread cannot scroll out of the follow band, so it pages its history while following.
    @State private var cannotDetach = false
    /// Lands the transcript on its tail after layout; only a mount's first few landings run inside it (ThreadTailPin).
    @State private var tailPin = ThreadTailPin()
    /// Gets a following transcript out of a stranded scroll position, where no row is realized (ThreadTailGuard).
    @State private var tailGuard = ThreadTailGuard()
    /// Hands the bottom marker back to SwiftUI once the landings after new rows have settled (ThreadTailHold).
    @State private var tailHold = ThreadTailHold()
    /// Whether this mount has appeared: `onAppear` also fires when a screen pushed over the thread is popped, which is no mount.
    @State private var appeared = false

    private static let bottomID = NativeTranscriptPlace.bottomMarker

    // iOS 27.1's bottom anchor can retain a lazy stack's estimated height after a fold, so there the size-change anchor
    // is left to the explicit following of macOS 27, and the initial anchor and the turn kept stay as they were before
    // a following transcript mounted at its tail (ComposerPresentation.nativeTail).
    private var nativeTail: Bool { ComposerPresentation.nativeTail }

    var body: some View {
        let presentation = presentation
        let rows = visibleRows(store.listRows)
        let running = store.running
        let thinking = store.showsThinking
        let liveRow = rows.last(where: \.live)
        let tail = rows.last?.id
        ScrollViewReader { proxy in
            // Counted here, where the transcript's own state is read: the body above reads the store only.
            let _ = SHRenderProbe.tick("thread.transcript")
            // iOS 27.1 still draws from every change of the follower (ComposerPresentation.followerChanges).
            let _ = nativeTail ? 0 : presentation.followerChanges
            ScrollView {
                // The notice and the loading line sit above the lazy stack, not in it: a line joining, changing or leaving the top of a
                // lazy stack made it estimate its height again, and a following view was thrown tens of thousands of points from its
                // tail for a few frames (the host dropping and coming back).
                VStack(alignment: .leading, spacing: MobileLayout.turnSpacing) {
                    if let banner {
                        Text(banner).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let host = hosts.host(ref.host), !host.phase.isConnected {
                            // One button in one place through every try and wait, so the turns
                            // under it never shift: off while a try is under way.
                            let connecting = host.phase == .connecting
                            Button(connecting ? "Connecting…" : "Retry connection") { hosts.retry(ref.host) }
                                .buttonStyle(.sh(.secondary))
                                .disabled(connecting)
                        }
                    }
                    // These are transcript notices, independent of host and pane status.
                    if let problem = store.originsProblem {
                        Text(problem).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let notice = store.clipNotice {
                        Text(notice.text).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if store.snapshot == nil && store.loadError == nil && store.startProblem == nil && (store.isLive || awaitsHistory) {
                        SHBusyLabel("Loading…").frame(maxWidth: .infinity)
                    }
                    LazyVStack(alignment: .leading, spacing: MobileLayout.turnSpacing) {
                        ForEach(rows) { row in
                            // One view per row whatever it holds, so the lazy stack builds only the
                            // rows on screen.
                            PadTurnRow(store: store, row: row, ref: ref, running: running, thinking: thinking,
                                       designChat: designChat, projectTranscript: projectTranscript, markupCanvas: markupCanvas,
                                       hosts: hosts, threads: threads, navigator: navigator)
                            .id(row.id)
                            .background {
                                if presentation.threadFind.currentRowID == row.id {
                                    RoundedRectangle(cornerRadius: SH.Radius.m).fill(Color.sh.bgSelected)
                                }
                            }
                            .background {
                                #if DEBUG
                                TailRowMarker(guardian: tailGuard, rowID: row.id)
                                #else
                                TailRowMarker(guardian: tailGuard)
                                #endif
                            }
                        }
                        if thinking, liveRow == nil { LiveWaitLine(wait: store.liveWait) }
                        if !projectTranscript { ThreadStartSection(store: store, ref: ref) }
                        Color.clear.frame(height: 1).id(Self.bottomID)
                    }
                    .scrollTargetLayout()
                }
                .background { TailScrollFinder(guardian: tailGuard) }
                .overlay(alignment: .top) {
                    Color.clear.frame(height: MobileLayout.turnSpacing)
                        .onScrollVisibilityChange { visible in
                            historyPaging.visible = visible
                            loadVisibleHistory()
                        }
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: sizeClass == .regular ? MobileLayout.padThreadColumn : .infinity)
                .padding(.horizontal, sizeClass == .regular && !designChat ? MobileLayout.padThreadGutter : MobileLayout.gutter)
                .padding(.vertical, tailGap)
                // iPad bubbles (iPadThread) are wider than the phone's and the Duo's (DuoOpenThread).
                .environment(\.shUserBubbleMetrics, sizeClass == .regular && navigator.hingeClosed == nil ? .pad : .standard)
                .frame(maxWidth: .infinity)
                // Which compactions show what the agent kept: its own object, so a toggle
                // redraws only the compaction lines.
                .environment(\.compactionExpansion, store.compactions)
                .environment(\.turnErrorExpansion, store.errors)
                .environment(\.workReportExpansion, store.workReports)
                .environment(\.agentMessageExpansion, store.agentMessages)
            }
            // The bar is a hard edge: the soft fade left the turns' words legible through the title and its status line as they scrolled
            // under it (the boards' thread starts below its header).
            .scrollEdgeEffectStyle(.hard, for: .top)
            // ⌘F's bar insets the top while it shows, so a match brought to the top lands below it.
            .safeAreaInset(edge: .top, spacing: 0) {
                PadThreadFindBar(find: presentation.threadFind, store: store) { visibleRows($0) } jump: { presentation.find($0) }
            }
            // Open at the tail and stay pinned while it grows; only the reader's own drag
            // detaches, and sending re-attaches.
            .scrollPosition(id: Binding(get: {
                let id = presentation.position(tail: tail)
                tailGuard.noteOfferedPosition(id)
                return id
            }, set: { presentation.noteVisibleTurn($0, tail: tail) }), anchor: .top)
            #if DEBUG
            .onChange(of: banner) { _, _ in
                SHRenderProbe.scrollEvent("thread.write.L13", "thread.banner", from: tailGuard, kind: "layout")
            }
            #endif
            .onScrollGeometryChange(for: Bool.self) { NativeScrollProbe($0).cannotDetach } action: { _, value in cannotDetach = value }
            .modifier(HistoryTriggers(enabled: historyEnabled, fillCursor: fillCursor, live: store.isLive,
                                      shown: detailActive && scenePhase == .active,
                                      load: { loadVisibleHistory() }, fill: { await fillHistory() },
                                      retry: { historyPaging.retryFill(cursor: store.olderCursor) },
                                      again: { historyPaging.shownAgain(cursor: store.olderCursor) }))
            .onChange(of: store.sessionKey) { old, _ in
                tailPin.reset()
                // Another session has other turns, so the one kept is gone; the first key a new store learns is the same thread's.
                if old != nil {
                    SHRenderProbe.scrollEvent("thread.write.I7", "position.newSession", from: tailGuard, kind: "binding")
                    presentation.newSession()
                }
                loadVisibleHistory()
            }
            .modifier(TurnKeptThroughPane(proxy: proxy, presentation: presentation))
            // A reused view (the design pane's chat has no identity of its own) shows another thread, which mounts as a new transcript does.
            .onChange(of: ref) { _, _ in
                tailPin.reset()
                SHRenderProbe.scrollEvent("thread.write.I7", "position.mountRef", from: tailGuard, kind: "binding")
                presentation.mount()
            }
            .defaultScrollAnchor(nativeTail && SHRenderProbe.scrollAnchorEnabled("I2.initial") ? (presentation.restoresTurn ? .top : .bottom) : nil,
                                 for: .initialOffset)
            .defaultScrollAnchor(nativeTail
                                 ? (presentation.follows && SHRenderProbe.scrollAnchorEnabled("I2.following") ? .bottom : nil)
                                 : (!presentation.follows && SHRenderProbe.scrollAnchorEnabled("I2.detached") ? .top : nil), for: .sizeChanges)
            .onScrollGeometryChange(for: TailReading.self, of: Self.reading) { old, new in
                // Insets and row wrapping can settle separately from scroll offsets. While
                // following, keep the tail above the composer through every change. This runs
                // inside the layout pass, so it records and the pin lands after it; only a
                // mount's first few landings run here, so its first frames are already at the tail.
                #if DEBUG
                if SHRenderProbe.scrollEvents != nil {
                    if old.width != new.width || old.probe.container != new.probe.container {
                        SHRenderProbe.scrollEvent("thread.write.L12", "viewport.resized", from: tailGuard, kind: "layout")
                    }
                    if old.probe.inset != new.probe.inset {
                        SHRenderProbe.scrollEvent("thread.write.L11", "viewport.bottomInset", from: tailGuard, kind: "layout")
                        if tailGuard.traceMotion == "touching" {
                            SHRenderProbe.scrollEvent("thread.write.I8", "bottomInset.whileTouching", from: tailGuard, kind: "layout")
                        }
                    }
                }
                #endif
                if presentation.scrollFollower.userScrolling, new.probe.offset < old.probe.offset,
                   !new.probe.layoutDiffers(from: old.probe) {
                    historyPaging.scrolledUp()
                }
                let wants = follow { $0.observe(from: old.probe, to: new.probe, gesture: $0.userScrolling, nativeAnchor: nativeTail) }
                tailPin.reading(distance: NativeTailRepin.distance(of: new.probe, belowMarker: tailGap), wants: wants || leftPastEnd(new.probe),
                                resized: new.resized(from: old), land: lander(proxy))
                tailGuard.suspect(standAside: { [tailPin] in tailPin.standAside($0) }, status: { [store] in
                    .init(following: presentation.scrollFollower.sticky && !presentation.scrollFollower.userScrolling, hasRows: !store.rows.isEmpty,
                          tailGap: tailGap)
                }, land: { lander(proxy, actor: "thread.write.I4")(true) })
            }
            .onScrollPhaseChange { old, phase, context in
                #if DEBUG
                tailGuard.phase = phase
                #endif
                if phase == .interacting {
                    historyPaging.beginScroll()
                    historyPaging.beginGesture()
                }
                // Only a finger on the thread is intent; momentum and programmatic scrolls are
                // not, and a drag that ends near the bottom re-sticks where it lands.
                follow { follower in
                    follower.userScrolling = phase == .interacting
                    if phase == .idle, old == .interacting || old == .decelerating {
                        follower.observe(distanceFromBottom: NativeScrollProbe(context.geometry).distance, userIntent: true)
                    }
                    return false
                }
                tailPin.reader(scrolling: phase != .idle, touching: phase == .tracking || phase == .interacting)
                if phase == .idle { loadVisibleHistory() }
            }
            .onChange(of: conversationSends ?? store.sentCount) { _, _ in
                // A send that goes in now re-attaches; a follow-up in Up next leaves the reader where they are. The
                // lander goes with the ask: a screen popped over the thread leaves the pin without one (`stop()`), and the
                // send supplies its own, so it needn't wait for a scroll reading to set it again.
                guard !store.lastSendQueued else { return }
                SHRenderProbe.scrollEvent("thread.write.I6", "send.ask", from: tailGuard, target: Self.bottomID, kind: "request")
                presentation.sent(turnPresent: store.lastSendShownEarly)
                tailPin.asked(lander(proxy))
            }
            .onChange(of: rows.last(where: \.isUser)?.id) { _, id in
                // The echoed turn joins once pi takes it: land on it, unless the reader dragged
                // away meanwhile.
                guard id != nil else { return }
                let session = store.sessionKey
                Task { @MainActor in
                    await Task.yield()
                    guard !Task.isCancelled, store.isLive, store.sessionKey == session,
                          follow({ $0.userTurnArrived() }) else { return }
                    SHRenderProbe.scrollEvent("thread.write.I6", "userTurn.ask", from: tailGuard, target: id, kind: "request")
                    tailPin.asked(lander(proxy))
                }
            }
            // New output at the tail is what "unseen" means, never the content height.
            .onChange(of: rows.last) { _, row in
                SHRenderProbe.scrollEvent("thread.write.L7", "thread.tailChanged", from: tailGuard, target: row?.id, kind: "layout")
                follow { $0.contentArrived(); return false }
                tailPin.outputArrived()
            }
            .onChange(of: navigator.composerPresentation.state(for: ref).findRequest) { _, request in
                guard let request else { return }
                Task { await find(request.entryID, proxy: proxy) }
            }
            // Laid out in the thread's safe area, so it sits on the composer; the margin of its
            // 44pt hit area draws the capsule 8pt above it.
            .overlay(alignment: .bottom) {
                SHJumpToLatest(action: NativeScrollFollower.showsJump(sticky: presentation.follows, unseen: presentation.unseen, running: running) ? {
                    SHRenderProbe.scrollEvent("thread.write.I6", "jumpToLatest.ask", from: tailGuard, target: Self.bottomID, kind: "request")
                    presentation.jumpToLatest()
                    tailPin.asked(lander(proxy))
                } : nil)
            }
            .shThreadPeekOverlay()
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                tailHold.resume()
                // Also a return from a screen pushed over the thread.
                historyPaging.shownAgain(cursor: store.olderCursor)
                guard !appeared else { return }
                appeared = true
                SHRenderProbe.scrollEvent("thread.write.I7", "position.mount", from: tailGuard, kind: "binding")
                presentation.mount()
            }
            .onDisappear {
                tailHold.stop()
                tailPin.stop()
                tailGuard.stop()
                SHRenderProbe.scrollEvent("thread.write.I7", "position.leave", from: tailGuard, kind: "binding")
                presentation.leave()
            }
        }
    }

    /// What a landing leaves below the bottom marker: the thread's bottom padding. A view on its
    /// tail reads this far from the end of its content, and that is where the pin treats it as at rest.
    private var tailGap: CGFloat { sizeClass == .regular && !designChat ? MobileLayout.padThreadGutter : MobileLayout.gutter }

    private var historyReady: Bool { store.isLive && store.ready && !store.loadingOlder }
    private var historyEnabled: Bool { historyReady && !presentation.follows }
    // A reply still parsing is short only for now.
    private var historyFillable: Bool {
        historyReady && presentation.follows && cannotDetach && store.olderCursor != nil
            && !store.tailAwaitsParse(lastRows: store.listRows.count)
    }
    private var fillCursor: String? { historyFillable ? store.olderCursor : nil }

    /// Unlike a page at the top, this keeps no turn in place: the view stays on its tail.
    private func fillHistory() async {
        // Rows that just arrived are not measured yet, so `cannotDetach` may still be the last ones'.
        guard fillCursor != nil, (try? await Task.sleep(for: NativeHistoryPaging.fillSettle)) != nil else { return }
        guard historyPaging.takeFill(session: store.sessionKey, cursor: store.olderCursor, enabled: historyFillable) else { return }
        Task { await store.loadOlder() }
    }

    private func loadVisibleHistory() {
        guard historyPaging.takeRequest(session: store.sessionKey, cursor: store.olderCursor, enabled: historyEnabled) else { return }
        // ScrollViewReader jumps can leave the native position binding nil at the boundary.
        presentation.pinHistoryTurn(store.rows.first?.id)
        Task {
            #if DEBUG
            let before = SHRenderProbe.scrollEvents != nil ? store.rows.first?.id : nil
            #endif
            await store.loadOlder()
            #if DEBUG
            if let before, store.rows.first?.id != before {
                SHRenderProbe.scrollEvent("thread.write.L6", "history.prepended", from: tailGuard, target: store.rows.first?.id, kind: "layout")
            }
            #endif
        }
    }

    /// Brings the turn holding `entryID` (a tool result, a compaction) to the top of the thread,
    /// loading older pages until it is there (the context sheet's Largest and Show summary).
    private func find(_ entryID: String, proxy: ScrollViewProxy) async {
        func holder() -> NativeThreadRow? { store.rows.first { $0.turn.messages.contains { $0.entryID == entryID } } }
        var pages = 0
        while holder() == nil, store.olderCursor != nil, pages < MobileLayout.findPageLimit {
            await store.loadOlder()
            pages += 1
        }
        guard let row = holder() else { return }
        if let message = row.turn.messages.first(where: { $0.entryID == entryID }),
           row.presentation?.foldHides(message, live: row.live) == true {
            presentation.openWork.insert(row.id)
        }
        follow { $0.beginJump(); return false }
        SHRenderProbe.scrollEvent("thread.write.I6", "find", from: tailGuard, target: row.id)
        withSHAnimation(.scroll) { proxy.scrollTo(row.id, anchor: .top) }
    }

    /// Applies a change to the follower, writing it back only when it changed, so a scroll frame
    /// that changes nothing redraws nothing. Returns what the change returned.
    @discardableResult
    private func follow(_ change: (inout NativeScrollFollower) -> Bool) -> Bool {
        let presentation = presentation
        var next = presentation.scrollFollower
        let result = change(&next)
        if next != presentation.scrollFollower { presentation.follow(next) }
        return result
    }

    /// The follower asks only for a view above its tail; a followed one past the end is off it too.
    private func leftPastEnd(_ probe: NativeScrollProbe) -> Bool {
        presentation.scrollFollower.sticky && NativeTailRepin.isPastEnd(probe)
    }

    private static func reading(_ geometry: ScrollGeometry) -> TailReading {
        TailReading(probe: NativeScrollProbe(geometry), width: geometry.containerSize.width)
    }

    /// What the pin calls once the layout pass that asked is over. It holds the presentation, not
    /// the view, so a landing asked for before a remount reads the follower it was asked for.
    private func lander(_ proxy: ScrollViewProxy, actor: StaticString = "thread.write.I3") -> ThreadTailPin.Land {
        let presentation = presentation
        let store = store
        let hold = tailHold
        return { [weak tailGuard] resized in
            Self.land(proxy, presentation: presentation, resized: resized, actor: actor, guardRef: tailGuard)
            let tail = store.rows.last?.id
            guard presentation.withholdsMarker(tail: tail) else { return }
            hold.landed {
                if store.rows.last?.id == tail {
                    if !presentation.scrollFollower.userScrolling, presentation.withholdsMarker(tail: tail) {
                        SHRenderProbe.scrollEvent("thread.write.I5", "position.hold", from: tailGuard, target: Self.bottomID)
                    }
                    presentation.hold(tail: tail)
                }
            }
        }
    }

    /// Lands on the tail while the reader still follows it and has not taken hold of the thread.
    private static func land(_ proxy: ScrollViewProxy, presentation: ComposerPresentation, resized: Bool,
                             actor: StaticString, guardRef: ThreadTailGuard?) {
        let follower = presentation.scrollFollower
        guard follower.sticky, !follower.userScrolling else { return }
        SHRenderProbe.tick(resized ? "thread.tailLandingResized" : "thread.tailLanding")
        MobileSignposts.tailLanding()
        var transaction = Transaction()
        transaction.disablesAnimations = true
        SHRenderProbe.scrollEvent(actor, "tail.land", from: guardRef, target: bottomID)
        withTransaction(transaction) { proxy.scrollTo(bottomID, anchor: .bottom) }
    }

    /// A coordinator's rows as the shared rule draws them (`ProjectWakeups.visible`). Every other transcript is unchanged.
    /// The streaming row is a shell here, so whether it shows is decided by the live turn it stands for.
    private func visibleRows(_ rows: [NativeThreadRow]) -> [NativeThreadRow] {
        guard projectTranscript else { return rows }
        return rows.compactMap { row in
            let source = row.live ? (store.liveRow ?? row) : row
            guard let turn = ProjectWakeups.visible(source.turn, operations: projectWakeups) else { return nil }
            var shown = row
            shown.turn = turn
            return shown
        }
    }

}

/// One turn as the transcript draws it, read from the row it is handed. The transcript lists stable rows and hands the
/// streaming turn here only through `LiveTurnRow`, so a chunk redraws this for that turn alone. Equatable like the views
/// inside it: a row whose inputs did not change is not redrawn.
struct PadTurnContent: View, Equatable {
    let ref: AgentRef
    let row: NativeThreadRow
    let running: Bool
    let thinking: Bool
    let designChat: Bool
    let projectTranscript: Bool
    let markupCanvas: PadDesignCanvas?
    let store: NativeThreadStore
    let hosts: MobileHosts
    let threads: ThreadStores
    let navigator: MobileNavigator

    static func == (a: Self, b: Self) -> Bool {
        a.row == b.row && a.ref == b.ref && a.running == b.running && a.thinking == b.thinking
            && a.designChat == b.designChat && a.projectTranscript == b.projectTranscript
            && a.store === b.store && a.hosts === b.hosts && a.threads === b.threads && a.navigator === b.navigator
            && a.markupCanvas === b.markupCanvas
    }

    var body: some View {
        let _ = SHRenderProbe.tick("thread.turn")
        if row.isUser {
            // A design's chat reads Pencil markup as the line the agent read it with (iPadDesign).
            if designChat, let counts = row.designMarkup {
                PadMarkupReadLine(counts: counts).equatable()
            } else if projectTranscript, row.turn.messages.contains(where: { ProjectWakeups.decisionAnswer($0) != nil }) {
                // The person's answer on a decision card is one quiet line, not the text the coordinator reads (`ProjectWakeups`).
                VStack(alignment: .leading, spacing: MobileLayout.turnItemSpacing) {
                    ForEach(Array(ProjectWakeups.parts(row.turn).enumerated()), id: \.offset) { _, part in
                        switch part {
                        case .decision(let answer):
                            SHLeadStatusLine(ProjectWakeups.decisionLead(answer), glyph: .resolved, emphasis: ProjectWakeups.decisionChoice(answer))
                                .accessibilityHint(answer.question ?? "")
                        case .person(let turn):
                            UserTurnView(turn: turn, host: ref.host).equatable()
                                .environment(\.threadImages, store.supportedActions.contains("images") ? store.images : nil)
                        }
                    }
                }
            } else {
                UserTurnView(turn: row.turn, host: ref.host).equatable()
                    .environment(\.threadImages, store.supportedActions.contains("images") ? store.images : nil)
            }
        } else if let presentation = row.presentation {
            // The card stands in for its call only where a canvas can apply it (iPadDesign).
            let proposals = designChat && markupCanvas != nil ? row.markupProposals : nil
            AgentTurnView(thread: ref, presentation: presentation, live: row.live, turnID: row.id,
                          subagents: store.placements[row.id]?.all.count ?? 0,
                          startedAt: row.startedAt, thinking: thinking, wait: thinking ? store.liveWait : NativeLiveWait(),
                          changes: row.changes,
                          changesBusy: row.changes?.turnID.map { TurnUndoStore.shared.busy.contains($0) } ?? false,
                          proposals: proposals,
                          actions: actions(row, running: running)) {
                if let proposals, let markupCanvas {
                    PadMarkupProposalsView(canvas: markupCanvas, proposals: proposals)
                }
            }
            .equatable()
        }
        }

    private func actions(_ row: NativeThreadRow, running: Bool) -> AgentTurnActions {
        let ref = ref
        let navigator = navigator
        var actions = AgentTurnActions()
        guard !projectTranscript else { return actions }
        if store.canRetry(row, running: running) {
            let composer = ComposerStates.shared.state(for: ref).promptComposer
            actions.retry = { [store] in Task { await store.retry(row, composer: composer) } }
        } else if store.canRestorePrompt(row, running: running) {
            let composer = ComposerStates.shared.state(for: ref).promptComposer
            actions.restore = { [store] in Task { await store.retry(row, composer: composer, restoreOnly: true) } }
        }
        actions.review = { path in ReviewHooks.open(thread: ref, file: path, navigator: navigator) }
        actions.reviewChanges = { ReviewHooks.open(thread: ref, file: nil, navigator: navigator) }
        if let turn = row.changes?.turnID {
            let hosts = hosts
            let threads = threads
            actions.review = { path in ReviewHooks.open(thread: ref, turn: turn, file: path, navigator: navigator) }
            actions.reviewTurn = { id in ReviewHooks.open(thread: ref, turn: id, navigator: navigator) }
            actions.undo = { id in TurnUndoStore.shared.undo(id, ref: ref, hosts: hosts, threads: threads) }
            actions.redo = { id in TurnUndoStore.shared.redo(id, ref: ref, hosts: hosts, threads: threads) }
        }
        if store.placements[row.id]?.isEmpty == false {
            actions.subagents = { navigator.open(SubagentHooks.list(thread: ref)) }
        }
        return actions
    }
}

/// One row of the transcript: the streaming turn through `LiveTurnRow`, every other through its content view, equatable
/// so a chunk leaves it alone. Only one thing moves in it (LiveText): a running call's own line (MobileApproval),
/// thinking, or the reply as it is written; between tools the live turn ends in "Thinking…".
struct PadTurnRow: View {
    let store: NativeThreadStore
    let row: NativeThreadRow
    let ref: AgentRef
    let running: Bool
    let thinking: Bool
    let designChat: Bool
    let projectTranscript: Bool
    let markupCanvas: PadDesignCanvas?
    let hosts: MobileHosts
    let threads: ThreadStores
    let navigator: MobileNavigator

    var body: some View {
        if row.live {
            LiveTurnRow(store: store, shell: row, ref: ref, running: running, thinking: thinking,
                        designChat: designChat, projectTranscript: projectTranscript, markupCanvas: markupCanvas,
                        hosts: hosts, threads: threads, navigator: navigator)
        } else {
            PadTurnContent(ref: ref, row: row, running: running, thinking: false, designChat: designChat,
                           projectTranscript: projectTranscript, markupCanvas: markupCanvas, store: store,
                           hosts: hosts, threads: threads, navigator: navigator)
                .equatable()
                .turnTransfer(row, thread: ref)
        }
    }
}

/// The streaming turn: the shell the transcript lists, drawn from the store's live row, so each chunk redraws this view
/// and the turn in it, never the transcript around it. Its copy/drag text is the live row's, as every other row's is its own.
struct LiveTurnRow: View {
    let store: NativeThreadStore
    let shell: NativeThreadRow
    let ref: AgentRef
    let running: Bool
    let thinking: Bool
    let designChat: Bool
    let projectTranscript: Bool
    let markupCanvas: PadDesignCanvas?
    let hosts: MobileHosts
    let threads: ThreadStores
    let navigator: MobileNavigator

    var body: some View {
        let shown = store.liveRow ?? shell
        PadTurnContent(ref: ref, row: shown, running: running, thinking: thinking, designChat: designChat,
                       projectTranscript: projectTranscript, markupCanvas: markupCanvas, store: store,
                       hosts: hosts, threads: threads, navigator: navigator)
            .turnTransfer(shown, thread: ref)
    }
}

/// The title and its status line (MobileThread, MobileQueue, MobileQuestion, iPadThread, DuoClosedThread boards): the name in 16/600, over
/// the state in words ("Idle", "Needs you" in `lantern`, "Failed" in `failed`), a dot, and the branch in mono. Centered on a phone, the
/// thread's column leading on iPad, where the host follows the branch when there are several.
struct ThreadTitle: View {
    struct Status: Equatable {
        var state: AgentState
        var label: String

        /// `away`: the thread's Mac isn't connected, so what it was doing is only the last this device heard.
        @MainActor init(store: NativeThreadStore, agent: Agent?, away: Bool = false) {
            if away { state = .idle; label = "Offline" }
            else if store.loadError != nil { state = .failed; label = "Error" }
            else if let problem = store.startProblem { state = .failed; label = problem.statusLabel }
            else if !store.dialogs.isEmpty { state = .attention; label = AgentState.attention.label }
            else if agent?.isStarting == true { state = .queued; label = "Starting" }
            else if store.running { state = .running; label = AgentState.running.label }
            else if store.lastTurnFailed { state = .failed; label = AgentState.failed.label }
            else if let agent { state = AgentState(agent.status); label = state.label }
            else { state = .idle; label = AgentState.idle.label }
        }
    }

    /// The thread that started this one: its name, and opening it where this device has it.
    struct Parent {
        var name: String
        var open: (() -> Void)?
    }

    let name: String
    let status: Status
    var branch: AgentBranchLabel?
    var parent: Parent?
    /// iPad: the title leads its column rather than centering.
    var wide = false
    var goalStore: NativeThreadStore? = nil

    var body: some View {
        VStack(alignment: wide ? .leading : .center, spacing: SH.Space.xxs) {
            HStack(spacing: SH.Space.m) {
                // A thread another thread started names it: a link where it opens (a phone has no room, so it sits in the status line).
                if wide, let parent {
                    parentName(parent).font(.shBar(.title, weight: .regular)).layoutPriority(-1)
                    Text("/").font(.shBar(.title, weight: .regular)).foregroundStyle(Color.sh.textTertiary).accessibilityHidden(true)
                }
                Text(name).font(.shBar(.title)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
            }
            statusLine
        }
        .accessibilityElement(children: .combine)
        .accessibilityActions {
            if let parent, let open = parent.open { Button("Open \(parent.name)", action: open) }
        }
    }

    /// The parent's name: a link when it opens.
    @ViewBuilder private func parentName(_ parent: Parent) -> some View {
        let text = Text(parent.name).foregroundStyle(parent.open == nil ? Color.sh.textSecondary : Color.sh.running).lineLimit(1)
        if let open = parent.open {
            Button(action: open) { text }.buttonStyle(.plain)
        } else {
            text
        }
    }

    /// "Running · pi/shepherd-extensions": only the words that ask for you are colored; the dot is the board's, not a status dot.
    private var statusLine: some View {
        let asks = status.state == .attention || status.state == .failed
        return HStack(spacing: SH.Space.xs) {
            Text(status.label)
                .fontWeight(asks ? .medium : .regular)
                .foregroundStyle(asks ? status.state.textColor : Color.sh.textSecondary)
                .fixedSize()
            // The phone's title has no room for a breadcrumb: the parent leads with the sidebar's sub-thread mark instead.
            if !wide, let parent {
                Text("· ↳").foregroundStyle(Color.sh.textTertiary).accessibilityHidden(true)
                parentName(parent).layoutPriority(-1)
            }
            if wide { ThreadGoalHeader(store: goalStore) }
            if let branch {
                Text("·").foregroundStyle(Color.sh.textTertiary).accessibilityHidden(true)
                Text(branch.branch).font(.shBar(.mono)).foregroundStyle(Color.sh.textTertiary)
                    .lineLimit(1).truncationMode(.tail)
                if wide, let host = branch.host {
                    Text("· \(host)").foregroundStyle(Color.sh.textTertiary).lineLimit(1).layoutPriority(-1)
                }
            }
        }
        .font(.shBar(.caption))
        .lineLimit(1)
    }
}

/// Goal updates invalidate this child, not the screen or the header's other controls.
private struct ThreadGoalHeader: View {
    let store: NativeThreadStore?

    var body: some View {
        if let store {
            if let goal = store.goal, goal.isActive {
                Text("·").foregroundStyle(Color.sh.textTertiary).accessibilityHidden(true)
                SHGoalStatusText(time: goal.timeLabel, clockStart: goal.clockStart)
            }
        }
    }
}

extension EnvironmentValues {
    /// The thread's column beside an open side pane, which its title keeps to; nil is the bar's width.
    @Entry var threadTitleMaxWidth: CGFloat? = nil
}

/// The header's one side-pane button (DuoOpenThread, DuoOpenSidePane; the Mac's `SHSidePaneButton`): Show side pane opens it on the
/// tab it last showed; while it is open it wears the selection's fill and hides it, its glyph
/// ink as on the Mac: amber means a thread needs you.
private struct ThreadSidePaneButton: View {
    let isOn: Bool
    /// A dot on the glyph: the branch has file changes.
    var marked = false
    /// What it says off and on.
    var names = (show: "Show side pane", hide: "Hide side pane")
    let action: () -> Void

    var body: some View {
        let label = isOn ? names.hide : names.show
        Button(action: action) {
            DuoStripLabel(label, systemImage: "sidebar.right", size: MobileLayout.stripPaneGlyph)
                .overlay(alignment: .topTrailing) {
                    if marked {
                        Circle().fill(Color.sh.textSecondary)
                            .frame(width: MobileLayout.statusDot, height: MobileLayout.statusDot)
                            .offset(x: MobileLayout.statusDot / 2, y: -MobileLayout.statusDot / 2)
                            .accessibilityHidden(true)
                    }
                }
                .padding(SH.Space.s)
                .background(isOn ? Color.sh.bgSelected : .clear, in: Capsule())
        }
            .tint(Color.sh.textPrimary)
            .accessibilityAddTraits(isOn ? .isSelected : [])
            .accessibilityValue(marked ? "Has file changes" : "")
    }
}

/// The laptop pose's capsule (DuoLaptop, DuoLaptopChanges): the transcript, Changes or the terminal above the composer.
private struct ThreadArrangedPicker: View {
    let selection: ArrangedTab
    let choose: (ArrangedTab) -> Void

    var body: some View {
        item(.transcript, "Transcript", systemImage: "text.alignleft")
        item(.changes, PadSidePaneTab.changes.title, systemImage: PadSidePaneTab.changes.systemImage)
        item(.terminal, "Terminal", systemImage: "apple.terminal")
    }

    private func item(_ tab: ArrangedTab, _ title: String, systemImage: String) -> some View {
        Button { choose(tab) } label: {
            Image(systemName: systemImage)
                .accessibilityLabel(title)
                .padding(SH.Space.s)
                .background(selection == tab ? Color.sh.bgSelected : .clear, in: Capsule())
        }
            .tint(selection == tab ? Color.sh.lantern : nil)
            .accessibilityAddTraits(selection == tab ? .isSelected : [])
    }
}

/// The review's options in the thread's ••• menu while the arrangement shows Changes.
private struct ArrangedReviewOptions: View {
    let ref: AgentRef
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let commits = CommitHooks.available(host: hosts.host(ref.host))
        Section {
            ReviewOptionsItems(store: ReviewStores.shared.store(for: ref),
                               askAgentToCommit: commits ? { navigator.finishArrangedReview(ref, hosts: hosts) } : nil)
        }
    }
}

/// Changes above the fold (DuoLaptopChanges): today's list, and a file's diff over it until Back. The list stays mounted under the
/// diff, so it keeps its place.
private struct ArrangedChanges: View {
    let ref: AgentRef
    @Environment(MobileNavigator.self) private var navigator

    var body: some View {
        let diff = navigator.sidePane.arrangedDiff
        ZStack {
            ChangesScreen(ref: ref, embedded: true)
                .opacity(diff == nil ? 1 : 0)
                .allowsHitTesting(diff == nil)
                .accessibilityHidden(diff != nil)
            if let diff { DiffScreen(ref: ref, path: diff, embedded: true) }
        }
    }
}

/// Next thread (n), first in a phone's menu: the bar keeps Back, the title and ••• alone (MobileThread). Not drawn on regular width,
/// where the bar has room for the Next button itself.
private struct NextThreadItem: View {
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let current = navigator.selectedThread.map { FleetRef(host: $0.host, agent: $0.agent) }
        let count = sizeClass == .regular ? 0 : HomeFeed.of(hosts).supervisionQueues.needingYouCount(excluding: current)
        if count > 0 {
            Section {
                Button("Next thread (\(count))", systemImage: SHGlyph.nextThread.symbolName) { navigator.openNextNeedingYou(hosts: hosts) }
            }
        }
    }
}

/// The thread's menu, in the bar's ••• (DuoClosedThreadMenu): the side pane's five tabs with what each says of its work (the
/// totals, "1 running"), and Side chat while the thread has one, then Stop agent and More… (Refresh, Open in new window, the agent
/// actions). On a phone each tab is pushed over the thread (Side chat is a sheet); on regular width it opens in the side pane.
private struct ThreadOptionsItems: View {
    let ref: AgentRef
    let store: NativeThreadStore
    let branch: AgentBranchLabel?
    let enabled: Bool
    /// Opens the branch sheet (GitPhoneD's Branch).
    let openBranch: () -> Void
    @Environment(MobileNavigator.self) private var navigator
    @Environment(MobileHosts.self) private var hosts

    var body: some View {
        NextThreadItem()
        if let branch {
            Section {
                Button(action: openBranch) {
                    Label("Branch", systemImage: SHGlyph.gitBranch.symbolName)
                    Text(BranchStatusStore.of(ref).menuDetail(branch: branch.branch))
                }
            }
        }
        Section {
            // Side chat while the thread has one (`/btw`).
            ForEach(PadSidePaneTab.allCases.filter { $0 != .sideChat || SideChats.of(ref, hosts: hosts) != nil }, id: \.self) { tab in
                Button { navigator.open(.paneScreen(tab, thread: ref)) } label: {
                    Label(tab.title, systemImage: tab.systemImage)
                    if let detail = detail(tab) { Text(detail) }
                }
            }
        }
        Section {
            Button("Stop agent", systemImage: "stop.circle", role: .destructive) { Task { await store.abort() } }
                .disabled(!enabled || !store.running || !store.supports("abort"))
            Menu {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await store.refresh(fresh: true) } }
                    .disabled(!enabled)
                OpenInNewWindowButton(thread: ref)
                AgentActionsMenu(thread: ref)
            } label: {
                Label("More\u{2026}", systemImage: "ellipsis")
            }
        }
    }

    /// "+137 −16", "1 running", ":5173"; nil when there is nothing to say.
    private func detail(_ tab: PadSidePaneTab) -> String? {
        switch tab {
        case .changes:
            let review = ReviewStores.shared.store(for: ref)
            if review.loaded { return "+\(review.totals.added) \u{2212}\(review.totals.removed)" }
            return branch.flatMap { $0.changedFiles > 0 ? nativeCount($0.changedFiles, "file") + " changed" : nil }
        case .terminal:
            let running = runningTerminals(ref)
            return running > 0 ? "\(running) running" : nil
        case .subagents:
            let running = store.subagents.count { nativeRunPhase($0) == .running }
            return running > 0 ? "\(running) running" : nil
        case .browser:
            return MobileBrowsers.shared.portLabel(ref)
        case .files, .sideChat:
            return nil
        }
    }
}

/// When a thread asks for older turns. Apart from the transcript's own modifiers, whose chain the compiler gives up on when longer.
private struct HistoryTriggers: ViewModifier {
    let enabled: Bool
    let fillCursor: String?
    let live: Bool
    let shown: Bool
    let load: @MainActor () -> Void
    let fill: @MainActor () async -> Void
    let retry: @MainActor () -> Void
    let again: @MainActor () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: enabled) { _, _ in load() }
            .task(id: fillCursor) { await fill() }
            .onChange(of: live) { _, live in if live { retry() } }
            .onChange(of: shown) { _, shown in if shown { again() } }
    }
}
