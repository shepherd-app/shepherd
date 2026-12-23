import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol

/// What the Usage page reads a host through: its `RemoteHostClient`, or a stand-in in tests.
public protocol UsageClient: AnyObject, Sendable {
    func usage(_ request: RemoteUsageRequest) async throws -> RemoteUsageResult
    /// The host's providers' and harness accounts' limits (`hostInventory.v1`).
    func hostInventory(_ request: RemoteHostInventoryRequest) async throws -> RemoteHostInventoryResult
}

extension RemoteHostClient: UsageClient {}

/// A Mac the Usage page can ask, as the client knows it now.
public struct UsageHost: Identifiable, Sendable {
    public let id: UUID
    public let name: String
    /// nil while it isn't connected.
    public let client: (any UsageClient)?
    public let capabilities: Set<String>
    /// Its threads as last pushed, for the line that says they aren't counted.
    public let threads: Int?
    /// Changes when the client hears that the Mac's accounts or connection did.
    public let revision: String

    public init(id: UUID, name: String, client: (any UsageClient)?, capabilities: Set<String>, threads: Int? = nil,
                revision: String = "") {
        self.id = id
        self.name = name
        self.client = client
        self.capabilities = capabilities
        self.threads = threads
        self.revision = revision
    }

    /// The page asks again when this changes: a Mac connects, leaves, changes what it serves or says its accounts did
    /// (a harness's limits reach the host after its first answer).
    public var askKey: String { "\(id)|\(client != nil)|\(capabilities.count)|\(name)|\(revision)" }

    var answers: Bool { client != nil && capabilities.contains(RemoteProtocol.usageDashboardCapability) }
}

/// The Usage page's model, shared by the Mac and the iPhone and iPad: asks every Mac the page covers for its usage at once
/// (each answers for its own threads), adds the answers up and derives the page once per change. A Mac that is offline, too old
/// or fails is listed as not counted. Reads again on open and every minute while the page is on screen (`run`).
@MainActor @Observable
public final class UsageDashboardModel {
    public enum Phase: Equatable, Sendable {
        case loading
        case loaded
        /// Nothing could be read: no Mac answered.
        case failed(String)
    }

    public var period: UsagePeriod = .month {
        didSet { if period != oldValue { Task { await reload() } } }
    }
    /// nil: all harnesses.
    public var harness: String? {
        didSet { if harness != oldValue { derive() } }
    }
    /// nil: all Macs.
    public var host: UUID? {
        didSet { if host != oldValue { derive() } }
    }

    public private(set) var phase: Phase = .loading
    public private(set) var page: UsagePage?
    /// The harnesses the menu offers: those any Mac answered with.
    public private(set) var harnessChoices: [String] = []
    /// The Macs the menu offers.
    public private(set) var hostChoices: [(id: UUID, name: String)] = []

    @ObservationIgnored public var hosts: [UsageHost] = [] {
        didSet { hostChoices = hosts.map { ($0.id, $0.name) } }
    }
    @ObservationIgnored private var answers: [UUID: Result<UsageDashboard, Error>] = [:]
    @ObservationIgnored private var limits: [UUID: [String: [HostProviderStatus]]] = [:]
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let zone: TimeZone
    @ObservationIgnored public var refreshInterval: Duration = .seconds(60)

    public init(hosts: [UsageHost] = [], zone: TimeZone = .current) {
        self.zone = zone
        self.hosts = hosts
        hostChoices = hosts.map { ($0.id, $0.name) }
    }

    /// Reads now and then every `refreshInterval` until the calling task ends (the page leaves the screen).
    public func run() async {
        while !Task.isCancelled {
            await reload()
            try? await Task.sleep(for: refreshInterval)
        }
    }

    /// Asks every connected Mac that serves usage for the period, all at once.
    public func reload() async {
        generation += 1
        let mine = generation
        if page == nil { phase = .loading }
        let query = UsageDashboardQuery(period: period, timeZone: zone)
        let asked = hosts.filter(\.answers).compactMap { host in host.client.map { (host.id, $0) } }
        var results: [UUID: Result<UsageDashboard, Error>] = [:]
        var accounts: [UUID: [String: [HostProviderStatus]]] = [:]
        await withTaskGroup(of: (UUID, Result<UsageDashboard, Error>, [String: [HostProviderStatus]]).self) { group in
            for (id, client) in asked {
                group.addTask {
                    let result: Result<UsageDashboard, Error>
                    do {
                        guard case .dashboard(let dashboard) = try await client.usage(.dashboard(query)) else {
                            throw RemoteHostClientError.rejected(code: "protocol", message: "unexpected usage reply")
                        }
                        result = .success(dashboard)
                    } catch { result = .failure(error) }
                    // Asking starts agy there, so only for a Mac with Antigravity threads in the period.
                    let ran = (try? result.get())?.harnesses.contains { $0.harness == "antigravity" } ?? false
                    return (id, result, await Self.accounts(client, antigravity: ran))
                }
            }
            for await (id, result, found) in group {
                results[id] = result
                accounts[id] = found
            }
        }
        guard mine == generation else { return }
        answers = results
        limits = accounts
        derive()
    }

