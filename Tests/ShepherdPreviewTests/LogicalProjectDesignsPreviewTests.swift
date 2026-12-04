import Foundation
import SwiftUI
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdTestSupport
import ShepherdUI
@testable import ShepherdApp

/// Projects · Designs boards on the Mac from the real owner: the Files tab's sections, the Add designs sheet, a task card handed a
/// design and the worker's "From the project" card. Fictional names only.
@Suite("Project designs previews", .serialized, .mainActorExclusive, .enabled(if: Preview.enabled))
@MainActor
struct LogicalProjectDesignsPreviewTests {
    @Test func filesSheetCardAndHandoff() async throws {
        let world = try PreviewWorkspace()
        defer { world.stop() }
        world.settings.projectsEnabled = true
        world.settings.designToolEnabled = true
        let folder = world.dir.appendingPathComponent("acme-api")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = Space(name: "acme-api", path: folder.path)
        try await world.seed(ShepherdState(spaces: [space]))
        world.server.designSystems.register(.init(info: DesignSystemInfo(namespace: "acme-web", title: "Acme web", createdAt: 0),
                                                  files: ["tokens.css": Data(":root{}".utf8)]))
        let widget = Design(name: "Checkout widget", createdAt: 1_000), storefront = Design(name: "Partner storefront", createdAt: 2_000)
        _ = try await world.server.createDesign(widget)
        _ = try await world.server.createDesign(storefront)
        guard case .project(let created) = try await world.server.logicalProjects(
            .create(projectID: ProjectID(), name: "Acme Pay", goal: "Launch embeddable checkout for partner sites", linkedSpaceIDs: [space.id])) else {
            throw PreviewError("no project")
        }
        guard case .project(let project) = try await world.server.logicalProjects(
            .setDesigns(projectID: created.id, expectedRevision: created.revision, designIDs: [widget.id, storefront.id], designSystem: "acme-web")) else {
            throw PreviewError("no designs")
        }
        let vm = world.vm, ref = LogicalProjectRef(home: .local, id: project.id)
        try await eventuallyOnMain("the owner's project and designs") {
            vm.state.projects.first?.linkedDesigns.count == 2 && vm.state.designs.count == 2 && vm.projectCanLinkDesigns(.local)
        }

        try await Preview.renderMatrix("project-designs-files", size: CGSize(width: 520, height: 520), scales: [1]) {
            LogicalProjectFiles(vm: vm, ref: ref, project: project)
                .frame(width: 520, height: 520).background(Color.sh.bgWindow)
        }

        let loaded = try await vm.logicalProjects.designs(ref)
        var draft = AddProjectDesignsDraft(loaded: loaded)
        draft.toggle(storefront.id)
        try await Preview.renderMatrix("project-designs-add", size: CGSize(width: 560, height: 460), scales: [1]) {
            AddProjectDesignsSheet(vm: vm, ref: ref, project: project, draft: draft) { _ in }
                .frame(width: 560, height: 460).background(Color.sh.bgWindow)
        }

        // A task handed the widget: its card's chip, and the worker's assignment with the design under it.
        var record = project
        var task = ProjectTask(operationID: UUID(), spaceID: space.id, title: "Build the checkout widget", prompt: "Build it.", phase: .running)
        task.designIDs = [widget.id]
        record.tasks = [task]
        let row = try #require(ProjectPagePresentation(record).rows.first)
        try await Preview.renderMatrix("project-designs-handoff", size: CGSize(width: 720, height: 260), scales: [1]) {
            VStack(alignment: .leading, spacing: SH.Space.xl) {
                ProjectTaskCard(vm: vm, ref: ref, row: row)
                ProjectUserSegments(segments: [.assignment("Build the checkout widget from the linked design.")],
                                    designs: [.init(id: widget.id.rawValue, name: "Checkout widget")])
                    .environment(\.openProjectDesign) { _ in }
            }
            .padding(SH.Space.xl)
            .frame(width: 720, height: 260, alignment: .topLeading).background(Color.sh.bgWindow)
        }
    }
}
