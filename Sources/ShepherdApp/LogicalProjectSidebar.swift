import SwiftUI
import ShepherdRemote
import ShepherdCore
import ShepherdUI
import ShepherdSidebar

/// A Project's row in the sidebar. Activity (ProjectLead-Activity) draws the summary row; the Spaces mode
/// (ProjectLead-AddsSpace, -Paused, -Question) draws the count row, with a lantern dot while something waits. A click opens
/// the Project page.
struct LogicalProjectSidebarRow: View {
    var vm: ShepherdViewModel
    let project: SidebarLogicalProject
    /// The Spaces mode's row.
    var spaces = false

    var body: some View {
        Group {
            if spaces {
                SHLeadSpaceProjectRow(project.name, selected: project.selected, count: project.count, needsYou: project.needsYou,
                                      archived: project.archived)
                    .equatable()
            } else {
                SHLeadProjectRow(project.name, selected: project.selected, summary: project.summary, needsYou: project.needsYou,
                                 archived: project.archived)
                    .equatable()
            }
        }
        .help(project.hostName.map { "\(project.name) on \($0)" } ?? project.name)
        .sidebarTapRow { vm.openLogicalProject(project.ref) }
        // The tap row makes its own accessibility element, so the label is set after it, as every row's is.
        .accessibilityLabel([project.name, "project", project.archived ? "archived" : project.summary ?? (spaces ? "\(project.count) threads" : nil)]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(project.selected ? .isSelected : [])
        .contextMenu { menu }
    }

    /// Open, Project settings…, Pause or Resume, Archive, Delete… (ProjectArchiveB). An archived Project has Unarchive instead of Pause
    /// and Archive: it is already stopped. Archive and Unarchive are offered only when the owner serves them. Read when the menu opens.
    @ViewBuilder private var menu: some View {
        let ref = project.ref
        let record = vm.logicalProjects.project(ref)
        let paused = record.map { $0.paused && $0.pausedByPerson } ?? false
        let busy = vm.logicalProjects.busy.contains(ref)
        Button("Open") { vm.openLogicalProject(ref) }
        Button("Project settings…") { vm.openLogicalProjectSettings(ref) }
        Divider()
        if project.archived {
            if vm.projectCanArchive(ref.home) {
                Button("Unarchive") { Task { _ = await vm.logicalProjects.setArchived(ref, false) } }.disabled(busy)
            }
        } else {
            Button(paused ? "Resume" : "Pause") { Task { _ = await vm.logicalProjects.setPaused(ref, !paused) } }
                .disabled(busy || (paused && record?.interruptPending == true))
            if vm.projectCanArchive(ref.home) {
                Button("Archive") { Task { _ = await vm.logicalProjects.setArchived(ref, true) } }.disabled(busy)
            }
        }
        Divider()
        Button("Delete…", role: .destructive) { vm.requestDeleteLogicalProject(ref) }.disabled(busy)
    }
}

/// "Show archived (N)" / "Hide archived": the Projects list's last row while something is archived. Session-only: the choice is
/// never saved.
struct ArchivedProjectsToggleRow: View {
    var vm: ShepherdViewModel
    let count: Int
    let shown: Bool
    /// The Spaces mode's rows are indented past their glyph.
    var aligned = false

    var body: some View {
        let title = shown ? "Hide archived" : "Show archived (\(count))"
        SHLeadArchivedToggleRow(title, aligned: aligned)
            .equatable()
            .sidebarTapRow { vm.showsArchivedProjects.toggle() }
            .accessibilityLabel(title)
    }
}

/// A task thread under its Project in the Spaces mode (ProjectLead-Paused, -Question): a state dot, the title, and a word
/// ("answer") in mono 10.5 `lanternText` while it waits on you. 26pt in from the left (a Project's child), 8 from the right.
struct LogicalProjectTaskRow: View {
    var vm: ShepherdViewModel
    let ref: LogicalProjectRef
    let task: ProjectTaskRow

    var body: some View {
        SHLeadTaskRow(title: task.title, attention: task.group == .waiting, word: task.group == .waiting ? "answer" : nil)
            .equatable()
            .sidebarTapRow {
                if task.drawnDesignID != nil, vm.projectServesDesigns(ref.home) { vm.openProjectRow(ref, task); return }
                vm.openLogicalProject(ref)
                vm.logicalProjectPaneTask = task.id
            }
            .accessibilityLabel([task.title, task.group == .waiting ? "answer" : nil].compactMap { $0 }.joined(separator: ", "))
    }
}
