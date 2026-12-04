import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// A Project's Files tab with the Design tool on (Projects · Designs "1 · Files" and "1 · Add designs"): the sections drawn from the
/// owner, Add design… ticking a design through the sheet's own checkbox, the owner saving it, and a design
/// row opening that design. Every control is pressed through accessibility.
@Suite("Project designs on the Mac", .mainActorExclusive)
@MainActor
struct LogicalProjectDesignsFlowTests {
    @Test func addDesignLinksADesignOnTheOwnerItsRowOpensItAndADeletedOneReadsAsGone() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) { await completingScenario { try await Self.link() } }
        expectScenarioCompleted(result)
    }

    private static func link() async throws {
        AccessibilityNode.enable()
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        app.settings.projectsEnabled = true
        app.settings.designToolEnabled = true
        let folder = app.dir.appendingPathComponent("acme-api")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = Fixture.space("acme-api", path: folder.path)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: []))
        app.server.designSystems.register(.init(info: DesignSystemInfo(namespace: "acme-web", title: "Acme web", createdAt: 0),
                                                files: ["tokens.css": Data(":root{}".utf8)]))
        let widget = Design(name: "Checkout widget", createdAt: 1_000)
        _ = try await app.server.createDesign(widget)
        guard case .project(let project) = try await app.server.logicalProjects(
            .create(projectID: ProjectID(), name: "Acme Pay", goal: "", linkedSpaceIDs: [space.id])) else { throw FlowError("no project") }
        let ref = LogicalProjectRef(home: .local, id: project.id)
        try await eventuallyOnMain("the project and design arrive") { vm.state.projects.count == 1 && vm.state.designs.count == 1 }
        try await eventuallyOnMain("the owner offers Project designs") { vm.projectCanLinkDesigns(.local) }

        vm.openLogicalProject(ref)
        vm.logicalProjectPaneOpen = true
        let window = OffscreenWindow(size: CGSize(width: 1600, height: 900), dark: true, RootView(vm: vm))
        defer { window.close() }
        try await eventuallyOnMain("the pane") { window.layout(); return window.controls().contains { $0.label == "Files" } }
        try window.press("Files")
        try await eventuallyOnMain("the empty design sections") {
            window.layout(); return window.controls().contains { $0.label == "Add design…" } && window.controls().contains { $0.label == "Choose…" }
        }
        let add = try #require(window.controls().first { $0.label == "Add design…" })
        #expect(ControlPress.undersized([add], minimum: .desktop).isEmpty, "Add design… is \(add.frame.size)")

        // The sheet: tick the design, Done. The owner saves it in one revisioned change.
        try window.press("Add design…")
        try await eventuallyOnMain("the sheet opens") { window.window.attachedSheet != nil }
        let sheet = try #require(window.window.attachedSheet?.contentView)
        try await eventuallyOnMain("the sheet lists the owner's design") {
            ControlPress.controls(in: sheet).contains { $0.label?.hasPrefix("Checkout widget") == true }
        }
        try ControlPress.press(try #require(ControlPress.controls(in: sheet).first { $0.label?.hasPrefix("Checkout widget") == true }?.label),
                               role: ControlRole.checkBox, under: sheet)
        try ControlPress.press("Done", under: sheet)
        try await eventuallyOnMain("the owner links the design") { app.server.state.projects.first?.linkedDesigns.map(\.designID) == [widget.id] }
        try await eventuallyOnMain("the sheet closes") { window.window.attachedSheet == nil }

        // The linked design is a row; pressing it opens the design.
        try await eventuallyOnMain("the design's row") {
            window.layout(); return window.controls().contains { $0.label?.hasPrefix("Checkout widget") == true }
        }
        try window.press(try #require(window.controls().first { $0.label?.hasPrefix("Checkout widget") == true }?.label))
        try await eventuallyOnMain("the design opens") { vm.designsPageSelection == widget.id }

        // Deleted elsewhere while linked: the row stops offering to open it and says why, without a press of Files.
        vm.openLogicalProject(ref)
        vm.logicalProjectPaneOpen = true
        vm.logicalProjectPaneTab = .files
        _ = try await app.server.deleteDesign(widget.id, undoable: false)
        try await eventuallyOnMain("the gone design reads as gone") {
            window.layout()
            return window.elements().contains { $0.label == "Deleted design, No longer on this project's Mac" }
                && !window.controls().contains { $0.label == "Checkout widget, No boards yet" }
        }
        #expect(app.server.state.projects.first?.linkedDesigns.map(\.designID) == [widget.id], "the link stays until the person removes it")
    }

    private struct FlowError: Error { let message: String; init(_ message: String) { self.message = message } }
}
