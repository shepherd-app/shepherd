import SwiftUI
import ShepherdCore
import ShepherdRemote
import ShepherdSidebar
import ShepherdUI

/// What the menu bar shows, as narrow cached values. Each menu reads only its own fields, and a
/// field changes only when its value does, so an agent's status report (or any other workspace
/// churn) never rebuilds the main menu. `MenuStateSync` keeps it current.
@MainActor @Observable
final class MenuState {
    struct Item: Equatable, Identifiable {
        let id: String
        let title: String
    }

    struct Snapshot: Equatable {
        var hasVisibleThread = false
        var canActOnSelection = false
        var sidebarVisible = true
        var sidebarStyle = SHSidebarStyle.activity
        /// The Activity sidebar is on, with its sections in an order of the person's own.
        var canResetSectionOrder = false
        var rightPaneOpen = false
        var hasMachineAgents = false
        var hasNextNeedingYou = false
        /// Threads Stop All Working Threads would stop.
        var workingThreadCount = 0
        var reviewQueueCount = 0
        /// The focused pane is a terminal (or review) ⌘W can close.
        var canCloseTerminal = false
        /// This Mac's selected thread: what the Agent menu's thread commands act on.
        var selectedLocalAgent: AgentID?
        /// The commands that apply to it.
        var threadCommands: [ThreadCommand] = []
        /// Whether it is pinned; nil when it cannot be.
        var selectedPinned: Bool?
        /// Save in Settings ▸ Spaces or ▸ Subagents; nil hides the item.
        var saveTitle: String?
        var canSave = false
        /// A design's canvas is on screen: Jump to a Board… applies.
        var canJumpToBoard = false
        /// The New thread page is on screen: Choose Space… and Choose Model… open its menus.
        var showsNewThread = false
        var agents: [Item] = []
        var spaces: [Item] = []
    }

    static let unavailable = MenuState()

    static func reviewNextTitle(count: Int) -> String {
        count > 0 ? "Review Next (\(count))" : ShortcutAction.reviewNext.title
    }

    private(set) var hasVisibleThread = false
    private(set) var canActOnSelection = false
    private(set) var sidebarVisible = true
    private(set) var sidebarStyle = SHSidebarStyle.activity
    private(set) var canResetSectionOrder = false
    private(set) var rightPaneOpen = false
    private(set) var hasMachineAgents = false
    private(set) var hasNextNeedingYou = false
    private(set) var workingThreadCount = 0
    /// The Agent menu's Stop All Working Threads item.
    var stopAllTitle: String { StopAllWorking.menuTitle(count: workingThreadCount) }
    var canStopAll: Bool { workingThreadCount > 0 }
    private(set) var reviewQueueCount = 0
    private(set) var canCloseTerminal = false
    private(set) var selectedLocalAgent: AgentID?
    private(set) var threadCommands: [ThreadCommand] = []
    private(set) var selectedPinned: Bool?
    private(set) var saveTitle: String?
    private(set) var canSave = false
    private(set) var canJumpToBoard = false
    private(set) var showsNewThread = false
    private(set) var agents: [Item] = []
    private(set) var spaces: [Item] = []

