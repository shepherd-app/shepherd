import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
@testable import ShepherdRemote

/// A host as the phone's Settings reads it: its settings, root instructions and suggestions kept
/// in memory, every request recorded.
class FakeSettingsClient: SettingsClient, @unchecked Sendable {
    private let lock = NSLock()
    private var settings: HostSettings
    private var files: InstructionsSnapshot
    private var suggestionsSnapshot: SuggestionsSnapshot
    private var log: [String] = []
    var refusesChanges = false
    var beforeInstructions: (@Sendable (RemoteInstructionsRequest) async throws -> Void)?
    var beforeHostSettings: (@Sendable () async -> Void)?
    var beforeSuggestions: (@Sendable () async -> Void)?
    var suggestionsFailure: RemoteHostClientError?
    /// Saved versions a restore can put back (their entries are in the files' history).
    var revisions: [InstructionRevision] = []

    init(settings: HostSettings = HostSettings(), files: InstructionsSnapshot = InstructionsSnapshot(directory: "~/i"),
         suggestions: SuggestionsSnapshot = SuggestionsSnapshot()) {
        self.settings = settings
        self.files = files
        self.suggestionsSnapshot = suggestions
    }

    var requests: [String] { lock.withLock { log } }
    var saved: InstructionsSnapshot { lock.withLock { files } }

    func spaceLifecycle(_ action: RemoteSpaceLifecycle, spaceID: SpaceID) async throws {
        lock.withLock { log.append("spaceLifecycle.\(action)") }
    }

    /// Settings' pages never ask for skills (ClientSkillsTests has a host that answers them).
    func skills(_ request: RemoteSkillsRequest) async throws -> RemoteSkillsResult {
        throw RemoteHostClientError.rejected(code: "unsupported", message: "No skills here.")
    }

    func hostSettings(_ request: RemoteHostSettingsRequest) async throws -> HostSettings {
        await beforeHostSettings?()
        return try lock.withLock {
            log.append("settings.\(request)")
            if case .change(let change) = request {
                if refusesChanges { throw RemoteHostClientError.rejected(code: "settings_failed", message: "The host said no.") }
                settings.apply(change)
            }
            return settings
        }
    }

    func instructions(_ request: RemoteInstructionsRequest) async throws -> InstructionsSnapshot {
        try await beforeInstructions?(request)
        return lock.withLock {
            switch request {
            case .fetch:
                log.append("instructions.fetch")
            case .save(let file, let content, let origin, let sync):
                log.append("instructions.save(\(file.fileName), sync: \(sync), origin: \(origin))")
                files[file] = content
            case .restore(let revisionID, _):
                log.append("instructions.restore")
                if let revision = revisions.first(where: { $0.id == revisionID }) { files[revision.file] = revision.content }
            }
            return files
        }
    }

    func suggestions(_ request: RemoteSuggestionsRequest) async throws -> SuggestionsSnapshot {
        await beforeSuggestions?()
        return try lock.withLock {
            log.append("suggestions.\(String(describing: request).prefix { $0 != "(" })")
            if let suggestionsFailure { throw suggestionsFailure }
            switch request {
            case .fetch:
                break
            case .configure(let settings):
                suggestionsSnapshot.settings = settings
                if !settings.enabled { suggestionsSnapshot.waiting = [] }
            case .add(let id, let line, let file):
                if let index = suggestionsSnapshot.waiting.firstIndex(where: { $0.id == id }) {
                    let suggestion = suggestionsSnapshot.waiting.remove(at: index)
                    suggestionsSnapshot.added.insert(AddedSuggestion(id: id, line: line ?? suggestion.line, file: file ?? suggestion.file,
                                                                     sourceName: suggestion.source.name, addedAt: 0), at: 0)
                }
            case .addAll:
                for suggestion in suggestionsSnapshot.waiting.reversed() {
                    suggestionsSnapshot.added.insert(AddedSuggestion(id: suggestion.id, line: suggestion.line, file: suggestion.file,
                                                                     sourceName: suggestion.source.name, addedAt: 0), at: 0)
                }
                suggestionsSnapshot.waiting = []
            case .dismiss(let id):
                suggestionsSnapshot.waiting.removeAll { $0.id == id }
            case .undo(let id):
                suggestionsSnapshot.added.removeAll { $0.id == id }
            }
            return suggestionsSnapshot
        }
    }
}

/// A host's inventory and configuration in memory: one server, a sign-in that finishes on its
/// first poll.
final class FakeConfigClient: SettingsClient, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var server = HostMCPServer(name: "github", kind: .remote, endpoint: "https://x", status: .connected)
    private var signedIn = false
    private var extensionRows = [HostExtension(id: "your-extensions/added/acme-login", name: "acme-login", subtitle: "Added from https://example.invalid/acme/pi-login",
                                               on: true, added: true)]
    private var pendingPrompt: HostSignInPrompt?
    private var kestrelSignedIn = false
    private var claudeSignedIn = false
    var wrongClaudeInventory = false
    var claudeRows: [HostProviderStatus]?
    var museRows: [HostProviderStatus]?
    private var museSignedIn = false
    private var nextRead: SettingsRequestGate?
    func holdNextRead(_ gate: SettingsRequestGate) { lock.withLock { nextRead = gate } }
    private var configLog: [RemoteHostConfigRequest] = []
    var configRequests: [RemoteHostConfigRequest] { lock.withLock { configLog } }
    func showPrompt(_ prompt: HostSignInPrompt) { lock.withLock { pendingPrompt = prompt } }
    var refuses = false
    var drops = false
    /// What a read throws while the connection drops.
    var lost = RemoteHostClientError.disconnected
    var requests: [String] { lock.withLock { log } }
    /// The server's JSON as the host holds it, for `mcpEntry`.
    var entryJSON = "{}"

    func skills(_ request: RemoteSkillsRequest) async throws -> RemoteSkillsResult { throw RemoteHostClientError.disconnected }
    /// The harnesses the host's settings list.
    var harnesses: [HostSettings.Harness] = []
    var codexRows: [HostProviderStatus] = []
    var beforeSettings: (@Sendable () async throws -> Void)?
    func hostSettings(_ request: RemoteHostSettingsRequest) async throws -> HostSettings {
        try await beforeSettings?()
        return HostSettings(harnesses: harnesses)
    }
    func instructions(_ request: RemoteInstructionsRequest) async throws -> InstructionsSnapshot { InstructionsSnapshot(directory: "~") }
    func suggestions(_ request: RemoteSuggestionsRequest) async throws -> SuggestionsSnapshot { SuggestionsSnapshot() }
    func listModels() async throws -> ModelListing {
        ModelListing(models: ["anthropic/claude-opus", "openai/gpt-5"], defaultModel: nil)
    }

