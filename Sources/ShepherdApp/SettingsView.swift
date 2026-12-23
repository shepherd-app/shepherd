import SwiftUI
import ShepherdUI
import AppKit
import ShepherdCore
import ShepherdProtocol

/// Settings is a modal over the window (`SettingsOverlay`). A 220pt nav on `bgBase` (search on ⌘F,
/// the pages in three groups, no icons) beside one centered 620pt column; Spaces fills the detail
/// area. Esc goes up a level: a sub-page to its parent, a page out of Settings.
///
/// Everything here is wired: a row exists only if changing it changes the app.
struct SettingsView: View {
    var vm: ShepherdViewModel
    var kestrelPreview: [HostProviderStatus]? = nil
    private var themes: ThemeManager { .shared }
    @State private var searchText: String
    @State private var toast: SHToast?

    /// `search` starts the field with words in it, for previews of a search.
    init(vm: ShepherdViewModel, kestrelPreview: [HostProviderStatus]? = nil, search: String = "") {
        self.vm = vm
        self.kestrelPreview = kestrelPreview
        _searchText = State(initialValue: search)
    }
    @FocusState private var searchFocused: Bool
    /// The `settingsScrollTarget`s laid out on the page.
    @State private var laidOutTargets: Set<String> = []

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The search's hits; a server found by name is a hit on Tools.
    private var hits: [SettingsSearchHit] { SettingsSection.hits(for: query, rows: [.tools: vm.mcp.rows.map(\.name)], experiment: vm.experimentsSwitchRow) }