    /// Writes only the fields that changed, so only the menus reading them rebuild.
    func apply(_ snapshot: Snapshot) {
        if hasVisibleThread != snapshot.hasVisibleThread { hasVisibleThread = snapshot.hasVisibleThread }
        if canActOnSelection != snapshot.canActOnSelection { canActOnSelection = snapshot.canActOnSelection }
        if sidebarVisible != snapshot.sidebarVisible { sidebarVisible = snapshot.sidebarVisible }
        if sidebarStyle != snapshot.sidebarStyle { sidebarStyle = snapshot.sidebarStyle }
        if canResetSectionOrder != snapshot.canResetSectionOrder { canResetSectionOrder = snapshot.canResetSectionOrder }
        if rightPaneOpen != snapshot.rightPaneOpen { rightPaneOpen = snapshot.rightPaneOpen }
        if hasMachineAgents != snapshot.hasMachineAgents { hasMachineAgents = snapshot.hasMachineAgents }
        if hasNextNeedingYou != snapshot.hasNextNeedingYou { hasNextNeedingYou = snapshot.hasNextNeedingYou }
        if workingThreadCount != snapshot.workingThreadCount { workingThreadCount = snapshot.workingThreadCount }
        if reviewQueueCount != snapshot.reviewQueueCount { reviewQueueCount = snapshot.reviewQueueCount }
        if canCloseTerminal != snapshot.canCloseTerminal { canCloseTerminal = snapshot.canCloseTerminal }
        if selectedLocalAgent != snapshot.selectedLocalAgent { selectedLocalAgent = snapshot.selectedLocalAgent }
        if threadCommands != snapshot.threadCommands { threadCommands = snapshot.threadCommands }
        if selectedPinned != snapshot.selectedPinned { selectedPinned = snapshot.selectedPinned }
        if saveTitle != snapshot.saveTitle { saveTitle = snapshot.saveTitle }
        if canSave != snapshot.canSave { canSave = snapshot.canSave }
        if canJumpToBoard != snapshot.canJumpToBoard { canJumpToBoard = snapshot.canJumpToBoard }
        if showsNewThread != snapshot.showsNewThread { showsNewThread = snapshot.showsNewThread }
        if agents != snapshot.agents { agents = snapshot.agents }
        if spaces != snapshot.spaces { spaces = snapshot.spaces }
    }
}

extension MenuState.Snapshot {
    @MainActor init(_ vm: ShepherdViewModel) {
        let selected = vm.selectedRemoteAgent?.agentID ?? vm.selectedAgentID
        let local = vm.selectedRemoteAgent == nil ? vm.selectedAgent : nil
        let save = vm.saveMenuItem
        let queues = vm.supervisionQueues
        self.init(
            hasVisibleThread: vm.visibleThread != nil,
            canActOnSelection: selected != nil,
            sidebarVisible: vm.isSidebarVisible,
            sidebarStyle: vm.sidebarStyle,
            canResetSectionOrder: vm.sidebarStyle == .activity && !vm.sidebarSectionOrder.isStandard,
            rightPaneOpen: vm.isRightPaneOpen,
            hasMachineAgents: !vm.sidebarWalkRows.isEmpty,
            hasNextNeedingYou: queues.nextNeedingYou(after: vm.selectedSidebarRow) != nil,
            workingThreadCount: vm.workingThreads.count,
            reviewQueueCount: queues.review.count,
            canCloseTerminal: vm.canCloseTerminal,
            selectedLocalAgent: local?.id,
            threadCommands: local == nil ? [] : ThreadCommand.allCases,
            selectedPinned: local.map { vm.canPin(.local($0.id)) ? vm.isPinned(.local($0.id)) : nil } ?? nil,
            saveTitle: save?.title,
            canSave: save?.enabled ?? false,
            canJumpToBoard: vm.jumpableDesign != nil,
            showsNewThread: vm.shownDestination == .newThread,
            agents: vm.sidebarShortcutRows.prefix(9).map { MenuState.Item(id: "\($0.id)", title: $0.title) },
            spaces: vm.visibleSpaces.map { MenuState.Item(id: $0.id.rawValue, title: $0.name) }
        )
    }
}

/// Keeps `vm.menuState` in step with the workspace. Invisible; lives in the window.
struct MenuStateSync: View {
    var vm: ShepherdViewModel

    var body: some View {
        let snapshot = MenuState.Snapshot(vm)
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: snapshot, initial: true) { vm.menuState.apply(snapshot) }
    }
}

// MARK: Menus

/// Menu actions run on the next main-queue turn, outside the menu's own event handling.
private func later(_ action: @escaping @MainActor () -> Void) {
    Task { @MainActor in action() }
}

/// Register command groups before the asynchronous workspace launch. SwiftUI can update their
/// items, but groups omitted at launch do not reliably join the main menu afterward.
struct WorkspaceCommands: Commands {
    let launch: ShepherdLaunch<ShepherdViewModel>
    let keys: KeybindingsStore
    let themes: ThemeManager

