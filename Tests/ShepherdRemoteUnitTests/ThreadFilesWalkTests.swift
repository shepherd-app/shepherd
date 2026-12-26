import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// Go to's file list: folders read side by side, the same files in the same order as one at a time.
@Suite("Thread files walk", .timeLimit(.minutes(1)))
struct ThreadFilesWalkTests {
    typealias Tree = [String: ThreadFileListing]

    /// The walk as it was, one folder at a time: what the parallel one must return, and the folders it lists.
    static func serial(_ tree: Tree) -> (paths: [String], listed: [String]) {
        var paths: [String] = [], folders = [""], listed: [String] = []
        while !folders.isEmpty, listed.count < 60, paths.count < 2_000 {
            let folder = folders.removeFirst()
            listed.append(folder)
            guard let listing = tree[folder] else { continue }
            for entry in listing.entries where !entry.name.hasPrefix(".") && entry.error == nil {
                let path = folder.isEmpty ? entry.name : folder + "/" + entry.name
                if entry.isDirectory {
                    if entry.name != "node_modules" { folders.append(path) }
                } else if paths.count < 2_000 {
                    paths.append(path)
                }
            }
        }
        return (paths, listed)
    }

    /// A tree `depth` deep: each folder holds `width` folders and `files` files between a hidden entry, a `node_modules` and
    /// an unreadable file. Every seventh folder can't be listed.
    static func tree(width: Int, depth: Int, files: Int) -> Tree {
        var tree: Tree = [:], level = [""], count = 0
        for deep in 0...depth {
            var next: [String] = []
            for folder in level {
                count += 1
                if count % 7 == 0 { continue }
                let names = deep < depth ? (0..<width).map { "d\($0)" } : []
                tree[folder] = ThreadFileListing(entries:
                    ([".git", "node_modules"] + names).map { ThreadFileEntry(name: $0, kind: .directory) }
                    + [ThreadFileEntry(name: ".env", kind: .file), ThreadFileEntry(name: "locked", kind: .file, error: "Permission denied")]
                    + (0..<files).map { ThreadFileEntry(name: "f\($0).swift", kind: .file) })
                next += names.map { folder.isEmpty ? $0 : folder + "/" + $0 }
            }
            level = next
        }
        return tree
    }

    struct Missing: Error {}

    actor Asked {
        var folders: [String] = []
        func add(_ folder: String) { folders.append(folder) }
    }

    @Test(arguments: [(0, 0, 3), (1, 5, 2), (4, 2, 3), (12, 2, 5), (3, 5, 1), (80, 1, 1), (9, 2, 150), (2, 3, 2_100)])
    func theSameFilesInTheSameOrderAsOneAtATimeWhateverAnswersFirst(width: Int, depth: Int, files: Int) async {
        let tree = Self.tree(width: width, depth: depth, files: files)
        let expected = Self.serial(tree)
        for seed in 0..<5 {
            let asked = Asked()
            let paths = await ThreadFilesModel.walk { folder, hidden in
                #expect(!hidden)
                await asked.add(folder)
                // Answers overtake each other.
                let turns = folder.utf8.reduce(seed) { ($0 &* 31 &+ Int($1)) & 0xFFFF } % 23
                for _ in 0..<turns { await Task.yield() }
                guard let listing = tree[folder] else { throw Missing() }
                return listing
            }
            #expect(paths == expected.paths)
            let folders = await asked.folders
            #expect(Set(folders).count == folders.count && folders.count <= 60)
            // Past the file limit a few folders were already asked for; otherwise exactly the same ones are.
            if expected.paths.count < 2_000 {
                #expect(Set(folders) == Set(expected.listed))
            } else {
                #expect(Set(folders).isSuperset(of: expected.listed))
            }
        }
    }

    @Test func sixFoldersAreAskedForAtOnceAndNoMore() async {
        let host = HeldRequests()
        let tree = Self.tree(width: 10, depth: 1, files: 1)
        let walk = Task {
            await ThreadFilesModel.walk { folder, _ in
                try await host.hold(folder)
                guard let listing = tree[folder] else { throw Missing() }
                return listing
            }
        }
        await host.waitUntilHolding(1)
        #expect(await host.asked == [""])
        await host.answer("")
        await host.waitUntilHolding(6)
        #expect(await Set(host.asked) == Set([""] + (0..<6).map { "d\($0)" }))
        // The first one is slow; the rest go on meanwhile, one asked for each one answered.
        for index in 1..<5 {
            await host.answer("d\(index)")
            await host.waitUntilHolding(6)
        }
        for index in [9, 8, 7, 6, 5, 0] { await host.answer("d\(index)") }
        #expect(await walk.value == Self.serial(tree).paths)
        #expect(await host.peak == 6)
        #expect(await host.asked.count == 11)
    }

    @Test func aCancelledWalkAsksForNothingMore() async {
        let host = HeldRequests()
        let tree = Self.tree(width: 30, depth: 1, files: 1)
        let walk = Task {
            await ThreadFilesModel.walk { folder, _ in
                try await host.hold(folder)
                return tree[folder] ?? ThreadFileListing(entries: [])
            }
        }
        await host.waitUntilHolding(1)
        await host.answer("")
        await host.waitUntilHolding(6)
        walk.cancel()
        _ = await walk.value
        #expect(await host.held == 0)
        #expect(await host.asked.count == 7)
    }

    /// Closing Go to frees its requests at once: the client stops waiting for a listing whose task is cancelled.
    @Test func aCancelledListingStopsWaitingForTheHost() async throws {
        let channel = RemotePeerChannelTests.Channel()
        let client = RemoteHostClient(peerChannel: channel, hostID: RemotePeerChannelTests.mini, capabilities: [RemoteProtocol.filesCapability])
        let listing = Task { try await client.listFiles(agentID: AgentID(rawValue: "a"), path: "", showHidden: false) }
        var calls = channel.calls.makeAsyncIterator()
        let (id, _) = try #require(await calls.next())
        listing.cancel()
        await #expect(throws: CancellationError.self) { try await listing.value }
        // The late answer is dropped and the connection stays.
        client.receivePeerAnswer(id: id, reply: .agentResult(id: id, result: .files(ThreadFileListing(entries: []))))
        await client.waitUntilIdle()
        #expect(channel.closed.isEmpty)
    }
}
