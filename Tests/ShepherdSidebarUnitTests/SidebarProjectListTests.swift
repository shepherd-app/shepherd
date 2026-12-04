import Foundation
import ShepherdCore
import ShepherdRemote
import Testing
@testable import ShepherdSidebar

/// The Projects list's archive rules (ProjectArchiveB): archived Projects leave the list, "Show archived (N)" brings them back after
/// the active ones, and the header counts the active Projects only.
@MainActor
struct SidebarProjectListTests {
    private func project(_ name: String, archived: Bool = false) -> SidebarLogicalProject {
        SidebarLogicalProject(ref: LogicalProjectRef(home: .local, id: ProjectID()), name: name, hostName: nil, archived: archived)
    }

    private var mixed: [SidebarLogicalProject] {
        [project("A"), project("Old", archived: true), project("B"), project("Older", archived: true)]
    }

    @Test func archivedProjectsAreHiddenAndOnlyTheActiveOnesAreCounted() {
        let list = SidebarProjectList(mixed, archivedShown: false)
        #expect(list.rows.map(\.name) == ["A", "B"])
        #expect(list.activeCount == 2 && list.archivedCount == 2)
        #expect(list.toggleTitle == "Show archived (2)")
    }

    @Test func showingArchivedListsThemAfterTheActiveOnesAndTheRowReadsHide() {
        let list = SidebarProjectList(mixed, archivedShown: true)
        #expect(list.rows.map(\.name) == ["A", "B", "Old", "Older"])
        #expect(list.rows.map(\.archived) == [false, false, true, true])
        #expect(list.activeCount == 2, "the header's count never includes archived Projects")
        #expect(list.toggleTitle == "Hide archived")
    }

    @Test func noToggleWithNothingArchivedOrOnASurfaceThatOffersNone() {
        #expect(SidebarProjectList([project("A")], archivedShown: false).toggleTitle == nil)
        let silent = SidebarProjectList(mixed)
        #expect(silent.rows.map(\.name) == ["A", "B"] && silent.toggleTitle == nil, "archived stay hidden where there is no row to show them")
    }

    @Test func activityEndsTheProjectsGroupWithTheToggleRowAndCountsActiveOnly() {
        let hidden = SidebarLists().items(collapsed: [], projects: mixed, archivedProjectsShown: false)
        #expect(hidden.first == .header(.projects, count: 2, collapsed: false))
        #expect(hidden.count == 4, "header, two Projects, the toggle row")
        #expect(hidden.last == .archivedProjects(count: 2, shown: false))

        let shown = SidebarLists().items(collapsed: [], projects: mixed, archivedProjectsShown: true)
        #expect(shown.first == .header(.projects, count: 2, collapsed: false))
        #expect(shown.count == 6, "header, two Projects, two archived, the toggle row")
        #expect(shown.last == .archivedProjects(count: 2, shown: true))

        let folded = SidebarLists().items(collapsed: [.projects], projects: mixed, archivedProjectsShown: false)
        #expect(folded == [.header(.projects, count: 2, collapsed: true)], "a folded group hides the toggle with its rows")
    }

    @Test func aSurfaceWithoutTheRowListsActiveProjectsOnly() {
        let items = SidebarLists().items(collapsed: [], projects: mixed)
        #expect(items.count == 3)
        #expect(!items.contains { if case .archivedProjects = $0 { true } else { false } })
    }
}