    func hostInventory(_ request: RemoteHostInventoryRequest) async throws -> RemoteHostInventoryResult {
        let gate = lock.withLock {
            defer { nextRead = nil }
            return nextRead
        }
        if drops { throw lost }
        if refuses { throw RemoteHostClientError.rejected(code: "inventory_failed", message: "The host said no.") }
        let result: RemoteHostInventoryResult = lock.withLock {
            log.append("inventory.\(request)")
            switch request {
            case .harnessAccounts("claude"):
                if wrongClaudeInventory { return .subagents([]) }
                return .providers(claudeRows ?? [.init(id: "subscription", name: "Claude Code", badge: "Subscription", auth: claudeSignedIn ? .signedIn : .notSignedIn)])
            case .harnessAccounts("muse"):
                return .providers(museRows ?? [.init(id: "meta", name: "Meta", badge: "Subscription", auth: museSignedIn ? .signedIn : .notSignedIn)])
            case .harnessAccounts("codex"): return .providers(codexRows)
            case .harnessAccounts("antigravity"):
                return .providers([.init(id: "google", name: "Google", badge: "Subscription", auth: .notSignedIn, detail: "1.6.2")])
            case .harnessAccounts("kestrel"):
                return .providers([.init(id: "openai", name: "OpenAI", badge: "Subscription", auth: kestrelSignedIn ? .signedIn : .notSignedIn)])
            case .providers:
                var rows = [HostProviderStatus(id: "anthropic", name: "Anthropic", badge: "Subscription", auth: signedIn ? .signedIn : .notSignedIn)]
                if extensionRows.contains(where: { $0.name == "acme-login" }) {
                    rows.append(HostProviderStatus(id: "acme", name: "Acme", badge: "Subscription", auth: .notSignedIn))
                }
                return .providers(rows)
            case .extensions: return .extensions(extensionRows)
            default: return .mcp(HostMCPInventory(servers: [server], configPath: "~/mcp.json"))
            }
        }
        await gate?.hold()
        return result
    }

    func hostConfig(_ request: RemoteHostConfigRequest) async throws -> RemoteHostConfigResult {
        try lock.withLock {
            log.append("config.\(String(describing: request).prefix { $0 != "(" })")
            configLog.append(request)
            if drops { throw RemoteHostClientError.disconnected }
            if refuses { throw RemoteHostClientError.rejected(code: "config_failed", message: "The host said no.") }
            let id = UUID(uuidString: "00000000-0000-0000-0000-0000000000AA")!
            switch request {
            case .mcpEntry:
                return .mcpEntry(json: entryJSON)
            case .mcpSave:
                return .mcp(HostMCPInventory(servers: [server], configPath: "~/mcp.json"))
            case .mcpSetEnabled(_, let on):
                server.enabled = on
                return .mcp(HostMCPInventory(servers: [server], configPath: "~/mcp.json"))
            case .extensionSetEnabled(let destination, let on):
                if let index = extensionRows.firstIndex(where: { $0.id == destination }) { extensionRows[index].on = on }
                return .extensions(extensionRows)
            case .extensionRemove(let destination):
                extensionRows.removeAll { $0.id == destination }
                return .extensions(extensionRows)
            case .extensionAddGit(let url):
                extensionRows.append(HostExtension(id: "your-extensions/added/acme-tools", name: "acme-tools", subtitle: "Added from \(url)", on: true, added: true))
                return .extensions(extensionRows)
            case .harnessAccount("claude", "subscription", .signIn):
                claudeSignedIn = true
                return .signIn(HostSignInProgress(id: id, phase: .done, name: "Claude Code"))
            case .harnessAccount("claude", "api-key", .saveKey):
                return .providers([.init(id: "api-key", name: "Anthropic", badge: "API key", auth: .apiKey)])
            case .harnessAccount("antigravity", "google", .check):
                return .providers([.init(id: "google", name: "Google", badge: "Subscription", auth: .signedIn, detail: "1.6.2")])
            case .harnessAccount("muse", "meta", .signIn):
                museSignedIn = true
                return .signIn(HostSignInProgress(id: id, phase: .done, name: "Meta"))
            case .harnessAccount("muse", "meta", .signOut):
                museSignedIn = false
                return .providers([.init(id: "meta", name: "Meta", badge: "Subscription", auth: .notSignedIn)])
            case .harnessAccount("kestrel", "openai", .signIn):
                kestrelSignedIn = true
                return .signIn(HostSignInProgress(id: id, phase: .done, name: "OpenAI"))
            case .harnessAccount("kestrel", "openai", .signOut):
                kestrelSignedIn = false
                return .providers([.init(id: "openai", name: "OpenAI", badge: "Subscription", auth: .notSignedIn)])
            case .providerSignIn:
                return .signIn(HostSignInProgress(id: id, phase: .waiting, name: "Anthropic", authorizationURL: "https://claude.ai", wantsCode: true, prompt: pendingPrompt))
            case .signIn:
                signedIn = true
                return .signIn(HostSignInProgress(id: id, phase: .done, name: "Anthropic"))
            default:
                return .providers([])
            }
        }
    }
}

/// Deterministic request boundary: no timers, polling, sockets or UI.
actor SettingsRequestGate {
    private var held = false
    private var waiting: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?

    func hold() async {
        await withCheckedContinuation { continuation in
            waiting = continuation
            held = true
            entered?.resume()
            entered = nil
        }
    }

    func waitUntilHeld() async {
        if held { return }
        await withCheckedContinuation { entered = $0 }
    }

    func release() {
        waiting?.resume()
        waiting = nil
    }
}

@Suite("Another Mac's Ask before acting")
struct RemoteAsksFirstTests {
    private func host(_ client: FakeSettingsClient?, _ capabilities: Set<String>) -> SettingsHost {
        SettingsHost(id: UUID(), name: "Studio", client: client, capabilities: capabilities)
    }

    @Test func theWordsAboutAccessFollowThatMacsSwitch() async {
        let serves: Set<String> = [Capability.hostSettings.rawValue, Capability.hostSettingsHarnessOptions.rawValue]
        let on = FakeSettingsClient(settings: HostSettings(harnessOptions: ["codex": ["askFirst": "on"]]))
        #expect(await host(on, serves).asksFirst("codex") == true)
        #expect(await host(on, serves).asksFirst("antigravity") == false)
        #expect(await host(nil, serves).asksFirst("codex") == nil, "not connected: nothing is claimed")
        let older = FakeSettingsClient()
        #expect(await host(older, [Capability.hostSettings.rawValue]).asksFirst("codex") == false, "it has no switch")
        #expect(older.requests.isEmpty)
    }
}

@Suite("Client settings")
@MainActor
struct ClientSettingsTests {
    static let all: Set<String> = [RemoteProtocol.hostSettingsCapability, RemoteProtocol.instructionsCapability,
                                   RemoteProtocol.suggestionsCapability]

