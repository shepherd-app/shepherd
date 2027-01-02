import Foundation
import Observation
import ShepherdProtocol
import ShepherdCore

/// An MCP server being added (`replacing` nil) or edited as `{"mcpServers": …}` JSON. It outlives
/// the editor's view, which is rebuilt each time the Mac reconnects.
public struct MCPEditor: Equatable, Sendable {
    /// The Mac it was opened for, the only one it is saved to.
    public var hostID: UUID
    public var replacing: String?
    /// The text as typed.
    public var json: String
    /// The server as the Mac held it when the editor opened.
    public var opened: String

    public static let template = "{\n  \"mcpServers\": {\n    \"name\": { \"type\": \"http\", \"url\": \"https://\" }\n  }\n}"

    public init(hostID: UUID, replacing: String?, json: String) {
        self.hostID = hostID
        self.replacing = replacing
        self.json = json
        opened = json
    }

    /// Its Mac, connected or not.
    public func host(in hosts: [SettingsHost]) -> SettingsHost? { hosts.first { $0.id == hostID } }
}

/// Each host's MCP servers, subagent profiles and provider sign-ins as a client's Settings shows
/// and changes them (`hostInventory.v1` to read, `hostConfig.v1` to change). Every answer lands
/// in one place, so a page shows the host as it is after the last change. A secret the person
/// types goes out in one request and is never kept here.
@MainActor
@Observable
public final class ClientHostConfig {
    public enum Page: String, Hashable, Sendable, CaseIterable {
        case mcp, subagents, providers, extensions, kestrel, muse, claude, codex, antigravity

        public static func accounts(for engine: AgentEngine) -> Self {
            switch engine {
            case .muse: .muse
            case .claude: .claude
            case .codex: .codex
            case .antigravity: .antigravity
            case .kestrel: .kestrel
            default: .providers
            }
        }

        public var harness: String? {
            switch self {
            case .kestrel, .muse, .claude, .codex, .antigravity: rawValue
            default: nil
            }
        }
    }

    public private(set) var mcp: [UUID: HostMCPInventory] = [:]
    public private(set) var profiles: [UUID: [HostSubagentProfile]] = [:]
    public private(set) var providers: [UUID: [HostProviderStatus]] = [:]
    private var accounts: [Page: [UUID: [HostProviderStatus]]] = [:]
    public var kestrel: [UUID: [HostProviderStatus]] { accounts[.kestrel] ?? [:] }
    public var muse: [UUID: [HostProviderStatus]] { accounts[.muse] ?? [:] }
    public var claude: [UUID: [HostProviderStatus]] { accounts[.claude] ?? [:] }
    public var codex: [UUID: [HostProviderStatus]] { accounts[.codex] ?? [:] }
    public var antigravity: [UUID: [HostProviderStatus]] { accounts[.antigravity] ?? [:] }
    /// A page's accounts as the host last listed them, in this launch or an earlier one; nil when it never has.
    public func accounts(on host: SettingsHost, page: Page) -> [HostProviderStatus]? {
        if page == .muse && !host.isConnected { return nil }
        return accounts(on: host.id, page: page)
    }

    public func accounts(on host: UUID, page: Page) -> [HostProviderStatus]? {
        // A saved Muse login is not a current account check.
        if page == .muse { return muse[host] }
        return (page == .providers ? providers[host] : accounts[page]?[host]) ?? saved(host)[page.rawValue]
    }

    /// Read on first use, so nothing waits on the files at launch. Not observed: every save follows a change to the live rows.
    @ObservationIgnored private var saved: [UUID: [String: [HostProviderStatus]]] = [:]
    @ObservationIgnored private var cache = AccountListingCache.none
    @ObservationIgnored private var savedAs: (UUID) -> UUID = { $0 }

    /// Keeps accounts in `cache` between launches, each host under the id `savedAs` gives it.
    public func keep(in cache: AccountListingCache, savedAs: @escaping (UUID) -> UUID = { $0 }) {
        self.cache = cache
        self.savedAs = savedAs
        saved = [:]
    }

