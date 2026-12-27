import AppKit
import ShepherdCore
import ShepherdSidebar
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

@Suite("Sidebar disclosure cursor", .mainActorExclusive)
@MainActor
struct SidebarDisclosureCursorTests {
    // Pass events straight to the classifier. Nothing is posted to the desktop.
    private func key(_ text: String, code: UInt16, in vm: ShepherdViewModel) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                  windowNumber: 0, context: nil, characters: text,
                                                  charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        try #require(vm.handleListKeyDown(event))
    }

    @Test func pastWorkCollapseRejectsHiddenCursorAndSelectionFallback() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors {
                try await SidebarDisclosureCursorTests().pressPastWork()
            }
        }
    }

    private func pressPastWork() async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        var parent = Fixture.agent("Lead", in: space)
        var worker = Fixture.agent("Retained", in: space, order: 1)
        worker.agent.startedBy = .init(agentID: parent.agent.id, agentTitle: "Lead", at: 1, depth: 1)
        var lead = OrchestratorLead()
        let now = Date(timeIntervalSince1970: 1)
        let work = try lead.add(.init(title: "Retained", brief: "Fix", spaceID: space.id), at: now)
        let claimed = lead.claim(work, thread: worker.agent.id, branch: "fix", at: now)
        let started = lead.started(work, thread: worker.agent.id, model: nil)
        try #require(claimed && started)
        try lead.settle(work, .done, note: "", at: now)
        parent.agent.orchestrator = lead
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [parent, worker]))
        vm.setSidebarStyle(.activity)
        let root = SidebarRowID.local(parent.agent.id)
        let child = SidebarRowID.local(worker.agent.id)
        vm.selectSidebarRow(child)
        vm.focusList(on: child)
        try #require(vm.sidebarWalkRows.map(\.id) == [root, child])
        let window = OffscreenWindow(size: CGSize(width: 300, height: 700), SidebarView(vm: vm))
        defer { window.close() }
        try await eventuallyOnMain("Past work disclosure") {
            window.layout()
            return window.controls().contains { $0.label == "Past work, 1" }
        }
        try window.press("Past work, 1")
        try #require(vm.sidebarWalkRows.map(\.id) == [root])
        try #require(vm.selectedSidebarRow == child && vm.listFocused)
        try #require(app.settings.skipped(.deleteAgent) == nil)
        for cursor in [child, nil] {
            vm.listCursorRow = cursor
            try key("p", code: 35, in: vm)
            #expect(!vm.isPinned(child) && !vm.isPinned(root))
            try key("r", code: 15, in: vm)
            #expect(vm.agentRenameTarget == nil)
            try key("x", code: 7, in: vm)
            try key("\u{7f}", code: 51, in: vm)
            #expect(vm.agentDeleteTarget == nil)
            try key(".", code: 47, in: vm)
            #expect(vm.listRowMenuRow == nil)
            try key("\r", code: 36, in: vm)
            #expect(vm.sidebarWalkRows.map(\.id) == [root])
            #expect(vm.selectedSidebarRow == child && vm.listFocused)
        }
        try key("j", code: 38, in: vm)
        #expect(vm.listCursorRow == root)
        #expect(vm.sidebarWalkRows.map(\.id) == [root])
        try key("r", code: 15, in: vm)
        #expect(vm.agentRenameTarget == parent.agent.id)
    }

    @Test(arguments: [false, true])
    func collapseProtectsHiddenChild(chevron: Bool) async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let parent = Fixture.agent("Parent", in: space)
        let children = (1...3).map { n in
            var child = Fixture.agent("Child \(n)", in: space, order: n)
            child.agent.startedBy = StartedBy(agentID: parent.agent.id, agentTitle: "Parent", at: Double(n), depth: 1)
            return child
        }
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [parent] + children))
        vm.setSidebarStyle(.activity)
        let root = SidebarRowID.local(parent.agent.id)
        let child = SidebarRowID.local(children[0].agent.id)
        vm.selectSidebarRow(child)
        if !chevron {
            let parentRow = try #require(vm.presentedSidebarLists.all.first { $0.id == root })
            vm.activateSidebarRow(parentRow)
            try #require(vm.selectedSidebarRow == root)
        }
        vm.focusList(on: root)
        try key("j", code: 38, in: vm)
        try #require(vm.listCursorRow == child)
        let row = try #require(vm.presentedSidebarLists.all.first { $0.id == root })
        try #require(row.fold?.open == true)
        let reveal = vm.sidebarRevealRequest
        if chevron {
            let fold = try #require(row.disclosure { vm.toggleSentFold($0, parent: root) })
            fold.toggle()
        } else {
            vm.activateSidebarRow(row)
        }
        #expect(vm.selectedSidebarRow == (chevron ? child : root))
        #expect(vm.sidebarRevealRequest == reveal)
        #expect(vm.listCursorRow == root && vm.listFocused)
        #expect(vm.sidebarWalkRows.map(\.id) == [root])

        // At either boundary the cursor stays on the parent, even with its child displayed.
        for (text, code) in [("j", UInt16(38)), ("k", UInt16(40))] {
            try key(text, code: code, in: vm)
            #expect(vm.listScrollTarget == root)
            #expect(vm.sidebarWalkRows.map(\.id) == [root])
        }

        // Intercept x at the confirmation target. Never confirm or skip it.
        try #require(app.settings.skipped(.deleteAgent) == nil)
        try key("x", code: 7, in: vm)
        #expect(vm.agentDeleteTarget == parent.agent.id)
        vm.agentDeleteTarget = nil
        vm.listCursorRow = child
        try key("x", code: 7, in: vm)
        #expect(vm.agentDeleteTarget == nil)
        try key("\u{7f}", code: 51, in: vm)
        #expect(vm.agentDeleteTarget == nil)
        #expect(vm.listScrollTarget == nil)
        #expect(vm.state.agents.count == 4)
        vm.selectSidebarRow(child)
        #expect(vm.sidebarWalkRows.contains { $0.id == child })
    }
}
