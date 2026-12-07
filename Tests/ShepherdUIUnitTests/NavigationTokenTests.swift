import Foundation
import SwiftUI
import Testing
@testable import ShepherdUI

@Suite("Navigation measures")
struct NavigationTokenTests {
    /// In a roomy window the palette keeps its designed place and size, and its list scrolls only past the most rows it shows.
    @Test func aRoomyWindowKeepsThePaletteAtItsDesignedPlaceAndSize() {
        let row = SHPaletteMetrics.rowHeight
        let placement = SHPaletteMetrics.placement(in: CGSize(width: 1440, height: 900), rowHeight: row)
        #expect(placement.top == SHPaletteMetrics.top)
        #expect(placement.width == SHPaletteMetrics.width)
        #expect(placement.maxListHeight == row * CGFloat(SHPaletteMetrics.maxVisibleRows))
    }

    /// In a short window the list gives way so the card never runs off the bottom; in a narrow
    /// one the card keeps a margin on each side.
    @Test func thePaletteIsCappedByTheWindow() {
        let short = SHPaletteMetrics.placement(in: CGSize(width: 720, height: 600), rowHeight: 28)
        let cardBottom = short.top + SHPaletteMetrics.chrome + short.maxListHeight
        #expect(cardBottom <= 600 - SHPaletteMetrics.margin)
        #expect(short.width == SHPaletteMetrics.width)

        let narrow = SHPaletteMetrics.placement(in: CGSize(width: 500, height: 600), rowHeight: 28)
        #expect(narrow.width == 500 - 2 * SHPaletteMetrics.margin)
    }

    @Test func aTinyWindowStillLeavesRoomForOneRow() {
        let tiny = SHPaletteMetrics.placement(in: CGSize(width: 100, height: 80), rowHeight: 28)
        #expect(tiny.maxListHeight == 28)
        #expect(tiny.width >= 0)
    }
}

@Suite("Place menu")
struct PlaceMenuTests {
    @Test func aSearchMatchesAProjectsPathAsWellAsItsName() {
        let section = SHPlaceSection(id: "local", title: "This Mac", options: [
            SHPlaceOption(id: "a", section: "local", title: "payments", path: "~/Developer/payments"),
            SHPlaceOption(id: "b", section: "local", title: "homelab", path: "~/src/homelab"),
        ])
        #expect(SHPlaceMenu<EmptyView>.visible([section], query: "Developer", expanded: []).flatMap(\.options).map(\.id) == ["a"])
        #expect(SHPlaceMenu<EmptyView>.visible([section], query: "lab", expanded: []).flatMap(\.options).map(\.id) == ["b"])
    }
}
