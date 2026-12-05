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

/// Projects · Designs, step 2 (PDDesignStarted, PDDesignOpen, PDDesignDone, PDPhoneFiles) on the Mac, from the real runtime: the
/// stub engine's coordinator calls `project_create_design` on the owner for real (`owner_call` in stub-pi.py), the design's own chat
/// is the task's worker, and its finished turn wakes the coordinator, whose scripted reply links the design. Fictional names only.
extension LogicalProjectPreviewTests {
    @Test func projectDesignStartedOpenAndDone() async throws {
        try StubPi.installAsEngine()
        let world = try PreviewWorkspace()
        defer { world.stop() }
        world.settings.projectsEnabled = true
        world.settings.designToolEnabled = true
        let folder = world.dir.appendingPathComponent("acme-api")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = Space(name: "acme-api", path: folder.path)
        try await world.seed(ShepherdState(spaces: [space]))
        world.server.designSystems.register(.init(info: DesignSystemInfo(namespace: "acme-web", title: "Acme web", createdAt: 0),
                                                  files: ["tokens.css": Data(":root{--accent:#d97706}".utf8),
                                                          "tokens.json": try JSONEncoder().encode(JSONValue.object([
                                                              "format": .string(DesignSystemTokens.format), "name": .string("acme-web"),
                                                              "colors": .array([]), "type": .array([]), "spacing": .array([]),
                                                              "radii": .array([]), "components": .array([])]))]))
        let widget = Design(name: "Checkout widget", createdAt: 1_000)
        _ = try await world.server.createDesign(widget)
        try await DesignFixtures.draw(Array(DesignFixtures.checkout.prefix(1)), in: widget.id, on: world.server)
        guard case .project(let created) = try await world.server.logicalProjects(
            .create(projectID: ProjectID(), name: "Acme Pay", goal: "Launch embeddable checkout for partner sites", linkedSpaceIDs: [space.id])) else {
            throw PreviewError("no project")
        }
        guard case .project(let project) = try await world.server.logicalProjects(
            .setDesigns(projectID: created.id, expectedRevision: created.revision, designIDs: [widget.id], designSystem: "acme-web")) else {
            throw PreviewError("no designs")
        }
        let vm = world.vm, ref = LogicalProjectRef(home: .local, id: project.id)
        try await eventuallyOnMain("the owner's project") { vm.state.projects.first?.linkedDesigns.count == 1 && vm.projectServesDesigns(.local) }

        // The coordinator's turn: it says what it will do and starts the design; the design's chat holds until released.
        let ask = "Draw the partner pricing page so we can build it."
        let operation = UUID(), designID = ProjectDesignNaming.designID(operation)
        let brief = "A pricing page for partner sites: three plans (Starter, Growth, Scale) with Growth highlighted, a monthly/yearly switch and a short FAQ."
        let coordinatorFolder = world.dir.appendingPathComponent("logical-projects/\(ref.id.rawValue)")
        try FileManager.default.createDirectory(at: coordinatorFolder, withIntermediateDirectories: true)
        let items: [[String: Any]] = [
            ["text": "I’ll start a design for it in Acme web, the project’s design system."],
            ["owner": ["project_create_design": ["operationID": operation.uuidString.lowercased(), "title": "Pricing for partners", "prompt": brief]]],
            ["text": "It’s drawing now. Comment on its canvas to steer it; I’ll summarize when it’s done."],
        ]
        func writeBook(_ book: [String: Any], to url: URL) throws {
            try JSONSerialization.data(withJSONObject: book).write(to: url.appendingPathComponent("project-script.json"))
        }
        try writeBook(["prompts": [ask: items], "socket": world.scratch.socketPath], to: coordinatorFolder)
        // The design's chat runs in its own folder under the designs folder, so its book is that folder's.
        let designsFolder = try #require(world.server.designs.folder(for: widget.id)).deletingLastPathComponent()
        // It draws its boards for real (`board_write` through the host), then waits to be released before it sums up.
        let boards = [("A.dc.html", "A · Cards", "#4f46e5", 0), ("B.dc.html", "B · Table", "#0f766e", 1360), ("C.dc.html", "C · Toggle first", "#b45309", 2720)]
            .map { path, title, accent, x -> [String: Any] in
                let board = DesignFixtures.Board(path: path, title: title, width: 1280, height: 800, accent: accent)
                return ["board": ["path": path, "title": title, "width": 1280, "height": 800, "x": x, "y": 0, "html": DesignFixtures.source(board)]]
            }
        try writeBook(["otherwise": boards + [["wait": "release-design", "timeout": 120],
                                     ["text": "Drew three directions for the partner pricing page in Acme web: A · Cards, B · Table and C · Toggle first."]],
                       "socket": world.scratch.socketPath], to: designsFolder)

        #expect(await vm.logicalProjects.sendMessage(ref, text: ask), "\(vm.logicalProjects.failure?.message ?? "no refusal")")
        try await eventuallyOnMain("the design's chat drew its boards", timeout: .seconds(60)) {
            vm.state.projects.first?.tasks.contains { $0.drawnDesignID == designID && $0.phase == .running } == true
                && vm.state.designs.first { $0.id == designID }?.boardCount == 3
        }
        let task = try #require(vm.state.projects.first?.tasks.first { $0.drawnDesignID == designID })
        await vm.loadDesignThumbnails()
        await vm.loadDesignSystems()
        // The card's picture is drawn before the page opens, so its first frame has it.
        vm.projectDesignThumbnailVisible(designID, of: .local, true)
        try await eventuallyOnMain("the design's picture") { vm.projectDesignThumbnail(designID, of: .local) != nil }

        let coordinator = try #require(vm.state.projects.first?.coordinatorAgentID)
        let server = world.server
        Task { await vm.threadStores.store(for: coordinator).run(request: { try await server.nativeThread(agentID: coordinator, request: $0) }) }
        Task { await vm.threadStores.store(for: task.workerAgentID).run(request: { try await server.nativeThread(agentID: task.workerAgentID, request: $0) }) }
        func cards(_ count: Int) -> @MainActor () -> Bool {
            {
                let rows = vm.threadStores.existing(for: coordinator)?.rows.flatMap(\.turn.messages) ?? []
                return rows.filter { $0.projectAction?.taskID == task.id }.count >= 1
                    && rows.flatMap(\.blocks).filter { $0.text.contains(task.id.rawValue) }.count >= count - 1
                    && vm.projectDesignThumbnail(designID, of: .local) != nil
            }
        }
        vm.openLogicalProject(ref)
        vm.logicalProjectPaneOpen = true
        // PDDesignStarted: the card in the conversation and the design under Threads, drawing.
        try await Preview.renderMatrix("pd-design-started", size: CGSize(width: 1600, height: 900), scales: [1], ready: cards(1)) {
            window(vm, style: .projects)
        }

        // PDDesignDone: the chat finishes, the coordinator hears it and links the design in its summary.
        let link = "[Pricing for partners](\(ProjectTaskLinks.url(project: ref.id, task: task.id)))"
        try writeBook(["prompts": [ask: items],
                       "events": [[["text": "The partner pricing design is ready: three directions and a phone version.\n\n\(link)\n\nWant me to build direction A in acme-api?"]]],
                       "socket": world.scratch.socketPath], to: coordinatorFolder)
        let designFolder = try #require(world.server.designs.folder(for: designID))
        FileManager.default.createFile(atPath: designFolder.appendingPathComponent("release-design").path, contents: nil)
        try await eventuallyOnMain("the coordinator summarized the design", timeout: .seconds(60)) {
            vm.state.projects.first?.tasks.first { $0.id == task.id }?.phase == .settled
                && vm.state.projects.first?.messages.contains { $0.source?.taskID == task.id && $0.phase == .delivered } == true
        }
        vm.openLogicalProject(ref)
        try await Preview.renderMatrix("pd-design-done", size: CGSize(width: 1600, height: 900), scales: [1, 1.3], ready: cards(2)) {
            window(vm, style: .projects)
        }

        // PDDesignOpen: the design's screen, its breadcrumb starting with the Project and its chat part of it.
        vm.selectSidebarRow(.design(designID))
        let screen = vm.designScreen(designID)
        screen.select("A.dc.html")
        vm.sidebarHidden = true
        try await Preview.renderMatrix("pd-design-open", size: CGSize(width: 1600, height: 1000), scales: [1], ready: { screen.isDrawn }) {
            RootView(vm: vm)
        }
        vm.sidebarHidden = false


        // PDPhoneFiles on the Mac: Files lists it as made here, beside the linked one. (The fixture's script isn't one of its files.)
        try? FileManager.default.removeItem(at: coordinatorFolder.appendingPathComponent("project-script.json"))
        let current = try #require(vm.state.projects.first)
        try await Preview.renderMatrix("pd-files-made-here", size: CGSize(width: 520, height: 520), scales: [1]) {
            LogicalProjectFiles(vm: vm, ref: ref, project: current)
                .frame(width: 520, height: 520).background(Color.sh.bgWindow)
        }
    }
}
