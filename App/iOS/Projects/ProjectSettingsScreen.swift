import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Project settings (the Mac's General, Spaces, Memory and Automations pages) as one Settings page, built from the same sections
/// and cards as the app's own Settings.
/// Every control edits the owner's record through `LogicalProjectsModel`, carrying the revision it
/// was shown; a refusal is said at the top and nothing is replayed.
struct ProjectSettingsScreen: View {
    let ref: LogicalProjectRef
    @Environment(MobileProjects.self) private var projects
    @Environment(MobileNavigator.self) private var navigator
    @State private var name = ""
    @State private var goal = ""
    @State private var instructions = ""
    @State private var loaded: UInt64?
    /// What the owner's record said when the fields were last filled from it.
    @State private var shown: (name: String, goal: String, instructions: String) = ("", "", "")
    /// nil until the owner's catalog answered.
    @State private var models: [String]?
    @State private var hostOptions: [ProjectHostOption]?
    @State private var confirmingDelete = false
    @State private var deleting = false

    private var model: LogicalProjectsModel { projects.model }

    var body: some View {
        let project = model.project(ref)
        let host = projects.host(ref)
        let editable = projects.canEdit(ref)
        SettingsPageScaffold("Project settings", subtitle: project?.name) {
            if let project {
                if let failure = model.failure { SettingsFootnote(failure.message, tone: .failed) }
                general(project, editable: editable)
                spaces(project, host: host, editable: editable)
                memory(project, editable: editable)
                automations(project, host: host, editable: editable)
                SettingsSection("Delete") {
                    SettingsCard {
                        // Only where the owner serves it (`logicalProjectArchive.v1`). Archive pauses the project and takes it out of
                        // the list; Unarchive resumes it.
                        if projects.canArchive(ref) {
                            SettingsControlRow(project.archived ? "Archived" : "Archive project",
                                               note: project.archived ? "Out of your project list, and nothing runs. Its conversation, memory and threads are kept."
                                                   : "Stops its threads at a safe point and moves it out of your project list. Its conversation, memory and threads are kept.") {
                                Button(project.archived ? "Unarchive" : "Archive") {
                                    Task { _ = await model.setArchived(ref, !project.archived) }
                                }
                                .buttonStyle(.settingsLink)
                                .disabled(!editable || deleting)
                            }
                        }
                        SettingsControlRow("Delete project", note: "Removes its conversation, memory and automations. Threads and branches stay.") {
                            Button("Delete…", role: .destructive) { confirmingDelete = true }
                                .buttonStyle(.settingsLink(.failed))
                                .disabled(!editable || deleting)
                        }
                    }
                }
            } else {
                SettingsFootnote("This project is gone. It was deleted on its host.")
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .onAppear { load(project) }
        .onChange(of: project?.revision) { load(project) }
        .task(id: host?.session) {
            // A summaries host's stub has no memory texts; fetch the full record once.
            await model.ensureFull(ref)
            if let client = host?.connectedClient, let listing = try? await client.listModels() { models = listing.models } else { models = nil }
            hostOptions = await model.hostOptions(ref.home)
        }
        .confirmationDialog("Delete project", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete project", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes \(project?.name ?? "the project")’s conversation, memory and automations from \(host?.name ?? "its host"). "
                 + "Threads stay in their spaces; branches and pull requests are untouched. "
                 + "The project’s files stay on that host: Shepherd does not delete them.")
        }
    }

    // MARK: General

    @ViewBuilder private func general(_ project: Project, editable: Bool) -> some View {
        let settings = project.settings
        let textChanged = name != project.name || goal != project.goal
        SettingsSection("Project") {
            SettingsCard {
                SettingsControlRow("Name") {
                    TextField("Name", text: $name)
                        .textFieldStyle(SHTextFieldStyle())
                        .frame(maxWidth: MobileLayout.projectSettingsFieldWidth)
                        .accessibilityLabel("Project name")
                }
                SettingsControlRow("Goal", note: "One line the project works toward. Optional.") {
                    TextField("Goal", text: $goal)
                        .textFieldStyle(SHTextFieldStyle())
                        .frame(maxWidth: MobileLayout.projectSettingsFieldWidth)
                        .accessibilityLabel("Goal")
                }
                SettingsControlRow("Conversation model", note: "Plans the work and talks with you.") {
                    modelPicker("Conversation model", current: settings.conversationModel, editable: editable) { settings, choice in settings.conversationModel = choice }
                }
                SettingsControlRow("Thread model", note: "Each thread uses it unless the task says otherwise.") {
                    modelPicker("Thread model", current: settings.threadModel, editable: editable) { settings, choice in settings.threadModel = choice }
                }
            }
            if textChanged {
                Button("Save name and goal") {
                    Task { _ = await model.edit(ref, name: name.trimmingCharacters(in: .whitespacesAndNewlines), goal: goal) }
                }
                .buttonStyle(.settingsPill(.dark))
                .disabled(!editable || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    /// A model preference from the owner's real catalog. Default clears it; the saved one stays listed
    /// even when the owner no longer offers it.
    private func modelPicker(_ label: String, current: String?, editable: Bool,
                             change: @escaping (inout LogicalProjectSettings, String?) -> Void) -> some View {
        let options = ([current].compactMap { $0 } + (models ?? [])).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        return SettingsPicker(label, selection: current, options: [String?.none] + options.map { Optional($0) }, title: { $0 ?? "Default" }) { choice in
            guard choice != current else { return }
            Task { _ = await model.saveSettings(ref) { change(&$0, choice) } }
        }
        .disabled(!editable || models == nil)
    }

    // MARK: Spaces

    @ViewBuilder private func spaces(_ project: Project, host: MobileHost?, editable: Bool) -> some View {
        let owned = host?.state.spaces ?? []
        // Links to the owner's own Spaces; one placed on another host is named by the owner's record only.
        let linked = project.linkedSpaces
        let addable = owned.filter { space in !linked.contains { $0.destination == .local && $0.spaceID == space.id } }
        let offers = project.spaceProposals.filter { $0.phase == .pending }
        SettingsSection("Spaces") {
            SettingsCard {
                if linked.isEmpty {
                    SettingsControlRow("No spaces yet", note: "Add one, or let the project add one when the work needs it.") { EmptyView() }
                }
                ForEach(linked, id: \.id) { link in
                    let space = link.destination == .local ? owned.first { $0.id == link.spaceID } : nil
                    // Where it can run: its own host, then the other Macs with a checkout of it (ProjectHostsPresentation).
                    let runsOn = [link.destination == .local ? host?.name : hostOptions?.first { $0.reference == link.destination }?.name].compactMap { $0 }
                        + ProjectHostsPresentation.runners(of: link, space: space ?? remoteSpace(link), options: hostOptions, settings: project.settings)
                    SettingsControlRow(space?.name ?? remoteSpace(link)?.name ?? "A space on another host",
                                       note: ([runsOn.joined(separator: ", ")].filter { !$0.isEmpty } + [Self.provenance(link)]).joined(separator: " · ")) {
                        Button("Remove", role: .destructive) {
                            Task { _ = await model.unlink(ref, space: link.spaceID, host: link.host) }
                        }
                        .buttonStyle(.settingsLink(.failed))
                        .disabled(!editable)
                        .accessibilityLabel("Remove \(space?.name ?? "space")")
                    }
                }
                if !addable.isEmpty {
                    SettingsControlRow("Add a space") {
                        Menu {
                            ForEach(addable) { space in
                                Button(space.name) { Task { _ = await model.link(ref, space: space.id) } }
                            }
                        } label: {
                            SettingsMenuLabel("Choose")
                        }
                        .accessibilityLabel("Add a space…")
                        .disabled(!editable)
                    }
                }
            }
            ForEach(offers) { ProjectSpaceOffer(ref: ref, proposal: $0) }
        }
        SettingsSection("Where work happens") {
            SettingsCard {
                SettingsSwitchRow("The project can add spaces", note: "It links a folder when work needs one and says so in the conversation. Off, it only suggests.",
                                  isOn: project.settings.canRequestSpaceLinks) { value in
                    Task { _ = await model.saveSettings(ref) { $0.canRequestSpaceLinks = value } }
                }
                .disabled(!editable)
                SettingsControlRow("Hosts", note: ProjectHostsPresentation.note(
                    linked: linked.map { link in (link, link.destination == .local ? owned.first { $0.id == link.spaceID } : remoteSpace(link)) },
                    options: hostOptions, settings: project.settings, ownerName: host?.name ?? "the host")) {
                    hostsPicker(project, owner: host?.name ?? "The host", editable: editable)
                }
            }
        }
    }

    /// Where threads may run, from the OWNER's own host list: "<owner> and <host>", "<owner> only", "Any connected host".
    private func hostsPicker(_ project: Project, owner: String, editable: Bool) -> some View {
        let settings = project.settings
        var choices: [(title: String, policy: ProjectHostPolicy, hosts: [ProjectHostReference])] = []
        for option in hostOptions ?? [] where option.reference != .local {
            choices.append(("\(owner) and \(option.name)", .selected, [.local, option.reference]))
        }
        choices.append(("\(owner) only", .selected, [.local]))
        choices.append(("Any connected host", .anyConnected, settings.allowedHosts))
        let current = choices.first { $0.policy == settings.hostPolicy && ($0.policy == .anyConnected || $0.hosts == settings.allowedHosts) }?.title
        let titles = (current == nil ? [String?.none] : []) + choices.map { Optional($0.title) }
        return SettingsPicker("Hosts", selection: current, options: titles, title: { $0 ?? "As set on the Mac" }) { title in
            guard title != current, let choice = choices.first(where: { $0.title == title }) else { return }
            Task { _ = await model.saveSettings(ref) { $0.hostPolicy = choice.policy; $0.allowedHosts = choice.hosts } }
        }
        .disabled(!editable || hostOptions == nil)
    }

    /// A link to another Mac's Space, as the owner's inventory lists it there.
    private func remoteSpace(_ link: ProjectSpaceLink) -> Space? {
        guard link.destination != .local else { return nil }
        return hostOptions?.first { $0.reference == link.destination }?.spaces?.first { $0.id == link.spaceID }
    }

    static func provenance(_ link: ProjectSpaceLink) -> String {
        switch link.provenance {
        case .user: "Added by you"
        case .project: "Added by the project · " + Date(milliseconds: link.linkedAt).formatted(.dateTime.month(.abbreviated).day())
        }
    }

    // MARK: Memory

    @ViewBuilder private func memory(_ project: Project, editable: Bool) -> some View {
        let limit = Project.maximumInstructionsLength
        let edited = instructions != project.settings.instructions
        SettingsSection("Instructions") {
            TextEditor(text: $instructions)
                .font(.sh(.body))
                .scrollContentBackground(.hidden)
                .frame(minHeight: MobileLayout.projectInstructionsMinHeight)
                .shField(focused: false)
                .accessibilityLabel("Project instructions")
            SettingsFootnote("Sent to the conversation and to every new thread, after each space’s AGENTS.md. \(instructions.count.formatted()) of \(limit.formatted()) characters.",
                             tone: instructions.count > limit ? .failed : .quiet)
            if edited {
                HStack(spacing: SH.Space.l) {
                    Button("Save") {
                        let text = instructions
                        Task { _ = await model.saveSettings(ref) { $0.instructions = text } }
                    }
                    .buttonStyle(.settingsPill(.dark))
                    .disabled(!editable || instructions.count > limit)
                    Button("Revert") { instructions = project.settings.instructions }
                        .buttonStyle(.settingsPill)
                }
            }
        }
        SettingsSection("Brief for new threads") {
            SettingsCard {
                if project.brief.isEmpty {
                    SettingsControlRow("Nothing pinned", note: "Notes and files pinned here reach every new thread with its task, and you can unpin any of them.") { EmptyView() }
                }
                ForEach(project.brief) { item in
                    SettingsControlRow(item.label, note: item.preview) {
                        Button("Unpin") { Task { _ = await model.unpin(ref, brief: item.id) } }
                            .buttonStyle(.settingsLink)
                            .disabled(!editable)
                            .accessibilityLabel("Unpin: \(item.label)")
                    }
                }
            }
        }
        SettingsSection("What the project remembers") {
            SettingsCard {
                if project.memory.isEmpty {
                    SettingsControlRow("Nothing yet", note: "What you decide and what the project learns is kept here, and you can make it forget any of it.") { EmptyView() }
                }
                ForEach(project.memory) { entry in
                    SettingsControlRow(entry.text) {
                        Button("Forget") { Task { _ = await model.forget(ref, memory: entry.id) } }
                            .buttonStyle(.settingsLink)
                            .disabled(!editable)
                            .accessibilityLabel("Forget: \(entry.text)")
                    }
                }
            }
        }
    }

    // MARK: Automations

    @ViewBuilder private func automations(_ project: Project, host: MobileHost?, editable: Bool) -> some View {
        let rows = (host?.state.automations ?? []).filter { $0.projectID == project.id }
        let manageable = host?.supports(RemoteProtocol.logicalProjectAutomationsCapability) == true
        SettingsSection("Automations") {
            SettingsCard {
                if rows.isEmpty {
                    SettingsControlRow("No automations yet", note: "Automations that belong to \(project.name) show here with a switch for each.") { EmptyView() }
                }
                ForEach(rows) { automation in
                    SettingsSwitchRow(automation.name, note: automation.prompt.split(whereSeparator: \.isNewline).first.map(String.init),
                                      isOn: automation.enabled) { value in
                        Task { _ = await model.automation(ref, automation.id, .setEnabled(value)) }
                    }
                    .disabled(!editable || !manageable)
                }
            }
            if !rows.isEmpty, !manageable { SettingsFootnote("Update Shepherd on \(host?.name ?? "the host") to switch these here.") }
        }
    }

    // MARK: Loading and deleting

    /// A newer revision replaces the fields only where there are no unsaved edits, so typing is never overwritten.
    private func load(_ project: Project?) {
        guard let project, loaded != project.revision else { return }
        let fresh = loaded == nil
        if fresh || name == shown.name { name = project.name }
        if fresh || goal == shown.goal { goal = project.goal }
        if fresh || instructions == shown.instructions { instructions = project.settings.instructions }
        shown = (project.name, project.goal, project.settings.instructions)
        loaded = project.revision
    }

    private func delete() {
        deleting = true
        Task {
            let ok = await model.delete(ref)
            deleting = false
            if ok { navigator.popToRoot() }
        }
    }
}
