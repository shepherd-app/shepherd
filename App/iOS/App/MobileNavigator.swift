import SwiftUI
import ShepherdCore
import ShepherdRemote
import ShepherdSidebar

/// Where the app is: one model for iPhone (five tabs, each a stack) and iPad (a sidebar, the
/// selected thread as the detail, and a stack pushed over it). Screens never touch paths
/// directly; they call `open` or `present`, and the navigator puts the route where the current
/// layout shows it.
@MainActor
@Observable
final class MobileNavigator {
    typealias Tab = MobileTab

    enum Layout: Equatable {
        /// Compact width: iPhone, or an iPad window as narrow as one.
        case phone
        /// Regular width: the split view.
        case pad
    }

    /// Set by the root from the horizontal size class.
    var layout: Layout = .phone

    /// What this window's Stop all working threads asks and has done (`StopAllWorkingMenu`).
    let stopAll = StopAllWorkingModel()

    /// Single-key list navigation (hardware keyboard): whether the sidebar list or a Project's
    /// task list has keyboard focus, and the row the plain keys draw. Engaged by a row tap;
    /// Return (open) and Esc hand the keys back (`SidebarContent`, `ProjectTaskList`).
    var padListEngaged = false
    var padListCursor: SidebarRowID?
    var taskListEngaged = false
    var taskListCursor: ProjectTaskID?

    func engagePadList(_ row: SidebarRowID) {
        padListCursor = row
        padListEngaged = true
    }

    func engageTaskList(_ task: ProjectTaskID) {
        taskListCursor = task
        taskListEngaged = true
    }

    // iPhone
    var tab: Tab = .home {
        didSet { if layout == .phone, tab != oldValue { queuedReview = nil } }
    }
    var homePath: [MobileRoute] = [] { didSet { phonePathChanged(.home) } }
    var designsPath: [MobileRoute] = [] { didSet { phonePathChanged(.designs) } }
    var projectsPath: [MobileRoute] = [] {
        didSet {
            phonePathChanged(.projects)
            orchestratorPathChanged(from: oldValue, to: projectsPath)
        }
    }
    var automationsPath: [MobileRoute] = [] { didSet { phonePathChanged(.automations) } }
    var settingsPath: [MobileRoute] = [] { didSet { phonePathChanged(.settings) } }

    private func phonePathChanged(_ tab: Tab) {
        // Back gestures write the path binding without going through open(_:).
        guard layout == .phone, tab == self.tab, let queuedReview,
              !currentPhonePath.contains(.review(.changes(queuedReview, file: nil))),
              !(currentPhonePath.contains(.thread(queuedReview)) && showsArrangedChanges(queuedReview)) else { return }
        self.queuedReview = nil
    }

    /// A tab's stack.
    subscript(path tab: Tab) -> [MobileRoute] {
        get {
            switch tab {
            case .home: homePath
            case .designs: designsPath
            case .projects: projectsPath
            case .automations: automationsPath
            case .settings: settingsPath
            }
        }
        set {
            switch tab {
            case .home: homePath = newValue
            case .designs: designsPath = newValue
            case .projects: projectsPath = newValue
            case .automations: automationsPath = newValue
            case .settings: settingsPath = newValue
            }
        }
    }

