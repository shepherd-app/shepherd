import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdRemote
import ShepherdTestKit

@Suite("Saved model listings")
@MainActor
struct ModelListingCacheTests {
    private static let listing = ModelListing(
        models: ["acme/large"], defaultModel: "acme/large", withoutThinking: ["acme/large"], contexts: ["acme/large": "200K"],
        newThreadModels: ["acme/large", "kestrel:acme/small"], enabledHarnesses: ["pi", "kestrel"], failedHarnesses: ["codex"],
        names: ["acme/large": "Acme Large 2"])

    @Test func aRelaunchStartsFromWhatEachMacLastListed() throws {
        let root = try makeScratchDirectory("mlc")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ModelListingCache(directory: root.appending(path: "cache")), host = UUID()
        KnownModels(cache: cache).learn(Self.listing, of: host)
        cache.flush()

        let relaunched = KnownModels(cache: cache)
        #expect(relaunched[host] == Self.listing)
        #expect(relaunched[UUID()] == nil)

        relaunched.forget(host)
        cache.flush()
        #expect(relaunched[host] == nil && KnownModels(cache: cache)[host] == nil)
    }

    @Test func aHarnessThatCouldNotBeReadKeepsTheModelsItListedBefore() {
        let known = KnownModels(), host = UUID()
        known.learn(Self.listing, of: host)
        var failed = Self.listing
        failed.newThreadModels = ["acme/large"]
        failed.failedHarnesses = ["kestrel"]
        known.learn(failed, of: host)
        #expect(known[host] == Self.listing)

        var signedOut = failed
        signedOut.failedHarnesses = nil
        known.learn(signedOut, of: host)
        #expect(known[host] == signedOut, "signed out is an answer")
    }

    @Test func anUnreadableFileIsNothing() throws {
        let root = try makeScratchDirectory("mlc")
        defer { try? FileManager.default.removeItem(at: root) }
        let host = UUID()
        try Data("{\"version\":99}".utf8).write(to: root.appending(path: host.uuidString + ".json"))
        #expect(KnownModels(cache: ModelListingCache(directory: root))[host] == nil)
    }
}