    /// The host left this device's list: what it answered goes too. It may be added again (`forget` is for good).
    public func remove(host: UUID) {
        ahead.removeValue(forKey: host)?.task.cancel()
        saved[host] = nil
        cache.forget(savedAs(host))
        mcp[host] = nil
        profiles[host] = nil
        providers[host] = nil
        for page in Page.allCases {
            accounts[page]?[host] = nil
            accountRead[page]?[host] = nil
        }
        extensions[host] = nil
        signIns[host] = nil
        loginPage[host] = nil
        harnessLoginProvider[host] = nil
        problems[host] = nil
        readProblems[host] = nil
    }

    private func saved(_ host: UUID) -> [String: [HostProviderStatus]] {
        if let rows = saved[host] { return rows }
        guard !forgotten.contains(host) else { return [:] }
        let rows = cache.load(savedAs(host)) ?? [:]
        saved[host] = rows
        return rows
    }

    /// A sign-in under way or a failed read is this moment's, not what the next launch opens on: that account keeps what it said before.
    private func save(_ rows: [HostProviderStatus], page: Page, on host: UUID) {
        var pages = saved(host)
        let before = pages[page.rawValue]
        let kept = rows.compactMap { row in
            row.problem == nil && row.auth != .signingIn ? row : before?.first { $0.id == row.id }
        }
        guard before != kept, !kept.isEmpty || rows.isEmpty else { return }
        pages[page.rawValue] = kept
        saved[host] = pages
        cache.save(pages, for: savedAs(host))
    }

    /// The harnesses `readAccountsAhead` found on a host, for whoever lists them.
    @ObservationIgnored public var heardHarnesses: ((UUID, [HostSettings.Harness]) -> Void)?

    /// Reads the accounts of the host's harnesses ahead of their pages: as it connects, and each time it says they changed. One read of
    /// a host at a time, since each starts its harnesses there; asked again meanwhile, it reads once more after. A failure is left for
    /// the page to say. `pi` is false where another store shows Pi's.
    @discardableResult
    public func readAccountsAhead(on host: SettingsHost, pi: Bool = true) -> Task<Void, Never>? {
        guard canRead(host), host.supports(.harnessAccounts), host.supports(.hostSettings), host.client != nil, !forgotten.contains(host.id) else { return nil }
        if let running = ahead[host.id] {
            ahead[host.id]?.again = (host, pi)
            return running.task
        }
        let task = Task { [weak self] in
            var next: (host: SettingsHost, pi: Bool)? = (host, pi)
            while let (host, pi) = next, !Task.isCancelled {
                await self?.readAccounts(of: host, pi: pi)
                guard !Task.isCancelled else { return }
                next = self?.ahead[host.id]?.again
                self?.ahead[host.id]?.again = nil
            }
            if !Task.isCancelled { self?.ahead[host.id] = nil }
        }
        ahead[host.id] = (task, nil)
        return task
    }

    @ObservationIgnored private var ahead: [UUID: (task: Task<Void, Never>, again: (SettingsHost, Bool)?)] = [:]

    private func readAccounts(of host: SettingsHost, pi: Bool) async {
        guard let client = host.client else { return }
        // Fence the settings preflight too: a page refresh or account change may
        // already have supplied a newer Muse answer by the time this fails.
        let preflight = UUID()
        if accountRead[.muse]?[host.id] == nil { accountRead[.muse, default: [:]][host.id] = preflight }
        let harnesses = try? await client.hostSettings(.fetch).harnesses
        let ownsMuse = accountRead[.muse]?[host.id] == preflight
        if ownsMuse { accountRead[.muse]?[host.id] = nil }
        guard !Task.isCancelled, !forgotten.contains(host.id) else { return }
        guard let harnesses else {
            if ownsMuse { museCheckFailed(on: host.id) }
            return
        }
        heardHarnesses?(host.id, harnesses)
        for harness in harnesses where harness.on && harness.installed != false {
            guard !Task.isCancelled else { return }
            let page: Page
            if harness.id == AgentEngine.pi.rawValue, pi { page = .providers }
            else if let own = Page(rawValue: harness.id), own.harness != nil { page = own }
            else { continue }
            // The page is open and reading its own.
            guard accountRead[page]?[host.id] == nil else { continue }
            let readID = UUID()
            accountRead[page, default: [:]][host.id] = readID
            let request: RemoteHostInventoryRequest = page == .providers ? .providers : .harnessAccounts(harness: page.rawValue)
            let result = try? await client.hostInventory(request)
            // Anything newer (the page's own read, a sign-in or out) took the mark.
            guard !Task.isCancelled, accountRead[page]?[host.id] == readID else { continue }
            accountRead[page]?[host.id] = nil
            guard case .providers(let rows)? = result else {
                if page == .muse { museCheckFailed(on: host.id) }
                if page == .claude { claudeCheckFailed(on: host.id) }
                continue
            }
            if page == .providers { setProviders(rows, on: host) } else { updateAccounts(rows, page: page, on: host) }
        }
    }