    /// Pages with a hit, or whose name matches; every page when not searching.
    private var matchingSections: [SettingsSection] {
        let offersMuse = (vm.settingsSection == .muse && vm.harnessSettingsHostID != nil)
            || vm.settings.harnessRows.contains { $0.id == "muse" }
        let pages = SettingsSection.allCases.filter { $0 != .muse || offersMuse }
        guard !query.isEmpty else { return pages }
        let hit = Set(hits.map(\.section))
        return pages.filter { hit.contains($0) || $0.title.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        HStack(spacing: 0) {
            nav
            SHHairline(.vertical, width: SHSettingsNavMetrics.borderWidth)
            detail
        }
        .background(Color.sh.bgWindow)
        .overlay {
            if vm.settingsSection == .projects, vm.projects.showingBrowser,
               let project = vm.projects.selected, let removal = vm.projectCookies.pending {
                ProjectBrowserSettings(model: vm.projectCookies, project: project, scope: vm.cookieScope(for: project)).confirmation(removal)
            }
            if vm.settingsSection == .projects, vm.projects.selected != nil, vm.projects.pending != nil,
               vm.projects.category == .pi, !vm.projects.showingSettingsJSON, !vm.projects.showingBrowser, !vm.projects.showingHooks {
                SpaceSettingsLeaveDialog(model: vm.projects)
            }
            if vm.settingsSection == .projects, let project = vm.projects.selected,
               vm.projects.category == .skills, !vm.projects.showingBrowser, !vm.projects.showingHooks {
                SpaceResourceDialogs(projects: vm.projects, project: project)
            }
        }
        .preferredColorScheme(themes.mode.colorScheme)
        .onChange(of: searchText) { Self.showFirstMatch(of: matchingSections, in: vm) }
        .background {
            // ⌘F focuses the search field.
            Button("Search settings") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
            // Esc: out of a sub-page, or out of Settings. Invisible; VoiceOver still finds the way back.
            Button("Back to Shepherd") { goBack() }
                .keyboardShortcut(.escape, modifiers: [])
                .buttonStyle(.plain)
                .foregroundStyle(.clear)
        }
    }

    private var nav: some View {
        let hits = self.hits
        let matching = Set(matchingSections.map(\.navSelection))
        let groups = SettingsSection.groups.map { group in
            (title: group.title, sections: group.sections.filter { matching.contains($0) })
        }.filter { !$0.sections.isEmpty }
        return VStack(alignment: .leading, spacing: 0) {
            SHSettingsSearchField("Search", text: $searchText, placement: .navigation)
                .focused($searchFocused)
                .padding(.horizontal, SHSettingsNavMetrics.sidePadding)
                .padding(.top, SHSettingsNavMetrics.topPadding)
                .padding(.bottom, SH.Space.m)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: SHSettingsNavMetrics.groupGap) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                        VStack(alignment: .leading, spacing: 0) {
                            if let title = group.title {
                                SHSectionHeader(title, style: .settingsNav)
                                    .padding(.horizontal, SH.Space.m)
                                    .padding(.bottom, SHSettingsNavMetrics.groupHeaderBottom)
                                    .frame(height: SHSettingsNavMetrics.groupHeaderHeight, alignment: .bottomLeading)
                            }
                            ForEach(group.sections) { section in
                                SHSettingsNavRow(section.title, selected: vm.settingsSection.navSelection == section,
                                                 attention: section == .pi && vm.piSignInNeedsAttention) {
                                    navigate(to: section)
                                }
                                if !query.isEmpty {
                                    ForEach(hits.filter { $0.section.navSelection == section }) { hit in
                                        SettingsSearchHitRow(hit: hit) {
                                            // A server found by name opens with its row open.
                                            vm.mcpOpenServer = hit.isServer && vm.mcp.entry(hit.item) != nil ? hit.item : nil
                                            navigate(to: hit.section)
                                            // A hit far down a long page (Pi's) lands at its group.
                                            if let target = hit.scrollTarget { vm.settingsScrollTarget = target }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if groups.isEmpty {
                        Text("No matching settings")
                            .font(.sh(.caption))
                            .foregroundStyle(Color.sh.textTertiary)
                            .padding(.horizontal, SH.Space.m)
                            .padding(.top, SH.Space.xs)
                    }
                }
                .padding(.horizontal, SHSettingsNavMetrics.sidePadding)
                .padding(.bottom, SH.Space.l)
            }
            .scrollIndicators(.hidden)
        }
        .disabled((vm.settingsSection == .projects && (vm.projectCookies.pending != nil || vm.projectCookies.clearing)) ||
                  (vm.settingsSection == .subagents && ((vm.subagentDefinitions.busy && vm.subagentDefinitions.editing) || vm.subagentDefinitions.confirmation != nil)))
        .accessibilityHidden((vm.settingsSection == .projects && vm.projectCookies.pending != nil) ||
                             (vm.settingsSection == .subagents && vm.subagentDefinitions.confirmation != nil))
        .frame(width: SHSettingsNavMetrics.width - SHSettingsNavMetrics.borderWidth)
        .background(Color.sh.bgGlass.ignoresSafeArea())
    }

    private func navigate(to section: SettingsSection) {
        if section == .muse, vm.settingsSection == .muse, vm.harnessSettingsHostID != nil { return }
        vm.harnessSettingsHostID = nil
        if vm.settingsSection == .subagents { vm.subagentDefinitions.leave { vm.settingsSection = section } }
        else { vm.settingsSection = section }
    }

    /// The drill-in the current page has open (an editor, a skill, a server, a space): its parent's
    /// title and how to close it. Esc and the "‹" button both go through it.
    private var drill: (parent: String, close: () -> Void)? {
        switch vm.settingsSection {
        case _ where vm.editingInstructions: (vm.settingsSection.title, {
            vm.instructions.editing = false
            if vm.settingsSection == .pi { vm.settingsScrollTarget = PiSettings.instructionsID }
        })
        case .subagents where vm.subagentDefinitions.editing: ("Profiles", { vm.subagentDefinitions.back() })
        case .skills where vm.skillsOpenSkill != nil: ("Skills", { vm.skillsOpenSkill = nil })
        case .experiments where vm.experimentsPage != nil: ("Experiments", { vm.experimentsPage = nil })
        case .tools where vm.mcpOpenServer != nil: ("Tools", { vm.mcpOpenServer = nil })
        default: nil
        }
    }

    /// Esc: the guards the Back row had, then up to the parent page, or out of Settings.
    private func goBack() {
        if vm.projectCookies.pending != nil { vm.projectCookies.pending = nil; return }
        guard !vm.projectCookies.clearing else { return }
        if vm.settingsSection == .projects, vm.projects.selected != nil {
            if !vm.projects.saving && !vm.projects.resources.saving { Task { await vm.projects.stepBack() } }
            return
        }
        if let drill { drill.close(); return }
        let leave = {
            if let parent = vm.settingsSection.parent { vm.settingsSection = parent } else { vm.showSettings = false }
        }
        if vm.settingsSection == .subagents { vm.subagentDefinitions.leave(leave) } else { leave() }
    }

    /// Searching shows the first page with a match when the current one has none. It lands at
    /// once: the page cross-fades when it is picked, never per keystroke.
    static func showFirstMatch(of sections: [SettingsSection], in vm: ShepherdViewModel) {
        guard let first = sections.first, !sections.contains(vm.settingsSection) else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        if vm.settingsSection == .subagents && vm.subagentDefinitions.dirty { return }
        withTransaction(instant) { vm.settingsSection = first }
    }

    /// The page: every Settings page is this host's own; Fleet shares the content that crosses hosts.
    /// The "‹ Parent" link's words, on a sub-page or a drill-in; nil on a page in the nav.
    private var backTitle: String? { drill?.parent ?? vm.settingsSection.parent?.title }

    @ViewBuilder private var page: some View {
        if let back = backTitle {
            VStack(alignment: .leading, spacing: 0) {
                Button { goBack() } label: {
                    HStack(spacing: SH.Space.xs) {
                        Image(systemName: "chevron.left").font(.system(size: SHSettingsControlMetrics.popupChevronSize + 2, weight: .semibold))
                        Text(back).font(.shSans(SHSettingsControlMetrics.segmentTextSize))
                    }
                    .foregroundStyle(Color.sh.textSecondary)
                    .frame(height: AppLayout.settingsGroupHeaderHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .shFocusRing(radius: SH.Radius.xs, color: .sh.running)
                .accessibilityLabel("Back to \(back)")
                // The board lifts the link into the column's top margin: it sits `settingsUpLinkLift` above the
                // column's top, and the page starts `settingsUpLinkDrop` below it. `detail` takes the lift off its
                // top margin so the link is laid out there, not offset: an offset link draws outside the column's
                // content shape, and a click on it hits nothing.
                .padding(.bottom, AppLayout.settingsUpLinkLift + AppLayout.settingsUpLinkDrop - AppLayout.settingsGroupHeaderHeight)
                localPage
            }
        } else {
            localPage
        }
    }

    @ViewBuilder private var localPage: some View {
        switch vm.settingsSection {
        case .general: GeneralSettings(vm: vm)
        case .appearance: AppearanceSettings(vm: vm)
        case .keyboard: KeyboardSettings(vm: vm)
        case .kestrel: HarnessAccountSettings(vm: vm, preview: kestrelPreview).id(vm.harnessSettingsHostID)
        case .claude: HarnessAccountSettings(vm: vm, engine: .claude).id(vm.harnessSettingsHostID)
        case .muse: HarnessAccountSettings(vm: vm, engine: .muse).id(vm.harnessSettingsHostID)
        case .pi where vm.harnessSettingsHostID != nil:
            HarnessAccountSettings(vm: vm, engine: .pi).id(vm.harnessSettingsHostID)
        case .models: SettingsPage(title: "Models") { AgentModelGroups(pi: vm.pi, settings: vm.settings) }
        case .pi where vm.editingInstructions: InstructionsSettings(model: vm.instructions)
        case .pi: PiSettings(pi: vm.pi, yourPi: vm.yourPi, auth: vm.piAuth, instructions: vm.instructions, settings: vm.settings,
                             slashSummary: vm.slashCommands.presentation.summary,
                             openExtensions: { vm.settingsScrollTarget = ExtensionsSettingsGroup.scrollID },
                             openExtension: { vm.settingsScrollTarget = ExtensionsSettingsGroup.rowScrollID($0) },
                             manageSlashCommands: { vm.settingsSection = .piSlashCommands })
        case .agents: AgentSettings(settings: vm.settings, profiles: vm.subagentDefinitions.definitions.map(\.name)) { vm.settingsSection = .subagents }
        case .subagents: SubagentsSettings(model: vm.subagentDefinitions, settings: vm.settings)
        case .instructions: InstructionsSettings(model: vm.instructions)
        case .skills: SkillsSettings(vm: vm, model: vm.skills, toast: $toast)
        case .tools: ToolsSettings(vm: vm, store: vm.mcp, settings: vm.settings, toast: $toast)
        case .piSlashCommands: SlashCommandsSettings(model: vm.slashCommands, settings: vm.settings)
        case .hooks: HooksSettings(model: vm.hooks, harnesses: vm.settings.harnessRows)
        case .projects: ProjectsSettings(vm: vm, model: vm.projects)
        case .worktrees: WorktreeSettings(client: vm.localHost?.settingsClient)
        case .apps: AppsSettings(vm: vm, model: vm.apps)
        case .fleet:
            FleetSettings(model: vm.fleet, serviceKeepsRunning: vm.backgroundServiceStatus?.keepsAgentsRunning,
                          serve: FleetServe(isOn: Binding(get: { vm.remoteListenerEnabled }, set: { vm.setRemoteListenerEnabled($0) }),
                                            status: vm.remoteListenerStatus, problem: vm.remoteListenerProblem,
                                            problemDetail: vm.remoteListenerProblemDetail),
                          notInFleet: vm.remoteHosts.notInFleet.map {
                              FleetNotInFleetMac(id: $0.id, name: $0.name, host: $0.host, port: $0.port)
                          },
                          dismissNotInFleet: { vm.remoteHosts.dismissNotInFleet(id: $0) },
                          code: FleetCodeSettings(
                              uncommitted: vm.settings.fleetUncommitted, setUncommitted: { vm.settings.fleetUncommitted = $0 },
                              spaces: vm.state.spaces.filter { !$0.hidden && $0.repoKey != nil }.map {
                                  FleetExcludeSpace(id: $0.id, name: $0.name, excludes: vm.settings.fleetExcludes(of: $0.id))
                              },
                              setExcludes: { vm.settings.setFleetExcludes($1, of: $0) }),
                          dispatch: FleetDispatchControls(
                              autoDispatch: Binding(get: { vm.settings.autoDispatch(pairedMacs: vm.fleetPage.snapshot.peers.count) },
                                                    set: { vm.settings.fleetAutoDispatch = $0 }),
                              threadsCanSend: Binding(get: { vm.settings.fleetThreadsCanSend }, set: { vm.settings.fleetThreadsCanSend = $0 }),
                              threadCap: Binding(get: { vm.settings.fleetThreadCap }, set: { vm.settings.fleetThreadCap = $0 }),
                              batteryCountsHalf: Binding(get: { vm.settings.fleetBatteryCountsHalf }, set: { vm.settings.fleetBatteryCountsHalf = $0 })))
                .task { await vm.refreshRemoteListener() }
        case .advanced: AdvancedSettings(vm: vm)
        case .experiments:
            ExperimentsSettings(model: vm.suggestions, instructions: vm.instructions, settings: vm.settings,
                                showsProjects: vm.legacyProjectsServed, orchestrators: vm.orchestratorsExperimentRow, page: Binding(get: { vm.experimentsPage }, set: { vm.experimentsPage = $0 })) { vm.settingsSection = .instructions }
        }
    }

    private var detail: some View {
        Group {
            // Spaces draws its own column, header and bar (the space pages), so it is never inside the shared scroll view.
            if vm.settingsSection == .projects {
                page
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    Group { page }
                        .shTransition(.content)
                        .frame(maxWidth: AppLayout.settingsColumnWidth, alignment: .leading)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("SettingsPageContent")
                        .padding(.top, AppLayout.settingsTop - (backTitle == nil ? 0 : AppLayout.settingsUpLinkLift))
                        .padding(.bottom, AppLayout.settingsBottom)
                        .padding(.horizontal, SH.Space.xxxl)
                        // The one column, centered; a page picked in the nav cross-fades in place and
                        // search switches pages at once.
                        .frame(maxWidth: .infinity)
                        .shAnimation(.content, value: vm.settingsSection)
                }
                .scrollContentBackground(.hidden)
                // The confirmation belongs to the viewport, not a row that can scroll away.
                .shToast(item: $toast, headerHeight: AppLayout.settingsTop + AppLayout.settingsGroupHeaderHeight)
                .overlay(alignment: .bottom) {
                    // The page fades into the modal's foot (the board's 32pt `gs-scroll` shade).
                    LinearGradient(colors: [Color.sh.bgWindow.opacity(0), Color.sh.bgWindow], startPoint: .top, endPoint: .bottom)
                        .frame(height: AppLayout.settingsFadeHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .shTransition(.content)
                .onPreferenceChange(SettingsScrollTargets.self) { laidOut in
                    MainActor.assumeIsolated { if laidOutTargets != laidOut { laidOutTargets = laidOut } }
                }
                // A link into another page's group (Sign-in's Add a provider): once the target is laid out, which
                // can be a while after its page appears (a slow Mac, a list read after the page opens).
                .task(id: SettingsScrollRequest(target: vm.settingsScrollTarget,
                                                laidOut: vm.settingsScrollTarget.map(laidOutTargets.contains) ?? false)) {
                    guard let target = vm.settingsScrollTarget, laidOutTargets.contains(target) else { return }
                    withSHAnimation(.scroll) { proxy.scrollTo(target, anchor: .top) }
                    vm.settingsScrollTarget = nil
                }
                }
            }
        }
        .onChange(of: vm.settingsSection) { toast = nil }
        .shAnimation(.content, value: vm.settingsSection == .projects && vm.projects.selected != nil)
        .background(Color.sh.bgWindow)
    }

    /// ✕ and a click on the scrim: out of Settings, through an unsaved profile's guard.
    static func close(_ vm: ShepherdViewModel) {
        guard vm.projectCookies.pending == nil, !vm.projectCookies.clearing else { return }
        let leave = { vm.showSettings = false }
        if vm.settingsSection == .subagents { vm.subagentDefinitions.leave(leave) } else { leave() }
    }
}

/// A link into another page's group: where it scrolls, and whether that is laid out yet.
private struct SettingsScrollRequest: Equatable {
    let target: String?
    let laidOut: Bool
}

/// The `settingsScrollTarget`s laid out on the page (`settingsScrollTarget(_:)`).
struct SettingsScrollTargets: PreferenceKey {
    static let defaultValue: Set<String> = []
    static func reduce(value: inout Set<String>, nextValue: () -> Set<String>) { value.formUnion(nextValue()) }
}

extension View {
    /// A place a link into Settings scrolls to (`ShepherdViewModel.settingsScrollTarget`): its `id`, and word once
    /// it is laid out, so the scroll never runs before it has a place on the page.
    func settingsScrollTarget(_ id: String) -> some View { modifier(SettingsScrollTargetModifier(id: id)) }
}

private struct SettingsScrollTargetModifier: ViewModifier {
    let id: String
    @State private var laidOut = false

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: Bool.self) { $0.size.height > 0 } action: { laidOut = $0 }
            // Added to what it holds: Extensions' rows are targets inside the Extensions target.
            .transformPreference(SettingsScrollTargets.self) { if laidOut { $0.insert(id) } }
            .id(id)
    }
}

/// Settings as a modal (SettingsModal).
struct SettingsOverlay: View {
    var vm: ShepherdViewModel

    var body: some View {
        SettingsModal(isPresented: vm.showSettings, closeLabel: "Close settings", close: { SettingsView.close(vm) }) {
            SettingsView(vm: vm)
        }
    }
}

/// The Settings modal's frame, for Settings and for a Project's settings: 980 × 680 at most, centered over the window on its
/// scrim, radius 12 with a `lineStrong` line and the popover's shadow, ✕ in its top-right corner. A click on the scrim or ✕
/// runs `close`.
struct SettingsModal<Content: View>: View {
    let isPresented: Bool
    let closeLabel: String
    let close: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if isPresented {
                    Color.sh.modalScrim
                        .contentShape(Rectangle())
                        .onTapGesture(perform: close)
                        .accessibilityHidden(true)
                        .shTransition(.content)
                    let shape = RoundedRectangle(cornerRadius: SH.Radius.l)
                    content()
                        .clipShape(shape)
                        .shBorder(Color.sh.lineSubtle, radius: SH.Radius.l)
                        .shFloatBackground(shape.fill(Color.sh.bgWindow))
                        .overlay(alignment: .topTrailing) {
                            Button(action: close) {
                                Image(systemName: "xmark")
                                    .font(.sh(.caption))
                                    .foregroundStyle(Color.sh.textSecondary)
                                    .frame(width: SH.Height.controlS, height: SH.Height.controlS)
                                    .background(Color.sh.bgHover, in: Circle())
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .shHelp("Close (Esc)")
                            .accessibilityLabel(closeLabel)
                            .padding(SH.Space.l)
                        }
                        .frame(width: min(AppLayout.settingsModalWidth, geo.size.width - 2 * AppLayout.settingsModalMargin),
                               height: min(AppLayout.settingsModalHeight, geo.size.height - 2 * AppLayout.settingsModalMargin))
                        // VoiceOver stays inside Settings while it is up.
                        .accessibilityAddTraits(.isModal)
                        .shTransition(.overlay, anchor: .center)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .allowsHitTesting(isPresented)
        // However it opened or closed: ⌘,, the app menu, ✕, Esc, the palette.
        .shAnimation(.overlay, value: isPresented)
    }
}

/// A row found by the search, listed under its page: jumps to the page.
private struct SettingsSearchHitRow: View {
    let hit: SettingsSearchHit
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(hit.item)
                .font(.sh(.caption))
                .foregroundStyle(Color.sh.textTertiary)
                .lineLimit(1)
                .padding(.leading, SHSettingsNavMetrics.rowPadding + SH.Space.m)
                .frame(maxWidth: .infinity, minHeight: SH.Height.controlS, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.shRow(radius: SH.Radius.m))
        .accessibilityLabel("\(hit.item), in \(hit.section.title)")
    }
}

/// A row the search found: its page and its title, which together name it.
struct SettingsSearchHit: Identifiable, Hashable {
    let section: SettingsSection
    let item: String
    /// A row found by its own name (an MCP server), not a titled row: a server named like a toggle keeps its own hit.
    var isServer = false
    var id: String { "\(section.rawValue)/\(isServer ? "server/" : "")\(item)" }

    /// Where on its page the hit's row is, for a page long enough to need it (Pi); nil lands at the top.
    var scrollTarget: String? {
        guard section == .pi, !isServer else { return nil }
        switch item {
        case "Extensions": return ExtensionsSettingsGroup.scrollID
        case "Commands in the / menu": return PiSettings.slashCommandsID
        case "APPEND_SYSTEM.md": return PiSettings.instructionsID
        case "Compact at", "Trim old tool output", "Load rarely used tools on demand", "Codemode", "Load MCP tools on demand":
            return PiSettings.contextID
        case "Native subagents", "Show subagent runs", "Run at most", "Model", "Thinking", "Context": return PiSettings.subagentsID
        case "Shepherd's pi", "Models": return PiSettings.shepherdPiID
        default: return nil
        }
    }
}

enum SettingsSection: String, CaseIterable, Identifiable {
    // The nav's order, then the pages under another.
    case general, appearance, keyboard
    case pi, kestrel, muse, claude, models, agents, instructions, skills, tools, hooks
    case projects, worktrees, apps, fleet
    case advanced, experiments
    case subagents, piSlashCommands

    var id: String { rawValue }

    /// The nav's groups: a label for each run of pages, or none.
    static let groups: [(title: String?, sections: [SettingsSection])] = [
        (nil, [.general, .appearance, .keyboard]),
        ("Harnesses", [.pi, .kestrel, .muse, .claude]),
        ("Agents", [.models, .agents, .instructions, .skills, .tools, .hooks]),
        ("Work", [.projects, .worktrees, .apps, .fleet]),
        (nil, [.advanced, .experiments]),
    ]

    /// The page a sub-page opens from; nil for a page in the nav.
    var parent: SettingsSection? {
        switch self {
        case .subagents: .agents
        case .piSlashCommands: .pi
        default: nil
        }
    }

    /// The nav row this page highlights.
    var navSelection: SettingsSection { parent ?? self }

    var title: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .keyboard: return "Keyboard"
        case .pi: return "Pi"
        case .kestrel: return "Kestrel"
        case .muse: return "Muse Code"
        case .claude: return "Claude Code"
        case .models: return "Models"
        case .agents: return "Agents"
        case .instructions: return "Instructions"
        case .skills: return "Skills"
        case .tools: return "Tools"
        case .hooks: return "Hooks"
        case .projects: return "Spaces"
        case .worktrees: return "Git"
        case .apps: return "Apps"
        case .fleet: return "Fleet"
        case .advanced: return "Advanced"
        case .experiments: return "Experiments"
        case .subagents: return "Profiles"
        case .piSlashCommands: return "Slash commands"
        }
    }

    /// Row titles on the page, as the search lists them under the section.
    var items: [String] {
        switch self {
        case .general: ["Keep agents running", "Turn finished", "Open files in", "By file type", "Channel", "Check automatically", "Version"]
        case .appearance: ["Mode", "Sidebar rows", "Density", "Text size", "Sidebar width", "Organize by", "Keep idle threads", "Edited files",
                           "Font", "Size", "Shell"]
        case .kestrel: ["Kestrel", "Subscriptions", "OpenAI", "Google Cloud", "API keys", "Add an API key"]
        case .claude: ["Claude Code", "Subscriptions", "API keys", "Add an API key"]
        case .muse: ["Muse Code", "Subscription", "Sign in with Meta", "Sign out", "API keys", "Add API key"]
        case .pi: ["Pi", "Subscriptions", "Anthropic", "OpenAI Codex", "GitHub Copilot", "xAI", "Kimi", "Radius", "Subscription usage",
                       "API keys", "Add an API key", "Add a provider", "Custom providers", "Extensions", "Commands in the / menu", "APPEND_SYSTEM.md",
                       "Compact at", "Trim old tool output", "Load rarely used tools on demand", "Codemode", "Load MCP tools on demand",
                       "Native subagents", "Show subagent runs", "Run at most", "Model", "Thinking", "Context",
                       "Shepherd's pi", "Models"]
        case .models: ["Model", "Thinking", "Speed", "Short text", "Suggested prompts", "Describe images for"]
        case .agents: ["Send queued messages", "Threads can start threads", "Where they work", "Profiles"]
        case .worktrees: ["Worktree storage", "Branch from", "Fetch first", "Draft commit messages", "Close the thread when its PR merges", "Worktree"]
        case .subagents: ["New profile", "Restore defaults", "Folder"]
        case .projects: ["Add space", "Instructions", "Skills", "Prompt templates", "MCP servers", "Subagent profiles",
                         "Harness settings", "Extensions"]
        case .tools: ["Add server", "Import…", "Also use a repo’s .mcp.json",
                      "Terminals and agent tools", "Diff review", "Browser", "Design references"]
        case .piSlashCommands: ["Off", "Extensions", "Prompt templates", "Skills"]
        case .apps: ["Add app", "On this Mac", "Run", "Quick action"]
        case .hooks: ["Add hook", "Yours", ".claude/settings.json", ".codex/hooks.json"]
        case .instructions: ["AGENTS.md", "History"]
        case .skills: ["Installed", "Browse skills.sh", "Add from repo", "Show in the / menu", "Update automatically"]
        case .fleet: ["Auto", "Threads can send work to other Macs", "At most per thread", "On battery", "Uncommitted changes",
                      "Ignored files", "Macs", "Add a Mac", "Join a fleet", "Phones and tablets", "Add a device", "Revoke", "Listener"]
        case .keyboard: ["Shortcuts", "Reset all shortcuts"]
        case .advanced: ["Share diagnostics", "Workspace state", "Extension socket", "Confirmations you skipped", "All settings"]
        case .experiments: ["Suggested instructions", "Waiting", "Learn from", "Can suggest for", "Instruction files",
                            "Design tool", "Goals", "Projects", "Computer use", "Allowed apps", "Screen capture"]
        }
    }

    /// Words people search for that aren't row titles ("dark" → Appearance).
    private var keywords: [String: [String]] {
        switch self {
        case .claude: ["Claude Code": ["engine", "agent", "harness", "Anthropic", "install", "update"],
                       "Subscriptions": ["login", "sign in", "sign out"]]
        case .muse: ["Muse Code": ["engine", "agent", "harness", "Meta", "install"], "Subscription": ["usage", "limits", "login"]]
        case .kestrel: ["Kestrel": ["engine", "agent", "harness", "swift"], "OpenAI": ["ChatGPT", "login", "sign in", "sign out"],
                        "Google Cloud": ["Gemini", "login", "sign in"], "API keys": ["Anthropic", "Kimi", "DeepSeek"]]
        case .general: ["Turn finished": ["banner", "notification", "alert", "notify", "finished"],
                        "Keep agents running": ["quit", "login items", "background"],
                        "Open files in": ["editor", "xcode", "zed", "vs code", "textedit", "links"],
                        "Channel": ["beta", "nightly", "sparkle", "update channel"],
                        "Check automatically": ["updates", "sparkle"], "Version": ["check for updates"]]
        case .appearance: ["Mode": ["dark", "light", "color", "shepherd design", "theme"], "Text size": ["font", "zoom", "scale"], "Sidebar rows": ["row height", "comfortable"], "Density": ["compact", "spacing"],
                           "Organize by": ["spaces", "activity", "folders", "sidebar style", "tree"],
                           "Keep idle threads": ["archive", "idle"], "Edited files": ["review", "changes", "diff", "undo"],
                           "Font": ["ghostty", "monospace", "terminal", "font family"], "Size": ["terminal", "font size"],
                           "Shell": ["zsh", "bash", "fish", "terminal"]]
        case .models: ["Model": ["claude", "gpt", "provider", "default model"], "Short text": ["titles and commit messages", "name", "title", "rename", "haiku", "naming", "session naming", "generate", "text generation"],
                       "Suggested prompts": ["suggestion", "next prompt", "follow up", "autocomplete"],
                       "Describe images for": ["vision", "images", "screenshots", "pictures", "describe", "multimodal", "image reading"], "Thinking": ["reasoning", "effort", "default thinking level"],
                       "Speed": ["fast", "fast mode", "priority", "service tier", "codex", "openai", "standard", "speed for new threads"]]
        case .pi: ["Pi": ["engine", "agent", "harness"], "Add a provider": ["sign-in extension", "provider extension", "custom sign-in"],
                       "Subscriptions": ["login", "log in", "sign in", "oauth", "subscription", "auth.json", "claude", "chatgpt", "copilot",
                                         "sign out", "expired"],
                       "API keys": ["api key", "key", "environment", "variable", "auth.json", "sign out"],
                       "Add an API key": ["groq", "mistral", "openrouter", "deepseek"],
                       "Custom providers": ["models.json", "ollama", "gateway"],
                       "Subscription usage": ["limits", "anthropic", "codex"],
                       "Extensions": ["sign-in extension", "provider extension", "oauth", "git", "add extension", "full access", "switch on", "didn't load"],
                       "Commands in the / menu": ["slash", "/ menu", "command", "composer"],
                       "APPEND_SYSTEM.md": ["instructions", "system prompt", "override", "history", "restore", "undo"],
                       "Compact at": ["compaction", "compacting", "context window", "percent", "full", "tokens", "auto-compact"],
                       "Trim old tool output": ["tool results", "clear", "clipping", "context", "tokens", "compaction",
                                                "screenshots", "cache"],
                       "Load rarely used tools on demand": ["tool search", "tool_search", "deferred", "defer", "tokens", "codemode"],
                       "Codemode": ["javascript", "script", "batch", "tools", "space"],
                       "Load MCP tools on demand": ["mcp servers", "tool search", "codemode"],
                       "Native subagents": ["children", "workflows"], "Run at most": ["parallel", "limit", "concurrency"],
                       "Shepherd's pi": ["version", "engine", "home", "folder", "pi"]]
        case .agents: ["Send queued messages": ["queue", "follow-up", "one per turn", "all at once"],
                       "Threads can start threads": ["sub-threads", "subthreads", "agent_spawn", "spawn", "nested", "depth"],
                       "Where they work": ["sub-threads", "worktree", "checkout", "branch", "agent_spawn"],
                       "Profiles": ["subagent", "children", "helpers", "agents", "scout", "reviewer", "planner", "worker"]]
        case .worktrees: ["Worktree storage": ["disk", "cleanup", "cache", "build output"],
                          "Branch from": ["git", "origin", "base branch"], "Fetch first": ["fetch", "remote"],
                          "Draft commit messages": ["pr description", "commit"],
                          "Close the thread when its PR merges": ["merged", "auto-close", "delete branch", "github", "pull request"],
                          "Worktree": ["deleting", "keep", "remove", "ask", "delete"]]
        case .subagents: ["New profile": ["children", "helpers", "profiles", "agents", "Markdown"], "Folder": ["where they live", "directory"], "Restore defaults": ["scout", "reviewer", "planner", "worker"]]
        case .projects: ["Add space": ["folders", "directory", "space settings"], "Instructions": ["AGENTS.md", "APPEND_SYSTEM.md"],
                         "Prompt templates": ["slash", "commands", ".shepherd/prompts"], "Harness settings": [".shepherd", "settings.json", "codemode", "context and tools"]]
        case .tools: ["Add server": ["remote", "local", "url", "command", "stdio", "http", "sse", "mcp", "servers", "connectors"],
                      "Import…": ["claude desktop", "cursor", "vs code", "paste json", "mcpServers"],
                      "Also use a repo’s .mcp.json": ["project", "repository", ".mcp.json"],
                      "Terminals and agent tools": ["panes", "notifications", "loops", "automations"],
                      "Diff review": ["review_diff"], "Browser": ["screenshots"],
                      "Design references": ["design_get"]]
        case .piSlashCommands: ["Off": ["slash", "/ menu", "command", "composer", "hide", "hidden", "turn off", "turned off", "switch", "disabled"],
                                "Extensions": ["registerCommand", "pi extensions"],
                                "Prompt templates": ["prompts", "templates", "argument-hint"],
                                "Skills": ["skill:", "SKILL.md"]]
        case .apps: ["Add app": ["dev server", "storybook", "simulator", "command", "apps.json", "package.json", "script"],
                     "Run": ["stop", "running", "start", "localhost", "port"]]
        case .hooks: ["Add hook": ["PreToolUse", "PostToolUse", "Stop", "SessionStart", "UserPromptSubmit", "matcher", "command", "hooks.json"],
                      ".claude/settings.json": ["claude code", "read hooks"], ".codex/hooks.json": ["config.toml", "read hooks"]]
        case .instructions: ["AGENTS.md": ["system prompt", "how you work", "context"],
                             "History": ["restore", "undo"]]
        case .skills: ["Installed": ["SKILL.md", ".agents", "agent skills", "imported", "copied", ".shepherd"],
                       "Browse skills.sh": ["directory", "search", "install"],
                       "Add from repo": ["github", "git", "folder"], "Show in the / menu": ["slash", "command", "composer"],
                       "Update automatically": ["update", "upgrade"]]
        case .fleet: ["Macs": ["pair", "code", "bonjour", "peers", "machines", "lan"], "Add a Mac": ["pair", "code", "6 digit"],
                      "Join a fleet": ["code", "address", "pair"],
                      "Phones and tablets": ["iphone", "ipad", "phone", "tablet", "client", "token", "remote", "devices"],
                      "Add a device": ["qr", "code", "pair", "scan"], "Listener": ["port", "serve", "remote"],
                      "Ignored files": [".env", "node_modules", "build caches", "exclude"]]
        case .keyboard: ["Shortcuts": ["hotkey", "keybinding", "chord", "steer", "queue"]]
        case .advanced: ["Workspace state": ["state.json"], "Confirmations you skipped": ["don't ask again", "confirm", "dialog", "skipped"],
                         "All settings": ["reset", "defaults"],
                         "Share diagnostics": ["telemetry", "privacy", "errors", "crash", "performance", "memory"]]
        case .experiments: ["Projects": ["coordinate", "project work", "new project"],
                            "Orchestrators": ["team", "engineers", "manage", "lead", "delegate", "orchestrator"],
                            "Suggested instructions": ["lessons", "learned"], "Learn from": ["threads", "loops", "automations"],
                            "Design tool": ["designs", "boards", "mockups"],
                            "Computer use": ["apps", "click", "type", "control", "desktop", "permissions"],
                            "Allowed apps": ["accessibility", "screen recording", "permissions"],
                            "Screen capture": ["screenshot", "record", "annotate", "draw", "mark up", "capture"]]
        }
    }

    /// Items matching `query` by title or keyword; every item when the section's name matches.
    /// `rows` are the page's own rows found by name (MCP servers' servers).
    /// `experiment` is the row this Mac's host has where Experiments lists Projects.
    func matches(for query: String, rows: [String] = [], experiment: ExperimentsSwitchRow = .projects) -> [String] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let items = self == .experiments ? self.items.compactMap { $0 == "Projects" ? experiment.title : $0 } : self.items
        if title.localizedCaseInsensitiveContains(query) { return items }
        return items.filter { item in
            item.localizedCaseInsensitiveContains(query)
                || (keywords[item] ?? []).contains { $0.localizedCaseInsensitiveContains(query) }
        } + rows.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    /// Every hit for `query`, page by page in nav order; a hit is named by its page and title.
    /// `rows` are pages' own rows found by name (Tools' MCP servers).
    static func hits(for query: String, rows: [SettingsSection: [String]] = [:],
                     experiment: ExperimentsSwitchRow = .projects) -> [SettingsSearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return allCases.flatMap { section in
            section.matches(for: query, experiment: experiment).map { SettingsSearchHit(section: section, item: $0) }
                + (needle.isEmpty ? [] : (rows[section] ?? []).filter { $0.localizedCaseInsensitiveContains(needle) }
                    .map { SettingsSearchHit(section: section, item: $0, isServer: true) })
        }
    }

}
