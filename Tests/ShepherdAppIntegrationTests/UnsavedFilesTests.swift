import Foundation
import ShepherdCore
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// The Files tab's unsaved edits outlive a quit: kept in a private file, put back as dirty tabs,
/// a file that changed meanwhile read as a conflict, and the file removed once nothing is unsaved.
@Suite("Unsaved files", .mainActorExclusive)
@MainActor
struct UnsavedFilesTests {
    @Test func unsavedEditsComeBackAfterARelaunch() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let folder = try makeScratchDirectory("unsaved")
        defer { try? FileManager.default.removeItem(at: folder) }
        let notes = folder.appendingPathComponent("notes.txt")
        try "before\n".write(to: notes, atomically: true, encoding: .utf8)
        let space = Fixture.space(path: folder.path)
        let agent = Fixture.agent(in: space)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        let id = agent.agent.id
        let kept = app.dir.appendingPathComponent("unsaved-files.json")

        vm.keepUnsavedFiles(in: kept)
        vm.ensureFileTree(.local(id))
        let tree = try #require(vm.fileTree(for: id))
        await tree.loadRoot()
        await tree.select(path: notes.path)
        tree.setText("mine\n", for: notes.path)
        try await eventuallyOnMain("the edit to be kept after the pause") { FileManager.default.fileExists(atPath: kept.path) }
        #expect(try FileManager.default.attributesOfItem(atPath: kept.path)[.posixPermissions] as? Int == 0o600)
        tree.setText("mine, finished\n", for: notes.path)
        vm.unsavedFiles?.flush() // as at quit, before the pause is over

        // The relaunch, after the file changed on disk.
        try "theirs\n".write(to: notes, atomically: true, encoding: .utf8)
        vm.fileTrees = [:]
        vm.keepUnsavedFiles(in: kept)
        vm.ensureFileTree(.local(id))
        let restored = try #require(vm.fileTree(for: id))
        try await eventuallyOnMain("the kept file to be read again") { restored.edits[notes.path]?.conflict != nil }
        #expect(restored.selectedPath == notes.path && restored.openTabs.map(\.id) == [notes.path])
        #expect(restored.edits[notes.path]?.text == "mine, finished\n")
        #expect(restored.edits[notes.path]?.conflict == "theirs\n")
        #expect(try String(contentsOf: notes, encoding: .utf8) == "theirs\n", "a restore writes nothing")

        restored.revert()
        try await eventuallyOnMain("the kept file to go") { !FileManager.default.fileExists(atPath: kept.path) }
    }

    @Test func deletingAThreadWithUnsavedEditsRemovesTheKeptFile() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let folder = try makeScratchDirectory("unsaved")
        defer { try? FileManager.default.removeItem(at: folder) }
        let notes = folder.appendingPathComponent("notes.txt")
        try "before\n".write(to: notes, atomically: true, encoding: .utf8)
        let space = Fixture.space(path: folder.path)
        let agent = Fixture.agent(in: space)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [agent]))
        let id = agent.agent.id
        let kept = app.dir.appendingPathComponent("unsaved-files.json")

        vm.keepUnsavedFiles(in: kept)
        vm.ensureFileTree(.local(id))
        let tree = try #require(vm.fileTree(for: id))
        await tree.loadRoot()
        await tree.select(path: notes.path)
        tree.setText("mine\n", for: notes.path)
        try await eventuallyOnMain("the edit to be kept") { FileManager.default.fileExists(atPath: kept.path) }

        try await app.server.deleteAgent(id)
        try await eventuallyOnMain("the kept file to go with its thread") { !FileManager.default.fileExists(atPath: kept.path) }
    }

    @Test func aFailedWriteIsTriedAgain() throws {
        let folder = try makeScratchDirectory("unsaved")
        defer { try? FileManager.default.removeItem(at: folder) }
        // A file where the kept file's folder should be: the write fails until it is gone.
        let blocker = folder.appendingPathComponent("support")
        try Data().write(to: blocker)
        let file = blocker.appendingPathComponent("unsaved-files.json")
        let agent = AgentID()
        let entry = UnsavedFiles.Entry(agent: agent, root: "/acme-web", path: "/acme-web/a.txt", saved: "a", text: "b")
        let store = UnsavedFiles(file: file)
        store.live = { [entry] }
        store.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path))

        try FileManager.default.removeItem(at: blocker)
        store.flush()
        #expect(UnsavedFiles(file: file).take(agent: agent, root: "/acme-web") == [entry])
    }

    @Test func editsFollowAThreadWhoseFolderMoved() throws {
        let folder = try makeScratchDirectory("unsaved")
        defer { try? FileManager.default.removeItem(at: folder) }
        let moved = folder.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        try "theirs".write(to: moved.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let old = folder.appendingPathComponent("old").path
        let agent = AgentID()
        func entry(_ root: String, _ name: String) -> UnsavedFiles.Entry {
            UnsavedFiles.Entry(agent: agent, root: root, path: root + "/" + name, saved: "a", text: "b")
        }
        let store = UnsavedFiles(file: folder.appendingPathComponent("unsaved-files.json"))
        store.hold([entry(old, "a.txt"), entry(old, "gone.txt")])
        #expect(store.take(agent: agent, root: moved.path) == [entry(moved.path, "a.txt")])
        #expect(try String(contentsOf: moved.appendingPathComponent("a.txt"), encoding: .utf8) == "theirs")
        store.flush()
        #expect(UnsavedFiles(file: folder.appendingPathComponent("unsaved-files.json")).take(agent: agent, root: old)
            == [entry(old, "gone.txt")], "with no file to go to, it is still kept")
    }

    @Test func editsWaitForTheirTreeAndGoWithTheirThread() throws {
        let folder = try makeScratchDirectory("unsaved")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("unsaved-files.json")
        let agent = AgentID()
        let entry = UnsavedFiles.Entry(agent: agent, root: "/acme-web", path: "/acme-web/a.txt", saved: "a", text: "b")
        let huge = UnsavedFiles.Entry(agent: agent, root: "/acme-web", path: "/acme-web/z.txt", saved: "",
                                      text: String(repeating: "x", count: UnsavedFiles.sizeCap))
        let first = UnsavedFiles(file: file)
        first.live = { [entry, huge] }
        first.flush()

        let next = UnsavedFiles(file: file)
        #expect(next.take(agent: agent, root: "/elsewhere").isEmpty)
        next.flush()
        #expect(UnsavedFiles(file: file).take(agent: agent, root: "/acme-web") == [entry],
                "kept until its tree takes it, and nothing past the cap")
        next.prune(agents: [])
        next.flush()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
