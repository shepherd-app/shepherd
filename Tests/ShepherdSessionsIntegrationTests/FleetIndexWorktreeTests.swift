import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// The index lets go of the worktrees no thread works in any more.
@Suite("Fleet index worktrees", .integrationTimeLimit)
struct FleetIndexWorktreeTests {
    private struct Setup: @unchecked Sendable {
        let scratch: ScratchServer
        let index: FleetIndexService
        let space: Space
        /// The folders threads work in, as the host would report them.
        let worktrees: Locked<[String]>
        let repo: String

        func folder(_ name: String) -> String { scratch.dir.appendingPathComponent("checkouts/" + name).path }
        func hash(_ name: String) -> FleetHash { FleetHash(of: Data("\(name)\n".utf8)) }

        func on<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T { await scratch.server.queue.testHop(body) }

        func stored() -> Int {
            (try? FileManager.default.contentsOfDirectory(atPath: scratch.dir.appendingPathComponent("index/roots").path).count) ?? 0
        }

        func stop() {
            scratch.server.queue.sync { index.stop() }
            scratch.stop()
        }

        /// A space and two threads' worktrees, indexed; a third folder no thread uses yet.
        static func make() async throws -> Setup {
            let scratch = try ScratchServer()
            for name in ["main", "one", "two", "three"] {
                let folder = scratch.dir.appendingPathComponent("checkouts/" + name, isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("\(name)\n".utf8).write(to: folder.appendingPathComponent("file.txt"))
            }
            let space = Space(name: "acme-web", path: scratch.dir.appendingPathComponent("checkouts/main").path)
            let index = FleetIndexService(queue: scratch.server.queue, directory: scratch.dir.appendingPathComponent("index"))
            let fixture = Setup(scratch: scratch, index: index, space: space,
                                  worktrees: Locked([]), repo: FleetSnapshotProtocol.repoName(key: nil, space: space.id.rawValue))
            fixture.worktrees.withValue { $0 = [fixture.folder("one"), fixture.folder("two")] }
            let worktrees = fixture.worktrees
            await fixture.on {
                index.isCheckout = { _ in true }
                index.host = .init(spaces: { [space] }, worktrees: { worktrees.current.map { (space.id, $0) } })
                index.setActive(true)
            }
            try await eventually("the three checkouts to be indexed") {
                await fixture.on {
                    index.indexes().count == 3 && index.indexes().allSatisfy { $0.stateNow == .ready }
                        && index.localManifest(repo: fixture.repo)?.contains(fixture.hash("two")) == true
                }
            }
            return fixture
        }
    }

    @Test func aDeletedThreadsWorktreeIsDroppedAndNothingIsAdded() async throws {
        let fixture = try await Setup.make()
        defer { fixture.stop() }
        let (index, repo) = (fixture.index, fixture.repo)
        let dropped = try #require(await fixture.on { index.index(at: fixture.folder("two")) })

        await fixture.on {
            fixture.worktrees.withValue { $0 = [fixture.folder("one"), fixture.folder("three")] }
            index.dropUnwanted()
        }

        try await eventually("its index to go") {
            await fixture.on {
                index.index(at: fixture.folder("two")) == nil && index.localManifest(repo: repo)?.contains(fixture.hash("two")) == false
            }
        }
        #expect(await fixture.on { index.indexes().count == 2 && index.index(at: fixture.folder("three")) == nil })
        #expect(await dropped.queue.testHop { dropped.eventStream == nil })
        #expect(fixture.stored() == 2)
    }

    @Test func aWorktreeWantedAgainWhileItsIndexIsErasedIsIndexedAgain() async throws {
        let fixture = try await Setup.make()
        defer { fixture.stop() }
        let index = fixture.index
        let dropped = try #require(await fixture.on { index.index(at: fixture.folder("two")) })

        await fixture.on {
            fixture.worktrees.withValue { $0 = [fixture.folder("one")] }
            index.dropUnwanted()
            fixture.worktrees.withValue { $0 = [fixture.folder("one"), fixture.folder("two")] }
        }

        try await eventually("a new index of it") {
            await fixture.on {
                let now = index.index(at: fixture.folder("two"))
                return now != nil && now !== dropped && now?.stateNow == .ready
            }
        }
    }
}
