import SwiftUI
import ShepherdRemote
import ShepherdCore
import ShepherdProtocol
import ShepherdUI

// Project settings: the Settings modal (`SettingsModal`) over the Project's page, drawn as Settings draws its own pages. The nav
// names the Project and lists General, Spaces, Memory and Automations; each page is a `SettingsPage` of `SettingsGroup`s. Every
// control edits the owner's persisted record through `LogicalProjectsModel`, carrying the revision it was shown.

/// The modal, while `ShepherdViewModel.logicalProjectSettingsOpen` and its Project exists.
struct LogicalProjectSettingsOverlay: View {
    var vm: ShepherdViewModel

    private var shown: (LogicalProjectRef, Project)? {
        guard vm.projectsEnabled, vm.logicalProjectSettingsOpen, let ref = vm.selectedLogicalProject, let project = vm.logicalProjects.project(ref) else { return nil }
        return (ref, project)
    }

    var body: some View {
        SettingsModal(isPresented: shown != nil, closeLabel: "Close project settings", close: { vm.logicalProjectSettingsOpen = false }) {
            if let (ref, project) = shown {
                LogicalProjectSettingsView(vm: vm, ref: ref, project: project)
            }
        }
    }
}

/// Settings' two columns for one Project: the nav, then one centered page column.
struct LogicalProjectSettingsView: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let project: Project
    /// nil until the owner has answered (an empty answer is a catalog with nothing in it).
    @State private var models: [String]?
    @State private var confirmingDelete = false

    private var tab: LogicalProjectSettingsTab { vm.logicalProjectSettingsTab }
    private var model: LogicalProjectsModel { vm.logicalProjects }

    var body: some View {
        let _ = SHRenderProbe.tick("page.projectSettings")
        HStack(spacing: 0) {
            nav
            SHHairline(.vertical, width: SHSettingsNavMetrics.borderWidth)
            detail
        }
        .background(Color.sh.bgWindow)
        .background {
            // Esc: out of the modal. Invisible and hidden from VoiceOver, which reaches ✕ under the same name.
            Button("Close project settings") { vm.logicalProjectSettingsOpen = false }
                .keyboardShortcut(.escape, modifiers: [])
                .buttonStyle(.plain)
                .foregroundStyle(.clear)
                .accessibilityHidden(true)
        }
        .task(id: ref) { models = await vm.ownerModelIDs(of: ref.home) }
        .sheet(isPresented: $confirmingDelete) {
            DeleteLogicalProjectDialog(vm: vm, ref: ref, project: project) { confirmingDelete = false }
                .dialogSheetFrame()
        }
    }

    /// The Project's name as the nav's one group label, over its four pages.
    private var nav: some View {
        VStack(alignment: .leading, spacing: 0) {
            SHSectionHeader(project.name, style: .settingsNav)
                .lineLimit(1)
                .padding(.horizontal, SH.Space.m)
                .padding(.bottom, SHSettingsNavMetrics.groupHeaderBottom)
                .frame(height: SHSettingsNavMetrics.groupHeaderHeight, alignment: .bottomLeading)
                .padding(.top, SHSettingsNavMetrics.topPadding)
            ForEach(LogicalProjectSettingsTab.allCases) { item in
                SHSettingsNavRow(item.rawValue, selected: item == tab) { vm.logicalProjectSettingsTab = item }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SHSettingsNavMetrics.sidePadding)
        .frame(width: SHSettingsNavMetrics.width - SHSettingsNavMetrics.borderWidth)
        .frame(maxHeight: .infinity)
        .background(Color.sh.bgGlass.ignoresSafeArea())
    }

    private var detail: some View {
        ScrollView(.vertical) {
            Group {
                switch tab {
                case .general: LogicalProjectGeneralTab(vm: vm, ref: ref, project: project, models: models, confirmingDelete: $confirmingDelete)
                case .spaces: LogicalProjectSpacesTab(vm: vm, ref: ref, project: project)
                case .memory: LogicalProjectMemoryTab(vm: vm, ref: ref, project: project)
                case .automations: LogicalProjectAutomationsTab(vm: vm, ref: ref, project: project)
                }
            }
            .shTransition(.content)
            .frame(maxWidth: AppLayout.settingsColumnWidth, alignment: .leading)
            .padding(.top, AppLayout.settingsTop)
            .padding(.bottom, AppLayout.settingsBottom)
            .padding(.horizontal, SH.Space.xxxl)
            .frame(maxWidth: .infinity)
            .shAnimation(.content, value: tab)
        }
        .scrollContentBackground(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(Color.sh.bgWindow)
    }
}

/// The owner's refusal of the last edit, under a page's title.
struct LogicalProjectSettingsFailure: View {
    var vm: ShepherdViewModel

    var body: some View {
        if let failure = vm.logicalProjects.failure {
            Text(failure.message).font(.sh(.caption)).foregroundStyle(Color.sh.failed)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .padding(.horizontal, SH.Space.xs)
                .accessibilityLabel(failure.stale ? "This project changed. \(failure.message)" : failure.message)
        }
    }
}

// MARK: General

private struct LogicalProjectGeneralTab: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let project: Project
    let models: [String]?
    @Binding var confirmingDelete: Bool
    @State private var goal = ""
    @State private var loaded: UInt64?
    @FocusState private var goalFocused: Bool

    private var model: LogicalProjectsModel { vm.logicalProjects }
    private var settings: LogicalProjectSettings { project.settings }
    private var saving: Bool { model.busy.contains(ref) }

    var body: some View {
        SettingsPage(title: "General") {
            LogicalProjectSettingsFailure(vm: vm)
            SettingsGroup(title: "Project") {
                SettingsRow(title: "Goal", subtitle: "One line the project works toward. Optional.") {
                    SettingsTextField(label: "Goal", prompt: "Keep the release on track", text: $goal)
                        .focused($goalFocused)
                        .onSubmit(commitText)
                        .disabled(saving)
                }
                SettingsRow(title: "Conversation model", subtitle: "Plans the work and talks with you.") {
                    ProjectModelField(label: "Conversation model", current: settings.conversationModel, choices: models ?? [],
                                      disabled: saving || models == nil) { choice in
                        Task { _ = await model.saveSettings(ref) { $0.conversationModel = choice } }
                    }
                }
                SettingsRow(title: "Thread model", subtitle: "Each thread uses it unless the task says otherwise.") {
                    ProjectModelField(label: "Thread model", current: settings.threadModel, choices: models ?? [],
                                      disabled: saving || models == nil) { choice in
                        Task { _ = await model.saveSettings(ref) { $0.threadModel = choice } }
                    }
                }
                SettingsRow(title: "Threads at once", subtitle: "More wait for a slot. Counts across every host.") {
                    SHPopupMenu("\(settings.maxConcurrentWorkers)") {
                        ForEach(1...6, id: \.self) { count in
                            Button("\(count)") {
                                guard count != settings.maxConcurrentWorkers else { return }
                                Task { _ = await model.saveSettings(ref) { $0.maxConcurrentWorkers = count } }
                            }
                        }
                    }
                    .disabled(saving)
                    .shHelp("Threads at once")
                    .accessibilityLabel("Threads at once")
                }
            }
            SettingsGroup(title: "Pause and delete") {
                // The person's Pause (ProjectLead-PausedV2's way in). A stop the runtime made on its own is not this: it reads unpaused here.
                let paused = project.paused && project.pausedByPerson
                // Archived holds the pause: its row offers Unarchive, which resumes, rather than a Resume the owner would refuse.
                if project.archived {
                    SettingsRow(title: "Archived", subtitle: "Out of your project list and paused. Unarchive brings it back and resumes it.") {
                        Button("Unarchive") { Task { _ = await model.setArchived(ref, false) } }
                            .buttonStyle(.sh(.secondary, size: .s))
                            .disabled(saving)
                    }
                } else {
                    SettingsRow(title: paused ? "Paused" : "Pause project",
                                subtitle: paused ? "Nothing new starts and automations skip their runs."
                                    : "Stops threads at a safe point and skips automation runs until you resume.") {
                        Button(paused ? "Resume" : "Pause") { Task { _ = await model.setPaused(ref, !paused) } }
                            .buttonStyle(.sh(.secondary, size: .s))
                            .disabled(saving || (paused && project.interruptPending))
                    }
                }
                SettingsRow(title: "Delete project",
                            subtitle: "Removes its conversation, memory and automations. Threads and branches stay.") {
                    Button("Delete…") {
                        // After the dialog's "Don't ask again" it deletes at once; a failure is the action error.
                        guard vm.settings.skipped(.deleteProject) != nil else { confirmingDelete = true; return }
                        Task { if let failure = await DeleteLogicalProjectDialog.delete(ref, vm: vm) { vm.remoteActionError = failure } }
                    }
                    .buttonStyle(.sh(.danger, size: .s))
                    .disabled(saving)
                }
            }
        }
        .onAppear(perform: load)
        // A newer revision from the host replaces what is shown unless the person is typing.
        .onChange(of: project.revision) { load() }
        // Leaving the field saves it, as Return does.
        .onChange(of: goalFocused) { _, focused in if !focused { commitText() } }
    }

    private func load() {
        guard loaded != project.revision, !goalFocused else { return }
        loaded = project.revision
        goal = project.goal
    }

    /// Goal saves as one revisioned edit, keeping the name the host has.
    private func commitText() {
        guard goal != project.goal else { return }
        Task { _ = await model.edit(ref, name: project.name, goal: goal) }
    }
}