    // The page may already be open. Keep a retry, not a stale login, usage or key.
    private func museCheckFailed(on host: UUID) {
        guard let previous = muse[host] else { return }
        accounts[.muse]?[host] = previous.map {
            HostProviderStatus(id: $0.id, name: $0.name, badge: $0.badge,
                               auth: .checkFailed, problem: "Couldn’t check Muse Code accounts. Try again.")
        }
    }

    // Override even the disk fallback, without saving a transport error as an account change.
    private func claudeCheckFailed(on host: UUID) {
        let previous = accounts(on: host, page: .claude) ?? []
        let rows = previous.isEmpty
            ? [HostProviderStatus(id: "subscription", name: "Claude", badge: "Subscription", auth: .checkFailed)]
            : previous
        accounts[.claude, default: [:]][host] = rows.map {
            HostProviderStatus(id: $0.id, name: $0.name, badge: $0.badge,
                               auth: .checkFailed, problem: "Couldn’t check Claude Code accounts. Try again.")
        }
    }

    private func setProviders(_ rows: [HostProviderStatus], on host: SettingsHost) {
        accountRead[.providers]?[host.id] = nil
        providers[host.id] = rows
        save(rows, page: .providers, on: host.id)
    }
    public private(set) var extensions: [UUID: [HostExtension]] = [:]
    /// The sign-in a host runs for this client, while it shows.
    public private(set) var signIns: [UUID: HostSignInProgress] = [:]
    private var loginPage: [UUID: Page] = [:]
    private var harnessLoginProvider: [UUID: String] = [:]
    /// Polls that got no answer, by sign-in: true when the host was only slow.
    @ObservationIgnored private var unanswered: [UUID: Bool] = [:]

    public func progress(on host: SettingsHost, page: Page) -> HostSignInProgress? {
        loginPage[host.id] == page ? signIns[host.id] : nil
    }
    /// The host whose sign-in on `page` is still under way, or says why it failed.
    public func signingHost(in hosts: [SettingsHost], page: Page) -> SettingsHost? {
        hosts.first { host in progress(on: host, page: page).map { $0.phase != .done } == true }
    }
    /// What failed last, per host and page, in words.
    public private(set) var problems: [UUID: String] = [:]
    /// The problem each host's last failed read left, which reading that page again takes back.
    @ObservationIgnored private var readProblems: [UUID: (page: Page, message: String)] = [:]
    public private(set) var busy: Set<UUID> = []
    @ObservationIgnored private var forgotten: Set<UUID> = []
    // The page, a host notification and a finished login can all read accounts at once.
    @ObservationIgnored private var accountRead: [Page: [UUID: UUID]] = [:]

    /// How often a sign-in under way is asked about, and for how long at most.
    @ObservationIgnored public var pollInterval: Duration = .milliseconds(1500)
    public static let pollLimit = 220

    public init() {}

    public func forget(host: UUID) {
        forgotten.insert(host)
        remove(host: host)
    }

    /// The host takes changes here; an older one is read-only.
    public func canEdit(_ host: SettingsHost) -> Bool { host.serves(RemoteProtocol.hostConfigCapability) }

