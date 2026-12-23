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

@Suite("Saved account listings")
@MainActor
struct AccountListingCacheTests {
    private static let served: Set<String> = [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability,
                                              RemoteProtocol.harnessAccountsCapability]
    private static let claude = [HostSettings.Harness(id: "claude", name: "Claude Code", note: "", on: true, installed: true)]

    @Test func accountsAreReadBeforeTheirPageOpensAndSurviveARelaunch() async throws {
        let root = try makeScratchDirectory("alc")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = AccountListingCache(directory: root.appending(path: "cache")), kept = UUID()
        let client = FakeConfigClient()
        let host = SettingsHost(id: UUID(), name: "Studio", client: client, capabilities: Self.served)
        let config = ClientHostConfig()
        // The host's id changes each launch; its saved accounts are under one that doesn't.
        config.keep(in: cache) { _ in kept }
        #expect(config.accounts(on: host, page: .claude) == nil)
        await config.prefetchAccounts(of: Self.claude + [.init(id: "codex", name: "Codex", note: "", on: true, installed: false),
                                                         .init(id: "muse", name: "Muse Code", note: "", on: false)], on: host)
        #expect(config.accounts(on: host, page: .claude)?.first?.auth == .notSignedIn)
        #expect(client.requests.count == 1, "only a harness that is on and installed")
        await config.prefetchAccounts(of: Self.claude, on: host)
        #expect(client.requests.count == 1, "known already")
        cache.flush()

        let relaunched = ClientHostConfig(), later = SettingsHost(id: UUID(), name: "Studio", client: FakeConfigClient(), capabilities: Self.served)
        relaunched.keep(in: cache) { _ in kept }
        #expect(relaunched.accounts(on: later, page: .claude)?.first?.name == "Claude Code", "the page's first frame, before the host answers")
        relaunched.dropSaved(host: later.id)
        cache.flush()
        #expect(cache.load(kept) == nil)
    }

    @Test func aHostThatCannotAnswerKeepsTheAccountsItListedBefore() async {
        let client = FakeConfigClient(), config = ClientHostConfig()
        let host = SettingsHost(id: UUID(), name: "Studio", client: client, capabilities: Self.served)
        client.refuses = true
        await config.prefetchAccounts(of: Self.claude, on: host)
        #expect(config.problems[host.id] == nil, "reading ahead never shows a problem")
        client.refuses = false
        await config.refresh(.claude, on: host)
        let rows = config.accounts(on: host, page: .claude)
        client.refuses = true
        await config.refresh(.claude, on: host)
        #expect(rows != nil && config.accounts(on: host, page: .claude) == rows)
    }
}