    static func host(_ name: String, _ client: FakeSettingsClient?, capabilities: Set<String> = all, id: UUID = UUID()) -> SettingsHost {
        SettingsHost(id: id, name: name, client: client, capabilities: capabilities)
    }

    // MARK: Host settings

    @Test(arguments: ["goals", "projects"])
    func anExperimentCanBeToggledOnlyOnHostsThatAdvertiseIt(_ experiment: String) async {
        let goals = experiment == "goals"
        let change: (Bool) -> HostSettingChange = { goals ? .goalsEnabled($0) : .projectsEnabled($0) }
        let capability = goals ? RemoteProtocol.goalExperimentCapability : RemoteProtocol.projectsExperimentCapability
        let value: KeyPath<HostSettings, Bool> = goals ? \.goalsEnabled : \.projectsEnabled
        let client = FakeSettingsClient()
        let model = ClientHostSettings()
        let old = Self.host("old", client)
        await model.refresh(old)
        #expect(model.post(change(true), on: old) == nil)
        #expect(model.settings(of: old)?[keyPath: value] == false)
        #expect(client.requests == ["settings.fetch"])
        let live = Self.host("new", client, capabilities: Self.all.union([capability]))
        await model.refresh(live)
        await model.change(change(true), on: live)
        #expect(model.settings(of: live)?[keyPath: value] == true)
        await model.change(change(false), on: live)
        #expect(model.settings(of: live)?[keyPath: value] == false)
        #expect(client.requests.count == 4, "two fetches and only the capable host's two changes")
    }

    /// Every change that needs a newer host waits for that host: the Design tool switch and
    /// hostSettings.v2's rows.
    @Test func newerSwitchesReachOnlyHostsThatAdvertiseThem() async {
        let client = FakeSettingsClient(settings: HostSettings())
        let model = ClientHostSettings()
        let old = Self.host("old", client)
        await model.refresh(old)
        for change: HostSettingChange in [.designToolEnabled(true), .skillsInSlashMenu(false),
                                          .subagentDefaults(HostSettings.SubagentDefaults(concurrency: 2)), .closeOnMerge(true)] {
            #expect(model.post(change, on: old) == nil, "\(change)")
        }
        #expect(client.requests == ["settings.fetch"])
        let live = Self.host("new", client, capabilities: Self.all.union([RemoteProtocol.designToolExperimentCapability,
                                                                          RemoteProtocol.hostSettingsV2Capability,
                                                                          RemoteProtocol.hostSettingsCloseOnMergeCapability]))
        await model.refresh(live)
        await model.change(.designToolEnabled(true), on: live)
        #expect(model.settings(of: live)?.designToolEnabled == true)
        await model.change(.slashCommand(name: "review", on: false), on: live)
        #expect(model.settings(of: live)?.hiddenSlashCommands == ["review"])
        await model.change(.closeOnMerge(true), on: live)
        #expect(model.settings(of: live)?.closeOnMerge == true)
    }

    @Test func claudeAccountsAreSeparateFromOtherHarnesses() async {
        let client = FakeConfigClient()
        let config = ClientHostConfig()
        let host = SettingsHost(id: UUID(), name: "Studio", client: client,
                                capabilities: [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability,
                                               RemoteProtocol.harnessAccountsCapability])
        await config.refresh(.providers, on: host)
        await config.refresh(.kestrel, on: host)
        await config.refresh(.muse, on: host)
        await config.perform(.harnessAccount(harness: "claude", provider: "subscription", action: .signIn), on: host)
        await config.follow(signInOn: host, page: .claude)
        #expect(config.claude[host.id]?.first?.isSignedIn == true)
        #expect(config.progress(on: host, page: .claude)?.phase == .done)
        #expect(config.progress(on: host, page: .kestrel) == nil)
        await config.perform(.harnessAccount(harness: "claude", provider: "api-key", action: .saveKey("fixture")), on: host)
        #expect(config.claude[host.id]?.first?.id == "api-key")
        #expect(config.muse[host.id]?.first?.id == "meta")
        #expect(config.progress(on: host, page: .muse) == nil)
        #expect(config.kestrel[host.id]?.first?.id == "openai")
        #expect(config.providers[host.id]?.first?.id == "anthropic")
        config.forget(host: host.id)
        #expect(config.claude[host.id] == nil)
    }

    @Test func museSubscriptionIsScopedToItsHarnessAndHost() async {
        let client = FakeConfigClient()
        let config = ClientHostConfig()
        let host = SettingsHost(id: UUID(), name: "Studio", client: client,
                                capabilities: [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability,
                                               RemoteProtocol.harnessAccountsCapability])
        await config.refresh(.providers, on: host)
        await config.refresh(.kestrel, on: host)
        await config.refresh(.muse, on: host)
        #expect(config.muse[host.id]?.first?.auth == .notSignedIn)
        await config.perform(.harnessAccount(harness: "muse", provider: "meta", action: .signIn), on: host)
        await config.follow(signInOn: host, page: .muse)
        #expect(config.progress(on: host, page: .kestrel) == nil)
        #expect(config.muse[host.id]?.first?.auth == .signedIn)
        await config.perform(.harnessAccount(harness: "muse", provider: "meta", action: .signOut), on: host)
        #expect(config.progress(on: host, page: .muse) == nil)
        #expect(config.muse[host.id]?.first?.auth == .notSignedIn)
        #expect(config.kestrel[host.id]?.first?.id == "openai")
        #expect(config.providers[host.id]?.first?.id == "anthropic")
        config.forget(host: host.id)
        #expect(config.muse[host.id] == nil)
    }

    @Test func antigravityIsReadAndLookedAtAgain() async {
        let client = FakeConfigClient(), config = ClientHostConfig()
        let host = SettingsHost(id: UUID(), name: "Studio", client: client,
                                capabilities: [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability,
                                               RemoteProtocol.harnessAccountsCapability])
        await config.refresh(.antigravity, on: host)
        #expect(config.antigravity[host.id]?.first?.auth == .notSignedIn)
        await config.perform(.harnessAccount(harness: "antigravity", provider: "google", action: .check), on: host)
        #expect(config.antigravity[host.id]?.first?.auth == .signedIn)
        #expect(config.muse[host.id] == nil)
        config.forget(host: host.id)
        #expect(config.antigravity[host.id] == nil)
    }