    /// The host lists its pi extensions and takes changes to them (`hostExtensions.v1`): the screen shows only here.
    public func servesExtensions(_ host: SettingsHost) -> Bool {
        canRead(host) && canEdit(host) && host.serves(RemoteProtocol.hostExtensionsCapability)
    }

    public func canRead(_ host: SettingsHost) -> Bool { host.serves(RemoteProtocol.hostInventoryCapability) }

    public func dismissProblem(on host: SettingsHost) { problems[host.id] = nil }

    private func clearReadProblem(_ page: Page, on host: SettingsHost) {
        if let failed = readProblems[host.id], failed.page == page {
            readProblems[host.id] = nil
            if problems[host.id] == failed.message { problems[host.id] = nil }
        }
    }

    /// Reads a page of the host afresh.
    public func refresh(_ page: Page, on host: SettingsHost) async {
        guard canRead(host), let client = host.client, !forgotten.contains(host.id) else { return }
        clearReadProblem(page, on: host)
        let readID: UUID?
        if page.harness != nil {
            guard host.serves(RemoteProtocol.harnessAccountsCapability) else { return }
            readID = UUID()
            accountRead[page, default: [:]][host.id] = readID
            if accounts[page]?[host.id] == nil { problems[host.id] = nil }
        } else { readID = nil }
        // However it ends, a read that is over doesn't hold off the next one.
        defer { if let readID, accountRead[page]?[host.id] == readID { accountRead[page]?[host.id] = nil } }
        let request: RemoteHostInventoryRequest = switch page {
        case .kestrel, .muse, .claude, .codex, .antigravity: .harnessAccounts(harness: page.rawValue)
        case .mcp: .mcp
        case .subagents: .subagents
        case .providers: .providers
        case .extensions: .extensions
        }
        do {
            let result = try await client.hostInventory(request)
            guard !Task.isCancelled, !forgotten.contains(host.id) else { return }
            if let readID {
                guard accountRead[page]?[host.id] == readID else { return }
                guard case .providers(let rows) = result else {
                    if page == .claude { claudeCheckFailed(on: host.id) }
                    if page == .muse { throw RemoteHostClientError.outcomeUnknown(message: "Couldn’t check Muse Code accounts. Try again.") }
                    return
                }
                updateAccounts(rows, page: page, on: host)
                return
            }
            switch result {
            case .mcp(let value): mcp[host.id] = value
            case .subagents(let value): profiles[host.id] = value
            case .providers(let value): setProviders(value, on: host)
            case .extensions(let value): extensions[host.id] = value
            case .subagent: break
            }
        } catch {
            guard !Task.isCancelled, !forgotten.contains(host.id) else { return }
            if let readID, accountRead[page]?[host.id] != readID { return }
            if page == .muse { accounts[page]?[host.id] = nil }
            if page == .claude { claudeCheckFailed(on: host.id) }
            // The page asked by itself and says the Mac is offline; it reads again once it's back.
            if (error as? RemoteHostClientError)?.isLostConnection == true { return }
            let message = settingsProblem(error)
            // Words a tap was already refused in stay the tap's, which only dismissing it takes back.
            if problems[host.id] != message || readProblems[host.id] != nil { readProblems[host.id] = (page, message) }
            problems[host.id] = message
        }
    }

    /// A completed sign-in can still be visible when this device or another signs out.
    private func updateAccounts(_ rows: [HostProviderStatus], page: Page, on host: SettingsHost) {
        accountRead[page]?[host.id] = nil
        // A background recheck can also recover a failed page read.
        if page == .claude { clearReadProblem(page, on: host) }
        // Recognize older hosts' check errors without masking a real expiry or missing install.
        let rows = rows.map { row in
            var row = row
            if page == .muse, row.auth == .notSignedIn, row.problem != nil { row.auth = .checkFailed }
            if page == .claude, row.id == "subscription", row.auth == .expired,
               row.problem == "Couldn’t check the Claude Code sign-in." { row.auth = .checkFailed }
            if page == .claude, row.id == "api-key", row.auth == .notSignedIn,
               row.problem == "Couldn’t read the Mac’s Keychain." { row.auth = .checkFailed }
            return row
        }
        accounts[page, default: [:]][host.id] = rows
        save(rows, page: page, on: host.id)
        if progress(on: host, page: page)?.phase == .done, let provider = harnessLoginProvider[host.id],
           !rows.contains(where: { $0.id == provider && ($0.isSignedIn || $0.auth == .checkFailed) }) {
            clearSignIn(on: host)
        }
    }

