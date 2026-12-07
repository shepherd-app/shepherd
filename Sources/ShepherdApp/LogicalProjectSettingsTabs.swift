import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import ShepherdSidebar

// The Spaces, Memory and Automations pages of Project settings, drawn as Settings pages. Spaces are the owner's, named by the
// owner's own IDs; this device never resolves them against its own list unless it is the owner.

// MARK: Spaces

struct LogicalProjectSpacesTab: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let project: Project

    @State private var hostOptions: [ProjectHostOption]?
    @State private var choosingFolder = false
    private var model: LogicalProjectsModel { vm.logicalProjects }
    private var ownerName: String { vm.ownerName(of: ref.home) }
    private var saving: Bool { model.busy.contains(ref) }
    /// Each link resolved against its own destination (the owner's Spaces for this Mac, the owner's inventory for a host), never by a
    /// bare SpaceID: see `ProjectSpaceLinks`.
    private var rows: [ProjectSpaceLinks.Row] {
        ProjectSpaceLinks.rows(links: project.linkedSpaces, ownerSpaces: vm.ownerSpaces(of: ref.home), options: hostOptions,
                               ownerName: ownerName, abbreviatesHome: ref.home == .local, settings: project.settings)
    }
    private var addable: [ProjectSpaceLinks.AddChoice] {
        ProjectSpaceLinks.addChoices(links: project.linkedSpaces, ownerSpaces: vm.ownerSpaces(of: ref.home), options: hostOptions,
                                     ownerName: ownerName)
    }

    var body: some View {
        SettingsPage(title: "Spaces") {
            LogicalProjectSettingsFailure(vm: vm)
            SettingsGroup(title: "Spaces", links: [addLink]) {
                if project.linkedSpaces.isEmpty {
                    SettingsActionRow(leading: {
                        Text("No spaces yet. Add one, or let the project add one when the work needs it.")
                            .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }, actions: { EmptyView() })
                } else {
                    ForEach(rows) { row in linkRow(row) }
                }
            }
            SettingsGroup(title: "Where work happens") {
                SettingsRow(title: "The project can add spaces",
                            subtitle: "It links a folder when work needs one and says so in the conversation. Off, it only suggests.") {
                    SettingsSwitch(label: "The project can add spaces", isOn: Binding(
                        get: { project.settings.canRequestSpaceLinks },
                        set: { value in Task { _ = await model.saveSettings(ref) { $0.canRequestSpaceLinks = value } } }))
                    .disabled(saving)
                }
                hostsRow
            }
        }
        .task(id: ref) { hostOptions = await model.hostOptions(ref.home) }
        .sheet(isPresented: $choosingFolder) {
            ProjectFolderPicker(vm: vm, route: vm.projectFolderRoute(ref.home), chosen: { space in _ = await model.link(ref, space: space) },
                                close: { choosingFolder = false })
                .dialogSheetFrame()
        }
    }

    /// Where threads may run, from the owner's own host list. Choosing one saves the policy against the revision shown. Its note
    /// names the other Macs that can run this Project's Spaces now, or says none can.
    private var hostsRow: some View {
        let hosts = ProjectHostChoices(settings: project.settings, options: hostOptions, ownerName: ownerName)
        let note = ProjectHostsPresentation.note(linked: rows.map { row in (row.link, spaceOf(row.link)) }, options: hostOptions,
                                                 settings: project.settings, ownerName: ownerName)
        return SettingsRow(title: "Hosts", subtitle: note) {
            SHPopupMenu(hosts.current, maxWidth: AppLayout.settingsFieldWidth) {
                ForEach(hosts.choices) { choice in
                    Button(choice.title) {
                        guard choice != hosts.selected else { return }
                        Task { _ = await model.saveSettings(ref) { $0.hostPolicy = choice.policy; $0.allowedHosts = choice.allowedHosts } }
                    }
                }
            }
            .disabled(saving)
            .shHelp("Hosts")
            .accessibilityLabel("Hosts")
        }
    }

    /// A link's Space as its own host lists it: the owner's for its own machine, that host's inventory otherwise.
    private func spaceOf(_ link: ProjectSpaceLink) -> Space? {
        let spaces = link.destination == .local ? vm.ownerSpaces(of: ref.home) : hostOptions?.first { $0.reference == link.destination }?.spaces
        return spaces?.first { $0.id == link.spaceID }
    }

    /// "Add a space…" at the group label's right: the owner's other spaces, then a folder of its own. With nothing to offer (no
    /// other space, the owner offline) it is drawn off.
    private var addLink: SettingsLink {
        let route = vm.projectFolderRoute(ref.home)
        var items = addable.map { choice in
            SettingsLink(choice.title) { Task { _ = await model.link(ref, space: choice.space.id, host: choice.host) } }
        }
        if route.isAvailable { items.append(SettingsLink(route.menuTitle) { choosingFolder = true }) }
        guard !items.isEmpty, !saving else { return SettingsLink("Add a space…", enabled: false, help: "Add a space…") {} }
        return SettingsLink("Add a space…", help: "Add a space…", menu: items)
    }

    /// "Added by you", or "Added by the project · Oct 9": the link's own provenance and day.
    static func provenance(_ link: ProjectSpaceLink) -> String {
        switch link.provenance {
        case .user: "Added by you"
        case .project: "Added by the project · " + Date(timeIntervalSince1970: link.linkedAt / 1000).formatted(.dateTime.month(.abbreviated).day())
        }
    }

    /// The space's name over `host · provenance · path`, then Remove. A Settings description is one line: the host that tells two
    /// links apart comes first, and the path, which is the long part, is the one cut short (whole in the row's tooltip).
    private func linkRow(_ row: ProjectSpaceLinks.Row) -> some View {
        SettingsRow(title: row.name, subtitle: ([row.hosts, Self.provenance(row.link)] + [row.path].compactMap { $0 }).joined(separator: " · ")) {
            // Remove names the link's own destination: another host's Space with the same ID is a different link and is left alone.
            Button("Remove") { Task { _ = await model.unlink(ref, space: row.link.spaceID, host: row.link.host) } }
                .buttonStyle(.sh(.ghost, size: .s))
                .disabled(saving)
                .accessibilityLabel(row.removeLabel)
        }
        .help(row.detail)
    }
}

