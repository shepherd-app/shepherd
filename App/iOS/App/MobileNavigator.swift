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
              !currentPhonePath.contains(.review(.changes(queuedReview, file: nil))) else { return }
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
    var padPath: [MobileRoute] = [] { didSet { orchestratorPathChanged(from: oldValue, to: padPath) } }
    /// Whether the sidebar card shows. `.all` from the start (`.automatic` reads as `.detailOnly`, which drew the first frames with
    /// the sidebar away and then slid it in); `PadShell` corrects it as soon as it knows the window's shape, without animating.
    var padColumns: NavigationSplitViewVisibility = .all
    /// Portrait: the sidebar slides over the thread, so choosing a row hides it again; with no
    /// thread chosen it stays out.
    var padSidebarOverlays = false
    /// iPhone Duo half open (`PadShell`): Issues & PRs then splits the window at the fold, its
    /// list on one side and the item on the other, with the sidebar out (DuoBookPR).
    var padFolded = false
    /// Issues & PRs shows a pull request beside its diff (iPadPRChanges): the sidebar steps aside.
    var padForgeDiff = false
    /// The side pane beside the thread on regular width, and the laptop arrangement.
    let sidePane = SidePaneState()
    /// iPhone Duo's hinge: true folded shut (the outer display), false open or half open (the
    /// inner one), nil on a device without a hinge (`onHingeClosedChange`). Starts as the last launch saw it (`HingeMemory`): the system
    /// reports it a moment after the first frame.
    var hingeClosed: Bool? = HingeMemory.last
    /// The thread whose composer has the focus in this window (`ThreadComposer`).
    @ObservationIgnored var focusedComposer: AgentRef?
    /// The composer to focus again as it mounts: the split view's change of style (a turn
    /// between portrait and landscape) builds its columns anew, and the keyboard would go down
    /// mid-draft (`PadShell`).
    @ObservationIgnored var refocusComposer: AgentRef?

    /// Window-local presentation. Operation/data stores remain shared across windows.
    let settingsSelection = SettingsSelection()
    let composerPresentation = ComposerPresentations()
    var commitPopover: AgentRef?
    /// Review advancement is local to the window that opened the queue.
    @ObservationIgnored var queuedReview: AgentRef?

    init() {
        sidePane.leftChanges = { [weak self] in self?.queuedReview = nil }
        sidePane.openChanged = { [weak self] in self?.syncPadColumns() }
        sidePane.closedSideChat = { [weak self] in
            guard let self, let thread = selectedThread else { return }
            closedSideChat?(thread)
        }
    }

    /// A thread's side chat was closed in this window (its sheet dismissed, the pane hidden on it): it ends (`SideChats.end`).
    @ObservationIgnored var closedSideChat: ((AgentRef) -> Void)?

    /// The window's size as `PadShell` last measured it, for `padOverlays`.
    @ObservationIgnored var padWindow: CGSize = .zero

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

    /// The columns the layout calls for: where the sidebar overlays, the thread alone, but with no thread chosen the sidebar stays
    /// out (the overview alone offers no way to one); else both. A design takes the whole window either way (iPadDesign; DesignPad/).
    func desiredPadColumns(overlays: Bool) -> NavigationSplitViewVisibility {
        if padShowsDesign || padShowsForgeWide || padShowsFullReview { return .detailOnly }
        return overlays && (padSelection != nil || padOrchestratorHost != nil || !padPath.isEmpty) ? .detailOnly : .all
    }

    /// The thread's Changes are full screen (iPadReviewSplit, from the pane's Full screen): they take the window, the sidebar out until
    /// "‹ Thread" (`PadChangesFull`) brings the thread, and the sidebar with it, back.
    var padShowsFullReview: Bool {
        guard layout == .pad, sidePane.isOpen, sidePane.tab == .changes, sidePane.arranged == nil, let ref = selectedThread else { return false }
        return ReviewStores.shared.store(for: ref).padLayout == .full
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
        let columns = desiredPadColumns(overlays: overlays)
        if padColumns != columns { padColumns = columns }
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
        // A side chat is a sheet over the thread where no pane sits beside it (a phone, a half-open Duo).
        if case .sidePane(.sideChat) = route, layout == .phone || padFolded {
            present(route)
            return
        }
        switch layout {
        case .phone:
            let target = Tab.landing(of: route, from: tab)
            tab = target
            if route.isTabRoot {
                if !self[path: target].isEmpty { self[path: target] = [] }
            } else if self[path: target].last != route {
                self[path: target].append(route)
            }
        case .pad:
            // A thread's Changes, Terminal, Subagents, Files or Browser opens as the pane's tab
            // beside the thread, never as a screen over it; half open (iPhone Duo) it is pushed over
            // the thread, the sidebar kept on the fold's left (DuoBookChanges).
            if !padFolded, let tab = route.sidePaneTab, let thread = route.thread {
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

    /// Unfolded (or restored wide) with the selected thread's Changes, Terminal, Subagents, Files
    /// or Browser pushed over it: those screens become the open pane's tab (DuoClosedThreadMenu).
    func takePaneScreens() {
        guard let pane = NavigationCarry.takePaneScreens(selection: padSelection, path: padPath) else { return }
        padPath = pane.path
        showInPane(pane.route, tab: pane.tab)
    }

    /// Carry the active stack across size classes, not an old selection from the other layout.
    func adopt(_ layout: Layout) {
        guard layout != self.layout else { return }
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
            takePaneScreens()
            self.layout = layout
        case .phone:
            let carry = NavigationCarry.narrow(selection: padSelection, orchestrator: padOrchestratorHost, path: padPath, presented: presented?.route)
            tab = carry.tab
            self[path: carry.tab] = carry.path
            self.layout = layout
            if let search = carry.search {
                dismissPresented()
                open(search)
            }
        }
    }
}