    @Test func aSignInOutlivesALostConnectionAndEndsOnARefusal() async {
        let client = FakeConfigClient(), config = ClientHostConfig()
        config.pollInterval = .zero
        let capabilities: Set<String> = [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability]
        let host = SettingsHost(id: UUID(), name: "Studio", client: client, capabilities: capabilities)
        await config.perform(.providerSignIn(provider: "anthropic"), on: host)
        client.drops = true
        await config.follow(signInOn: host, page: .providers)
        #expect(config.progress(on: host, page: .providers)?.phase == .waiting)
        #expect(config.problems[host.id] == nil)
        await config.follow(signInOn: SettingsHost(id: host.id, name: host.name, client: nil, capabilities: capabilities), page: .providers)
        #expect(config.progress(on: host, page: .providers)?.phase == .waiting)

        let reconnected = SettingsHost(id: host.id, name: host.name, client: FakeConfigClient(), capabilities: capabilities)
        await config.follow(signInOn: reconnected, page: .providers)
        #expect(config.progress(on: host, page: .providers)?.phase == .done)

        client.drops = false
        await config.perform(.providerSignIn(provider: "anthropic"), on: host)
        client.refuses = true
        await config.follow(signInOn: host, page: .providers)
        #expect(config.progress(on: host, page: .providers) == nil)
    }

    @Test func aSignInIsFoundOnItsHostWhileThatHostIsAway() async {
        let client = FakeConfigClient(), config = ClientHostConfig()
        config.pollInterval = .zero
        let capabilities: Set<String> = [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability]
        let first = SettingsHost(id: UUID(), name: "Attic", client: client, capabilities: capabilities)
        let second = SettingsHost(id: UUID(), name: "Studio", client: client, capabilities: capabilities)
        await config.perform(.providerSignIn(provider: "anthropic"), on: second)
        let away = [first, second].map { SettingsHost(id: $0.id, name: $0.name, client: nil, capabilities: []) }
        #expect(config.signingHost(in: away, page: .providers)?.id == second.id)
        #expect(config.signingHost(in: away, page: .muse) == nil)
        await config.follow(signInOn: second, page: .providers)
        #expect(config.signingHost(in: away, page: .providers) == nil, "a finished sign-in holds no page")
    }

    @Test func museVerificationOnlyOpensHTTPSMetaOrigins() {
        for address in ["https://meta.ai/device", "https://www.meta.com/verify", "https://AUTH.Meta.AI/start", "https://meta.com/"] {
            #expect(HostSignInProgress.museVerificationURL(address) != nil)
        }
        for address in ["http://meta.ai", "https://notmeta.com", "https://meta.ai.invalid", "file:///meta.com",
                        "https://meta.com@invalid.test", "https://user@meta.com", "https://:password@meta.ai", "https://@meta.com", "https://meta.ai:8443", "https://.meta.com"] {
            #expect(HostSignInProgress.museVerificationURL(address) == nil)
        }
    }

    @Test func museAccountExplainsSharedLoginAndPreservesHostDetails() {
        let account = MuseAccount(host: "Studio")
        var provider = HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .notSignedIn)
        #expect(account.subscription(provider) == "Use your Muse Code plan")
        #expect(account.sharing == "Shepherd shares this login with Muse Code on Studio.")
        provider.auth = .signedIn
        #expect(account.subscription(provider) == "Signed in on Studio")
        #expect(account.warning == "Signing out also signs out Muse Code on Studio.")
        provider.detail = "5-hour: 62% left\nWeek: 84% left\nAs of 1:15 PM"
        #expect(account.subscription(provider) == provider.detail)
    }

    @Test func harnessAccountsRequireSupportAndNeverReplacePiAccounts() async {
        let client = FakeConfigClient()
        let config = ClientHostConfig()
        let base = [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability]
        let old = SettingsHost(id: UUID(), name: "Studio", client: client, capabilities: Set(base))
        let request = RemoteHostConfigRequest.harnessAccount(harness: "kestrel", provider: "openai-api", action: .saveKey("fixture"))
        await config.refresh(.kestrel, on: old)
        _ = await config.perform(request, on: old)
        #expect(client.requests.isEmpty)
        let host = SettingsHost(id: old.id, name: old.name, client: client, capabilities: Set(base + [RemoteProtocol.harnessAccountsCapability]))
        await config.refresh(.providers, on: host)
        await config.refresh(.kestrel, on: host)
        #expect(config.kestrel[host.id]?.first?.id == "openai")
        _ = await config.perform(request, on: host)
        #expect(client.configRequests == [request])
        #expect(config.kestrel[host.id] == [])
        #expect(config.providers[host.id]?.first?.id == "anthropic")
        await config.perform(.providerSignIn(provider: "anthropic"), on: host)
        let requests = client.configRequests
        await config.perform(.harnessAccount(harness: "kestrel", provider: "openai", action: .signIn), on: host)
        #expect(client.configRequests == requests)
        #expect(config.progress(on: host, page: .kestrel) == nil)
        #expect(config.progress(on: host, page: .providers)?.name == "Anthropic")
        config.forget(host: host.id)
        #expect(config.kestrel[host.id] == nil)
    }

    @Test(arguments: [false, true])
    func signingOutClearsTheCompletedKestrelLogin(fromAnotherDevice: Bool) async {
        let client = FakeConfigClient()
        let host = SettingsHost(id: UUID(), name: "Studio", client: client,
                                capabilities: [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability,
                                               RemoteProtocol.harnessAccountsCapability])
        let config = ClientHostConfig()
        await config.perform(.harnessAccount(harness: "kestrel", provider: "openai", action: .signIn), on: host)
        await config.refresh(.kestrel, on: host)
        #expect(config.progress(on: host, page: .kestrel)?.phase == .done)
        let device = fromAnotherDevice ? ClientHostConfig() : config
        await device.perform(.harnessAccount(harness: "kestrel", provider: "openai", action: .signOut), on: host)
        if fromAnotherDevice { await config.refresh(.kestrel, on: host) }
        #expect(config.kestrel[host.id]?.first?.auth == .notSignedIn)
        #expect(config.progress(on: host, page: .kestrel) == nil)
    }

    @Test func aSuccessfulKestrelRetryClearsTheInitialLoadError() async {
        let client = FakeConfigClient(), config = ClientHostConfig()
        let host = SettingsHost(id: UUID(), name: "studio", client: client,
                                capabilities: [RemoteProtocol.hostInventoryCapability, RemoteProtocol.harnessAccountsCapability])
        client.refuses = true
        await config.refresh(.kestrel, on: host)
        #expect(config.problems[host.id] != nil)
        client.refuses = false
        await config.refresh(.kestrel, on: host)
        #expect(config.problems[host.id] == nil)
        #expect(config.kestrel[host.id]?.first?.id == "openai")
    }