    var body: some Commands {
        AppSettingsCommands(launch: launch, keys: keys, bindings: keys.overrides)
        FileCommands(launch: launch, keys: keys, bindings: keys.overrides)
        EditCommands(launch: launch, keys: keys, bindings: keys.overrides)
        ViewCommands(launch: launch, keys: keys, bindings: keys.overrides, themes: themes)
        PaneCommands(launch: launch, keys: keys, bindings: keys.overrides)
        SpaceCommands(launch: launch, keys: keys, bindings: keys.overrides)
        AgentCommands(launch: launch, keys: keys, bindings: keys.overrides)
        HelpCommands(launch: launch)
    }
}

/// Settings (⌘,), Check for Updates and Quit and Stop Agents, in the app menu.
struct AppSettingsCommands: Commands {
    let launch: ShepherdLaunch<ShepherdViewModel>
    let keys: KeybindingsStore
    /// Read so the menu rebuilds when a shortcut is rebound.
    let bindings: [ShortcutAction: KeyChord]
    private var vm: ShepherdViewModel? { launch.model }

    var body: some Commands {
        CommandGroup(after: .appTermination) {
            // Only while the background service runs the agents; ⌘Q leaves them running.
            if let service = vm?.backgroundService, HostSupervisor.shared?.ownsAgents != true {
                Button(ShortcutAction.quitAndStopAgents.title) {
                    do { try service.unregister() } catch { NSLog("Shepherd: background service not stopped: \(error)") }
                    NSApp.terminate(nil)
                }
                .keyboardShortcut(keys.shortcut(.quitAndStopAgents))
            }
        }
        CommandGroup(replacing: .appSettings) {
            Group {
                SettingsCommandButton(vm: vm)
                if vm != nil && AppUpdater.shared.available {
                    Button("Check for Updates…") { AppUpdater.shared.checkForUpdates() }
                }
            }
            .disabled(vm == nil)
        }
    }
}

/// The File menu's creation actions also stay mounted while the workspace starts.
struct FileCreationMenuItems: View {
    let launch: ShepherdLaunch<ShepherdViewModel>
    let keys: KeybindingsStore
    private var vm: ShepherdViewModel? { launch.model }

    var body: some View {
        Group {
            Button(ShortcutAction.newAgent.title) { later { vm?.openNewThread() } }
                .keyboardShortcut(keys.shortcut(.newAgent))
            Button(ShortcutAction.newSpace.title) { later { vm?.addSpaceFromPanel() } }
                .keyboardShortcut(keys.shortcut(.newSpace))
            if vm?.projectsEnabled == true {
                Button(ShortcutAction.newProject.title) { later { vm?.showNewProject() } }
                    .keyboardShortcut(keys.shortcut(.newProject))
            } else if vm?.orchestratorsAvailable == true {
                Button("New Orchestrator") { later { vm?.newOrchestrator() } }
                    .keyboardShortcut(keys.shortcut(.newProject))
            }
            if vm?.designToolEnabled == true {
                Divider()
                Button(ShortcutAction.importDesign.title) { later { vm?.chooseDesignProject() } }
                    .keyboardShortcut(keys.shortcut(.importDesign))
            }
        }
        .disabled(vm == nil)
    }
}

/// File ▸ New Thread, New Space…, New Project… (with Projects on), Import Claude Design Project… (⇧⌘I,
/// with the Design tool on), and ⌘W as Close Terminal.
struct FileCommands: Commands {
    let launch: ShepherdLaunch<ShepherdViewModel>
    private var vm: ShepherdViewModel? { launch.model }
    private var menu: MenuState { vm?.menuState ?? .unavailable }
    let keys: KeybindingsStore
    /// The rebindings, so a changed chord rebuilds these items.
    let bindings: [ShortcutAction: KeyChord]

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            FileCreationMenuItems(launch: launch, keys: keys)
        }
        CommandGroup(replacing: .saveItem) {
            Group {
                // Save exists only in Settings ▸ Spaces and ▸ Subagents; elsewhere there is no item.
                if let title = menu.saveTitle {
                    Button(title) { Task { await vm?.saveSettingsFile() } }
                        .keyboardShortcut(keys.shortcut(.saveProjectFile))
                        .disabled(!menu.canSave)
                }
                // Disabled with nothing to close, so ⌘W is not a beep.
                Button("Close Terminal") { later { vm?.closeFocusedTerminal() } }
                    .keyboardShortcut(keys.shortcut(.closeTerminal))
                    .disabled(!menu.canCloseTerminal)
            }
            .disabled(vm == nil)
        }
    }
}