    // iPad
    /// The thread the detail column shows; nil shows the overview.
    @ObservationIgnored private(set) var recentPadThreads: [AgentRef] = []
    var padSelection: AgentRef? {
        didSet {
            if padSelection != oldValue { bookReturn = nil }
            guard let padSelection, padSelection != oldValue else { return }
            // A thread takes the detail from an Orchestrator's conversation; going back to it is its sidebar row.
            padOrchestratorHost = nil
            recentPadThreads.removeAll { $0 == padSelection }
            recentPadThreads.append(padSelection)
        }
    }
    /// The host whose Orchestrator conversation the detail shows in place of the overview (the lead is that host's client selection,
    /// `MobileOrchestrators`). Cleared when a thread is chosen.
    var padOrchestratorHost: UUID?
    /// Screens pushed over the detail's root.
    var padPath: [MobileRoute] = [] {
        didSet {
            orchestratorPathChanged(from: oldValue, to: padPath)
            // Back from Changes pushed over an arrangement leaves the review queue, as hiding the pane on them does.
            guard let queuedReview, isArranged(queuedReview), !showsArrangedChanges(queuedReview) else { return }
            let changes = { (route: MobileRoute) in route.sidePaneTab == .changes }
            if oldValue.contains(where: changes), !padPath.contains(where: changes) { self.queuedReview = nil }
        }
    }
    /// Whether the sidebar card shows. `.all` from the start (`.automatic` reads as `.detailOnly`, which drew the first frames with
    /// the sidebar away and then slid it in); `PadShell` corrects it as soon as it knows the window's shape, without animating.
    var padColumns: NavigationSplitViewVisibility = .all {
        didSet { if padColumns != oldValue { foldShowedSidebar = false } }
    }
    /// The book pose brought back a sidebar that was hidden (`padFoldChanged`): laid flat it hides again, unless the sidebar has
    /// been shown or hidden since. Every change of `padColumns` but the layout's own (`layOutPadColumns`) clears it, and so does a
    /// change of layout (`adopt`): shutting the phone passes half open and takes `PadShell` away before it sees the display flat.
    @ObservationIgnored private var foldShowedSidebar = false
    /// Portrait: the sidebar slides over the thread, so choosing a row hides it again; with no
    /// thread chosen it stays out.
    var padSidebarOverlays = false
    /// iPhone Duo half open (`PadShell`): Issues & PRs then splits the window at the fold, its
    /// list on one side and the item on the other, with the sidebar out (DuoBookPR).
    var padFolded = false
    /// iPhone Duo folded into the laptop pose (`PadShell`): the thread on screen is arranged.
    @ObservationIgnored private(set) var padLaptop = false
    /// What the arrangement held above the fold when the book pose ended it, for the turn back (`poseLaptop`).
    @ObservationIgnored private var bookReturn: BookReturn?
    private struct BookReturn {
        var thread: AgentRef
        var tab: ArrangedTab
        var diff: String?
        var screens: [MobileRoute]
        /// What the pane showed that the fold could carry, so one opened since is told apart.
        var pane: ArrangedTab?
        /// A screen opened in the book pose that the fold's handler moved into the pane before the turn back got here.
        var moved: MobileRoute?
    }
    /// Issues & PRs shows a pull request beside its diff (iPadPRChanges): the sidebar steps aside.
    var padForgeDiff = false
    /// The side pane beside the thread on regular width, and the laptop arrangement.
    let sidePane = SidePaneState()
    /// iPhone Duo's hinge: true folded shut (the outer display), false open or half open (the
    /// inner one), nil on a device without a hinge (`onHingeClosedChange`). Starts as the last launch saw it (`HingeMemory`): the system
    /// reports it a moment after the first frame.
    var hingeClosed: Bool? = HingeMemory.last
    /// The thread whose composer has the focus in this window (`ThreadComposer`).
    @ObservationIgnored private(set) var focusedComposer: AgentRef?
    /// The composer to focus again as it mounts: a change of shell or the laptop arrangement builds
    /// the thread's views anew, and the keyboard would go down mid-draft.
    @ObservationIgnored private(set) var refocusComposer: AgentRef?
    /// Counts the refocuses a composer gave back (`composerLeft`): the one still on screen asks again.
    private(set) var refocusReturns = 0
    /// The field that took the refocus, until the refocus expires.
    @ObservationIgnored private var refocusedField: UUID?
    @ObservationIgnored private var focusedField: UUID?
    @ObservationIgnored private var focusMark = 0
    @ObservationIgnored private var refocusExpiry: Task<Void, Never>?

    /// How long a field that lost the keyboard still counts as focused: a rebuild ends its editing
    /// around the same update as the change that causes it, in either order.
    static let focusReleaseDelay: Duration = .milliseconds(500)
    /// How long a rebuild has to mount the composer again before the focus is given up.
    static let refocusWindow: Duration = .seconds(2)

    func composerFocused(_ thread: AgentRef, field: UUID) {
        focusedComposer = thread
        focusedField = field
        focusMark += 1
    }

    /// The composer left the screen. A rebuild can mount the thread twice and drop one at once: if that one had taken the
    /// refocus, the other gets it.
    func composerLeft(field: UUID) {
        if refocusedField == field, let focusedComposer, focusedComposer == selectedThread {
            refocusedField = nil
            refocusComposer = focusedComposer
            refocusReturns += 1
        }
        composerBlurred(field: field)
    }

    /// The field lost the keyboard or left the screen.
    func composerBlurred(field: UUID) {
        guard focusedField == field else { return }
        let mark = focusMark
        Task { [weak self] in
            try? await Task.sleep(for: Self.focusReleaseDelay)
            guard let self, focusMark == mark else { return }
            focusedComposer = nil
            focusedField = nil
        }
    }