    @Test(arguments: [RemoteHostClientError.disconnected, .connectionClosedBeforeSend])
    func aReadTheConnectionDroppedUnderIsNoProblem(error: RemoteHostClientError) async {
        let client = FakeConfigClient(), config = ClientHostConfig()
        let host = SettingsHost(id: UUID(), name: "Studio", client: client,
                                capabilities: [RemoteProtocol.hostInventoryCapability, RemoteProtocol.harnessAccountsCapability])
        await config.refresh(.codex, on: host)
        await config.refresh(.providers, on: host)
        client.drops = true
        client.lost = error
        await config.refresh(.codex, on: host)
        await config.refresh(.providers, on: host)
        await config.refresh(.claude, on: host)
        #expect(config.problems[host.id] == nil)
        #expect(config.providers[host.id]?.first?.id == "anthropic")
    }

    @Test(arguments: [false, true])
    func anOlderKestrelReadCannotUndoANewerAccountChange(signingIn: Bool) async {
        let client = FakeConfigClient(), config = ClientHostConfig(), gate = SettingsRequestGate()
        let host = SettingsHost(id: UUID(), name: "studio", client: client,
                                capabilities: [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability,
                                               RemoteProtocol.harnessAccountsCapability])
        let login = RemoteHostConfigRequest.harnessAccount(harness: "kestrel", provider: "openai", action: .signIn)
        if !signingIn { await config.perform(login, on: host) }
        client.holdNextRead(gate)
        let initial = Task { await config.refresh(.kestrel, on: host) }
        await gate.waitUntilHeld()
        if signingIn {
            await config.perform(login, on: host)
            await config.follow(signInOn: host, page: .kestrel)
        } else {
            await config.perform(.harnessAccount(harness: "kestrel", provider: "openai", action: .signOut), on: host)
        }
        await gate.release()
        await initial.value
        #expect(config.kestrel[host.id]?.first?.isSignedIn == signingIn)
        #expect((config.progress(on: host, page: .kestrel)?.phase == .done) == signingIn)
    }

    private static func configHost(_ client: FakeConfigClient, id: UUID = UUID()) -> SettingsHost {
        SettingsHost(id: id, name: "Studio", client: client,
                     capabilities: [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability])
    }

    @Test func anMCPEditDoesNotSaveOverAChangeMadeElsewhere() async {
        let client = FakeConfigClient(), config = ClientHostConfig()
        let host = Self.configHost(client)
        client.entryJSON = "opened"
        var editor = MCPEditor(hostID: host.id, replacing: "db", json: "opened")
        editor.json = "typed"
        client.entryJSON = "changed elsewhere"
        #expect(await config.save(editor, secrets: [:], on: host) == .changed("changed elsewhere"))
        #expect(client.configRequests == [.mcpEntry(name: "db")], "nothing was saved")
        #expect(config.problems[host.id]?.contains("changed on Studio") == true)
        // Saving again is the person's choice.
        editor.opened = "changed elsewhere"
        #expect(await config.save(editor, secrets: [:], on: host) == .saved)
        #expect(client.configRequests.last == .mcpSave(json: "typed", secrets: [:], replacing: "db"))
        #expect(config.problems[host.id] == nil)
    }

    @Test func anMCPEditorStaysWithItsMacWhileAnotherIsTheOneShown() {
        let first = Self.configHost(FakeConfigClient()), second = Self.configHost(FakeConfigClient())
        let editor = MCPEditor(hostID: first.id, replacing: nil, json: MCPEditor.template)
        let offline = SettingsHost(id: first.id, name: first.name, client: nil, capabilities: first.capabilities)
        #expect(editor.host(in: [second, offline])?.id == first.id)
        #expect(editor.host(in: [second]) == nil)
    }

    @Test func aProfileReadAgainKeepsAChangedDraftAndItsVersion() {
        let old = HostSubagentProfileText(file: "a.md", text: "old", fingerprint: "1")
        let new = HostSubagentProfileText(file: "a.md", text: "new", fingerprint: "2")
        let untouched = ClientHostConfig.reread(new, loaded: old, draft: "old")
        #expect(untouched.loaded == new && untouched.draft == "new")
        let typed = ClientHostConfig.reread(new, loaded: old, draft: "typed")
        #expect(typed.loaded == old && typed.draft == "typed")
        #expect(ClientHostConfig.reread(new, loaded: old, draft: "new").loaded == new, "a save whose answer was lost")
        #expect(ClientHostConfig.reread(new, loaded: nil, draft: "").draft == "new")
    }

    @Test func aHostsConfigurationIsReadOnlyUntilItAdvertisesHostConfig() async {
        let client = FakeConfigClient()
        let model = ClientHostConfig()
        model.pollInterval = .zero
        let old = SettingsHost(id: UUID(), name: "old", client: client, capabilities: [RemoteProtocol.hostInventoryCapability])
        await model.refresh(.mcp, on: old)
        #expect(model.mcp[old.id]?.servers.map(\.name) == ["github"])
        #expect(!model.canEdit(old))
        #expect(await model.perform(.mcpRemove(name: "github"), on: old) == nil)
        #expect(client.requests == ["inventory.mcp"])

        let live = SettingsHost(id: UUID(), name: "new", client: client,
                                capabilities: [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability])
        await model.perform(.mcpSetEnabled(name: "github", on: false), on: live)
        #expect(model.mcp[live.id]?.servers.first?.enabled == false)
        client.refuses = true
        await model.perform(.providerSignOut(provider: "openai"), on: live)
        #expect(model.problems[live.id] == "The host said no.")
        client.refuses = false
        await model.perform(.providerSignIn(provider: "anthropic"), on: live)
        #expect(model.signIns[live.id]?.phase == .waiting)
        #expect(model.progress(on: live, page: .providers)?.phase == .waiting)
        #expect(model.progress(on: live, page: .kestrel) == nil)
        await model.follow(signInOn: live, page: .providers)
        #expect(model.signIns[live.id]?.phase == .done)
        #expect(model.providers[live.id]?.first?.auth == .signedIn, "a finished sign-in reads the page again")
    }