/// Edit ▸ Find…: the find bar over the thread on screen (`findInThread(from:)`).
struct EditCommands: Commands {
    let launch: ShepherdLaunch<ShepherdViewModel>
    private var vm: ShepherdViewModel? { launch.model }
    private var menu: MenuState { vm?.menuState ?? .unavailable }
    let keys: KeybindingsStore
    let bindings: [ShortcutAction: KeyChord]

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            // Read now, before the menu's action runs on the next turn: the keyboard's place decides who finds.
            Button("Find…") {
                let responder = NSApp.keyWindow?.firstResponder
                later { vm?.findInThread(from: responder) }
            }
            .keyboardShortcut(keys.shortcut(.findInThread))
            .disabled(vm == nil || !menu.hasVisibleThread)
        }
    }
}

/// Help ▸ Keyboard Shortcuts (⇧⌘/): the registry's commands, generated (`KeyboardShortcutsHelp`).
struct HelpCommands: Commands {
    let launch: ShepherdLaunch<ShepherdViewModel>
    private var vm: ShepherdViewModel? { launch.model }

    var body: some Commands {
        CommandGroup(after: .help) {
            Button("Keyboard Shortcuts") { later { vm?.showKeyboardShortcutsHelp = true } }
                .keyboardShortcut("/", modifiers: [.command, .shift])
                .disabled(vm == nil)
        }
    }
}

/// View ▸ Command Palette, sidebar, right pane, Appearance (and the Debug component gallery).
struct ViewCommands: Commands {
    let launch: ShepherdLaunch<ShepherdViewModel>
    private var vm: ShepherdViewModel? { launch.model }
    private var menu: MenuState { vm?.menuState ?? .unavailable }
    let keys: KeybindingsStore
    let bindings: [ShortcutAction: KeyChord]
    let themes: ThemeManager

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Group {
                Button(ShortcutAction.commandPalette.title) { later { vm?.toggleCommandPalette() } }
                    .keyboardShortcut(keys.shortcut(.commandPalette))
                Button(ShortcutAction.quickOpen.title) { later { vm?.toggleQuickOpen() } }
                    .keyboardShortcut(keys.shortcut(.quickOpen))
                Button(ShortcutAction.focusComposer.title) { later { vm?.focusComposer() } }
                    .keyboardShortcut(keys.shortcut(.focusComposer))
                    .disabled(!menu.hasVisibleThread)
                // Over a design (JumpInContext); the toolbar's field opens it too.
                Button("Jump to a Board…") { later { vm?.toggleDesignJump() } }
                    .keyboardShortcut(keys.shortcut(.designJump))
                    .disabled(!menu.canJumpToBoard)
                Button(menu.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") { later { vm?.toggleSidebar() } }
                    .keyboardShortcut(keys.shortcut(.toggleSidebar))
                Button(ShortcutAction.openUsage.title) { later { vm?.openDestination(.usage) } }
                    .keyboardShortcut(keys.shortcut(.openUsage))
                // Settings ▸ Appearance ▸ Sidebar ▸ Organize by, here too (Sidebar — Projects). A picker
                // puts the check in the state column, where VoiceOver reads it.
                Picker("Organize Sidebar By", selection: Binding(get: { menu.sidebarStyle }, set: { style in later { vm?.setSidebarStyle(style) } })) {
                    ForEach(SHSidebarStyle.allCases) { style in Text(style.title).tag(style) }
                }
                .pickerStyle(.inline)
                Button(SidebarSectionMove.Kind.reset.rawValue) { later { vm?.resetSidebarSectionOrder() } }
                    .disabled(!menu.canResetSectionOrder)
                Picker("Appearance", selection: Binding(get: { themes.mode }, set: { option in
                    later { vm?.selectAppearance(option, systemColorScheme: ThemeManager.effectiveSystemColorScheme) }
                })) {
                    ForEach(AppearanceMode.allCases) { option in Text(option.title).tag(option) }
                }
                .pickerStyle(.inline)
                Button(menu.rightPaneOpen ? "Hide Side Pane" : "Show Side Pane") { later { vm?.toggleRightPane() } }
                    .keyboardShortcut(keys.shortcut(.toggleRightPane))
                    .disabled(!menu.hasVisibleThread)
                // ⌃1–7 pick the side pane's tabs: fixed, like ⌃⇧1–9 (no ⌘, so never rebound).
                ForEach(SidePaneTab.allCases, id: \.self) { tab in
                    Button(tab.title) { later { vm?.selectSidePaneTab(tab) } }
                        .keyboardShortcut(KeyEquivalent(Character("\(tab.digit)")), modifiers: .control)
                        .disabled(!menu.hasVisibleThread)
                }
                #if DEBUG
                Divider()
                Button("Component Gallery") { later { vm?.showComponentGallery.toggle() } }
                #endif
            }
            .disabled(vm == nil)
        }
    }
}