    /// Called before the thread's views are rebuilt: only a focused composer of the thread still
    /// selected takes the keyboard again, so it is never raised uninvited.
    func keepComposerFocus() {
        guard let focusedComposer, focusedComposer == selectedThread else { return }
        refocusComposer = focusedComposer
        refocusedField = nil
        refocusExpiry?.cancel()
        refocusExpiry = Task { [weak self] in
            try? await Task.sleep(for: Self.refocusWindow)
            guard !Task.isCancelled else { return }
            self?.refocusComposer = nil
            self?.refocusedField = nil
        }
    }

    /// Whether `thread`'s composer, mounting now, takes the keyboard again. Once, unless it leaves right away (`composerLeft`).
    func takeRefocus(_ thread: AgentRef, field: UUID) -> Bool {
        guard refocusComposer == thread else { return false }
        refocusComposer = nil
        refocusedField = field
        return true
    }

    /// Window-local presentation. Operation/data stores remain shared across windows.
    let settingsSelection = SettingsSelection()
    let composerPresentation = ComposerPresentations()
    let reviewPresentation = ReviewPresentations()
    let forgeWindow = ForgeWindow()
    let loopWindow = LoopWindow()
    let boardWindow = DesignBoardWindow()
    var commitPopover: AgentRef?
    /// The lists last drawn with their detail beside them, by the route that shows each (`PadListDetail`). Not cleared as a
    /// list leaves the screen: a change of shell takes it away in no certain order with `adopt`.
    @ObservationIgnored private var splitLists: Set<MobileRoute> = []
    /// Review advancement is local to the window that opened the queue.
    @ObservationIgnored var queuedReview: AgentRef?

    init() {
        sidePane.leftChanges = { [weak self] in self?.queuedReview = nil }
        sidePane.openChanged = { [weak self] in self?.syncPadColumns() }
        // What the arrangement pushed over its thread is the pane's tab once it ends.
        sidePane.arrangementEnded = { [weak self] in
            guard let self, layout == .pad, !padFolded else { return }
            takePaneScreens()
        }
        sidePane.arrangementWillChange = { [weak self] in self?.keepComposerFocus() }
        sidePane.closedSideChat = { [weak self] in
            guard let self, let thread = selectedThread else { return }
            closedSideChat?(thread)
        }
    }

    /// A thread's side chat was closed in this window (its sheet dismissed, the pane hidden on it): it ends (`SideChats.end`).
    @ObservationIgnored var closedSideChat: ((AgentRef) -> Void)?

    /// The window's size as `PadShell` last measured it, for `padOverlays` and `paneColumn`.
    var padWindow: CGSize = .zero {
        didSet {
            let tall = PadSplitLayout.sidebarOverlays(window: padWindow)
            if padWindowTall != tall { padWindowTall = tall }
        }
    }
    /// The window is taller than wide (`WindowsAvailable`). Not `padSidebarOverlays`, which an open side pane also raises.
    private(set) var padWindowTall = false

    /// No Mac is saved, as `PadShell` last saw it, for `desiredPadColumns`.
    @ObservationIgnored var padHasNoHosts = false

    /// Whether the sidebar slides over the thread instead of sitting beside it: a window taller than wide, or an open side pane
    /// that leaves the thread too little beside a docked sidebar (iPhone Duo's inner display).
    func padOverlays(window: CGSize) -> Bool {
        let docked = hingeClosed == nil ? MobileLayout.sidebarWidth : MobileLayout.duoSidebarWidth
        let crowded = sidePane.isOpen && padSelection != nil
            && !PadSplitLayout.sidebarFitsBesidePane(window: window.width, sidebar: docked)
        // Keep Work beside the lead when both fit the window but not a third, docked column.
        let workWidth = MobileLayout.orchestratorConversationMinWidth + MobileLayout.orchestratorInspectorWidth
        let needsWorkSpace = padOrchestratorHost != nil && window.width >= workWidth && window.width - docked < workWidth
        return PadSplitLayout.sidebarOverlays(window: window) || crowded || needsWorkSpace
    }

    /// The width the thread and its open side pane are laid out for, in a detail column `measured` wide now. The pane opening sends a
    /// docked sidebar away in the same change, but the thread inside the navigation stack is drawn once more in the old, narrower
    /// column first: by that width the pane would cover the thread for a moment, and the composer give up the keyboard. With no
    /// sidebar beside it (`PadShell`) the detail has the whole window.
    func paneColumn(measured: CGFloat) -> CGFloat {
        guard padColumns == .detailOnly || padOverlays(window: padWindow) else { return measured }
        return max(measured, padWindow.width)
    }

