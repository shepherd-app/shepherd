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

    @Test func aListSavedWithoutNamesPicksThemUpFromTheNextAnswer() throws {
        let root = try makeScratchDirectory("mlc")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ModelListingCache(directory: root), host = UUID()
        var nameless = Self.listing
        nameless.names = nil
        KnownModels(cache: cache).learn(nameless, of: host)
        cache.flush()
        KnownModels(cache: cache).learn(Self.listing, of: host)
        cache.flush()
        #expect(KnownModels(cache: cache)[host]?.names == ["acme/large": "Acme Large 2"])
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
                                              RemoteProtocol.hostSettingsCapability, RemoteProtocol.harnessAccountsCapability]

    private func host(_ harnesses: [(String, on: Bool, installed: Bool)] = [("claude", true, true)]) -> (FakeConfigClient, SettingsHost) {
        let client = FakeConfigClient()
        client.harnesses = harnesses.map { HostSettings.Harness(id: $0.0, name: $0.0, note: "", on: $0.on, installed: $0.installed) }
        return (client, SettingsHost(id: UUID(), name: "Studio", client: client, capabilities: Self.served))
    }

    @Test func accountsAreReadBeforeTheirPageOpensAndSurviveARelaunch() async throws {
        let root = try makeScratchDirectory("alc")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = AccountListingCache(directory: root.appending(path: "cache")), kept = UUID()
        let (client, host) = host([("pi", true, true), ("claude", true, true), ("codex", true, false), ("muse", false, true)])
        let config = ClientHostConfig()
        // The host's id changes each launch; its saved accounts are under one that doesn't.
        config.keep(in: cache) { _ in kept }
        #expect(config.accounts(on: host, page: .claude) == nil)
        await config.readAccountsAhead(on: host, pi: false)?.value
        #expect(config.accounts(on: host, page: .claude)?.first?.auth == .notSignedIn)
        #expect(client.requests.count == 1, "only a harness that is on, installed and shown from here")
        cache.flush()

        let relaunched = ClientHostConfig(), later = SettingsHost(id: UUID(), name: "Studio", client: client, capabilities: Self.served)
        relaunched.keep(in: cache) { _ in kept }
        #expect(relaunched.accounts(on: later, page: .claude)?.first?.name == "Claude Code", "the page's first frame, before the host answers")
        relaunched.remove(host: later.id)
        cache.flush()
        #expect(relaunched.accounts(on: later, page: .claude) == nil && cache.load(kept) == nil)
        await relaunched.readAccountsAhead(on: later)?.value
        #expect(relaunched.accounts(on: later, page: .providers) != nil, "a Mac added again is read again")
    }

    @Test func aChangeOnTheHostReachesAPageThatIsNotOpen() async {
        let (client, host) = host([("kestrel", true, true)])
        let config = ClientHostConfig(), device = ClientHostConfig()
        await config.readAccountsAhead(on: host)?.value
        #expect(config.kestrel[host.id]?.first?.auth == .notSignedIn)
        await device.perform(.harnessAccount(harness: "kestrel", provider: "openai", action: .signIn), on: host)
        await device.refresh(.kestrel, on: host)
        let elsewhere = device.kestrel[host.id]
        await config.readAccountsAhead(on: host)?.value
        #expect(elsewhere != nil && config.kestrel[host.id] == elsewhere)
        #expect(client.requests.isEmpty == false)
    }

    @Test func readsOfAHostNeverOverlapAndOneMoreFollows() async {
        let (client, host) = host(), config = ClientHostConfig(), gate = SettingsRequestGate()
        client.holdNextRead(gate)
        let first = config.readAccountsAhead(on: host)
        await gate.waitUntilHeld()
        for _ in 0..<5 { config.readAccountsAhead(on: host) }
        #expect(client.requests.count == 1, "each read starts the harness on the Mac")
        await gate.release()
        await first?.value
        #expect(client.requests.count == 2)
    }

    @Test func thePagesOwnReadWinsOverOneThatStartedAhead() async {
        let (client, host) = host([("kestrel", true, true)]), config = ClientHostConfig(), gate = SettingsRequestGate()
        client.holdNextRead(gate)
        let ahead = config.readAccountsAhead(on: host)
        await gate.waitUntilHeld()
        await config.perform(.harnessAccount(harness: "kestrel", provider: "openai", action: .signIn), on: host)
        await config.refresh(.kestrel, on: host)
        let now = config.kestrel[host.id]
        await gate.release()
        await ahead?.value
        #expect(now?.first?.auth == .signedIn && config.kestrel[host.id] == now)
    }

    @Test func aPageLeftBeforeItsAnswerDoesNotStopTheNextRead() async {
        let (client, host) = host(), config = ClientHostConfig(), gate = SettingsRequestGate()
        client.holdNextRead(gate)
        let page = Task { await config.refresh(.claude, on: host) }
        await gate.waitUntilHeld()
        page.cancel()
        await gate.release()
        await page.value
        #expect(config.claude[host.id] == nil)
        await config.readAccountsAhead(on: host)?.value
        #expect(config.claude[host.id] != nil)
    }

    @Test func aHostThatCannotAnswerKeepsTheAccountsItListedBefore() async {
        let (client, host) = host(), config = ClientHostConfig()
        client.refuses = true
        await config.readAccountsAhead(on: host)?.value
        #expect(config.problems[host.id] == nil, "reading ahead never shows a problem")
        client.refuses = false
        await config.refresh(.claude, on: host)
        let rows = config.accounts(on: host, page: .claude)
        client.refuses = true
        await config.refresh(.claude, on: host)
        #expect(rows != nil && config.accounts(on: host, page: .claude) == rows)
    }

    @Test func oneAccountThatCannotBeReadKeepsWhatItSaidAndTheOthersAreSaved() async throws {
        let root = try makeScratchDirectory("alc")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = AccountListingCache(directory: root), (client, host) = host([("codex", true, true)])
        let config = ClientHostConfig()
        config.keep(in: cache)
        func row(_ id: String, _ auth: HostProviderStatus.Auth, problem: String? = nil) -> HostProviderStatus {
            var row = HostProviderStatus(id: id, name: id, badge: "API key", auth: auth)
            row.problem = problem
            return row
        }
        client.codexRows = [row("openai", .signedIn), row("cloud", .apiKey)]
        await config.readAccountsAhead(on: host)?.value
        client.codexRows = [row("openai", .notSignedIn), row("cloud", .notSignedIn, problem: "Can't be read.")]
        await config.readAccountsAhead(on: host)?.value
        cache.flush()
        #expect(cache.load(host.id)?["codex"] == [row("openai", .notSignedIn), row("cloud", .apiKey)])
        #expect(config.codex[host.id]?.last?.problem != nil, "the page still says what is wrong now")
    }
}