/// A model preference from the owner's real catalog. "Default" clears it; the current value stays listed even when the owner no
/// longer offers it, so it can be seen and changed.
struct ProjectModelField: View {
    let label: String
    let current: String?
    let choices: [String]
    let disabled: Bool
    let choose: (String?) -> Void

    private static let useDefault = "Default"

    var body: some View {
        SHPopupMenu(current ?? Self.useDefault, mono: current != nil, maxWidth: AppLayout.settingsFieldWidth) {
            Button(Self.useDefault) { choose(nil) }
            Divider()
            ForEach(options, id: \.self) { id in
                Button(id) { choose(id) }
            }
        }
        .disabled(disabled)
        .shHelp(label)
        .accessibilityLabel(label)
    }

    private var options: [String] {
        ([current].compactMap { $0 } + choices).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
    }
}

/// Delete project: the confirmation says what is removed and what stays, truthfully. The host keeps the
/// project's directory and every file in it.
struct DeleteLogicalProjectDialog: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let project: Project
    let dismiss: () -> Void
    @State private var working = false
    @State private var failure: String?

    var body: some View {
        DialogSheet(
            title: "Delete project",
            subtitle: "Removes \(project.name)’s conversation, memory and automations from \(vm.ownerName(of: ref.home)). "
                + "Threads stay in their spaces; branches and pull requests are untouched. "
                + "The project’s files stay on that host: Shepherd does not delete them.",
            status: failure,
            actions: [
                DialogAction("Cancel", kind: .cancel) { if !working { dismiss() } },
                DialogAction(working ? "Deleting…" : "Delete project", kind: .destructive) {
                    working = true
                    failure = nil
                    Task {
                        failure = await Self.delete(ref, vm: vm)
                        working = false
                        if failure == nil { dismiss() }
                    }
                },
            ],
            dontAskAgain: .deleteProject,
            settings: vm.settings
        ) { EmptyView() }
    }

    /// Deletes the project, closes its settings and leaves its page; the failure, if any.
    static func delete(_ ref: LogicalProjectRef, vm: ShepherdViewModel) async -> String? {
        guard await vm.logicalProjects.delete(ref) else { return vm.logicalProjects.failure?.message ?? "The project was not deleted." }
        if vm.selectedLogicalProject == ref {
            vm.logicalProjectSettingsOpen = false
            vm.selectedLogicalProject = nil
            vm.destination = nil
        }
        return nil
    }
}
