import Foundation
import Observation
import ShepherdCore
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// The Files tab inside the real `SidePaneView`: a pane that is not on screen (`active` false) neither polls the
/// disk nor checks when the agent's edit ends, and showing it again checks at once, so an unsaved edit meets
/// the newer disk text as a conflict and keeps both sides.
@Suite("Files tab hidden polling", .mainActorExclusive)
@MainActor
struct FilesTabHiddenPollingTests {
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    @Observable @MainActor private final class Shown { var active = false }

    private struct Pane: View {
        let vm: ShepherdViewModel
        let agentID: AgentID
        let shown: Shown
        var body: some View {
            SidePaneView(vm: vm, owner: .local(agentID), tab: .files, news: [], review: nil,
                         store: vm.threadStores.store(for: agentID), active: shown.active)
        }
    }

    @Test func aHiddenPaneDoesNotPollAndRevealingChecksOnceKeepingUnsavedEdits() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space(path: app.dir.path)
        let agent = Fixture.agent("files", in: space)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        let id = agent.agent.id

        let root = try makeScratchDirectory("fhide")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("note.txt")
        try "one\ntwo\n".write(to: file, atomically: true, encoding: .utf8)
        let reads = Reads()
        let local = FileTreeSource.local(resolvedRoot: FileTreeModel(rootPath: root.path).resolvedRoot)
        let model = FileTreeModel(rootPath: root.path, source: FileTreeSource(
            list: local.list, read: { path in reads.bump(); return await local.read(path) }, write: local.write))
        await model.loadRoot()
        await model.select(path: file.path)
        vm.fileTrees[id] = model
        model.setText("mine\ntwo\n", for: file.path)

        let shown = Shown()
        let window = OffscreenWindow(size: CGSize(width: 820, height: 600), dark: true, Pane(vm: vm, agentID: id, shown: shown))
        defer { window.close() }
        window.layout()

        // Hidden: two poll intervals pass, and the disk is changed meanwhile, with no read at all.
        let before = reads.value
        try "one\ntheirs\n".write(to: file, atomically: true, encoding: .utf8)
        let end = Date().addingTimeInterval(AppLayout.Files.diskCheckInterval.seconds * 2 + 0.5)
        while Date() < end { window.layout(); try await Task.sleep(for: .milliseconds(100)) }
        #expect(reads.value == before, "a hidden Files pane reads nothing")
        #expect(model.edits[file.path]?.conflict == nil)

        // Shown: an immediate check finds the newer text, holds it as the conflict and keeps the edit and selection.
        shown.active = true
        try await eventuallyOnMain("the reveal's check", timeout: AppLayout.Files.diskCheckInterval.seconds - 0.5) {
            window.layout()
            return model.edits[file.path]?.conflict == "one\ntheirs\n"
        }
        #expect(model.edits[file.path]?.text == "mine\ntwo\n", "unsaved edits stay")
        #expect(model.selectedPath == file.path)

        // Polling resumes while shown, and stops again when hidden.
        let shownReads = reads.value
        try await eventuallyOnMain("polling while shown") { window.layout(); return reads.value > shownReads }
        shown.active = false
        window.layout()
        try await Task.sleep(for: .milliseconds(300))
        let hiddenReads = reads.value
        let again = Date().addingTimeInterval(AppLayout.Files.diskCheckInterval.seconds * 2 + 0.5)
        while Date() < again { window.layout(); try await Task.sleep(for: .milliseconds(100)) }
        #expect(reads.value == hiddenReads, "hiding stops the poll")
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