    /// One profile's Markdown and fingerprint, for its editor.
    public func profile(_ file: String, on host: SettingsHost) async -> HostSubagentProfileText? {
        guard canRead(host), let client = host.client else { return nil }
        do {
            if case .subagent(let text) = try await client.hostInventory(.subagent(file: file)) { return text }
        } catch {
            problems[host.id] = settingsProblem(error)
            readProblems[host.id] = nil
        }
        return nil
    }

    public enum MCPSave: Equatable, Sendable {
        case saved, failed
        /// The server changed on the Mac since the editor opened: nothing was saved. Saving again
        /// with this as `opened` replaces it.
        case changed(String)
    }

    /// Saves an editor's server. The host takes a whole entry, so an edit reads the server again
    /// first and doesn't silently undo a change made elsewhere.
    public func save(_ editor: MCPEditor, secrets: [String: String], on host: SettingsHost) async -> MCPSave {
        if let name = editor.replacing {
            guard case .mcpEntry(let current)? = await perform(.mcpEntry(name: name), on: host) else { return .failed }
            if current != editor.opened {
                problems[host.id] = "\(name) changed on \(host.name). Save again to replace it with what you typed."
                return .changed(current)
            }
        }
        let request = RemoteHostConfigRequest.mcpSave(json: editor.json, secrets: secrets, replacing: editor.replacing)
        return await perform(request, on: host) == nil ? .failed : .saved
    }

    /// What a profile's editor holds after reading the file again (the Mac reconnected): a draft the
    /// person changed stays, with the version it started from, so it isn't saved over a newer file.
    public static func reread(_ read: HostSubagentProfileText, loaded: HostSubagentProfileText?,
                              draft: String) -> (loaded: HostSubagentProfileText, draft: String) {
        guard let loaded, draft != loaded.text, draft != read.text else { return (read, read.text) }
        return (loaded, draft)
    }

    /// Sends one change and keeps what the host answers. Returns the answer, nil when it failed
    /// (the reason is in `problems`) or the host can't take it.
    @discardableResult
    public func perform(_ request: RemoteHostConfigRequest, on host: SettingsHost) async -> RemoteHostConfigResult? {
        guard canEdit(host), let client = host.client, !forgotten.contains(host.id) else { return nil }
        var accountPage: Page?
        if case .harnessAccount(let harness, _, _) = request {
            guard host.serves(RemoteProtocol.harnessAccountsCapability),
                  let page = [Page.kestrel, .muse, .claude, .codex, .antigravity].first(where: { $0.harness == harness }) else { return nil }
            accountPage = page
        }
        let page: Page? = switch request {
        case .providerSignIn, .providerAccount(_, .add): .providers
        case .harnessAccount(_, _, let action) where action.startsSignIn: accountPage
        case .mcpSignIn: .mcp
        default: nil
        }
        if let page, page != loginPage[host.id], let current = signIns[host.id], current.phase == .starting || current.phase == .waiting {
            problems[host.id] = "Finish or cancel the sign-in to \(current.name) first."
            return nil
        }
        busy.insert(host.id)
        problems[host.id] = nil
        readProblems[host.id] = nil
        defer { busy.remove(host.id) }
        do {
            let result = try await client.hostConfig(request)
            guard !forgotten.contains(host.id) else { return nil }
            // An answer already on the wire must not reopen a cancelled or replaced login.
            if case .signIn(let id, _) = request, signIns[host.id]?.id != id { return nil }
            if let accountPage, case .providers(let rows) = result {
                updateAccounts(rows, page: accountPage, on: host)
                return result
            }
            switch result {
            case .mcp(let value): mcp[host.id] = value
            case .subagents(let value): profiles[host.id] = value
            case .providers(let value): setProviders(value, on: host)
            case .extensions(let value): extensions[host.id] = value
            case .signIn(let value):
                if let page { loginPage[host.id] = page }
                if case .harnessAccount(_, let provider, let action) = request, action.startsSignIn { harnessLoginProvider[host.id] = provider }
                if let login = loginPage[host.id], value.phase == .done { accountRead[login]?[host.id] = nil }
                signIns[host.id] = value
            case .worktreeStorage, .mcpEntry, .subagent: break
            }
            if case .extensions = result {
                // A provider extension was added, switched or removed: the host lists its providers afresh.
                busy.remove(host.id)
                await refreshProvidersQuietly(on: host)
            }
            return result
        } catch {
            guard !forgotten.contains(host.id) else { return nil }
            // A poll the host never answered says nothing about the sign-in; only its refusal ends it.
            if case .signIn(let id, .poll) = request {
                switch error as? RemoteHostClientError {
                case .rejected?: break
                case .timeout?:
                    unanswered[id] = true
                    return nil
                default:
                    unanswered[id] = false
                    return nil
                }
            }
            problems[host.id] = settingsProblem(error)
            return nil
        }
    }

