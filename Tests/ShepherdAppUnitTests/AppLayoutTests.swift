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


    @Test func rowHeightsScaleWithDensityAndRoundToWholePoints() {
        var rows: [CGFloat] = [], settings: [CGFloat] = []
        for density in [0.85, 1.0, 1.2] as [CGFloat] {
            withDensity(density) {
                rows.append(SHDensity.standard.rowHeight)
                settings.append(AppLayout.settingsRowMinHeight)
            }
        }
        #expect((rows + settings).allSatisfy { $0 == $0.rounded() }, "heights are whole points, so lines stay sharp")
        #expect(rows == rows.sorted() && rows.first! < rows.last!, "a denser setting makes rows shorter, a looser one taller")
        #expect(settings == settings.sorted() && settings.first! < settings.last!)
    }




    /// A thread keeps its full gutters only while the widest column fits between them; narrower, it keeps
    /// its column and drops to compact gutters.
    @Test func aNarrowThreadKeepsItsColumnAndDropsToCompactGutters() {
        let fits = AppLayout.threadMaxWidth + 2 * AppLayout.gutter
        #expect(AppLayout.threadGutter(width: fits + 400) == AppLayout.gutter)
        #expect(AppLayout.threadGutter(width: fits) == AppLayout.gutter, "exactly enough room for the column and both gutters")
        #expect(AppLayout.threadGutter(width: fits - 1) == AppLayout.gutterCompact)
        #expect(AppLayout.threadGutter(width: 0) == AppLayout.gutterCompact)
        #expect(AppLayout.gutterCompact < AppLayout.gutter)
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
