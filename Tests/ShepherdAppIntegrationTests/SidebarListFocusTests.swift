import AppKit
import ShepherdCore
import ShepherdTestSupport
import Testing
@testable import ShepherdApp
import ShepherdSidebar

/// A sidebar click hands the list the plain keys; whatever opens next takes them back.
@Suite("Sidebar list focus", .mainActorExclusive)
@MainActor
struct SidebarListFocusTests {
    private func start(_ app: AppHarness) async throws -> (ShepherdViewModel, [SidebarRowID]) {
        _ = NSApplication.shared
        let space = Fixture.space("one", path: app.dir.path)
        var fixtures = (0..<3).map { Fixture.agent("agent-\($0)", in: space, order: $0) }
        for index in fixtures.indices { fixtures[index].agent.lastActiveAt = Double(100 - index) }
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: fixtures))
        return (vm, fixtures.map { .local($0.agent.id) })
    }

    private func marked(_ vm: ShepherdViewModel) -> [SidebarRowID] {
        vm.presentedSidebarLists.all.filter(\.selected).map(\.id)
    }

    private func pressX(_ vm: ShepherdViewModel) throws -> Bool {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: 0, context: nil, characters: "x",
                                                  charactersIgnoringModifiers: "x", isARepeat: false, keyCode: 7))
        return vm.handleListKeyDown(event)
    }

    @Test func openingAnotherThreadAfterAClickMarksTheNewRow() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let (vm, rows) = try await start(app)
        vm.clickSidebarRow(rows[0])
        #expect(vm.listFocused && vm.listCursorRow == rows[0], "a click engages the list")

        vm.selectAdjacentAgent(1)

        #expect(marked(vm) == [rows[1]])
        #expect(!vm.listFocused && vm.listCursorRow == nil)
    }

    @Test func aPageOpenedAfterAClickLeavesThePlainKeysNothingToActOn() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let (vm, rows) = try await start(app)
        app.settings.skip(.deleteAgent, with: "Delete")
        vm.clickSidebarRow(rows[0])

        vm.openDestination(.automations)

        #expect(vm.listCursorRow == nil && marked(vm).isEmpty)
        #expect(try pressX(vm) == false)
        #expect(vm.state.agents.count == 3)
    }

    @Test func aClickedThreadDeletedElsewhereTakesTheCursorWithIt() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let (vm, rows) = try await start(app)
        vm.clickSidebarRow(rows[0])
        guard case .local(let id) = rows[0] else { return }

        try await app.server.deleteAgent(id)

        try await eventuallyOnMain("the list to let go") { !vm.listFocused && vm.listCursorRow == nil }
    }

    /// x with no dialog deletes the clicked thread, and the list keeps the keys on the next row.
    @Test func deletingFromTheListKeepsItEngaged() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let (vm, rows) = try await start(app)
        app.settings.skip(.deleteAgent, with: "Delete")
        vm.clickSidebarRow(rows[0])

        #expect(try pressX(vm))
        #expect(vm.listFocused && vm.listCursorRow == rows[1])
        #expect(try pressX(vm))
        #expect(vm.listFocused && vm.listCursorRow == rows[2])
        try await eventuallyOnMain("both threads to be deleted") { app.server.state.agents.count == 1 }
    }
}
