import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdSessions

/// The index files Shepherd keeps for each working tree go once nothing has used them for a week.
@Suite("Changes index sweep", .integrationTimeLimit)
struct ChangesSweepTests {
    private static let day: TimeInterval = 86_400

    private func age(_ url: URL, days: Double) throws {
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-days * Self.day)], ofItemAtPath: url.path)
    }

    @Test func onlyIndexesAndScratchFilesNothingUsesAreRemoved() throws {
        let unused = try ChangesRepo(files: ["a.txt": "unused\n"])
        let used = try ChangesRepo(files: ["a.txt": "used\n"])
        let recent = try ChangesRepo(files: ["a.txt": "recent\n"])
        let directory = try makeScratchDirectory("sweep")
        defer { for url in [unused.url, used.url, recent.url, directory] { try? FileManager.default.removeItem(at: url) } }
        let earlier = ChangesService(directory: directory)
        let tree = try earlier.snapshot(earlier.repository(unused.path)).tree
        for repo in [used, recent] { _ = try earlier.snapshot(earlier.repository(repo.path)) }

        // The next run has only snapshotted `used`.
        let service = ChangesService(directory: directory)
        let index = try Data(contentsOf: unused.url.appendingPathComponent(".git/index"))
        func file(_ repo: ChangesRepo, _ suffix: String = "") throws -> URL {
            service.indexDirectory.appendingPathComponent(try service.repository(repo.path).key + suffix)
        }
        _ = try service.snapshot(service.repository(used.path))
        try age(file(unused), days: 8)
        try age(file(used), days: 8)
        let old = try [file(unused, ".own-A"), file(unused, ".restore-B"), file(used, ".staged"), file(recent, ".lock")]
        let new = try file(recent, ".own-C")
        for url in old + [new] { try Data().write(to: url) }
        for url in old { try age(url, days: 2) }

        service.sweepIndexes()

        #expect(try !FileManager.default.fileExists(atPath: file(unused).path))
        #expect(try FileManager.default.fileExists(atPath: file(used).path))
        #expect(try FileManager.default.fileExists(atPath: file(recent).path))
        #expect(old.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(FileManager.default.fileExists(atPath: new.path))

        #expect(try service.snapshot(service.repository(unused.path)).tree == tree)
        #expect(try Data(contentsOf: unused.url.appendingPathComponent(".git/index")) == index)
    }

    @Test func aRemovedWorktreesIndexGoesAndItsRepositorysStays() throws {
        let repo = try ChangesRepo(files: ["a.txt": "a\n", ".gitignore": "*.log\n"])
        let base = try makeScratchDirectory("sweep")
        defer { for url in [repo.url, base] { try? FileManager.default.removeItem(at: url) } }
        try repo.write("keep.log", "tracked though ignored\n")
        try repo.git("add", "-f", "keep.log")
        try repo.git("commit", "-qm", "keep a log")
        let linked = base.appendingPathComponent("linked", isDirectory: true)
        try repo.git("worktree", "add", "-q", linked.path, "-b", "side")
        let service = ChangesService(directory: base.appendingPathComponent("changes", isDirectory: true))
        let main = try service.repository(repo.path), side = try service.repository(linked.path)
        let tree = try service.snapshot(main).tree
        _ = try service.snapshot(side)
        func kept(_ repository: ChangesService.Repository) -> Bool {
            FileManager.default.fileExists(atPath: service.indexDirectory.appendingPathComponent(repository.key).path)
        }
        try repo.git("worktree", "remove", "--force", linked.path)

        service.sweepIndexes()
        #expect(kept(main) && kept(side), "both were used this week")
        service.sweepIndexes(now: Date().addingTimeInterval(8 * Self.day))
        #expect(!kept(main) && !kept(side))
        // Built again from the person's index, a file git tracks though it is ignored included.
        #expect(try service.snapshot(main).tree == tree)
        #expect(try repo.git("ls-tree", "--name-only", tree).contains("keep.log"))
        #expect(kept(main) && !kept(side))
    }

    @Test func theSweepWaitsForTheCheckoutsLock() async throws {
        let repo = try ChangesRepo(files: ["a.txt": "one\n"])
        let directory = try makeScratchDirectory("sweep")
        defer { for url in [repo.url, directory] { try? FileManager.default.removeItem(at: url) } }
        let earlier = ChangesService(directory: directory)
        let key = try earlier.repository(repo.path).key
        _ = try earlier.snapshot(earlier.repository(repo.path))
        let file = earlier.indexDirectory.appendingPathComponent(key)
        try age(file, days: 8)

        let service = ChangesService(directory: directory)
        let (reached, reach) = AsyncStream<Void>.makeStream()
        service.beforeSweepLock = { _ in reach.yield(()) }
        let holder = DispatchQueue(label: "sweep-test.holder")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await withCheckedContinuation { continuation in
            holder.async {
                let lock = service.indexLock(key)
                lock.lock()
                defer { lock.unlock() }
                continuation.resume()
                release.wait()
            }
        }
        let swept = Task.detached { service.sweepIndexes() }
        var iterator = reached.makeAsyncIterator()
        _ = await iterator.next()
        #expect(FileManager.default.fileExists(atPath: file.path))
        release.signal()
        await swept.value
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