    /// The columns the layout calls for: where the sidebar overlays, the thread alone, but with no thread chosen the sidebar stays
    /// out (the overview alone offers no way to one); else both. With no Mac yet there is nothing to pick, so an overlaying sidebar
    /// leaves Add a Mac whole. A design takes the whole window either way (iPadDesign; DesignPad/).
    func desiredPadColumns(overlays: Bool, noHosts: Bool? = nil) -> NavigationSplitViewVisibility {
        if padShowsDesign || padShowsForgeWide || padShowsFullReview { return .detailOnly }
        return overlays && (noHosts ?? padHasNoHosts || padSelection != nil || padOrchestratorHost != nil || !padPath.isEmpty) ? .detailOnly : .all
    }

    /// The thread's Changes are full screen (iPadReviewSplit, from the pane's Full screen): they take the window, the sidebar out until
    /// "‹ Thread" (`PadChangesFull`) brings the thread, and the sidebar with it, back.
    var padShowsFullReview: Bool {
        guard layout == .pad, sidePane.isOpen, sidePane.tab == .changes, sidePane.arranged == nil, let ref = selectedThread else { return false }
        return reviewPresentation.state(for: ref).padLayout == .full
    }

    /// The detail's first pushed screen beside the sidebar has no Back (`PadShell`), and the screens that draw their own column bar
    /// (`PadColumnBar`) have nothing for the system's bar to hold: it goes, and the bar sits where the boards draw it (iPadFleet, iPadInbox).
    var padBarHidden: Bool {
        layout == .pad && hingeClosed == nil && padColumns != .detailOnly && !padSidebarOverlays && padSelection == nil && padOrchestratorHost == nil && padPath.count <= 1
    }

    /// Brings the sidebar's state in line with the window and the side pane. Called as the pane opens or closes, in the same
    /// transaction, so the sidebar steps aside in the same animation the pane opens in: left to a later pass, the first one drew
    /// the sidebar as an overlay with its scrim, and the second slid it away (a flash on the side pane's button).
    func syncPadColumns() {
        guard layout == .pad, padWindow != .zero else { return }
        let overlays = padOverlays(window: padWindow)
        if padSidebarOverlays != overlays { padSidebarOverlays = overlays }
        layOutPadColumns(desiredPadColumns(overlays: overlays))
    }

    /// The columns the layout settles on by itself, which is not the person touching the sidebar.
    func layOutPadColumns(_ columns: NavigationSplitViewVisibility) {
        guard padColumns != columns else { return }
        let showedByFold = foldShowedSidebar
        padColumns = columns
        foldShowedSidebar = showedByFold
    }

    /// Half folded like a book, the list is on one half and the thread on the other (DuoBook): a hidden sidebar comes back, or the
    /// thread's column would run across the hinge. Only with a thread and no pane: pushed screens split at the fold without it
    /// (`PadListDetail`), and the pane takes the other half itself.
    func padFoldChanged(_ folded: Bool) {
        if folded {
            guard padPath.isEmpty, !sidePane.isOpen, sidePane.arranged == nil, padColumns == .detailOnly else { return }
            syncPadColumns()
            foldShowedSidebar = padColumns == .all
        } else if foldShowedSidebar {
            foldShowedSidebar = false
            if padPath.isEmpty, padSelection != nil || padOrchestratorHost != nil { padColumns = .detailOnly }
        }
    }

    /// A route shown modally over everything.
    var presented: PresentedRoute? {
        didSet {
            // A side chat's sheet that goes, however it goes, ends the side chat.
            if case .sidePane(.sideChat(let thread))? = oldValue?.route, presented?.route != oldValue?.route { closedSideChat?(thread) }
        }
    }

    /// The thread on screen, for highlighting its row.
    var selectedThread: AgentRef? {
        switch layout {
        case .pad:
            if case .thread(let ref)? = padPath.last { return ref }
            if let route = padPath.last { return route.thread }
            return padSelection
        case .phone:
            if case .thread(let ref)? = currentPhonePath.last { return ref }
            return currentPhonePath.last?.thread
        }
    }

    private var currentPhonePath: [MobileRoute] { self[path: tab] }

