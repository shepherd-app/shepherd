import Foundation
import Testing
import ShepherdCore
@testable import ShepherdRemote

/// The last state of each Mac, kept so a launch draws its threads before the Mac answers (`HostStateCache`).
@Suite("Host state cache")
struct HostStateCacheTests {
    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "hsc-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    }

    private func state(_ names: String...) -> ShepherdState {
        let space = Space(name: "acme-web", path: "/Users/dev/acme-web")
        return ShepherdState(spaces: [space], agents: names.map { Agent(name: $0, spaceID: space.id, tabID: TabID()) })
    }

    @Test func aSavedStateComesBackForItsMacAlone() {
        let cache = HostStateCache(directory: folder())
        let one = UUID(), other = UUID()
        let saved = state("Fix checkout", "Plan the migration")
        #expect(cache.save(saved, for: one))
        #expect(cache.load(one) == saved)
        #expect(cache.load(other) == nil)
    }

    @Test func theLatestSaveReplacesTheEarlierOne() {
        let cache = HostStateCache(directory: folder())
        let host = UUID()
        cache.save(state("First"), for: host)
        let latest = state("Second")
        cache.save(latest, for: host)
        #expect(cache.load(host) == latest)
    }

    @Test func forgettingAMacDropsItsState() {
        let cache = HostStateCache(directory: folder())
        let host = UUID()
        cache.save(state("Fix checkout"), for: host)
        cache.forget(host)
        #expect(cache.load(host) == nil)
    }

    @Test func aStatePastTheLimitIsNotKept() {
        let cache = HostStateCache(directory: folder(), limit: 64)
        let host = UUID()
        #expect(!cache.save(state("Fix checkout", "Plan the migration"), for: host))
        #expect(cache.load(host) == nil)
    }

    @Test func anUnreadableOrLaterFileIsNothing() throws {
        let directory = folder()
        let cache = HostStateCache(directory: directory)
        let host = UUID()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: directory.appending(path: host.uuidString + ".json"))
        #expect(cache.load(host) == nil)
        let later = Data(#"{"version":99,"state":{}}"#.utf8)
        try later.write(to: directory.appending(path: host.uuidString + ".json"))
        #expect(cache.load(host) == nil)
    }

    @Test func noDirectoryKeepsNothing() {
        let host = UUID()
        #expect(!HostStateCache.none.save(state("Fix checkout"), for: host))
        #expect(HostStateCache.none.load(host) == nil)
    }
}