    @Test func extensionsShowOnlyOnAHostThatServesThemAndRefreshSignIn() async {
        let client = FakeConfigClient()
        let model = ClientHostConfig()
        let base = [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability]
        let old = SettingsHost(id: UUID(), name: "old", client: client, capabilities: Set(base))
        let live = SettingsHost(id: UUID(), name: "new", client: client, capabilities: Set(base + [RemoteProtocol.hostExtensionsCapability]))
        #expect(!model.servesExtensions(old))
        #expect(model.servesExtensions(live))

        await model.refresh(.extensions, on: live)
        #expect(model.extensions[live.id]?.map(\.name) == ["acme-login"])
        await model.perform(.extensionSetEnabled(destination: "your-extensions/added/acme-login", on: false), on: live)
        #expect(model.extensions[live.id]?.first?.on == false)
        #expect(model.providers[live.id]?.map(\.id) == ["anthropic", "acme"], "an extension change reads the providers again")
        await model.perform(.extensionAddGit(url: "https://example.invalid/acme/pi-tools"), on: live)
        #expect(model.extensions[live.id]?.map(\.name) == ["acme-login", "acme-tools"])
        await model.perform(.extensionRemove(destination: "your-extensions/added/acme-login"), on: live)
        #expect(model.extensions[live.id]?.map(\.name) == ["acme-tools"])
        #expect(model.providers[live.id]?.map(\.id) == ["anthropic"])
        #expect(!model.busy.contains(live.id))
        model.forget(host: live.id)
        #expect(model.extensions[live.id] == nil)
    }

    @Test func anAnswerUsesTheRenderedQuestionRatherThanTheLatestPolledQuestion() async throws {
        let client = FakeConfigClient()
        let host = SettingsHost(id: UUID(), name: "studio", client: client,
                                capabilities: [RemoteProtocol.hostInventoryCapability, RemoteProtocol.hostConfigCapability])
        let model = ClientHostConfig()
        client.showPrompt(HostSignInPrompt(id: "p1", kind: .secret, message: "Password"))
        await model.perform(.providerSignIn(provider: "acme"), on: host)
        let rendered = try #require(model.signIns[host.id])
        client.showPrompt(HostSignInPrompt(id: "p2", kind: .text, message: "Tenant"))
        await model.perform(.providerSignIn(provider: "acme"), on: host)
        #expect(model.signIns[host.id]?.prompt?.id == "p2")
        await model.complete(signInOn: host, with: "fixture-password", signInID: rendered.id, promptID: rendered.prompt?.id)
        #expect(client.configRequests.last == .signIn(id: rendered.id, action: .complete("fixture-password", promptID: "p1")))
    }

    /// A host's model menus offer its own catalog, keeping a current model it no longer lists.
    @Test func aHostsModelMenusOfferItsOwnCatalog() async {
        let model = ClientHostSettings()
        let host = SettingsHost(id: UUID(), name: "studio", client: FakeConfigClient(), capabilities: Self.all)
        #expect(model.models(of: host).isEmpty)
        await model.loadModels(host)
        #expect(model.models(of: host) == ["anthropic/claude-opus", "openai/gpt-5"])
        #expect(model.models(of: host, current: "local/llama").first == "local/llama")
        #expect(model.models(of: host, current: "openai/gpt-5").count == 2)
        model.forget(host: host.id)
        #expect(model.models(of: host).isEmpty)
    }

    @Test func lateSettingsAndSuggestionReadsCannotRepopulateAForgottenHost() async {
        let client = FakeSettingsClient()
        let host = Self.host("gone", client)
        let settings = ClientHostSettings(), suggestions = ClientSuggestions()
        let settingsGate = SettingsRequestGate(), suggestionsGate = SettingsRequestGate()
        client.beforeHostSettings = { await settingsGate.hold() }
        client.beforeSuggestions = { await suggestionsGate.hold() }
        let readingSettings = Task { await settings.refresh(host) }
        let readingSuggestions = Task { await suggestions.refresh([host]) }
        await settingsGate.waitUntilHeld()
        await suggestionsGate.waitUntilHeld()
        settings.forget(host: host.id)
        suggestions.forget(host: host.id)
        await settingsGate.release()
        await suggestionsGate.release()
        await readingSettings.value
        await readingSuggestions.value
        #expect(settings.state(of: host) == .offline)
        #expect(suggestions.hosts([host]).isEmpty)
        client.beforeHostSettings = nil
        client.beforeSuggestions = nil
        let count = client.requests.count
        await settings.refresh(host)
        await suggestions.refresh([host])
        #expect(client.requests.count == count)
    }

    @Test func aHostsSettingsSayWhetherTheyCanBeShown() async {
        let model = ClientHostSettings()
        let offline = Self.host("orbit", nil)
        let old = Self.host("studio", FakeSettingsClient(), capabilities: [])
        let live = Self.host("demo-mac", FakeSettingsClient(settings: HostSettings(piVersion: "0.87.1")))
        #expect(model.state(of: offline) == .offline)
        #expect(model.state(of: old) == .unsupported)
        #expect(model.state(of: live) == .loading)
        await model.refresh([offline, old, live])
        #expect(model.settings(of: live)?.piVersion == "0.87.1")
    }

    @Test func aChangeShowsAtOnceAndAHostThatRefusesPutsItsOwnBack() async {
        let client = FakeSettingsClient(settings: HostSettings(fetchBeforeCreating: true))
        let host = Self.host("demo-mac", client)
        let model = ClientHostSettings()
        await model.refresh(host)
        await model.change(.fetchBeforeCreating(false), on: host)
        #expect(model.settings(of: host)?.fetchBeforeCreating == false)
        #expect(model.problem == nil)

        client.refusesChanges = true
        await model.change(.fetchBeforeCreating(true), on: host)
        #expect(model.settings(of: host)?.fetchBeforeCreating == false)
        #expect(model.problem == "The host said no.")
    }

    @Test func aSwitchShowsAtOnceAndTheHostFollows() async {
        let client = FakeSettingsClient(settings: HostSettings(updatePiDaily: false))
        let host = Self.host("demo-mac", client)
        let model = ClientHostSettings()
        await model.refresh(host)
        let sent = model.post(.updatePiDaily(true), on: host)
        // Before the host answers.
        #expect(model.settings(of: host)?.updatePiDaily == true)
        await sent?.value
        #expect(client.requests.count == 2)
        #expect(model.settings(of: host)?.updatePiDaily == true)
    }

    // MARK: Instructions