    /// Sets (or clears) `model`'s price on one Mac, then reads again: the Mac the page is narrowed to, else the first that
    /// answers (This Mac, on a Mac). The fleet's sync takes it to every other Mac of the fleet, asleep ones when they wake, so it
    /// isn't sent to each. One that fails passes it to the next. Throws when no Mac took it.
    public func setPrice(_ price: UsagePrice?, for model: String) async throws {
        let answering = hosts.filter(\.answers)
        let ordered = answering.filter { $0.id == host } + answering.filter { $0.id != host }
        var failure: Error?
        for client in ordered.compactMap(\.client) {
            do {
                _ = try await client.usage(.setPrice(model: model, price: price))
                failure = nil
                break
            } catch { failure = error }
        }
        if let failure { throw failure }
        await reload()
    }

    /// The providers' and harness accounts' limits a host reports, by harness. A host that can't say has none.
    nonisolated private static func accounts(_ client: any UsageClient, antigravity: Bool) async -> [String: [HostProviderStatus]] {
        var found: [String: [HostProviderStatus]] = [:]
        for (harness, request) in [("pi", RemoteHostInventoryRequest.providers), ("kestrel", .harnessAccounts(harness: "kestrel")),
                                   ("muse", .harnessAccounts(harness: "muse"))] {
            if case .providers(let statuses)? = try? await client.hostInventory(request) { found[harness] = statuses }
        }
        if antigravity, case .providers(let statuses)? = try? await client.hostInventory(.harnessAccounts(harness: "antigravity")) {
            // Its row's detail is agy's version, not a plan's name.
            found["antigravity"] = statuses.map { status in
                var status = status
                status.detail = nil
                return status
            }
        }
        return found
    }

    /// The page from the answers kept, for the harness and Macs picked.
    private func derive() {
        let shown = hosts.filter { host == nil || $0.id == host }
        var coverage: [UsageCoverage] = []
        var dashboards: [UsageDashboard] = []
        for host in shown {
            if host.client == nil {
                coverage.append(.init(name: host.name, threads: host.threads, problem: .noAnswer))
            } else if !host.capabilities.contains(RemoteProtocol.usageDashboardCapability) {
                coverage.append(.init(name: host.name, threads: host.threads, problem: .tooOld))
            } else {
                switch answers[host.id] {
                case .success(let dashboard)?: dashboards.append(dashboard)
                case .failure(let error)?: coverage.append(.init(name: host.name, threads: host.threads, problem: Self.problem(error)))
                case nil: break
                }
            }
        }
        guard let merged = UsageMerge.merge(dashboards) else {
            // Nothing answered yet: still loading while a read is out, else say why.
            if !answers.isEmpty || hosts.allSatisfy({ !$0.answers }) {
                phase = .failed(coverage.first?.sentence ?? "No Mac answered.")
                page = nil
            }
            return
        }
        harnessChoices = Array(Set(merged.harnesses.map(\.harness))).sorted { (UsagePage.rank($0), $0) < (UsagePage.rank($1), $1) }
        // Each harness's account: from the Macs shown, the provider its most used model runs on first.
        var byHarness: [String: UsageLimits] = [:]
        for harness in Set(merged.harnesses.map(\.harness)) {
            let providers = merged.models.filter { $0.harness == harness }.sorted { $0.amount.tokens > $1.amount.tokens }
                .compactMap { $0.model.split(separator: "/", maxSplits: 1).first.map(String.init) }
            let statuses = shown.flatMap { limits[$0.id]?[harness] ?? [] }
            byHarness[harness] = UsageLimits.pick(statuses, providers: providers)
        }
        let next = UsagePage(merged, harness: harness, limits: byHarness, coverage: coverage, zone: zone)
        if page != next { page = next }
        if phase != .loaded { phase = .loaded }
    }

    private static func problem(_ error: Error) -> UsageCoverage.Problem {
        if case RemoteHostClientError.rejected(let code, let message) = error {
            return code == "update_required" || code == "unsupported" ? .tooOld : .failed(message)
        }
        return .noAnswer
    }
}