    /// Shows `route` the way the current layout does. On iPhone it selects the route's tab
    /// first (`Tab.landing`), then pushes it on that tab's stack, or empties the stack for the
    /// tab's own root; on iPad a thread becomes the detail and anything else is pushed over it,
    /// a thread's runs or review over that thread.
    func open(_ route: MobileRoute) {
        if let queuedReview, route.thread != queuedReview { self.queuedReview = nil }
        MobileDiagnostics.record(.open, route: route)
        if case .review(.diff(let ref, _)) = route { reviewPresentation.state(for: ref).step = nil }
        // The laptop pose arranges whatever thread is opened, so another thread's tool opens over its arrangement, not in a
        // pane the arrangement then hides. The thread already selected stays as it is: after Back, its pane is on screen.
        if layout == .pad, padLaptop, route.sidePaneTab != nil, let thread = route.thread, thread != padSelection {
            padSelection = thread
            if !padPath.isEmpty { padPath = [] }
            sidePane.arranged = thread
            if padSidebarOverlays { padColumns = .detailOnly }
        }
        // A side chat is a sheet over the thread where no pane sits beside it (a phone, a half-open or laptop-posed Duo).
        if case .sidePane(.sideChat(let thread)) = route, layout == .phone || padFolded || isArranged(thread) {
            present(route)
            return
        }
        switch layout {
        case .phone:
            let target = Tab.landing(of: route, from: tab)
            tab = target
            if route.isTabRoot {
                if !self[path: target].isEmpty { self[path: target] = [] }
            } else if case .review(.changes(let thread, _)) = route, showsArrangedChanges(thread),
                      self[path: target].last == .thread(thread) {
                // A Duo shut from the laptop pose already draws them above the composer: no second screen of them over it.
                _ = showAboveFold(route)
            } else if self[path: target].last != route {
                self[path: target].append(route)
            }
        case .pad:
            // A thread's Changes, Terminal, Subagents, Files or Browser opens as the pane's tab
            // beside the thread, never as a screen over it; half open (iPhone Duo) with the pane
            // closed it is pushed over the thread, the sidebar kept on the fold's left (DuoBookChanges).
            if route.sidePaneTab != nil, let thread = route.thread, isArranged(thread) {
                openArranged(route)
            } else if let tab = route.sidePaneTab, let thread = route.thread, !padFolded || isPaneOpen(beside: thread) {
                // Beside the thread on screen: the selection, or one pushed over the stack.
                if padPath.last != .thread(thread) {
                    if padSelection != thread { padSelection = thread }
                    if !padPath.isEmpty { padPath = [] }
                }
                showInPane(route, tab: tab)
                if padSidebarOverlays { padColumns = .detailOnly }
            } else if case .thread(let ref) = route {
                padSelection = ref
                if !padPath.isEmpty { padPath = [] }
                if padSidebarOverlays { padColumns = .detailOnly }
            } else if let thread = route.thread, thread != padSelection {
                // A thread's own screen (its runs, its review) opened from elsewhere, such as Needs
                // you or the palette: its thread becomes the selection under it, so the sidebar
                // marks it and closing the screen returns to it.
                padSelection = thread
                padPath = [route]
                if padSidebarOverlays { padColumns = .detailOnly }
            } else if padPath.last != route {
                padPath.append(route)
                if padSidebarOverlays { padColumns = .detailOnly }
            }
        }
    }

    /// Whether the laptop arrangement of `thread` is what the window draws (`PadShell`): it has no side pane.
    func isArranged(_ thread: AgentRef) -> Bool {
        sidePane.arranged == thread && padSelection == thread
    }

    /// Whether the open side pane is on screen beside `thread`: a screen pushed then would cover both, across the fold.
    private func isPaneOpen(beside thread: AgentRef) -> Bool {
        sidePane.isOpen && (padPath.last == .thread(thread) || (padPath.isEmpty && padSelection == thread))
    }

    /// The arrangement holds Changes and the terminal itself; the other tools open over it, with Back.
    private func openArranged(_ route: MobileRoute) {
        if showAboveFold(route) {
            if !padPath.isEmpty { padPath = [] }
        } else if padPath.last != route {
            padPath.append(route)
        }
    }

    /// Picks `route` in the arrangement's switch; false for a screen the switch does not hold.
    private func showAboveFold(_ route: MobileRoute) -> Bool {
        switch route {
        case .terminal:
            sidePane.arrangedTab = .terminal
        case .review(.changes):
            sidePane.arrangedDiff = nil
            sidePane.arrangedTab = .changes
        case .review(.diff(_, let path)):
            sidePane.arrangedDiff = path
            sidePane.arrangedTab = .changes
        default:
            return false
        }
        return true
    }

    /// Whether `thread`'s Changes are what the arrangement holds above the composer.
    func showsArrangedChanges(_ thread: AgentRef) -> Bool {
        sidePane.arranged == thread && sidePane.arrangedTab == .changes
    }

    /// The arrangement's Back: from a file's diff to the list, else to the split view.
    func arrangedBack() {
        if sidePane.arrangedTab == .changes, sidePane.arrangedDiff != nil {
            sidePane.arrangedDiff = nil
        } else {
            leaveArrangement()
        }
    }

