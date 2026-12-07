import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// The coordinator's read-only file view on real git: a Space is its committed tree at the base ref, symlinks never leave it,
/// pages chain by offset and digest over redacted text, and only the Project's own coordinator is served, over the real socket.
@Suite("Project context reads", .integrationTimeLimit)
struct ProjectContextReadTests {
    static let secret = "sk-ant-api03-" + String(repeating: "Q", count: 24)
    /// Over two pages, with multibyte characters straddling page boundaries and a key in the clear.
    static let guide = String(repeating: "é雪😀 line of the guide\n", count: 1500) + "api_key = \(secret)\n"

    /// A repository whose Space is its `app` folder, so links can leave the Space while staying in the repository.
    static func repository() throws -> (repo: URL, space: URL) {
        let repo = try makeScratchRepo(files: ["outside.txt": "not in the Space\n", "app/docs/guide.md": guide, "app/server.pem": "pem\n",
                                               ".gitignore": "app/ignored.txt\n"])
        let space = repo.appendingPathComponent("app")
        for (name, target) in [("inside", "docs/guide.md"), ("up", "../outside.txt"), ("abs", "/etc/hosts"), ("updir", "..")] {
            try FileManager.default.createSymbolicLink(atPath: space.appendingPathComponent(name).path, withDestinationPath: target)
        }
        try git(["add", "."], in: repo)
        try git(["commit", "-qm", "links"], in: repo)
        try "ignored\n".write(to: space.appendingPathComponent("ignored.txt"), atomically: true, encoding: .utf8)
        try "untracked\n".write(to: space.appendingPathComponent("draft.md"), atomically: true, encoding: .utf8)
        try "uncommitted edit\n".write(to: space.appendingPathComponent("docs/guide.md"), atomically: true, encoding: .utf8)
        return (repo, space)
    }

    static func code(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch let error as LogicalProjectsError { return error.code } catch { return "\(error)" }
    }

    @Test func pathsAndSymlinksThatLeaveTheSpaceAreRefusedAndOnlyCommittedTrackedFilesExist() throws {
        let (_, space) = try Self.repository()
        let tree = try ProjectContextFiles.tree(directory: space.path, ref: "main")
        let id = SpaceID(rawValue: "s1")
        for path in ["../outside.txt", "/etc/hosts", "docs/../../outside.txt", "./docs/guide.md", "up", "abs", "updir/outside.txt"] {
            #expect(Self.code { _ = try ProjectContextFiles.read(tree, spaceID: id, path: path, offset: 0, sha256: nil) } == "path_escape", "\(path)")
        }
        #expect(Self.code { _ = try ProjectContextFiles.list(tree, spaceID: id, path: "updir", recursive: false, offset: 0, sha256: nil) } == "path_escape")
        // A link inside the Space resolves; it reads the committed file, not the working tree's edit.
        let inside = try ProjectContextFiles.read(tree, spaceID: id, path: "inside", offset: 0, sha256: nil)
        #expect(inside.text.hasPrefix("é雪😀 line") && inside.commit == tree.commit && inside.ref == "main")
        #expect(Self.code { _ = try ProjectContextFiles.read(tree, spaceID: id, path: "server.pem", offset: 0, sha256: nil) } == "secret_path")
        #expect(Self.code { _ = try ProjectContextFiles.read(tree, spaceID: id, path: "draft.md", offset: 0, sha256: nil) } == "not_found")

        let listing = try ProjectContextFiles.list(tree, spaceID: id, path: nil, recursive: false, offset: 0, sha256: nil)
        #expect(listing.entries.map(\.path).sorted() == ["abs", "docs", "inside", "up", "updir"])
        #expect(listing.entries.first { $0.path == "up" }?.kind == .symlink && listing.entries.first { $0.path == "docs" }?.kind == .directory)
        let recursive = try ProjectContextFiles.list(tree, spaceID: id, path: "docs", recursive: true, offset: 0, sha256: nil)
        #expect(recursive.entries == [.init(path: "docs/guide.md", kind: .file, size: Int64(Self.guide.utf8.count))])
    }

