import AppKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// The sidebar's motion, recorded from off-screen windows over a real server and view model:
/// sliding in docked (the main column snapping) and overlaid in a narrow window (only fading
/// under Reduce Motion), a thread moving up Recents, and easing a row's status dot. Selecting a
/// row lands at once. Removal transitions complete at once in an off-screen window, so these
/// watch what arrives.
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


    /// How unevenly a frame sits between `before` and `settled` across the columns that change
    /// most: a cross-fade moves them all together (a small spread), a slide has covered some
    /// and not yet others.
    private func fadeSpread(_ frame: MotionRecording.Frame, before: MotionRecording.Frame, settled: MotionRecording.Frame) -> Double? {
        let columns = (0..<frame.bitmap.pixelsWide).filter { abs(settled.lightness(x: $0) - before.lightness(x: $0)) > 0.25 }
        guard columns.count >= 2 else { return nil }
        let progress = columns.map { x in
            (frame.lightness(x: x) - before.lightness(x: x)) / (settled.lightness(x: x) - before.lightness(x: x))
        }
        return (progress.max() ?? 0) - (progress.min() ?? 0)
    }

    /// Two spaces with three agents each.
    private func twoSpaces(_ app: AppHarness) async throws -> (ShepherdViewModel, Space, [AgentFixture]) {
        let one = Fixture.space("one", path: app.dir.appendingPathComponent("one").path)
        let two = Fixture.space("two", path: app.dir.appendingPathComponent("two").path)
        let agents = (0..<3).map { Fixture.agent("one-\($0)", in: one, order: $0) }
            + (0..<3).map { Fixture.agent("two-\($0)", in: two, order: $0) }
        let vm = try await app.start(with: Fixture.state(spaces: [one, two], agents: agents))
        return (vm, one, agents)
    }

    private func sidebarWindow(_ vm: ShepherdViewModel) -> OffscreenWindow {
        OffscreenWindow(size: CGSize(width: AppLayout.sidebarDefaultWidth, height: 500), dark: false, SidebarView(vm: vm))
    }

    /// A column down the sidebar through the rows' titles.
    private let titles = CGRect(x: 60, y: 0, width: 1, height: 500)



}