    /// The split view comes back, by Back or a command (`showingPane` where the command then opens the side pane). With
    /// Changes above the fold that also leaves the review queue, unless the pane beside the thread still shows them.
    func leaveArrangement(showingPane: Bool = false) {
        let paneKeepsChanges = (sidePane.isOpen || showingPane) && sidePane.tab == .changes
        if sidePane.arranged != nil, sidePane.arrangedTab == .changes, !paneKeepsChanges { queuedReview = nil }
        sidePane.arranged = nil
    }

    /// The stack an Orchestrator's conversation is on: over the detail's root on iPad, the tab's on iPhone.
    var orchestratorPath: [MobileRoute] {
        get { layout == .pad ? padPath : projectsPath }
        set { if layout == .pad { padPath = newValue } else { projectsPath = newValue } }
    }

    /// An Orchestrator's record left the stack by Back or by leaving the chat: it closes. Not when it only moved beside the chat.
    @ObservationIgnored var closedOrchestratorRecord: ((UUID) -> Void)?
    @ObservationIgnored private var carryingRecord = false

    private func orchestratorPathChanged(from old: [MobileRoute], to new: [MobileRoute]) {
        guard !carryingRecord, !old.isEmpty else { return }
        for case .projects(.orchestratorRecord(let host)) in old where !new.contains(.projects(.orchestratorRecord(host: host))) {
            closedOrchestratorRecord?(host)
        }
    }

    func drillIntoOrchestrator(host: UUID, beside: Bool, inspecting: Bool) {
        let path = NavigationCarry.drillIn(orchestratorPath, host: host, beside: beside, inspecting: inspecting)
        guard path != orchestratorPath else { return }
        carryingRecord = beside
        orchestratorPath = path
        carryingRecord = false
    }

    /// Shows an Orchestrator's conversation: on iPad the detail (no thread selected, nothing pushed over it); on iPhone the tab's
    /// root, whose list opens it (`OrchestratorsScreen`).
    func openOrchestrator(host: UUID) {
        switch layout {
        case .phone:
            tab = .projects
        case .pad:
            padSelection = nil
            padOrchestratorHost = host
            if !padPath.isEmpty { padPath = [] }
            if padSidebarOverlays { padColumns = .detailOnly }
        }
    }

    /// Whether iPad's detail shows the overview: nothing is selected or pushed over it.
    var showsOverview: Bool { layout == .pad && padSelection == nil && padOrchestratorHost == nil && padPath.isEmpty }

    /// Shows iPad's overview in place of the selected thread, which stays mounted behind it (`PadDetailRoot`).
    func openOverview() {
        padSelection = nil
        padOrchestratorHost = nil
        if !padPath.isEmpty { padPath = [] }
        if padSidebarOverlays { padColumns = .detailOnly }
    }

    /// Leaves the Orchestrators of every host not in `serving`: their screens have nothing to show. iPad's overview takes the detail
    /// back; the phone returns to what was under the chat.
    func closeOrchestrators(except serving: Set<UUID>) {
        let kept = { (path: [MobileRoute]) in path.filter { route in !route.isOrchestrator || route.host.map(serving.contains) ?? false } }
        let phone = kept(projectsPath), pad = kept(padPath)
        if phone != projectsPath { projectsPath = phone }
        if pad != padPath { padPath = pad }
        if let host = padOrchestratorHost, !serving.contains(host) {
            padOrchestratorHost = nil
            padColumns = .all
        }
    }

    /// Shows `route` from outside the screen on show (a notification, a window's first route):
    /// a thread lands in Home whatever tab was chosen, rather than on top of another tab's stack.
    func reveal(_ route: MobileRoute) {
        if layout == .phone, Tab.owner(of: route) == nil { tab = .home }
        open(route)
    }

    /// Shows `route` modally (New thread, a host form).
    func present(_ route: MobileRoute) {
        MobileDiagnostics.record(.present, route: route)
        presented = PresentedRoute(route: route)
    }

    func dismissPresented() {
        if let presented { MobileDiagnostics.record(.dismiss, route: presented.route) }
        presented = nil
    }

    /// Back to the current stack's root.
    func popToRoot() {
        MobileDiagnostics.record(.popToRoot)
        switch layout {
        case .phone:
            self[path: tab] = []
        case .pad:
            padPath = []
        }
    }

