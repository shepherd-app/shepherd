import AppKit
import ShepherdCore
import ShepherdProtocol
import ShepherdSessions
import ShepherdTestSupport
import SwiftUI
@testable import ShepherdApp

extension AppHarness {
    struct DrawnCanvas {
        let vm: ShepherdViewModel
        let window: OffscreenWindow
        let design: Design
        let drawer: AgentFixture
        /// The plain thread beside the design agent, when one was asked for.
        let thread: AgentFixture?
    }

    /// A design drawn by a live stub agent, on screen in a window. `draw` replaces the checkout
    /// boards, or adds to what the server holds before the window opens.
    func openDesignCanvas(named name: String = "Checkout", besideThread: Bool = false, log: URL? = nil,
                          size: CGSize = CGSize(width: 1400, height: 900),
                          draw: (@MainActor (Design) async throws -> Void)? = nil) async throws -> DrawnCanvas {
        settings.designToolEnabled = true
        let space = Fixture.space(path: dir.path)
        var drawer = try await liveAgent("Checkout", in: space, order: 0, log: log)
        var thread: AgentFixture?
        if besideThread { thread = try await liveAgent("thread", in: space, order: 1) }
        let design = Design(name: name, agentID: drawer.agent.id, createdAt: 1_000)
        drawer.agent.designID = design.id
        let vm = try await start(with: Fixture.state(spaces: [space], agents: [drawer] + (thread.map { [$0] } ?? [])))
        vm.designNetwork = .none
        _ = try await server.createDesign(design)
        if let draw {
            try await draw(design)
        } else {
            try await DesignFixtures.draw(DesignFixtures.checkout, in: design.id, on: server, perRow: 3)
        }
        vm.selectAgent(drawer.agent.id)
        let window = OffscreenWindow(size: size, dark: true, WorkspaceView(vm: vm))
        let screen = vm.designScreen(design.id)
        try await eventuallyOnMain("the canvas to draw every board on screen", timeout: .seconds(60)) {
            window.layout()
            return screen.isDrawn && !screen.visibleBoards.isEmpty
        }
        return DrawnCanvas(vm: vm, window: window, design: design, drawer: drawer, thread: thread)
    }
}