/// The Terminal menu: New Terminal, show or hide the panel, maximize it, and the tab to go to.
struct PaneCommands: Commands {
    let launch: ShepherdLaunch<ShepherdViewModel>
    private var vm: ShepherdViewModel? { launch.model }
    let keys: KeybindingsStore
    let bindings: [ShortcutAction: KeyChord]

    var body: some Commands {
        CommandMenu("Terminal") {
            Group {
                Button(ShortcutAction.newTerminal.title) { later { vm?.newTerminalTab() } }
                    .keyboardShortcut(keys.shortcut(.newTerminal))
                Divider()
                Button(ShortcutAction.toggleTerminal.title) { later { vm?.toggleTerminalPanel() } }
                    .keyboardShortcut(keys.shortcut(.toggleTerminal))
                Button(ShortcutAction.maximizeTerminal.title) { later { vm?.toggleTerminalMaximized() } }
                    .keyboardShortcut(keys.shortcut(.maximizeTerminal))
                Divider()
                Button(ShortcutAction.nextTerminal.title) { later { vm?.selectAdjacentTerminal(1) } }
                    .keyboardShortcut(keys.shortcut(.nextTerminal))
                Button(ShortcutAction.previousTerminal.title) { later { vm?.selectAdjacentTerminal(-1) } }
                    .keyboardShortcut(keys.shortcut(.previousTerminal))
            }
            .disabled(vm == nil)
        }
    }
}

struct SpaceCommands: Commands {
    let launch: ShepherdLaunch<ShepherdViewModel>
    private var vm: ShepherdViewModel? { launch.model }
    private var menu: MenuState { vm?.menuState ?? .unavailable }
    let keys: KeybindingsStore
    /// The rebindings, so a changed chord rebuilds these items.
    let bindings: [ShortcutAction: KeyChord]

    var body: some Commands {
        CommandMenu("Space") {
            Group {
                if menu.spaces.isEmpty {
                    Button("No Spaces") {}.disabled(true)
                    Divider()
                } else {
                    ForEach(menu.spaces) { space in
                        Button(space.title) { later { vm?.selectSpace(SpaceID(rawValue: space.id)) } }
                    }
                    Divider()
                }
                Button("Choose Space…") { later { vm?.chooseNewThreadSpace() } }
                    .keyboardShortcut(keys.shortcut(.chooseSpace))
                    .disabled(!menu.showsNewThread)
                // The empty state offers the next step.
                Button("New Space…") { later { vm?.addSpaceFromPanel() } }
                    .keyboardShortcut(keys.shortcut(.newSpace))
            }
            .disabled(vm == nil)
        }
    }
}

struct AgentCommands: Commands {
    let launch: ShepherdLaunch<ShepherdViewModel>
    private var vm: ShepherdViewModel? { launch.model }
    private var menu: MenuState { vm?.menuState ?? .unavailable }
    let keys: KeybindingsStore
    let bindings: [ShortcutAction: KeyChord]