    /// Reads the providers again after an extension changed, if the host serves them; a failure
    /// here is not the change's.
    private func refreshProvidersQuietly(on host: SettingsHost) async {
        guard canRead(host), let client = host.client else { return }
        if let result = try? await client.hostInventory(.providers), case .providers(let value) = result, !forgotten.contains(host.id) {
            setProviders(value, on: host)
        }
    }

    /// Asks about the host's sign-in until it ends (or `pollLimit` asks), then reads the page it
    /// changes again. Cancelled with the task that runs it. A lost connection leaves the sign-in as it
    /// was, to be followed again with the host's new connection.
    public func follow(signInOn host: SettingsHost, page: Page) async {
        // Leave time to cancel Claude before the host expires the challenge at 330s.
        let limit = page == .claude ? 180 : Self.pollLimit
        for _ in 0..<limit {
            guard let progress = progress(on: host, page: page), progress.phase == .starting || progress.phase == .waiting else { break }
            try? await Task.sleep(for: pollInterval)
            guard !Task.isCancelled, signIns[host.id]?.id == progress.id, canEdit(host) else { return }
            guard await perform(.signIn(id: progress.id, action: .poll), on: host) == nil else { continue }
            if let slow = unanswered.removeValue(forKey: progress.id) {
                if slow { continue }
                return
            }
            if signIns[host.id]?.id == progress.id { signIns[host.id] = nil }
            return
        }
        if [.muse, .claude, .codex].contains(page), let current = progress(on: host, page: page),
           current.phase == .starting || current.phase == .waiting {
            // The device approval expired before the host reported a result. Release its
            // pending login and let the client dismiss the system authentication sheet.
            await cancelSignIn(on: host)
            if signIns[host.id] == nil, !forgotten.contains(host.id) {
                let name = page == .codex ? "ChatGPT" : page == .claude ? "Claude Code" : "Muse Code"
                problems[host.id] = "\(name) sign-in timed out. Try again."
            }
        } else if progress(on: host, page: page)?.phase == .done { await refresh(page, on: host) }
    }

    /// Sends the code or address the person pasted for the sign-in under way.
    public func complete(signInOn host: SettingsHost, with code: String, signInID: UUID? = nil, promptID: String? = nil) async {
        guard let progress = signIns[host.id], signInID == nil || signInID == progress.id else { return }
        // IDs belong to the rendered question, never whichever question polling read most recently.
        await perform(.signIn(id: signInID ?? progress.id, action: .complete(code, promptID: promptID)), on: host)
    }

    /// Ends the sign-in under way, and forgets it.
    public func cancelSignIn(on host: SettingsHost) async {
        guard let progress = signIns[host.id] else { return }
        signIns[host.id] = nil
        if progress.phase == .starting || progress.phase == .waiting {
            _ = try? await host.client?.hostConfig(.signIn(id: progress.id, action: .cancel))
        }
    }

    /// Drops a finished sign-in from the page.
    public func clearSignIn(on host: SettingsHost) { signIns[host.id] = nil }
}