// MARK: Memory

struct LogicalProjectMemoryTab: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let project: Project
    @State private var draft = ""
    @State private var loaded: UInt64?
    @State private var lastSaved = ""

    private var model: LogicalProjectsModel { vm.logicalProjects }
    private var saving: Bool { model.busy.contains(ref) }
    private var limit: Int { Project.maximumInstructionsLength }
    private var edited: Bool { draft != project.settings.instructions }

    var body: some View {
        SettingsPage(title: "Memory") {
            LogicalProjectSettingsFailure(vm: vm)
            VStack(alignment: .leading, spacing: SH.Space.m) {
                SHSectionHeader("Instructions", style: .settings)
                    .padding(.horizontal, SH.Space.xs)
                    .frame(minHeight: AppLayout.settingsGroupHeaderHeight)
                SettingsEditorCard(name: "instructions.md", edited: edited, openIn: $draft, fixedHeight: AppLayout.projectInstructionsEditorHeight) {
                    Button("Revert") { draft = project.settings.instructions }
                        .buttonStyle(.sh(.ghost, size: .s))
                        .disabled(!edited || saving)
                    Button("Save", action: save)
                        .buttonStyle(.sh(.bold, size: .s))
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!edited || saving || draft.count > limit)
                } content: {
                    InstructionsEditor(text: $draft, saved: project.settings.instructions, accessibilityLabel: "Project instructions")
                        .disabled(saving)
                }
                Text("Sent to the conversation and to every new thread, after each space’s AGENTS.md. \(draft.count.formatted()) of \(limit.formatted()) characters.")
                    .shText(size: SHTextStyle.caption.size, lineHeight: AppLayout.settingsFootnoteLineHeight)
                    .foregroundStyle(draft.count > limit ? Color.sh.failed : Color.sh.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, SH.Space.xs)
                    .accessibilityLabel("\(draft.count) of \(limit) characters")
            }
            .shControlScale(.settings)
            SettingsGroup(title: "Brief for new threads") {
                if project.brief.isEmpty {
                    SettingsActionRow(leading: {
                        Text("Nothing pinned. Notes and files pinned here reach every new thread with its task, and you can unpin any of them.")
                            .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }, actions: { EmptyView() })
                } else {
                    ForEach(project.brief) { item in
                        SettingsRow(title: item.label, subtitle: item.preview) {
                            Button("Unpin") { Task { _ = await model.unpin(ref, brief: item.id) } }
                                .buttonStyle(.sh(.ghost, size: .s))
                                .disabled(saving)
                                .accessibilityLabel("Unpin: \(item.label)")
                        }
                    }
                }
            }
            SettingsGroup(title: "What the project remembers") {
                if project.memory.isEmpty {
                    SettingsActionRow(leading: {
                        Text("Nothing yet. What you decide and what the project learns is kept here, and you can make it forget any of it.")
                            .font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }, actions: { EmptyView() })
                } else {
                    ForEach(project.memory) { entry in memoryRow(entry) }
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: project.revision) { load() }
    }

    private func memoryRow(_ entry: ProjectMemory) -> some View {
        SettingsActionRow {
            Text(entry.text)
                .font(.sh(.ui, weight: .regular))
                .foregroundStyle(Color.sh.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        } actions: {
            Button("Forget") { Task { _ = await model.forget(ref, memory: entry.id) } }
                .buttonStyle(.sh(.ghost, size: .s))
                .disabled(saving)
                .accessibilityLabel("Forget: \(entry.text)")
        }
        .accessibilityElement(children: .contain)
    }

    /// A newer revision replaces the text only while there are no unsaved edits, so typing is never overwritten.
    private func load() {
        guard loaded != project.revision else { return }
        let clean = draft == (loaded == nil ? draft : lastSaved)
        if loaded == nil || clean { draft = project.settings.instructions }
        loaded = project.revision
        lastSaved = project.settings.instructions
    }

    private func save() {
        let text = draft
        Task { _ = await model.saveSettings(ref) { $0.instructions = text } }
    }
}

// MARK: Automations

/// Project automations: each saved automation the owner associates with this Project, with a switch that is a revisioned
/// `setEnabled` through the owner. The caption is only what the record and its run log hold: the first line of its prompt, where
/// it works, the owner, and its newest real run (word and age). The records store no schedule or trigger, so none is drawn; no
/// run read means no run word, never a made-up success.
struct LogicalProjectAutomationsTab: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let project: Project

    private var model: LogicalProjectsModel { vm.logicalProjects }
    private var saving: Bool { model.busy.contains(ref) }
    private var rows: [ProjectAutomationSnapshot] {
        let host: AutomationHost
        switch ref.home {
        case .local: host = AutomationHost(id: PageHost.localID, name: vm.ownerName(of: .local), connected: true, manageable: true, state: vm.state)
        case .host(let id):
            guard let connection = vm.remoteHosts.allConnections.first(where: { $0.id == id }) else { return [] }
            host = AutomationHost(id: id, name: connection.config.name, connected: connection.phase == .connected,
                                  manageable: connection.supportsLogicalProjectAutomations, state: connection.state)
        }
        let runs = Dictionary(uniqueKeysWithValues: vm.automationRunsByKey.compactMap { key, value in
            key.host == host.id ? (key.automation, value) : nil
        })
        return ProjectAutomationSnapshot.rows(projectID: ref.id, host: host, runs: runs)
    }

    var body: some View {
        SettingsPage(title: "Automations") {
            LogicalProjectSettingsFailure(vm: vm)
            SettingsGroup(title: "Automations") {
                if rows.isEmpty {
                    SettingsRow(title: "No automations yet", subtitle: "Automations that belong to \(project.name) show here with a switch for each.") {
                        EmptyView()
                    }
                } else {
                    ForEach(rows) { row in
                        SettingsRow(title: row.automation.name,
                                    subtitle: Self.caption(row, space: vm.ownerSpaces(of: ref.home).first { $0.path == row.automation.cwd }?.name)) {
                            SettingsSwitch(label: "Run \(row.automation.name)", isOn: Binding(
                                get: { row.automation.enabled },
                                set: { value in Task { _ = await model.automation(ref, row.automation.id, .setEnabled(value)) } }))
                            .disabled(saving)
                        }
                    }
                }
            }
        }
        .task(id: vm.automationRunsSignature) { await vm.loadAutomationPageRuns() }
    }

    /// "<prompt's first line> · <space> · <owner> · <run word> · <age>": each part only if the record or its run log has it.
    static func caption(_ row: ProjectAutomationSnapshot, space: String? = nil) -> String {
        var parts: [String] = []
        let line = row.automation.prompt.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        if !line.isEmpty { parts.append(line) }
        if let space { parts.append(space) }
        parts.append(row.ownerName)
        if let run = row.latestRun {
            parts.append(AutomationsModel.word(run.result))
            parts.append(LogicalProjectPane.age(run.startedAt * 1000) + " ago")
        } else {
            parts.append("never run")
        }
        return parts.joined(separator: " · ")
    }
}