    /// Closes every screen of a forgotten host.
    func forget(host: UUID) {
        recentPadThreads.removeAll { $0.host == host }
        composerPresentation.forget(host: host)
        reviewPresentation.forget(host: host)
        forgeWindow.forget(host: host)
        loopWindow.forget(host: host)
        boardWindow.forget(host: host)
        if commitPopover?.host == host { commitPopover = nil }
        if queuedReview?.host == host { queuedReview = nil }
        for tab in Tab.allCases {
            self[path: tab] = NavigationCarry.removing(host: host, from: self[path: tab])
        }
        padPath = NavigationCarry.removing(host: host, from: padPath)
        if padSelection?.host == host {
            padSelection = nil
            padColumns = .all
        }
        if padOrchestratorHost == host {
            padOrchestratorHost = nil
            padColumns = .all
        }
        if sidePane.arranged?.host == host { sidePane.arranged = nil }
        if presented?.route.host == host { presented = nil }
    }

    /// The pane shows `route` on `tab`: the file a review was opened at, the run a subagent link named.
    private func showInPane(_ route: MobileRoute, tab: PadSidePaneTab) {
        switch route {
        case .review(.changes(let ref, let file)): ReviewStores.shared.store(for: ref).focus(file)
        case .review(.diff(let ref, let path)): ReviewStores.shared.store(for: ref).focus(path)
        case .subagents(.list(let ref)): SubagentInspection.of(self).show(ref, runID: nil)
        case .subagents(.run(let ref, let runID)): SubagentInspection.of(self).show(ref, runID: runID)
        default: break
        }
        sidePane.show(tab)
    }

    /// Folded into the laptop pose or out of it (`PadShell`).
    func poseLaptop(_ laptop: Bool) {
        guard laptop != padLaptop else { return }
        padLaptop = laptop
        guard laptop else { return }
        if let left = bookReturn, left.thread == padSelection {
            bookReturn = nil
            returnFromBook(left)
            return
        }
        // The fold carries the pane's tab above the composer: its Changes or terminal, else the transcript. A thread still arranged
        // keeps what its switch chose, as does the next thread opened in the pose.
        if sidePane.arranged == nil || sidePane.arranged != padSelection {
            sidePane.arrangedTab = paneAboveFold ?? .transcript
        }
        arrangeLaptop()
    }

    /// The open pane's tab, where the arrangement's switch holds it too.
    private var paneAboveFold: ArrangedTab? {
        guard sidePane.isOpen else { return nil }
        return switch sidePane.tab {
        case .changes: .changes
        case .terminal: .terminal
        default: nil
        }
    }

    /// Held like a book, the split view is back (DuoBook), so the arrangement ends.
    func endArrangementForBook() {
        guard let arranged = sidePane.arranged else { return }
        // Read before the end, which moves the pushed screens into the pane.
        var left = BookReturn(thread: arranged, tab: sidePane.arrangedTab, diff: sidePane.arrangedDiff, screens: padPath)
        sidePane.arranged = nil
        left.pane = paneAboveFold
        if arranged == padSelection { bookReturn = left }
    }

    /// The display is no longer half open: the next fold reads the pane afresh.
    func forgetBookReturn() {
        bookReturn = nil
    }

    /// Turned back from the book pose: what was above the fold is again. The tool that was open over the thread comes back
    /// if the book pose still showed it, pushed or as the pane's tab. The pane stays as it is: closing it would leave Changes.
    private func returnFromBook(_ left: BookReturn) {
        // Changes or a Terminal opened in the book pose goes above the fold, whatever was there before.
        let opened = paneAboveFold.flatMap { $0 == left.pane ? nil : $0 }
        sidePane.arrangedTab = opened ?? left.tab
        // Arranging clears the diff, so it is set after it.
        func restoreDiff() {
            if opened == nil { sidePane.arrangedDiff = left.diff }
        }
        // Pushed over the thread in the book pose, they are the arrangement's own, as in `openArranged`.
        if let route = padPath.last, route.sidePaneTab == .changes || route.sidePaneTab == .terminal {
            padPath = []
            arrangeLaptop()
            _ = showAboveFold(route)
        } else if let tool = left.screens.last?.sidePaneTab, tool != .changes,
                  padPath == left.screens || (padPath.isEmpty && sidePane.isOpen && sidePane.tab == tool) {
            sidePane.arranged = padSelection
            padPath = left.screens
            restoreDiff()
        } else {
            arrangeLaptop()
            if let route = left.moved, route.sidePaneTab == .changes, sidePane.isOpen, sidePane.tab == .changes {
                _ = showAboveFold(route)
            } else {
                restoreDiff()
            }
        }
    }

    /// The laptop pose arranges the selected thread (DuoLaptop) unless a screen is pushed over it.
    func arrangeLaptop() {
        guard padLaptop, let padSelection, padPath.isEmpty else { return }
        sidePane.arranged = padSelection
    }

