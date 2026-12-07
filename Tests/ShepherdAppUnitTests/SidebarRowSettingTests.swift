import Foundation
import ShepherdUI
import Testing
@testable import ShepherdApp

/// Settings ▸ Appearance ▸ Sidebar rows: Shepherd Design's Standard by default, and remembered.
@Suite("Sidebar rows setting")
@MainActor
struct SidebarRowSettingTests {

    @Test func anUnknownStoredValueFallsBackToStandard() {
        let store = Fixture.defaults()
        store.set("roomy", forKey: AppSettings.Key.sidebarRowDensity)
        #expect(AppSettings(store: store).sidebarRowDensity == .standard)
    }

}

/// Settings ▸ Appearance ▸ Sidebar: Organize by (Activity by default) and
/// Keep idle threads (7 days), each remembered and reset.
@Suite("Sidebar organize settings")
@MainActor
struct SidebarOrganizeSettingTests {


    /// A hand-edited or stale value falls back to the default rather than an unoffered choice.
    @Test(arguments: [("sideways", 5), ("projects", 7)] as [(String, Int)])
    func unknownStoredValuesFallBack(style: String, days: Int) {
        let store = Fixture.defaults()
        store.set(style, forKey: AppSettings.Key.sidebarStyle)
        store.set(days, forKey: AppSettings.Key.sidebarKeepIdleDays)
        let settings = AppSettings(store: store)
        #expect(settings.sidebarStyle == (style == "projects" ? .projects : .activity))
        #expect(settings.sidebarKeepIdleDays == 7)
    }

    /// Group by host is gone: the fleet shows a host as a tag on the row. A preference an older build
    /// stored is simply never read.
    @Test func anOldGroupByHostPreferenceLoadsAndChangesNothing() {
        let store = Fixture.defaults()
        store.set(true, forKey: "shepherd.sidebar.groupByHost")
        let settings = AppSettings(store: store)
        #expect(settings.sidebarStyle == .activity && settings.sidebarKeepIdleDays == 7)
    }

}
