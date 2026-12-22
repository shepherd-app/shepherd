import AppKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// The docked sidebar's slide-in, recorded from an off-screen window, with the main column
/// snapping.
@Suite("Sidebar motion", .mainActorExclusive, .timingSensitive)
@MainActor
struct SidebarMotionTests {
    /// One pixel row through the middle of the first destination, under the top bar of the inset panel, where its words are.
    private static func firstDestination(width: CGFloat) -> CGRect {
        CGRect(x: 0, y: SHSidebarMetrics.panelInset + SHSidebarMetrics.topBarHeight + SHSidebarMetrics.destinationsPadding + 14,
               width: width, height: 1)
    }

    /// ⇧⌘S with the sidebar hidden: it slides in from the leading edge while the main column
    /// takes its new frame at once (every mounted layout would otherwise reflow each frame).
    @Test func theDockedSidebarSlidesInWhileTheMainColumnSnaps() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let vm = try await app.start(with: ShepherdState(spaces: [space]))
        vm.selectSpace(space.id)
        vm.sidebarHidden = true
        let size = CGSize(width: 1280, height: 600)
        let window = OffscreenWindow(size: size, dark: false, RootView(vm: vm))
        defer { window.close() }
        let row = Self.firstDestination(width: size.width)
        _ = await MotionProbe.record(window, region: row, timeout: 0.5) {}

        let recording = await MotionProbe.record(window, region: row) { vm.toggleSidebar() }

        // The panel stands in from the window's edge, and its soft shadow reaches about twice its radius past it.
        let docked = ShellLayout.sidebar(windowWidth: size.width, preferredWidth: CGFloat(app.settings.sidebarWidth), userHidden: false, overlayShown: false)
        let edge = Int(docked.width + AppLayout.sidebarGutter + 2 * SHSidebarMetrics.panelShadowRadius) + 1
        #expect(!recording.inBetween.isEmpty, "the sidebar slides in")
        let reach = recording.inBetween.compactMap { $0.lastColumn(differingFrom: recording.settled) }
        #expect(reach.allSatisfy { $0 < edge }, "the main column is already where it settles (past \(edge)): \(reach)")
        let sidebarEdges = recording.inBetween.compactMap { $0.firstColumn(differingFrom: recording.settled) }
        #expect(!sidebarEdges.isEmpty, "caught mid-slide")
    }
}