    /// The files are the fleet's: the page edits the first host that answers, and the fleet carries a
    /// save to the other Macs. Nothing here writes to any other host.
    @Test func theFirstHostThatAnswersIsEditedAndOnlyItIsWritten() async throws {
        let first = FakeSettingsClient(files: InstructionsSnapshot(agents: "- a\n", directory: "~/i"))
        let second = FakeSettingsClient(files: InstructionsSnapshot(agents: "- old\n", appendSystem: "rule\n", directory: "~/i"))
        let hosts = [Self.host("demo-mac", first), Self.host("studio", second), Self.host("orbit", nil)]
        let model = ClientInstructions(origin: "iPhone")
        await model.refresh(hosts)
        #expect(model.edited(in: hosts)?.name == "demo-mac")
        #expect(model.text(.agents, in: hosts) == "- a\n")

        model.setText("- a\n- b\n", file: .agents, in: hosts)
        #expect(model.isEdited(.agents))
        await model.save(.agents, in: hosts)
        #expect(!model.isEdited(.agents))
        #expect(first.saved.agents == "- a\n- b\n")
        #expect(first.requests.last == "instructions.save(AGENTS.md, sync: false, origin: iPhone)")
        #expect(second.saved.agents == "- old\n" && !second.requests.contains { $0.hasPrefix("instructions.save") },
                "no fan-out and nothing owed: the hosts' sync does the rest")
        #expect(model.saved(.agents, in: hosts) == "- a\n- b\n")
    }

    @Test func whenTheEditedHostGoesAwayTheNextOneIsEdited() async {
        let first = FakeSettingsClient(files: InstructionsSnapshot(agents: "from first", directory: "~/i"))
        let second = FakeSettingsClient(files: InstructionsSnapshot(agents: "from second", directory: "~/i"))
        let model = ClientInstructions(origin: "iPad")
        let (firstID, secondID) = (UUID(), UUID())
        await model.refresh([Self.host("first", first, id: firstID), Self.host("second", second, id: secondID)])
        let offlineFirst = [Self.host("first", nil, id: firstID), Self.host("second", second, id: secondID)]
        #expect(model.edited(in: offlineFirst)?.name == "second")
        #expect(model.text(.agents, in: offlineFirst) == "from second")
    }

    @Test func withNoHostThereIsNothingToEdit() async {
        let model = ClientInstructions(origin: "iPhone")
        await model.refresh([])
        #expect(model.edited(in: []) == nil)
        model.setText("x", file: .agents, in: [])
        #expect(!model.isEdited(.agents), "no host, no draft: nothing could say what a save would replace")
        let old = Self.host("old", FakeSettingsClient(), capabilities: [])
        await model.refresh([old])
        #expect(model.files(of: old) == .unsupported && model.edited(in: [old]) == nil)
    }

    @Test(arguments: [false, true], ["newer edit", "saved"])
    func instructionWritesKeepEditsMadeWhileAwaitingTheirReply(restore: Bool, newer: String) async {
        let old = InstructionRevision(file: .agents, savedAt: 1, summary: "old", content: "restored")
        let client = FakeSettingsClient(files: InstructionsSnapshot(agents: "saved", directory: "~/i"))
        client.revisions = [old]
        let hosts = [Self.host("host", client)]
        let model = ClientInstructions(origin: "iPhone")
        await model.refresh(hosts)
        model.setText("submitted", file: .agents, in: hosts)
        let gate = SettingsRequestGate()
        client.beforeInstructions = { request in
            if case .fetch = request { return }
            await gate.hold()
        }
        let writing = Task {
            if restore { await model.restore(old.entry, in: hosts) }
            else { await model.save(.agents, in: hosts) }
        }
        await gate.waitUntilHeld()
        model.setText(newer, file: .agents, in: hosts)
        await gate.release()
        await writing.value
        #expect(client.saved.agents == (restore ? "restored" : "submitted"))
        #expect(model.text(.agents, in: hosts) == newer)
        #expect(model.isEdited(.agents))
    }

    @Test func aSaveKeepsALineAddedWhileItsDraftWaited() async throws {
        let client = FakeSettingsClient(files: InstructionsSnapshot(agents: "- a\n", directory: "~/i"))
        let hosts = [Self.host("demo-mac", client)]
        let model = ClientInstructions(origin: "iPhone")
        await model.refresh(hosts)
        model.setText("- mine\n- a\n", file: .agents, in: hosts)
        _ = try await client.instructions(.save(file: .agents, content: "- a\n- from the Mac\n", origin: "Mac", sync: false))

        await model.save(.agents, in: hosts)
        #expect(client.saved.agents == "- mine\n- a\n- from the Mac\n")
        #expect(!model.isEdited(.agents))
    }

    @Test func aDraftTakesInANewLineAfterAReadThatFailed() async throws {
        let client = FakeSettingsClient(files: InstructionsSnapshot(agents: "- a\n", directory: "~/i"))
        let hosts = [Self.host("demo-mac", client)]
        let model = ClientInstructions(origin: "iPhone")
        await model.refresh(hosts)
        model.setText("- mine\n- a\n", file: .agents, in: hosts)
        client.beforeInstructions = { _ in throw RemoteHostClientError.disconnected }
        await model.refresh(hosts)
        client.beforeInstructions = nil
        _ = try await client.instructions(.save(file: .agents, content: "- a\n- from the Mac\n", origin: "Mac", sync: false))

        await model.refresh(hosts)
        #expect(model.text(.agents, in: hosts) == "- mine\n- a\n- from the Mac\n")
        #expect(model.isEdited(.agents))
    }

    @Test func forgottenInstructionRepliesCannotRestoreFilesOrDrafts() async {
        let client = FakeSettingsClient(files: InstructionsSnapshot(agents: "old", directory: "~/i"))
        let host = Self.host("gone", client)
        let model = ClientInstructions(origin: "iPad")
        await model.refresh([host])
        model.setText("submitted", file: .agents, in: [host])
        let gate = SettingsRequestGate()
        client.beforeInstructions = { request in
            if case .fetch = request { return }
            await gate.hold()
        }
        let save = Task { await model.save(.agents, in: [host]) }
        await gate.waitUntilHeld()
        model.forget(host: host.id)
        await gate.release()
        await save.value
        #expect(model.files(of: host) == .offline)
        #expect(client.requests.filter { $0.hasPrefix("instructions.save") }.count == 1)
        #expect(model.isEdited(.agents), "the draft was never saved, so it stays")
        #expect(model.problem == nil)
        client.beforeInstructions = nil
        let count = client.requests.count
        await model.refresh([host])
        #expect(client.requests.count == count)
    }

    @Test func restoringAVersionPutsItBackOnTheEditedHost() async {
        let old = InstructionRevision(file: .agents, savedAt: 100, summary: "Added “- old”", content: "- old\n")
        let first = FakeSettingsClient(files: InstructionsSnapshot(agents: "- new\n", directory: "~/i", history: [old.entry]))
        first.revisions = [old]
        let second = FakeSettingsClient(files: InstructionsSnapshot(agents: "- new\n", directory: "~/i"))
        let hosts = [Self.host("demo-mac", first), Self.host("studio", second)]
        let model = ClientInstructions(origin: "iPad")
        await model.refresh(hosts)
        #expect(model.history(.agents, in: hosts).map(\.id) == [old.id])
        #expect(model.history(.appendSystem, in: hosts).isEmpty)
        model.setText("- draft\n", file: .agents, in: hosts)
        await model.restore(old.entry, in: hosts)
        #expect(first.saved.agents == "- old\n")
        #expect(second.saved.agents == "- new\n", "the other Macs take it from the fleet, not from this device")
        #expect(!model.isEdited(.agents))
        #expect(model.text(.agents, in: hosts) == "- old\n")
    }

    // MARK: Suggestions

    static func suggestion(_ line: String, at time: Double, file: InstructionFile = .agents) -> InstructionSuggestion {
        InstructionSuggestion(line: line, reason: "It failed twice.", file: file,
                              source: SuggestionSource(kind: .thread, name: "Ledger cleanup"), suggestedAt: time)
    }

    @Test func everyHostsLinesWaitTogetherNewestFirst() async {
        let on = SuggestedInstructionsSettings(enabled: true, since: 1)
        let first = FakeSettingsClient(suggestions: SuggestionsSnapshot(settings: on, waiting: [Self.suggestion("- a", at: 10)]))
        let second = FakeSettingsClient(suggestions: SuggestionsSnapshot(settings: on, waiting: [Self.suggestion("- b", at: 20)]))
        let hosts = [Self.host("demo-mac", first), Self.host("studio", second), Self.host("orbit", nil)]
        let model = ClientSuggestions()
        await model.refresh(hosts)
        #expect(model.isOn(hosts))
        #expect(model.waiting(hosts).map(\.suggestion.line) == ["- b", "- a"])
        #expect(model.waiting(hosts).map(\.hostName) == ["studio", "demo-mac"])

        let newest = try! #require(model.waiting(hosts).first)
        await model.add(newest, line: "- b, edited", in: hosts)
        #expect(second.requests.last == "suggestions.add")
        let added = try! await second.suggestions(.fetch).added
        #expect(added.map(\.line) == ["- b, edited"])
        #expect(added.map(\.id) == [newest.suggestion.id])
        #expect(try! await first.suggestions(.fetch).added.isEmpty)
        #expect(model.waiting(hosts).map(\.suggestion.line) == ["- a"])
        await model.addAll(hosts)
        #expect(model.waiting(hosts).isEmpty)
        // Only the host with lines waiting was asked.
        #expect(!second.requests.contains("suggestions.addAll"))
    }

    @Test func damageOnOneHostDoesNotHideHealthyHostsAndRefreshPicksUpRepair() async {
        let studio = FakeSettingsClient()
        let build = FakeSettingsClient()
        let hosts = [Self.host("acme-studio", studio), Self.host("acme-build", build)]
        let model = ClientSuggestions()
        await model.refresh(hosts)
        let message = "Couldn't read /tmp/acme/instructions/suggestions.json on the host."
        studio.suggestionsFailure = .rejected(code: "suggestions_unavailable", message: message)
        await model.refresh(hosts)
        #expect(model.unavailable == [hosts[0].id: message])
        #expect(model.hosts(hosts).map(\.id) == [hosts[1].id])
        await model.configure(hosts) { $0.enabled = true }
        #expect(!studio.requests.contains("suggestions.configure"))
        #expect(build.requests.contains("suggestions.configure"))

        studio.suggestionsFailure = nil
        await model.refresh(hosts)
        #expect(model.unavailable.isEmpty)
        #expect(model.hosts(hosts).map(\.id) == hosts.map(\.id))
    }

    @Test func mutationDamageIsOnlyReportedAsAHostWarning() async {
        let client = FakeSettingsClient()
        let host = Self.host("acme-studio", client)
        let model = ClientSuggestions()
        await model.refresh([host])

        let message = "Couldn't read /tmp/acme/instructions/suggestions.json on the host."
        client.suggestionsFailure = .rejected(code: "suggestions_unavailable", message: message)
        await model.configure([host]) { $0.enabled = true }
        #expect(client.requests.contains("suggestions.configure"))
        #expect(model.unavailable == [host.id: message])
        #expect(model.problem == nil)
    }

    @Test func disconnectClearsOnlyThatHostsSuggestionsWarningWithoutARefresh() async {
        let studio = FakeSettingsClient(), build = FakeSettingsClient()
        let message = "Couldn't read suggestions.json on the host."
        studio.suggestionsFailure = .rejected(code: "suggestions_unavailable", message: message)
        build.suggestionsFailure = .rejected(code: "suggestions_unavailable", message: message)
        let first = Self.host("acme-studio", studio), second = Self.host("acme-build", build)
        let model = ClientSuggestions()
        await model.refresh([first, second])
        #expect(model.unavailable == [first.id: message, second.id: message])

        model.use([Self.host(first.name, nil, id: first.id), second])
        #expect(model.unavailable == [second.id: message])
        model.use([Self.host(first.name, nil, id: first.id), Self.host(second.name, nil, id: second.id)])
        #expect(model.unavailable.isEmpty)
    }

    @Test func theExperimentChangesOnEveryHost() async {
        let first = FakeSettingsClient(suggestions: SuggestionsSnapshot())
        let second = FakeSettingsClient(suggestions: SuggestionsSnapshot())
        let hosts = [Self.host("demo-mac", first), Self.host("studio", second)]
        let model = ClientSuggestions()
        await model.refresh(hosts)
        #expect(!model.isOn(hosts))
        await model.configure(hosts) { $0.enabled = true }
        await model.configure(hosts) { $0.sources.remove(.automation) }
        #expect(model.isOn(hosts))
        #expect(model.settings(hosts)?.sources == [.thread])
        #expect(first.requests.filter { $0 == "suggestions.configure" }.count == 2)
        #expect(second.requests.filter { $0 == "suggestions.configure" }.count == 2)
    }

    @Test func theExperimentsSwitchShowsAtOnce() async {
        let on = SuggestedInstructionsSettings(enabled: true)
        let client = FakeSettingsClient(suggestions: SuggestionsSnapshot(settings: on, waiting: [Self.suggestion("- a", at: 10)]))
        let hosts = [Self.host("demo-mac", client)]
        let model = ClientSuggestions()
        await model.refresh(hosts)
        let sent = model.post(hosts) { $0.enabled = false }
        // Off drops what waits, before the host answers.
        #expect(!model.isOn(hosts))
        #expect(model.waiting(hosts).isEmpty)
        await sent.value
        #expect(client.requests.contains("suggestions.configure"))
        #expect(!model.isOn(hosts))
    }

    @Test func anEditedLineMustBeOneLine() async {
        let on = SuggestedInstructionsSettings(enabled: true)
        let client = FakeSettingsClient(suggestions: SuggestionsSnapshot(settings: on, waiting: [Self.suggestion("- a", at: 10)]))
        let hosts = [Self.host("demo-mac", client)]
        let model = ClientSuggestions()
        await model.refresh(hosts)
        let waiting = try! #require(model.waiting(hosts).first)
        await model.add(waiting, line: "- one\n- two", in: hosts)
        #expect(model.problem == "Suggest one line at a time.")
        #expect(!client.requests.contains("suggestions.add"))
    }
}
