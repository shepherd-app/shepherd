import ShepherdCore
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// Keyboard Phase 2 surfaces: the Keyboard Shortcuts help sheet (generated from the registry)
/// and the `.` row-menu sheet, each in light and dark. Made-up thread names and spaces.
@Suite("Keyboard previews", .serialized, .mainActorExclusive, .enabled(if: Preview.enabled && !Preview.liveModel, "set SHEPHERD_PREVIEW_DIR (without SHEPHERD_LIVE_MODEL) to render previews"))
@MainActor
struct KeyboardPreviewTests {
    @Test func theHelpSheetListsEveryCommand() async throws {
        let workspace = try PreviewWorkspace()
        defer { workspace.stop() }
        try await Preview.renderMatrix("keyboard-shortcuts-help", size: CGSize(width: 560, height: 640)) {
            KeyboardShortcutsHelp(vm: workspace.vm)
                .background(Color.sh.bgWindow)
        }
    }

    @Test func theListRowMenuSheetShowsTheRowsMenu() async throws {
        let workspace = try PreviewWorkspace()
        defer { workspace.stop() }
        let space = Space(name: "acme-web", path: workspace.dir.path)
        let (agent, tab) = try await workspace.agent("Fix the login redirect", in: space, order: 0, status: .working)
        try await workspace.seed(ShepherdState(spaces: [space], tabs: [tab], agents: [agent]))
        let row = try #require(workspace.vm.sidebarLists.all.first { item in
            if case .local = item.id { return true }
            return false
        })
        try await Preview.renderMatrix("list-row-menu", size: CGSize(width: 520, height: 640)) {
            ListRowMenuSheet(vm: workspace.vm, row: row).shPopover()
                .frame(width: 520, height: 640)
                .background(Color.sh.bgWindow)
        }
    }
}
