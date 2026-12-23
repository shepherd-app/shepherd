import CoreGraphics
import Testing
@testable import ShepherdUI

/// The composer menus' sizing: what the lazy lists and the room above the composer card rely on.
@Suite("Menu components")
struct MenuComponentTests {
    /// The slash menu shows eight rows at most, fewer when the room is short, and always one.
    @Test(arguments: [nil, .infinity, 1000, 324, 323, 120, 10] as [CGFloat?])
    @MainActor func theSlashMenuShowsTheRowsThatFit(room: CGFloat?) {
        let rows = SHSlashMenu.visibleRows(in: room)
        #expect(rows >= 1 && rows <= SHComposerMetrics.menuMaxRows)
        // The rows and the header fit the room unless even one row cannot.
        if let room, room.isFinite, rows > 1 {
            #expect(CGFloat(rows) * SHComposerMetrics.slashRowHeight + SHComposerMetrics.menuHeaderHeight + 2 * SH.Space.s <= room)
        }
        if room == nil { #expect(rows == SHComposerMetrics.menuMaxRows) }
    }
}
