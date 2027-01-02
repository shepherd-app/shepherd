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

    @Test func onlyAFreshMuseLogoutPromptsForSignIn() throws {
        let root = try makeScratchDirectory("muse-listing")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ModelListingCache(directory: root), host = UUID()
        let known = KnownModels(cache: cache)
        let current = "muse:meta/muse-spark-1.3"
        var answer = ModelListing(models: [], defaultModel: nil, newThreadModels: [],
                                  enabledHarnesses: ["muse"], museEmptyReason: .loggedOut)
        let fresh = known.learn(answer, of: host)
        cache.flush()
        #expect(HarnessModelPicker(listing: fresh.forRunningThread(current: current)).rail().last?.signIn == true)
        for cached in [known[host], KnownModels(cache: cache)[host]] {
            let previous = try #require(cached)
            #expect(HarnessModelPicker(listing: previous.forNewThreads).rail().last?.signIn == false)
        }
        answer.failedHarnesses = ["muse"]
        let failed = known.learn(answer, of: host)
        let picker = HarnessModelPicker(listing: failed.forRunningThread(current: current))
        #expect(picker.failedBeside(.muse) && picker.rail().last?.signIn == false)
        #expect(picker.sections(tab: .harness(.muse), current: current).first?.rows.first?.isCurrent == true)
        #expect(failed.forNewThreads.models.isEmpty)
        answer.failedHarnesses = nil
        answer.museEmptyReason = .rejected
        #expect(!HarnessModelPicker(listing: answer.forRunningThread(current: current)).offersModels(.muse))
        answer.museEmptyReason = nil
        answer.enabledHarnesses = []
        #expect(!HarnessModelPicker(listing: answer.forRunningThread(current: current)).offersModels(.muse))
        cache.flush()
    }

    @Test func aHarnessThatCouldNotBeReadKeepsTheModelsItListedBefore() {
        let known = KnownModels(), host = UUID()
        known.learn(Self.listing, of: host)
        var failed = Self.listing
        failed.newThreadModels = ["acme/large"]
        failed.failedHarnesses = ["kestrel"]
        var said = Self.listing
        said.failedHarnesses = ["kestrel"]
        #expect(known.learn(failed, of: host) == said, "the models stay, and so does the failure")
        #expect(known[host] == said)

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

    @Test func aPiThatCouldNotBeReadKeepsItsModelsBesideTheOthersNewOnes() {
        let known = KnownModels(), host = UUID()
        known.learn(Self.listing, of: host)
        let failed = ModelListing(models: [], defaultModel: "kestrel:acme/next", newThreadModels: ["kestrel:acme/next"],
                                  enabledHarnesses: ["pi", "kestrel"], failedHarnesses: ["pi"])
        let kept = known.learn(failed, of: host)
        #expect(kept.models == ["acme/large"])
        #expect(kept.newThreadModels == ["acme/large", "kestrel:acme/next"])
        #expect(kept.defaultModel == "acme/large" && kept.contexts == ["acme/large": "200K"])
        #expect(kept.withoutThinking == ["acme/large"] && kept.names == ["acme/large": "Acme Large 2"])
        #expect(known.learn(failed, of: host) == kept, "reading it again changes nothing")

        let off = ModelListing(models: [], defaultModel: nil, newThreadModels: [], enabledHarnesses: ["kestrel"], failedHarnesses: ["pi"])
        #expect(known.learn(off, of: host) == off, "a harness switched off keeps nothing")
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

    @Test func claudeRecheckSupersedesAnOlderFailureWithoutSigningIn() async throws {
        let (client, host) = host()
        let config = ClientHostConfig(), gate = SettingsRequestGate()
        var row = HostProviderStatus(id: "subscription", name: "Claude", badge: "Subscription", auth: .expired)
        client.claudeRows = [row]
        await config.refresh(.claude, on: host)
        #expect(config.claude[host.id]?.first?.auth == .expired)

        // Older hosts used expired for this specific CLI error.
        row.problem = "Couldn’t check the Claude Code sign-in."
        client.claudeRows = [row]
        await config.refresh(.claude, on: host)
        let failed = try #require(config.claude[host.id]?.first)
        #expect(failed.auth == .checkFailed && !failed.isSignedIn)
        #expect(HostInventoryPresentation.subscriptionLine(failed) == "Check failed")
        let data = try JSONEncoder().encode(failed)
        struct Legacy: Decodable { let auth: String }
        #expect(try JSONDecoder().decode(Legacy.self, from: data).auth == "notSignedIn")
        #expect(try JSONDecoder().decode(HostProviderStatus.self, from: data) == failed)

        client.claudeRows = [failed]
        client.holdNextRead(gate)
        let older = Task { await config.refresh(.claude, on: host) }
        await gate.waitUntilHeld()
        row.auth = .signedIn
        row.problem = nil
        client.claudeRows = [row]
        await config.refresh(.claude, on: host)
        await gate.release()
        await older.value
        #expect(config.accounts(on: host, page: .claude) == [row])
        #expect(client.configRequests.isEmpty)
    }

    @Test func failedSettingsPreflightInvalidatesMuseUnlessANewerPageReadWon() async throws {
        let (client, host) = host([("muse", true, true)])
        let config = ClientHostConfig()
        var row = HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .signedIn,
                                     detail: "Fixture", usage: [.init(name: "Week", usedPercent: 15)])
        row.usageObservedAt = 123
        client.museRows = [row]
        await config.readAccountsAhead(on: host)?.value
        #expect(config.muse[host.id] == [row])
        client.beforeSettings = { throw RemoteHostClientError.timeout }
        await config.readAccountsAhead(on: host)?.value
        let failed = try #require(config.muse[host.id]?.first)
        #expect(failed.auth == .checkFailed && !failed.isSignedIn && failed.problem != nil)
        #expect(failed.usage == nil && failed.usageObservedAt == nil && failed.detail == nil)

        let gate = SettingsRequestGate()
        client.beforeSettings = {
            await gate.hold()
            throw RemoteHostClientError.timeout
        }
        let older = config.readAccountsAhead(on: host)
        await gate.waitUntilHeld()
        await config.refresh(.muse, on: host)
        await gate.release()
        await older?.value
        #expect(config.muse[host.id] == [row])
        #expect(client.configRequests.isEmpty)
    }

    @Test func museRequiresALiveCheckAndCanRecoverWithoutSigningIn() async throws {
        let root = try makeScratchDirectory("muse-cache")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = AccountListingCache(directory: root)
        let (client, host) = host([("muse", true, true)])
        let config = ClientHostConfig()
        config.keep(in: cache)
        let signed = HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .signedIn)
        let key = HostProviderStatus(id: "meta-api", name: "Meta", badge: "API key", auth: .apiKey)
        client.museRows = [signed, key]
        await config.readAccountsAhead(on: host)?.value
        #expect(config.accounts(on: host, page: .muse) == [signed, key])
        cache.flush()
        let fresh = ClientHostConfig()
        fresh.keep(in: cache)
        #expect(fresh.accounts(on: host, page: .muse) == nil)
        var legacy = signed
        legacy.auth = .notSignedIn
        legacy.problem = "Unable to check."
        client.museRows = [legacy, key]
        await config.refresh(.muse, on: host)
        #expect(config.muse[host.id]?.map(\.auth) == [.checkFailed, .apiKey])
        client.refuses = true
        await config.refresh(.muse, on: host)
        #expect(config.accounts(on: host, page: .muse) == nil && config.problems[host.id] != nil)
        client.refuses = false
        client.museRows = [signed, key]
        await config.refresh(.muse, on: host)
        #expect(config.muse[host.id] == [signed, key] && config.problems[host.id] == nil)
        cache.flush()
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

    @Test func aHostThatCannotAnswerKeepsTheKestrelAccountsItListedBefore() async {
        let (client, host) = host(), config = ClientHostConfig()
        client.refuses = true
        await config.readAccountsAhead(on: host)?.value
        #expect(config.problems[host.id] == nil, "reading ahead never shows a problem")
        client.refuses = false
        await config.refresh(.kestrel, on: host)
        let rows = config.accounts(on: host, page: .kestrel)
        client.refuses = true
        await config.refresh(.kestrel, on: host)
        #expect(rows != nil && config.accounts(on: host, page: .kestrel) == rows)
    }

    @Test func claudeInventoryFailuresReplaceStaleActionsUntilAReadSucceeds() async throws {
        let (client, target) = host(), (other, another) = host()
        let config = ClientHostConfig()
        await config.refresh(.claude, on: another)
        let untouched = try #require(config.claude[another.id])
        await config.refresh(.kestrel, on: target)
        let kestrel = try #require(config.kestrel[target.id])
        for signedIn in [true, false] {
            let rows = [
                HostProviderStatus(id: "subscription", name: "Claude", badge: "Subscription",
                                   auth: signedIn ? .signedIn : .notSignedIn, detail: "old",
                                   usage: [.init(name: "Week", usedPercent: 15)]),
                HostProviderStatus(id: "api-key", name: "Anthropic", badge: "API key", auth: signedIn ? .apiKey : .notSignedIn)
            ]
            client.claudeRows = rows
            await config.refresh(.claude, on: target)
            for wrongType in [true, false] {
                #expect(config.accounts(on: target, page: .claude) == rows)
                client.wrongClaudeInventory = wrongType
                client.refuses = !wrongType
                await config.refresh(.claude, on: target)
                let failed = try #require(config.accounts(on: target, page: .claude))
                #expect(failed.map(\.auth) == [.checkFailed, .checkFailed])
                #expect(failed.allSatisfy { $0.problem != nil && $0.usage == nil && $0.detail == nil })
                #expect(HostInventoryPresentation.providerPage(failed).addableKeys.isEmpty)
                #expect(config.claude[another.id] == untouched && config.kestrel[target.id] == kestrel)
                client.wrongClaudeInventory = false
                client.refuses = false
                if wrongType { await config.refresh(.claude, on: target) }
                else { await config.readAccountsAhead(on: target)?.value }
                #expect(config.accounts(on: target, page: .claude) == rows && config.problems[target.id] == nil)
            }
        }
        #expect(client.configRequests.isEmpty && other.configRequests.isEmpty)
    }

    @Test func staleClaudeInventoryErrorsCannotReplaceNewerSuccess() async throws {
        let (client, target) = host()
        let config = ClientHostConfig(), gate = SettingsRequestGate()
        client.wrongClaudeInventory = true
        client.holdNextRead(gate)
        let stale = Task { await config.refresh(.claude, on: target) }
        await gate.waitUntilHeld()
        client.wrongClaudeInventory = false
        await config.refresh(.claude, on: target)
        let latest = try #require(config.claude[target.id])
        await gate.release()
        await stale.value
        #expect(config.claude[target.id] == latest && config.problems[target.id] == nil)
        client.wrongClaudeInventory = true
        await config.readAccountsAhead(on: target)?.value
        #expect(config.claude[target.id]?.first?.auth == .checkFailed)
        client.wrongClaudeInventory = false
        await config.readAccountsAhead(on: target)?.value
        #expect(config.claude[target.id] == latest)
    }

    @Test func aPagesFailedReadStopsBeingSaidOnceThePageIsReadAgain() async {
        let (client, host) = host(), config = ClientHostConfig()
        await config.refresh(.kestrel, on: host)
        await config.refresh(.claude, on: host)
        client.refuses = true
        await config.refresh(.claude, on: host)
        #expect(config.problems[host.id] != nil)
        client.refuses = false
        await config.refresh(.kestrel, on: host)
        #expect(config.problems[host.id] != nil, "another page's read says nothing about this one")
        await config.refresh(.claude, on: host)
        #expect(config.problems[host.id] == nil)

        // What a tap was refused stays until it is dismissed.
        client.drops = true
        await config.perform(.harnessAccount(harness: "claude", provider: "subscription", action: .signIn), on: host)
        let refused = config.problems[host.id]
        await config.refresh(.claude, on: host)
        #expect(refused != nil && config.problems[host.id] == refused)

        // A tap refused in the words a failed read used is still the tap's.
        client.drops = false
        client.refuses = true
        await config.refresh(.claude, on: host)
        await config.perform(.harnessAccount(harness: "claude", provider: "subscription", action: .signIn), on: host)
        let words = config.problems[host.id]
        client.refuses = false
        await config.refresh(.claude, on: host)
        #expect(words != nil && config.problems[host.id] == words)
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

@Suite("Saved harness listings")
@MainActor
struct HarnessListingCacheTests {
    private static let served: Set<String> = [RemoteProtocol.hostSettingsCapability, RemoteProtocol.harnessesCapability,
                                              RemoteProtocol.hostInventoryCapability, RemoteProtocol.harnessAccountsCapability]

    private func harness(_ id: String) -> HostSettings.Harness { .init(id: id, name: id, note: "", on: true) }

    private func away(_ id: UUID, capabilities: Set<String> = served) -> SettingsHost {
        SettingsHost(id: id, name: "Studio", client: nil, capabilities: capabilities)
    }

    @Test func aMacsHarnessesStayThroughARelaunchAndADropAndItsAloneToShow() async throws {
        let root = try makeScratchDirectory("hlc")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = HarnessListingCache(directory: root), client = FakeConfigClient()
        client.harnesses = [harness("pi"), harness("codex")]
        let host = SettingsHost(id: UUID(), name: "Studio", client: client, capabilities: Self.served)
        let settings = ClientHostSettings()
        settings.keep(in: cache)
        settings.remember(capabilities: Self.served, of: host.id)
        await settings.refresh(host)
        #expect(settings.harnesses(of: away(host.id)).map(\.id) == ["pi", "codex"], "a dropped Mac keeps them")
        cache.flush()

        let relaunched = ClientHostSettings()
        relaunched.keep(in: cache)
        #expect(relaunched.capabilities(last: host.id) == Self.served)
        #expect(relaunched.harnesses(of: host).map(\.id) == ["pi", "codex"], "before the Mac answers")
        #expect(relaunched.harnesses(of: away(UUID())).isEmpty)

        client.harnesses = [harness("pi")]
        await relaunched.refresh(host)
        cache.flush()
        #expect(relaunched.harnesses(of: away(host.id)).map(\.id) == ["pi"] && cache.load(host.id)?.harnesses.map(\.id) == ["pi"],
                "one the Mac stopped serving goes")
        relaunched.forget(host: host.id)
        cache.flush()
        #expect(relaunched.harnesses(of: away(host.id)).isEmpty && cache.load(host.id) == nil)
    }

    @Test func readingAccountsAheadSavesTheHarnessesTooWithoutSettingsEverOpening() async {
        let client = FakeConfigClient(), config = ClientHostConfig(), settings = ClientHostSettings()
        client.harnesses = [harness("claude")]
        let host = SettingsHost(id: UUID(), name: "Studio", client: client, capabilities: Self.served)
        config.heardHarnesses = { settings.remember(harnesses: $1, of: $0) }
        await config.readAccountsAhead(on: host)?.value
        #expect(settings.harnesses(of: away(host.id)).map(\.id) == ["claude"])
    }

    @Test func theHarnessPagesStayOnAMacThatIsAway() {
        let first = away(UUID()), second = SettingsHost(id: UUID(), name: "Build", client: FakeConfigClient(), capabilities: Self.served)
        #expect(SettingsHost.kept(in: [first, second])?.id == first.id)
        #expect(SettingsHost.shown(in: [first, second])?.id == second.id, "the other settings pages still move to a Mac that answers")
        #expect(SettingsHost.kept(in: [away(UUID(), capabilities: []), second])?.id == second.id, "a Mac never heard from is passed over")
    }

    @Test func aSavedListingMissingAFieldStillReads() throws {
        let saved = try JSONDecoder().decode(KnownHarnesses.self, from: Data(#"{"capabilities":["x"]}"#.utf8))
        #expect(saved == KnownHarnesses(capabilities: ["x"]))
    }
}