    /// Unfolded (or restored wide) with the selected thread's Changes, Terminal, Subagents, Files
    /// or Browser pushed over it: those screens become the open pane's tab (DuoClosedThreadMenu).
    func takePaneScreens() {
        // Arranged, no pane is drawn: what is pushed over the thread stays.
        if let arranged = sidePane.arranged, arranged == padSelection { return }
        guard let pane = NavigationCarry.takePaneScreens(selection: padSelection, path: padPath) else { return }
        padPath = pane.path
        var route = pane.route
        if case .review(.diff(let ref, let path)) = route { route = .review(.diff(ref, path: diffReached(ref, from: path))) }
        bookReturn?.moved = route
        showInPane(route, tab: pane.tab)
    }

    /// The file on screen in the diff opened at `path`: Next file can have moved it on, with a comment being written there.
    func diffReached(_ ref: AgentRef, from path: String) -> String {
        guard let step = reviewPresentation.state(for: ref).step, step.path == path,
              let file = ReviewStores.shared.store(for: ref).entry(step.fileID) else { return path }
        return file.path
    }

    /// The list at `root` drew its detail beside it, or was too narrow to.
    func listDrawn(_ root: MobileRoute, beside: Bool) {
        if beside { splitLists.insert(root) } else { splitLists.remove(root) }
    }

    /// What the list on top showed beside it, when the person chose it (not the first row or the General page a split shows on
    /// its own) and both were on screen: a compact window pushes it over the list.
    private var besideList: [MobileRoute] {
        guard let root = padPath.last, splitLists.contains(root) else { return [] }
        switch root {
        case .forge(.list):
            guard let key = forgeWindow.chosen else { return [] }
            if key.ref.kind == .issue { return [.forge(.issue(host: key.host, ref: key.ref))] }
            let file = forgeWindow.padFile.map { [MobileRoute.forge(.file(host: key.host, ref: key.ref, path: $0))] } ?? []
            return [.forge(.pullRequest(host: key.host, ref: key.ref))] + file
        case .home(.automations):
            guard let key = loopWindow.chosen, loopWindow.shown == key else { return [] }
            return [.automations(.detail(host: key.host, automation: key.automation))]
        case .settings(.root):
            return settingsSelection.chose ? [.settings(settingsSelection.page.route)] : []
        default:
            return []
        }
    }

    /// Carry the active stack across size classes, not an old selection from the other layout.
    func adopt(_ layout: Layout) {
        guard layout != self.layout else { return }
        foldShowedSidebar = false
        bookReturn = nil
        keepComposerFocus()
        // Moving the stack between layouts closes nothing on it.
        carryingRecord = true
        defer { carryingRecord = false }
        switch layout {
        case .pad:
            let carry = NavigationCarry.widen(tab: tab, path: currentPhonePath)
            padSelection = nil
            if let selection = carry.selection { padSelection = selection }
            padPath = carry.path
            let orchestrator = NavigationCarry.takeOrchestrator(path: carry.path)
            // As with the thread: what the phone left stays left.
            padOrchestratorHost = orchestrator?.host
            if let orchestrator {
                padPath = orchestrator.path
                // It moved: a copy kept here would bring back a record closed on the wide layout.
                projectsPath.removeAll(where: \.isOrchestrator)
            }
            // Shut and reopened, Changes pushed over the arranged thread on the outer display are its switch's again, under a
            // tool or not.
            if let arranged = sidePane.arranged, arranged == padSelection {
                let isChanges = { (route: MobileRoute) in route.sidePaneTab == .changes && route.thread == arranged }
                for route in padPath.filter(isChanges) { _ = showAboveFold(route) }
                padPath.removeAll(where: isChanges)
            }
            takePaneScreens()
            self.layout = layout
        case .phone:
            padLaptop = false
            let carry = NavigationCarry.narrow(selection: padSelection, orchestrator: padOrchestratorHost, path: padPath,
                                               presented: presented?.route, detail: besideList)
            tab = carry.tab
            var path = carry.path
            // The outer display has no upper half for an open diff: it is pushed right over its thread, under any tool already
            // there, Back returning to the list. None is left above the fold, where no Back would close it.
            if let arranged = sidePane.arranged, let diff = sidePane.arrangedDiff {
                if let thread = path.lastIndex(of: .thread(arranged)) {
                    path.insert(.review(.diff(arranged, path: diff)), at: thread + 1)
                }
                sidePane.arrangedDiff = nil
            }
            self[path: carry.tab] = path
            self.layout = layout
            if let search = carry.search {
                dismissPresented()
                open(search)
            }
        }
    }
}
