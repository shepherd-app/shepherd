import SwiftUI
import Testing
import ShepherdCore
import ShepherdRemote
import ShepherdUI
@testable import ShepherdApp

/// Density lives on the shared `ThemeStore`, so these run serialized and restore it.
@Suite("App layout", .serialized)
@MainActor
struct AppLayoutTests {
    private func withDensity(_ density: CGFloat, _ body: () -> Void) {
        let saved = ThemeStore.shared.density
        ThemeStore.shared.density = density
        defer { ThemeStore.shared.density = saved }
        body()
    }


    @Test(arguments: [(0.85, 24.0, 37.0), (1.2, 34.0, 53.0)])
    func rowHeightsScaleAndRoundToWholePoints(density: Double, row: Double, settings: Double) {
        withDensity(CGFloat(density)) {
            #expect(SHDensity.standard.rowHeight == CGFloat(row))
            #expect(AppLayout.settingsRowMinHeight == CGFloat(settings))
        }
    }




    /// A thread keeps its 32pt gutters only while the widest column fits between them (720 +
    /// 2 × 32 = 784); narrower, it keeps its column and drops to 16pt gutters.
    @Test(arguments: [(1180.0, 32.0), (784.0, 32.0), (783.0, 16.0), (606.0, 16.0), (0.0, 16.0)])
    func aNarrowThreadKeepsItsColumnAndDropsToCompactGutters(width: Double, gutter: Double) {
        #expect(AppLayout.threadGutter(width: CGFloat(width)) == CGFloat(gutter))
    }

    @Test func theMinimumWindowIsTheMainColumnAloneSoTheSidebarOverlaysThere() {
        #expect(AppLayout.windowMinWidth == AppLayout.mainColumnMinWidth)
        #expect(ShellLayout.sidebarFitWidth(AppLayout.sidebarDefaultWidth) > AppLayout.windowMinWidth)
        #expect(ShellLayout.sidebarFitWidth(AppLayout.sidebarDefaultWidth) <= AppLayout.windowDefaultWidth)
    }
}

@Suite("Agent state mapping")
struct AgentStateMappingTests {


}