    @Test func pagesChainByOffsetAndDigestOverRedactedTextWithoutSplittingCharacters() throws {
        let (_, space) = try Self.repository()
        let tree = try ProjectContextFiles.tree(directory: space.path, ref: "main")
        let id = SpaceID(rawValue: "s1")
        let first = try ProjectContextFiles.read(tree, spaceID: id, path: "docs/guide.md", offset: 0, sha256: nil)
        var pages = [first]
        while let next = pages.last?.nextOffset {
            pages.append(try ProjectContextFiles.read(tree, spaceID: id, path: "docs/guide.md", offset: next, sha256: first.sha256))
        }
        let text = pages.map(\.text).joined()
        #expect(pages.count > 2 && pages.allSatisfy { $0.text.utf8.count <= ProjectContextFiles.pageBytes && $0.sha256 == first.sha256 })
        #expect(Int64(text.utf8.count) == first.totalBytes && ProjectContextFiles.hash(Data(text.utf8)) == first.sha256)
        #expect(text == NativeRedaction.projectData(Self.guide))
        #expect(first.redacted && !text.contains(Self.secret) && text.contains("[redacted]"))

        let second = try #require(first.nextOffset)
        #expect(Self.code { _ = try ProjectContextFiles.read(tree, spaceID: id, path: "docs/guide.md", offset: second, sha256: nil) } == "invalid_page")
        #expect(Self.code { _ = try ProjectContextFiles.read(tree, spaceID: id, path: "docs/guide.md", offset: second,
                                                              sha256: String(repeating: "0", count: 64)) } == "content_changed")
        #expect(Self.code { _ = try ProjectContextFiles.read(tree, spaceID: id, path: "docs/guide.md", offset: 1, sha256: first.sha256) } == "invalid_offset")
    }

    @Test func onlyTheProjectsCoordinatorReadsItsLinkedSpacesOverTheSocket() async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        let (_, directory) = try Self.repository()
        let linked = Space(name: "acme-web", path: directory.path), unlinked = Space(name: "other", path: rig.host.dir.path)
        try await rig.host.server.addSpace(linked)
        try await rig.host.server.addSpace(unlinked)
        guard case .project(let project) = try await rig.host.server.logicalProjects(.create(projectID: .init(), name: "Project", goal: "Work",
                                                                                              linkedSpaceIDs: [linked.id])) else { throw WireError("Project missing") }
        let coordinator = try #require(try await rig.perform(project.id, .message(operationID: UUID(), text: "hello")).coordinatorAgentID)
        try await eventually("coordinator installed") { rig.agents.current[coordinator] != nil }

        let client = try ExtensionClient(path: rig.host.socketPath)
        try client.send(.projectContext(id: 1, agentID: coordinator, projectID: project.id, request: .readFile(spaceID: linked.id, path: "inside")))
        let reply = try client.readReply()
        guard case .projectContext(1, let read) = reply else { throw WireError("File page missing: \(reply)") }
        // No remote and the checkout on main: the base is HEAD.
        #expect(read.file?.text.hasPrefix("é雪😀 line") == true && read.file?.ref == "HEAD")

        try client.send(.projectContext(id: 2, agentID: coordinator, projectID: project.id, request: .readFile(spaceID: linked.id, path: "up")))
        guard case .error(2, "path_escape", _) = try client.readReply() else { throw WireError("Symlink escape was served") }
        try client.send(.projectContext(id: 3, agentID: coordinator, projectID: project.id, request: .listFiles(spaceID: unlinked.id)))
        guard case .error(3, "project_scope", _) = try client.readReply() else { throw WireError("Unlinked Space was served") }

        // Any agent but the coordinator is refused.
        try client.send(.projectContext(id: 4, agentID: AgentID(rawValue: "worker"), projectID: project.id, request: .listFiles(spaceID: linked.id)))
        guard case .error(4, "project_forbidden", _) = try client.readReply() else { throw WireError("A non-coordinator was served") }
    }
}
