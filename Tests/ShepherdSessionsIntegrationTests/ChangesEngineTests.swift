import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A scratch repository the Changes engine reads, and what it looks like to git.
struct ChangesRepo {
    let url: URL

    init(files: [String: String] = ["README.md": "# scratch\n"]) throws {
        url = try makeScratchRepo(files: files)
    }

    var path: String { url.path }

    func write(_ path: String, _ text: String) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    func read(_ path: String) -> String? {
        try? String(contentsOf: url.appendingPathComponent(path), encoding: .utf8)
    }

    func remove(_ path: String) throws {
        try FileManager.default.removeItem(at: url.appendingPathComponent(path))
    }

    func move(_ from: String, _ to: String) throws {
        try FileManager.default.moveItem(at: url.appendingPathComponent(from), to: url.appendingPathComponent(to))
    }

    @discardableResult
    func git(_ args: String...) throws -> String {
        try ShepherdTestSupport.git(args, in: url)
    }

    /// Everything a read must leave alone: the index (bytes and mtime), HEAD, every ref, the
    /// stash, the entries of `.git` other than its objects, and every working-tree file.
    struct State: Equatable {
        let index: Data
        let indexModified: Date?
        let head: String
        let refs: String
        let stash: String
        let gitEntries: [String: Entry]
        let files: [String: Entry]
    }

    struct Entry: Equatable {
        let kind: FileAttributeType
        let mode: UInt16
        let bytes: Data?
        let destination: String?
    }

    /// Expects `state()` to equal `before`, naming the parts that differ.
    func expectUnchanged(since before: State, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let now = try state()
        #expect(now.index == before.index, "the index's bytes", sourceLocation: sourceLocation)
        #expect(now.indexModified == before.indexModified, "the index's mtime", sourceLocation: sourceLocation)
        #expect(now.head == before.head, "HEAD", sourceLocation: sourceLocation)
        #expect(now.refs == before.refs, "refs: \(before.refs) → \(now.refs)", sourceLocation: sourceLocation)
        #expect(now.stash == before.stash, "the stash", sourceLocation: sourceLocation)
        #expect(now.gitEntries == before.gitEntries, ".git: \(before.gitEntries) → \(now.gitEntries)", sourceLocation: sourceLocation)
        #expect(now.files == before.files, "files: \(Set(before.files.keys).symmetricDifference(now.files.keys)) \(now.files.keys.filter { before.files[$0] != now.files[$0] })", sourceLocation: sourceLocation)
    }

    func state() throws -> State {
        let gitDir = url.appendingPathComponent(".git")
        let index = gitDir.appendingPathComponent("index")
        let modified = try FileManager.default.attributesOfItem(atPath: index.path)[.modificationDate] as? Date
        func entries(in directory: URL, excluding excluded: String) throws -> [String: Entry] {
            var result: [String: Entry] = [:]
            let enumerator = try #require(FileManager.default.enumerator(atPath: directory.path))
            while let relative = enumerator.nextObject() as? String {
                if relative == excluded { enumerator.skipDescendants(); continue }
                let file = directory.appendingPathComponent(relative)
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                let kind = try #require(attributes[.type] as? FileAttributeType)
                result[relative] = Entry(kind: kind, mode: try #require(attributes[.posixPermissions] as? NSNumber).uint16Value,
                    bytes: kind == .typeRegular ? try Data(contentsOf: file) : nil,
                    destination: kind == .typeSymbolicLink ? try FileManager.default.destinationOfSymbolicLink(atPath: file.path) : nil)
            }
            return result
        }
        let metadata = try entries(in: gitDir, excluding: "objects")
        let files = try entries(in: url, excluding: ".git")
        return State(index: try Data(contentsOf: index), indexModified: modified,
                     head: try String(contentsOf: gitDir.appendingPathComponent("HEAD"), encoding: .utf8),
                     refs: try git("for-each-ref", "--format=%(refname) %(objectname)"), stash: try git("stash", "list", "--format=%H"),
                     gitEntries: metadata, files: files)
    }
}

/// The engine on its own: a scratch support directory, a scratch trash, and one agent working in
/// `repo`.
struct ChangesHarness {
    let service: ChangesService
    let directory: URL
    let agent = AgentID()

    init(repo: ChangesRepo, worktreeBase: String? = nil, isWorktree: Bool = false) throws {
        directory = try makeScratchDirectory("chg")
        let trash = directory.appendingPathComponent("Trash")
        service = ChangesService(directory: directory.appendingPathComponent("changes"), trash: { url in
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        })
        let agent = agent
        let context = ChangesService.AgentContext(cwd: repo.path, worktreeBase: worktreeBase, isWorktree: isWorktree)
        service.agentContext = { $0 == agent ? context : nil }
    }

    func list(_ scope: ChangesScope, _ options: ChangesOptions = ChangesOptions()) async throws -> ChangesList {
        try await service.list(agentID: agent, scope: scope, options: options)
    }
}

extension ChangesList {
    /// "M a.txt", "R c.txt→e.txt": each file as a status and path.
    var summary: [String] {
        files.map { file in "\(file.status.rawValue) " + (file.oldPath.map { "\($0)→" } ?? "") + file.path }.sorted()
    }
}