    var body: some Commands {
        CommandMenu("Agent") {
            Group {
                Button("Focus") { later { vm?.focusSelectedAgent() } }
                    .disabled(!menu.canActOnSelection)
                Button("Rename…") { later { vm?.renameSelectedAgent() } }
                    .keyboardShortcut(keys.shortcut(.renameAgent))
                    .disabled(!menu.canActOnSelection)
                Divider()
                Button("Stop") { later { vm?.stopVisibleAgent() } }
                    .keyboardShortcut(keys.shortcut(.stopAgent))
                    .disabled(!menu.hasVisibleThread)
                Button(menu.stopAllTitle) { later { vm?.requestStopAll() } }
                    .keyboardShortcut(keys.shortcut(.stopAllWorking))
                    .disabled(!menu.canStopAll)
                Button(ShortcutAction.modelPicker.title) { later { vm?.chooseModel() } }
                    .keyboardShortcut(keys.shortcut(.modelPicker))
                    .disabled(!menu.hasVisibleThread && !menu.showsNewThread)
                Button(ShortcutAction.inspectSubagent.title) { later { vm?.sendThreadCommand(.inspectSubagent) } }
                    .keyboardShortcut(keys.shortcut(.inspectSubagent))
                    .disabled(!menu.hasVisibleThread)
                Button(ShortcutAction.previousTurn.title) { later { vm?.sendThreadCommand(.previousTurn) } }
                    .keyboardShortcut(keys.shortcut(.previousTurn))
                    .disabled(!menu.hasVisibleThread)
                Button(ShortcutAction.nextTurn.title) { later { vm?.sendThreadCommand(.nextTurn) } }
                    .keyboardShortcut(keys.shortcut(.nextTurn))
                    .disabled(!menu.hasVisibleThread)
                Divider()
                Button(ShortcutAction.nextAgent.title) { later { vm?.selectAdjacentAgent(1) } }
                    .keyboardShortcut(keys.shortcut(.nextAgent))
                    .disabled(!menu.hasMachineAgents)
                Button(ShortcutAction.previousAgent.title) { later { vm?.selectAdjacentAgent(-1) } }
                    .keyboardShortcut(keys.shortcut(.previousAgent))
                    .disabled(!menu.hasMachineAgents)
                Divider()
                Button(ShortcutAction.nextNeedingYou.title) { later { vm?.openNextNeedingYou() } }
                    .keyboardShortcut(keys.shortcut(.nextNeedingYou))
                    .disabled(!menu.hasNextNeedingYou)
                // The queue walks both ways, so there is a previous exactly when there is a next.
                Button(ShortcutAction.previousNeedingYou.title) { later { vm?.openPreviousNeedingYou() } }
                    .keyboardShortcut(keys.shortcut(.previousNeedingYou))
                    .disabled(!menu.hasNextNeedingYou)
                Button(MenuState.reviewNextTitle(count: menu.reviewQueueCount)) {
                    later { vm?.openReviewNext() }
                }
                .keyboardShortcut(keys.shortcut(.reviewNext))
                .disabled(menu.reviewQueueCount == 0)
                Divider()
                // The sidebar row's commands, on the selected local thread (ThreadCommand).
                if let vm, let agentID = menu.selectedLocalAgent {
                    PinMenuItem(vm: vm, target: .local(agentID), pinned: menu.selectedPinned)
                    ForEach(menu.threadCommands.filter { !$0.isDestructive }) { command in
                        Button(command.title, systemImage: command.symbol) { later { vm.perform(command, on: agentID) } }
                    }
                    Divider()
                }
                Button("Delete Agent…", role: .destructive) { later { vm?.deleteSelectedAgent() } }
                    .keyboardShortcut(keys.shortcut(.deleteAgent))
                    .disabled(!menu.canActOnSelection)
                if !menu.agents.isEmpty {
                    Divider()
                    ForEach(Array(menu.agents.enumerated()), id: \.element.id) { index, agent in
                        Button(agent.title) {
                            later {
                                vm?.showCommandPalette = false
                                vm?.selectAgentDigit(index + 1)
                            }
                        }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                    }
                }
            }
            .disabled(vm == nil)
        }
    }
}