@Suite("Changes engine", .integrationTimeLimit)
struct ChangesEngineTests {
    @Test func comparisonPickerCarriesExactRefsAndFleetPins() async throws {
        let repo = try ChangesRepo()
        let h = try ChangesHarness(repo: repo, worktreeBase: "nightly")
        defer { for url in [repo.url, h.directory] { try? FileManager.default.removeItem(at: url) } }
        let initial = try repo.git("rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        try repo.git("branch", "nightly")
        try repo.git("branch", "origin/nightly")
        try repo.git("update-ref", "refs/remotes/upstream/nightly", initial)
        try repo.git("tag", "-a", "pinned", "-m", "fleet")
        try repo.git("switch", "-qc", "topic")
        try repo.write("feature", "one\n")
        try repo.git("add", ".")
        try repo.git("commit", "-qm", "feature")
        try repo.git("tag", "upstream/nightly")
        try repo.git("update-ref", "refs/remotes/origin/nightly", "HEAD")
        let before = try repo.state()
        let branches = try await h.service.branches(agentID: h.agent)
        let options = changesBaseOptions(branches, selected: "refs/heads/origin/nightly")
        #expect(options.filter(\.selected).map(\.id) == ["refs/heads/origin/nightly"])
        for ref in ["refs/heads/nightly", "refs/heads/origin/nightly", "refs/remotes/upstream/nightly", "refs/remotes/origin/nightly"] {
            let option = try #require(options.first { $0.id == ref })
            let result = try await h.list(.branch(base: option.id))
            #expect(result.summary == (ref == "refs/remotes/origin/nightly" ? [] : ["A feature"]))
        }
        #expect(try await h.list(.branch(base: nil)).summary == ["A feature"])
        for pin in [initial, "refs/tags/pinned", "pinned"] {
            let pinned = try ChangesHarness(repo: repo, worktreeBase: pin)
            defer { try? FileManager.default.removeItem(at: pinned.directory) }
            #expect(try await pinned.service.overview(agentID: pinned.agent).defaultScope == .branch(base: nil))
            #expect(try await pinned.list(.branch(base: nil)).summary == ["A feature"])
        }
        try repo.expectUnchanged(since: before)
    }

    @Test func publishedDiffUsesOnlyGitHubEndpoints() async throws {
        let repo = try ChangesRepo()
        let h = try ChangesHarness(repo: repo, worktreeBase: "nightly")
        defer { for url in [repo.url, h.directory] { try? FileManager.default.removeItem(at: url) } }
        try repo.git("remote", "add", "origin", "https://github.com/acme/payments.git")
        try repo.git("switch", "-qc", "nightly")
        let base = try repo.git("rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        try repo.git("update-ref", "refs/remotes/origin/nightly", base)
        try repo.git("branch", "--set-upstream-to=origin/nightly")
        h.service.runPullQuery = { _ in Issue.record("Base must not query GitHub"); return nil }
        let clean = try await h.service.overview(agentID: h.agent)
        #expect(clean.defaultScope == .uncommitted && clean.pullRequest == nil)
        #expect(!changesScopeOptions(clean, selected: nil, base: nil).contains { $0.kind == .pullRequest })
        #expect(try await h.list(clean.defaultScope).files.isEmpty)
        try repo.write("published", "one\n")
        let status = BranchCardGitReader.status(cwd: repo.path, base: nil, changesBase: "nightly")
        #expect(status.sync?.detail == "Synced" && status.additions == 1 && status.featureBranch == nil)
        #expect(try await h.list(clean.defaultScope).summary == ["A published"])
        try repo.git("switch", "-qc", "topic")
        try repo.git("add", ".")
        try repo.git("commit", "-qm", "published")
        let head = try repo.git("rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        try repo.git("update-ref", "refs/remotes/origin/topic", head)
        try repo.git("branch", "--set-upstream-to=origin/topic")
        try repo.write("local", "two\n")
        try repo.git("add", ".")
        try repo.git("commit", "-qm", "unpublished")
        let before = try repo.state()
        h.service.runPullQuery = { args in
            #expect(args.contains("--head=topic") && args.contains("--state=open"))
            #expect(args.last?.contains("headRefOid") == true)
            return Data("""
            [{"number":5,"title":"draft","state":"OPEN","isDraft":true,"isCrossRepository":false,
            "url":"https://github.com/acme/payments/pull/5","baseRefName":"nightly","headRefName":"topic",
            "headRefOid":"\(head)","baseRefOid":"\(base)"}]
            """.utf8)
        }
        let overview = try await h.service.overview(agentID: h.agent)
        #expect(overview.pullRequest?.isDraft == true)
        #expect(overview.entries.first { $0.scope == .pullRequest }?.files == 1)
        #expect(try await h.list(.pullRequest).summary == ["A published"])
        #expect(try await h.list(.branch(base: "refs/heads/main")).summary == ["A local", "A published"])
        let topic = BranchCardGitReader.status(cwd: repo.path, base: nil, changesBase: "nightly")
        #expect(topic.sync?.ahead == 1 && topic.sync?.behind == 0 && topic.featureBranch == "topic")
        #expect(topic.base == nil && topic.additions == 2)
        try repo.expectUnchanged(since: before)
        let absent = try ChangesHarness(repo: repo, worktreeBase: "nightly")
        defer { try? FileManager.default.removeItem(at: absent.directory) }
        absent.service.runPullQuery = { _ in
            Data("""
            [{"number":6,"title":"missing","state":"OPEN","isCrossRepository":false,
            "url":"https://github.com/acme/payments/pull/6","baseRefName":"nightly","headRefName":"topic",
            "headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","baseRefOid":"\(base)"}]
            """.utf8)
        }
        await #expect(throws: ChangesError.self) { _ = try await absent.list(.pullRequest) }
        try repo.git("update-ref", "-d", "refs/remotes/origin/topic")
        let missing = BranchCardGitReader.status(cwd: repo.path, base: nil, changesBase: "nightly")
        #expect(missing.sync?.detail == "Sync unknown" && missing.sync?.ahead == nil)
    }

    @Test func tagCannotReplaceConfiguredBaseOrManualBranch() async throws {
        let repo = try ChangesRepo()
        let h = try ChangesHarness(repo: repo, worktreeBase: "refs/heads/nightly")
        defer { for url in [repo.url, h.directory] { try? FileManager.default.removeItem(at: url) } }
        try repo.git("branch", "nightly")
        try repo.git("switch", "-qc", "topic")
        try repo.write("feature", "committed\n")
        try repo.git("add", ".")
        try repo.git("commit", "-qm", "topic")
        let unpublished = BranchCardGitReader.status(cwd: repo.path, base: "nightly", changesBase: "main")
        #expect(unpublished.sync?.ahead == nil && unpublished.ahead == 1, "First push stays reachable without a tracking count")
        try repo.git("tag", "nightly")
        try repo.git("tag", "topic")
        let overview = try await h.service.overview(agentID: h.agent)
        #expect(overview.defaultBase == "nightly" && overview.branch == "topic")
        #expect(overview.commits.map(\.subject) == ["topic"])
        #expect(try await h.list(.branch(base: "nightly")).summary == ["A feature"])
        #expect(try await h.list(.branch(base: nil)).summary == ["A feature"])
        try repo.git("branch", "-D", "nightly")
        let missing = try await h.service.overview(agentID: h.agent)
        #expect(missing.defaultBase == nil && missing.defaultScope == .uncommitted && missing.pullRequest == nil)
    }

    @Test func projectBaseUsesWorkingTreeEvenWithReleaseHistoryAndManualCompareIsTransient() async throws {
        let repo = try ChangesRepo()
        let h = try ChangesHarness(repo: repo, worktreeBase: "origin/nightly", isWorktree: true)
        defer { for url in [repo.url, h.directory] { try? FileManager.default.removeItem(at: url) } }
        try repo.git("branch", "master")
        try repo.git("switch", "-qc", "nightly")
        try repo.git("update-ref", "refs/remotes/origin/nightly", "HEAD")
        try repo.write("release", "committed\n")
        try repo.git("add", "release")
        try repo.git("commit", "-qm", "release")
        try repo.write("scratch", "not tracked\n")
        let before = try repo.state()
        let overview = try await h.service.overview(agentID: h.agent)
        #expect(overview.defaultScope == .uncommitted && overview.pullRequest == nil)
        #expect(try await h.list(overview.defaultScope).summary == ["A scratch"])
        await #expect(throws: ChangesError.self) { _ = try await h.list(.pullRequest) }
        #expect(try await h.list(.branch(base: "master")).summary == ["A release", "A scratch"])
        #expect(try await h.service.overview(agentID: h.agent).defaultScope == .uncommitted)
        try repo.expectUnchanged(since: before)
        try repo.git("switch", "-qc", "topic")
        #expect(try await h.service.overview(agentID: h.agent).defaultScope == .branch(base: nil))
        try repo.git("update-ref", "-d", "refs/remotes/origin/nightly")
        let missing = try await h.service.overview(agentID: h.agent)
        #expect(missing.defaultScope == .uncommitted && missing.defaultBase == nil)
        #expect(try await h.list(.branch(base: "master")).summary == ["A release", "A scratch"])
    }

    /// `git add` refuses a repository with no commit and would take the whole project's Changes and Undo with it.
    @Test func aNewRepositoryWithNoCommitIsLeftOutUntilItHasOne() async throws {
        let repo = try ChangesRepo(files: ["a.txt": "one\n"])
        let h = try ChangesHarness(repo: repo)
        defer { for url in [repo.url, h.directory] { try? FileManager.default.removeItem(at: url) } }
        h.service.turnStarted(agentID: h.agent)
        await ChangesTurnTests.drain(h.service, h.agent)
        try repo.write("a.txt", "one\ntwo\n")
        try repo.write("sub/new.txt", "new\n")
        let sub = repo.url.appendingPathComponent("sub")
        try ShepherdTestSupport.git(["init", "-q"], in: sub)
        h.service.turnSettled(agentID: h.agent)
        await ChangesTurnTests.drain(h.service, h.agent)

        let turn = try #require(h.service.turns(agentID: h.agent).last)
        #expect(turn.state == .ready && turn.files.map(\.path) == ["a.txt"])
        let list = try await h.list(.uncommitted)
        #expect(list.summary == ["M a.txt"] && list.skipped == ["sub/"])

        try ShepherdTestSupport.git(["add", "."], in: sub)
        try ShepherdTestSupport.git(["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "first"], in: sub)
        let later = try await h.list(.uncommitted)
        #expect(later.summary == ["A sub", "M a.txt"] && later.skipped.isEmpty)
    }

    /// `sub/` is older than the turn that commits inside it: left out at its start, or (once the turn
    /// stages something of the project's too) recorded as files and then as a repository.
    @Test(arguments: [true, false])
    func undoKeepsAFolderThatBecameARepositoryDuringTheTurn(initializedBefore: Bool) async throws {
        let repo = try ChangesRepo(files: ["a.txt": "one\n"])
        let h = try ChangesHarness(repo: repo)
        defer { for url in [repo.url, h.directory] { try? FileManager.default.removeItem(at: url) } }
        try repo.write("sub/old.txt", "old\n")
        let sub = repo.url.appendingPathComponent("sub")
        if initializedBefore { try ShepherdTestSupport.git(["init", "-q"], in: sub) }
        h.service.turnStarted(agentID: h.agent)
        await ChangesTurnTests.drain(h.service, h.agent)
        try repo.write("a.txt", "one\ntwo\n")
        if !initializedBefore { try ShepherdTestSupport.git(["init", "-q"], in: sub) }
        try ShepherdTestSupport.git(["add", "."], in: sub)
        try ShepherdTestSupport.git(["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "first"], in: sub)
        try repo.git("add", "a.txt")
        h.service.turnSettled(agentID: h.agent)
        await ChangesTurnTests.drain(h.service, h.agent)

        let turn = try #require(h.service.turns(agentID: h.agent).last)
        #expect(turn.files.map(\.path) == ["a.txt"])
        _ = try await h.service.undoTurn(agentID: h.agent, turnID: turn.id)

        #expect(repo.read("a.txt") == "one\n")
        #expect(repo.read("sub/old.txt") == "old\n")
        #expect(FileManager.default.fileExists(atPath: sub.appendingPathComponent(".git").path))
    }

    /// The start records nothing under `svc/`, only that `svc/api/` was left out of it.
    @Test func undoKeepsAFolderThatHeldSomethingLeftOut() async throws {
        let repo = try ChangesRepo(files: ["a.txt": "one\n"])
        let h = try ChangesHarness(repo: repo)
        defer { for url in [repo.url, h.directory] { try? FileManager.default.removeItem(at: url) } }
        try repo.write("svc/api/old.txt", "old\n")
        let svc = repo.url.appendingPathComponent("svc")
        let api = svc.appendingPathComponent("api")
        try ShepherdTestSupport.git(["init", "-q"], in: api)
        h.service.turnStarted(agentID: h.agent)
        await ChangesTurnTests.drain(h.service, h.agent)
        try repo.write("a.txt", "one\ntwo\n")
        try FileManager.default.removeItem(at: api.appendingPathComponent(".git"))
        try ShepherdTestSupport.git(["init", "-q"], in: svc)
        try ShepherdTestSupport.git(["add", "."], in: svc)
        try ShepherdTestSupport.git(["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "first"], in: svc)
        h.service.turnSettled(agentID: h.agent)
        await ChangesTurnTests.drain(h.service, h.agent)

        let turn = try #require(h.service.turns(agentID: h.agent).last)
        #expect(turn.files.map(\.path) == ["a.txt"])
        _ = try await h.service.undoTurn(agentID: h.agent, turnID: turn.id)

        #expect(repo.read("a.txt") == "one\n")
        #expect(repo.read("svc/api/old.txt") == "old\n")
    }

    /// Git LFS is a required filter the person's PATH has and the background host's lacks.
    @Test func aRequiredFilterOnThePersonsPathRunsForSnapshotsRestoresAndDiffs() throws {
        let repo = try ChangesRepo(files: [".gitattributes": "*.bin filter=fake\n", "image.bin": "pixels\n"])
        let h = try ChangesHarness(repo: repo)
        let bin = try makeScratchDirectory("bin")
        defer { for url in [repo.url, h.directory, bin] { try? FileManager.default.removeItem(at: url) } }
        let tool = bin.appendingPathComponent("shepherd-fake-filter")
        try "#!/bin/sh\nexec /bin/cat\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        for (key, value) in [("clean", "shepherd-fake-filter"), ("smudge", "shepherd-fake-filter"), ("required", "true")] {
            try repo.git("config", "filter.fake.\(key)", value)
        }
        try repo.write("image.bin", "more pixels\n")
        // Newer than any index, so `write-tree` always rereads it through the filter, not only within the same second.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 3600)],
                                              ofItemAtPath: repo.url.appendingPathComponent("image.bin").path)

        try LoginShell.$suppliedPath.withValue(bin.path + ":/usr/bin:/bin") {
            let repository = try h.service.repository(repo.path)
            let tree = try h.service.snapshot(repository).tree
            #expect(try GitDiff.load(cwd: repo.path, reference: nil).map(\.displayPath) == ["image.bin"])
            try repo.write("image.bin", "other\n")
            try h.service.restoreFiles(repository, from: tree, paths: ["image.bin"])
        }

        #expect(repo.read("image.bin") == "more pixels\n")
    }

    @Test func cachedLargeDiffKeepsDisplayedContentAndIncompleteFlag() async throws {
        let repo = try ChangesRepo(files: ["large.txt": "before\n"])
        let h = try ChangesHarness(repo: repo)
        defer {
            try? FileManager.default.removeItem(at: repo.url)
            try? FileManager.default.removeItem(at: h.directory)
        }
        try repo.write("large.txt", (0..<(ChangesLimits.fileLines + 10)).map { "line \($0)\n" }.joined())
        let before = try repo.state()
        let list = try await h.list(.uncommitted)
        let first = try await h.service.file(agentID: h.agent, revision: list.revision, path: "large.txt", options: .init(fullFiles: true))
        let cached = try await h.service.file(agentID: h.agent, revision: list.revision, path: "large.txt", options: .init(fullFiles: true))
        #expect(first.truncated && cached.truncated)
        #expect(first == cached)
        #expect(cached.file.hunks.reduce(0) { $0 + $1.lines.count } == ChangesLimits.fileLines)
        try repo.expectUnchanged(since: before)
    }

    /// Working tree, index and HEAD: each scope sees its own part of the changes, untracked files
    /// count, ignored ones don't — and reading them touches nothing the user owns (loose objects
    /// in `.git/objects` are the only trace).
    @Test func scopesSplitTheWorkingTreeAndLeaveTheRepositoryAlone() async throws {
        let repo = try ChangesRepo(files: ["a.txt": "one\ntwo\n", "b.txt": "bee\n", "c.txt": "a file that moves\nwith its lines\n",
                                          "dir/d.txt": "dee\n", ".gitignore": "*.log\n"])
        try repo.write("executable", "#!/bin/sh\nexit 0\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: repo.url.appendingPathComponent("executable").path)
        try FileManager.default.createSymbolicLink(atPath: repo.url.appendingPathComponent("link").path, withDestinationPath: "a.txt")
        try repo.git("add", "executable", "link")
        try repo.git("commit", "-qm", "executable and symlink")
        // A stash entry, to prove it survives.
        try repo.write("a.txt", "stashed\n")
        try repo.git("stash")
        try repo.write("a.txt", "one\n2\n")
        try repo.remove("b.txt")
        try repo.move("c.txt", "e.txt")
        try repo.write("new.txt", "new\n")
        try repo.write("debug.log", "ignored\n")
        try repo.write("dir/d.txt", "dee staged\n")
        try repo.git("add", "dir/d.txt")
        let before = try repo.state()
        let h = try ChangesHarness(repo: repo)

        let uncommitted = try await h.list(.uncommitted)
        #expect(uncommitted.summary == ["A new.txt", "D b.txt", "M a.txt", "M dir/d.txt", "R c.txt→e.txt"])
        #expect(uncommitted.comparison.head == "Working tree" && uncommitted.comparison.base == "HEAD")
        #expect(uncommitted.files.first { $0.path == "a.txt" }.map { "+\($0.added) −\($0.removed)" } == "+1 −1")
        #expect(try await h.list(.staged).summary == ["M dir/d.txt"])
        #expect(try await h.list(.unstaged).summary == ["A new.txt", "D b.txt", "M a.txt", "R c.txt→e.txt"])

        let overview = try await h.service.overview(agentID: h.agent)
        #expect(overview.repository.map { ($0 as NSString).resolvingSymlinksInPath } == (repo.path as NSString).resolvingSymlinksInPath)
        #expect(overview.branch == "main" && overview.defaultScope == .uncommitted)
        #expect(overview.entries.first { $0.scope == .uncommitted }?.files == 5)
        #expect(overview.entries.first { $0.scope == .lastTurn }?.unavailable == "No turn yet.")
        #expect(overview.entries.first { $0.scope == .pullRequest }?.unavailable != nil, "no gh here")

        let a = try await h.service.file(agentID: h.agent, revision: uncommitted.revision, path: "a.txt")
        #expect(a.file.hunks.flatMap(\.lines).map { "\($0.kind.reviewMarker)\($0.text)" } == [" one", "-two", "+2"])
        _ = try await h.service.patch(agentID: h.agent, revision: uncommitted.revision)
        _ = try await h.service.diffs(agentID: h.agent, revision: uncommitted.revision)

        try repo.expectUnchanged(since: before)
    }

    @Test(arguments: [false, true])
    func snapshotsFollowNewlyTrackedIgnoredFilesAndBranchSwitches(switchBranch: Bool) async throws {
        let repo = try ChangesRepo(files: [".gitignore": "*.log\n"])
        let h = try ChangesHarness(repo: repo)
        #expect(try await h.list(.uncommitted).files.isEmpty)
        if switchBranch { try repo.git("switch", "-qc", "tracks-log") }
        try repo.write("tracked.log", "committed\n")
        try repo.git("add", "-f", "tracked.log")
        try repo.git("commit", "-qm", "track ignored file")
        if switchBranch {
            try repo.git("switch", "-q", "main")
            #expect(try await h.list(.uncommitted).files.isEmpty)
            try repo.git("switch", "-q", "tracks-log")
        }
        try repo.write("tracked.log", "working edit\n")
        try repo.write("ignored.log", "never tracked\n")
        let before = try repo.state()

        let list = try await h.list(.uncommitted)

        #expect(list.summary == ["M tracked.log"])
        let file = try await h.service.file(agentID: h.agent, revision: list.revision, path: "tracked.log")
        #expect(file.file.hunks.flatMap(\.lines).filter { $0.kind == .added }.map(\.text) == ["working edit"])
        try repo.expectUnchanged(since: before)
        // A removed ignored path must stop being privately tracked too.
        try repo.git("rm", "--cached", "tracked.log")
        try repo.git("commit", "-qm", "stop tracking log")
        #expect(try await h.list(.uncommitted).files.isEmpty)
    }

    /// A file's hunks come from the revision its list was made from, whatever changed since; the
    /// options hide whitespace changes and load the whole file.
    @Test func aFilesHunksBelongToItsListAndFollowTheOptions() async throws {
        let body = (1...30).map { "line \($0)" }.joined(separator: "\n") + "\n"
        let repo = try ChangesRepo(files: ["long.txt": body, "spaces.txt": "let x = 1\n"])
        try repo.write("long.txt", body.replacingOccurrences(of: "line 15\n", with: "line fifteen\n"))
        try repo.write("spaces.txt", "let  x = 1\n")
        let h = try ChangesHarness(repo: repo)
        let list = try await h.list(.uncommitted)

        try repo.write("long.txt", "rewritten\n")
        let long = try await h.service.file(agentID: h.agent, revision: list.revision, path: "long.txt")
        #expect(long.file.hunks.flatMap(\.lines).filter { $0.kind != .context }.map(\.text) == ["line 15", "line fifteen"])
        #expect(long.file.hunks.flatMap(\.lines).count == 8, "three lines of context either side")
        let full = try await h.service.file(agentID: h.agent, revision: list.revision, path: "long.txt", options: ChangesOptions(fullFiles: true))
        #expect(full.file.hunks.flatMap(\.lines).count == 31)

        let spaces = try await h.service.file(agentID: h.agent, revision: list.revision, path: "spaces.txt",
                                              options: ChangesOptions(ignoreWhitespace: true))
        #expect(spaces.file.hunks.isEmpty)
        // A file whose only changes are whitespace leaves the list while they are hidden.
        let hidden = try await h.list(.uncommitted, ChangesOptions(ignoreWhitespace: true))
        #expect(hidden.summary == ["M long.txt"])

        let words = DiffWords.changes(in: long.file)
        #expect(words.count == 2, "the changed line and its replacement pair")
    }

    /// Branch compares the working tree with its merge base; Commits takes one commit or a range;
    /// the overview lists the branch's commits and opens a worktree agent on Branch.
    @Test func branchAndCommitsCompareAgainstTheirBases() async throws {
        let repo = try ChangesRepo(files: ["shared.txt": "base\n"])
        try repo.git("checkout", "-q", "-b", "agent/refund-events")
        try repo.write("refund.go", "package ledger\n")
        try repo.git("add", "."); try repo.git("commit", "-qm", "Codec for outbox payloads")
        try repo.write("outbox.go", "package ledger\n")
        try repo.git("add", "."); try repo.git("commit", "-qm", "Emit refund events")
        try repo.git("checkout", "-q", "main")
        try repo.write("main-only.txt", "later on main\n")
        try repo.git("add", "."); try repo.git("commit", "-qm", "Main moves on")
        try repo.git("checkout", "-q", "agent/refund-events")
        try repo.write("draft.go", "package ledger // uncommitted\n")
        let h = try ChangesHarness(repo: repo, worktreeBase: "main", isWorktree: true)

        let branch = try await h.list(.branch(base: nil))
        #expect(branch.summary == ["A draft.go", "A outbox.go", "A refund.go"], "main's own commit is not the branch's")
        let mergeBase = try repo.git("merge-base", "main", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(branch.comparison.mergeBase == String(mergeBase.prefix(7)))
        #expect(branch.comparison.head == "agent/refund-events" && branch.title == "Branch · vs main")

        let overview = try await h.service.overview(agentID: h.agent)
        #expect(overview.defaultScope == .branch(base: nil) && overview.defaultBase == "main")
        #expect(overview.commits.map(\.subject) == ["Emit refund events", "Codec for outbox payloads"])
        #expect(overview.commitsBase == "main")
        let newest = try #require(overview.commits.first), oldest = try #require(overview.commits.last)
        #expect(try await h.list(.commits(first: newest.id, last: newest.id)).summary == ["A outbox.go"])
        #expect(try await h.list(.commits(first: oldest.id, last: newest.id)).summary == ["A outbox.go", "A refund.go"])

        await #expect(throws: ChangesError.self) { _ = try await h.list(.branch(base: "--output=/tmp/x")) }
        await #expect(throws: ChangesError.self) { _ = try await h.list(.commits(first: "nope", last: "nope")) }
    }

    /// The base picker: every branch, the default base, recents first once picked, and branches
    /// checked out in another worktree tagged with it.
    @Test func theBasePickerListsBranchesWorktreesAndRecents() async throws {
        let repo = try ChangesRepo()
        try repo.git("branch", "feat/ledger-v2")
        let worktree = try makeScratchDirectory("wt")
        try FileManager.default.removeItem(at: worktree)
        try repo.git("worktree", "add", "-q", "-b", "agent/retry-plan", worktree.path)
        try repo.git("checkout", "-q", "-b", "agent/refund-events")
        let h = try ChangesHarness(repo: repo)

        let branches = try await h.service.branches(agentID: h.agent)
        #expect(branches.defaultBase == "main")
        #expect(Set(branches.branches.map(\.name)) == ["main", "feat/ledger-v2", "agent/retry-plan", "agent/refund-events"])
        let retry = try #require(branches.branches.first { $0.name == "agent/retry-plan" })
        #expect(retry.worktree.map { ($0 as NSString).resolvingSymlinksInPath } == (worktree.path as NSString).resolvingSymlinksInPath)
        #expect(branches.branches.first { $0.isCurrent }?.name == "agent/refund-events")
        #expect(branches.recents.isEmpty)

        _ = try await h.list(.branch(base: "feat/ledger-v2"))
        #expect(try await h.service.branches(agentID: h.agent).recents == ["feat/ledger-v2"])
    }

    @Test(arguments: ["{", #"{"truncated":"#, #"{"/tmp/acme":["topic","main",null],"/tmp/docs":["main"]}"#])
    func damagedRecentsLeaveBranchesAndComparisonsUsableUntilRepaired(_ text: String) async throws {
        let repo = try ChangesRepo()
        try repo.git("checkout", "-q", "-b", "feat/ledger-v2")
        let remote = try RemoteHost()
        defer { remote.stop() }
        let space = Fixture.space("acme", path: repo.path)
        let worker = Fixture.agent(in: space)
        try await remote.host.seed(Fixture.workspace([worker], space: space))
        let client = try await remote.typed()
        defer { client.disconnect() }
        let agent = worker.agent.id
        let base = RemoteAgentQuery.changesList(scope: .branch(base: "feat/ledger-v2"), options: .init())
        _ = try await client.agentQuery(agentID: agent, query: base)
        try repo.write("README.md", "# changes\n")

        let url = remote.server.changes.directory.appendingPathComponent("bases.json")
        let damaged = Data(text.utf8)
        try damaged.write(to: url, options: .atomic)

        func expectDamage(_ listed: ChangesBranches) throws {
            #expect(Set(listed.branches.map(\.name)) == ["main", "feat/ledger-v2"])
            #expect(listed.recents.isEmpty)
            let problem = try #require(listed.recentsProblem)
            #expect(problem.contains("host Mac") && problem.contains(url.path))
            #expect(problem.contains("move or delete"))
        }
        await #expect(throws: Never.self) {
            guard case .changesBranches(let listed) = try await client.agentQuery(agentID: agent, query: .changesBranches()) else {
                Issue.record("Expected the thread's branch list"); return
            }
            try expectDamage(listed)
        }
        await #expect(throws: Never.self) {
            guard case .changesList(let listed) = try await client.agentQuery(agentID: agent, query: base) else {
                Issue.record("The explicit comparison should still work"); return
            }
            #expect(listed.comparison.base == "feat/ledger-v2")
            #expect(listed.files.map(\.id) == ["README.md"])
        }
        #expect(try Data(contentsOf: url) == damaged)
        await #expect(throws: Never.self) {
            try await expectDamage(client.creationBranches(spaceID: space.id))
        }
        guard case .changesList = try await client.agentQuery(agentID: agent,
                                                              query: .changesList(scope: .branch(base: nil), options: .init())) else {
            Issue.record("The default comparison should still work"); return
        }
        #expect(try Data(contentsOf: url) == damaged)

        try FileManager.default.removeItem(at: url)
        let repaired = try await client.creationBranches(spaceID: space.id)
        #expect(repaired.recents.isEmpty && repaired.recentsProblem == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        _ = try await client.agentQuery(agentID: agent, query: base)
        let saved = try await client.creationBranches(spaceID: space.id)
        #expect(saved.recents == ["feat/ledger-v2"] && saved.recentsProblem == nil)
    }

    /// Copy as patch: what the engine hands out applies cleanly to the commit it was made against.
    @Test func aPatchAppliesToAClone() async throws {
        let repo = try ChangesRepo(files: ["a.txt": "one\n", "gone.txt": "bye\n"])
        try repo.write("a.txt", "one\ntwo\n")
        try repo.remove("gone.txt")
        let binary = Data([0, 1, 2, 255, 0, 7])
        try binary.write(to: repo.url.appendingPathComponent("bin.dat"))
        let h = try ChangesHarness(repo: repo)
        let list = try await h.list(.uncommitted)
        let patch = try await h.service.patch(agentID: h.agent, revision: list.revision)

        let clone = try makeScratchDirectory("clone")
        try FileManager.default.removeItem(at: clone)
        try ShepherdTestSupport.git(["clone", "-q", repo.path, clone.path], in: repo.url)
        let patchFile = clone.appendingPathComponent("changes.patch")
        try patch.write(to: patchFile, atomically: true, encoding: .utf8)
        try ShepherdTestSupport.git(["apply", "changes.patch"], in: clone)
        #expect(try String(contentsOf: clone.appendingPathComponent("a.txt"), encoding: .utf8) == "one\ntwo\n")
        #expect(!FileManager.default.fileExists(atPath: clone.appendingPathComponent("gone.txt").path))
        #expect(try Data(contentsOf: clone.appendingPathComponent("bin.dat")) == binary)
    }

    @Test func aDirectoryOutsideGitHasNothingToCompare() async throws {
        let plain = try makeScratchDirectory("plain")
        let h = try ChangesHarness(repo: ChangesRepo())
        let overview = try await h.service.overview(agentID: nil, cwd: plain.path)
        #expect(overview.repository == nil && overview.reason?.contains("not a git repository") == true)
        let error = await #expect(throws: ChangesError.self) { _ = try await h.service.list(agentID: nil, scope: .uncommitted, cwd: plain.path) }
        #expect(error?.code == ChangesError.notARepository)
    }

    #if DEBUG
    /// A file's hunks are cached by the objects they came from: asking again runs no git, and a
    /// list of an unchanged working tree runs only its snapshot, not the diff.
    @Test func repeatedRequestsForUnchangedObjectsRunNoDiffs() async throws {
        let repo = try ChangesRepo(files: ["a.txt": "one\n"])
        try repo.write("a.txt", "one\ntwo\n")
        let h = try ChangesHarness(repo: repo)
        let root = try h.service.repository(repo.path).root
        func runs() -> Int { ChangesGit.runs.withValue { $0[root, default: 0] } }

        let list = try await h.list(.uncommitted)
        let beforeFile = runs()
        _ = try await h.service.file(agentID: h.agent, revision: list.revision, path: "a.txt")
        #expect(runs() - beforeFile == 1, "one git diff")
        let again = runs()
        _ = try await h.service.file(agentID: h.agent, revision: list.revision, path: "a.txt")
        #expect(runs() == again, "cached")

        let snapshot = runs()
        _ = try await h.service.snapshot(h.service.repository(repo.path))
        let snapshotRuns = runs() - snapshot
        let relist = runs()
        let second = try await h.list(.uncommitted)
        #expect(second.revision == list.revision)
        #expect(runs() - relist == snapshotRuns + 1, "the snapshot and HEAD, not the diff")
    }
    #endif

    /// Untracked files too big to hash stay out of snapshots (and out of `.git/objects`).
    @Test func aHugeUntrackedFileStaysOutOfTheSnapshot() async throws {
        let repo = try ChangesRepo()
        let big = repo.url.appendingPathComponent("dump.bin")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(ChangesLimits.untrackedFileBytes + 1))
        try handle.close()
        try repo.write("small.txt", "hi\n")
        let h = try ChangesHarness(repo: repo)
        let list = try await h.list(.uncommitted)
        #expect(list.summary == ["A small.txt"])
        #expect(list.skipped == ["dump.bin"])
    }

    /// The folder an agent's `review_diff` named stays readable over `changes.cwd` after a host restart.
    @Test func aReviewedFolderOutlivesAHostRestart() async throws {
        let own = try ChangesRepo(), reviewed = try ChangesRepo(files: ["acme.txt": "one\n"])
        let first = try ScratchServer.fresh()
        let space = Space(name: "acme-web", path: own.path)
        try await first.server.addSpace(space)
        let pane = LeafPane(cwd: own.path)
        let tab = ShepherdCore.Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        let agent = Agent(name: "review", spaceID: space.id, tabID: tab.id, paneID: pane.id, nameIsFinal: true)
        try await first.server.addAgent(agent, withTab: tab)
        first.server.onReviewRequest = { _, respond in respond(.submitted(text: "ok")) }
        let pi = try ExtensionClient(path: first.socketPath)
        try pi.send(.requestReview(id: 1, agentID: agent.id, cwd: reviewed.path, reference: nil))
        #expect(try await pi.reply() == .reviewResult(id: 1, text: "ok"))
        first.stop(keepFiles: true)

        let host = try ScratchServer(dir: first.dir)
        defer { host.stop() }
        let path = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: path, tokenURL: tokenURL)
        let client = RemoteHostClient(localSocket: path)
        defer { client.disconnect() }
        _ = try await client.connect(host: "", port: 0, token: try String(contentsOf: tokenURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), clientName: "Shepherd")
        guard case .changesOverview = try await client.agentQuery(agentID: agent.id, query: .changesOverview(cwd: reviewed.path)) else {
            Issue.record("expected an overview"); return
        }
    }
}
