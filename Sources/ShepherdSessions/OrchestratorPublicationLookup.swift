import Foundation
import ShepherdCore
import ShepherdProtocol

/// Shared lock-protected deadline flag checked before every follow-on request or cache write
/// so timed-out noncooperative operations never issue extra calls or pollute caches.
final class OrchestratorDeadlineFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var expired = false

    var isExpired: Bool { lock.withLock { expired } }
    func expire() { lock.withLock { expired = true } }
}

private final class OrchestratorDeadlineGate<V: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private var continuation: CheckedContinuation<V?, Never>?

    init(_ continuation: CheckedContinuation<V?, Never>) {
        self.continuation = continuation
    }

    func finish(_ value: V?) {
        let target: CheckedContinuation<V?, Never>? = lock.withLock {
            guard !resumed else { return nil }
            resumed = true
            let c = continuation
            continuation = nil
            return c
        }
        target?.resume(returning: value)
    }
}

/// Races an async operation against a real wall-clock deadline without waiting for uncancellable
/// continuations (unlike `withTaskGroup`, which blocks until every child finishes).
func raceWithRealDeadline<T: Sendable>(
    _ duration: Duration,
    operation: @escaping @Sendable (OrchestratorDeadlineFlag) async -> T
) async -> T? {
    let flag = OrchestratorDeadlineFlag()
    return await withCheckedContinuation { continuation in
        let gate = OrchestratorDeadlineGate<T>(continuation)
        let timer = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: duration)
            flag.expire()
            gate.finish(nil)
        }
        Task.detached(priority: .userInitiated) {
            let result = await operation(flag)
            timer.cancel()
            if flag.isExpired {
                gate.finish(nil)
            } else {
                gate.finish(result)
            }
        }
    }
}

/// Read-only, bounded, cached trusted publication and ancestry resolver for merged Shepherd PRs.
/// Uses the existing authorized `ForgeService.Runner` (`gh api graphql` and `gh api repos/.../...`),
/// runs off main and server queues, enforces real caller deadlines, respects `scripts/release.py`
/// appcast eligibility (`shepherd-appcast.json`), never uses PR head as the squash merge SHA, and
/// never infers containment from increasing build numbers, release dates, or partial compare data.
actor OrchestratorPublicationLookup {
    static let shared = OrchestratorPublicationLookup()

    struct Resolved: Equatable, Sendable {
        var resolvedBaseBranch: String?
        var publication: OrchestratorEvidenceDelivery.PublicationObservation?
        var installedContainment: OrchestratorEvidenceDelivery.InstalledObservation.Containment?
        var offeredContainment: OrchestratorEvidenceDelivery.InstalledObservation.Containment?
    }

    struct ReleaseTag: Equatable, Sendable {
        let tagName: String
        let channel: OrchestratorReleaseChannel
        let version: String
        let expectedAsset: String
        let commitOID: String
        let hasAppcastPolicy: Bool
    }

    struct Snapshot: Equatable, Sendable {
        let mergeCommit: String
        let baseRefName: String?
        let releases: [ReleaseTag]
        let hasNextPage: Bool
    }

    enum AncestryResult: Equatable, Sendable {
        case contained
        case notContained
        case unknown
    }

    enum EligibilityResult: Equatable, Sendable {
        case eligible
        case ineligible
        case unknown
    }

    private struct SnapshotKey: Hashable {
        let repo: String
        let prNumber: Int
    }

    private struct AncestryKey: Hashable {
        let repo: String
        let mergeCommit: String
        let releaseCommit: String
    }

    private struct EligibilityKey: Hashable {
        let repo: String
        let tagName: String
    }

    private let ttl: TimeInterval
    private let timeout: Duration
    private let maxInFlight: Int
    private let clock: @Sendable () -> Date
    private var inFlightCount = 0
    private var snapshotCache: [SnapshotKey: (at: Date, snapshot: Snapshot)] = [:]
    private var ancestryCache: [AncestryKey: Bool] = [:]
    private var eligibilityCache: [EligibilityKey: (at: Date, eligible: Bool)] = [:]
    private static let maxSnapshots = 64
    private static let maxAncestries = 256
    private static let maxEligibilities = 128
    private static let maxCandidateChecks = 3

    init(
        ttl: TimeInterval = ForgeService.ttl,
        timeout: Duration = .seconds(6),
        maxInFlight: Int = 4,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.ttl = ttl
        self.timeout = timeout
        self.maxInFlight = max(1, maxInFlight)
        self.clock = clock
    }

    var currentInFlightCount: Int { inFlightCount }

    private func tryAcquireSlot() -> Bool {
        guard inFlightCount < maxInFlight else { return false }
        inFlightCount += 1
        return true
    }

    private func releaseSlot() {
        inFlightCount = max(0, inFlightCount - 1)
    }

    /// Parses a Shepherd release tag according to `scripts/release.py` rules.
    /// Rejects retired RCs (`vX.Y.Z-rc.N`) and arbitrary non-release tags.
    static func parseTag(_ tag: String) -> (channel: OrchestratorReleaseChannel, version: String, expectedAsset: String)? {
        if tag.hasPrefix("nightly-") {
            let stamp = String(tag.dropFirst("nightly-".count))
            guard stamp.count == 12, stamp.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return (.nightly, "0.0.0-nightly.\(stamp)", "Shepherd-Nightly.dmg")
        }
        guard tag.hasPrefix("v") else { return nil }
        let rest = String(tag.dropFirst())
        if let betaRange = rest.range(of: "-beta.") {
            let core = String(rest[..<betaRange.lowerBound])
            let betaNum = String(rest[betaRange.upperBound...])
            guard isThreePartVersion(core), !betaNum.isEmpty, betaNum.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return (.beta, rest, "Shepherd.dmg")
        }
        guard isThreePartVersion(rest) else { return nil }
        return (.stable, rest, "Shepherd.dmg")
    }

    private static func isThreePartVersion(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    /// Resolves trusted publication and exact host/offered-version containment for a merged PR.
    /// Enforces a real caller deadline even if `runner` blocks on an uncancellable continuation,
    /// caps concurrent in-flight work, and prevents follow-on requests or cache writes after timeout.
    nonisolated func resolve(
        repo: String,
        prNumber: Int,
        storedBaseBranch: String?,
        installedChannel: OrchestratorReleaseChannel?,
        installedVersion: String?,
        offeredChannel: OrchestratorReleaseChannel? = nil,
        offeredVersion: String? = nil,
        runner: @escaping ForgeService.Runner
    ) async -> Resolved {
        guard ForgeItemRef.isValidRepo(repo), prNumber > 0 else { return Resolved() }
        guard await tryAcquireSlot() else { return Resolved() }
        let timeoutDuration = await timeout
        let result = await raceWithRealDeadline(timeoutDuration) { flag in
            defer { Task { await self.releaseSlot() } }
            return await self.resolveBounded(
                repo: repo,
                prNumber: prNumber,
                storedBaseBranch: storedBaseBranch,
                installedChannel: installedChannel,
                installedVersion: installedVersion,
                offeredChannel: offeredChannel,
                offeredVersion: offeredVersion,
                runner: runner,
                deadline: flag
            )
        }
        return result ?? Resolved()
    }

    private func resolveBounded(
        repo: String,
        prNumber: Int,
        storedBaseBranch: String?,
        installedChannel: OrchestratorReleaseChannel?,
        installedVersion: String?,
        offeredChannel: OrchestratorReleaseChannel?,
        offeredVersion: String?,
        runner: @escaping ForgeService.Runner,
        deadline: OrchestratorDeadlineFlag
    ) async -> Resolved {
        guard !deadline.isExpired else { return Resolved() }
        guard let snapshot = await fetchSnapshot(repo: repo, prNumber: prNumber, runner: runner, deadline: deadline) else {
            return Resolved()
        }
        guard !deadline.isExpired else { return Resolved() }

        // F4: If stored base was nil and fetched base is a non-release/feature branch, never match any channel.
        let effectiveBase = Self.nonEmpty(storedBaseBranch) ?? snapshot.baseRefName
        guard let effectiveBase else {
            return Resolved()
        }
        guard let targetChannel = OrchestratorReleaseChannel(branch: effectiveBase) else {
            return Resolved(resolvedBaseBranch: effectiveBase)
        }

        let matchingReleases = snapshot.releases.filter { $0.channel == targetChannel }
        var checkedAncestry: [String: AncestryResult] = [:]
        var checkedEligibility: [String: EligibilityResult] = [:]

        func eligibility(of release: ReleaseTag) async -> EligibilityResult {
            if let existing = checkedEligibility[release.tagName] { return existing }
            let result = await verifyAppcastEligibility(repo: repo, release: release, runner: runner, deadline: deadline)
            checkedEligibility[release.tagName] = result
            return result
        }

        func ancestry(of release: ReleaseTag) async -> AncestryResult {
            if let existing = checkedAncestry[release.tagName] { return existing }
            let result = await checkAncestry(repo: repo, mergeCommit: snapshot.mergeCommit,
                                             releaseCommit: release.commitOID, runner: runner, deadline: deadline)
            checkedAncestry[release.tagName] = result
            return result
        }

        // 1. Check the host's exact running (channel, version) release if compatible with targetChannel.
        var installedContainment: OrchestratorEvidenceDelivery.InstalledObservation.Containment?
        var hostMatchedRelease: ReleaseTag?
        if let installedChannel, installedChannel.accepts(targetChannel),
           let installedVersion = Self.nonEmpty(installedVersion) {
            if let exact = snapshot.releases.first(where: { installedChannel.accepts($0.channel) && $0.version == installedVersion }) {
                hostMatchedRelease = exact
                let anc = await ancestry(of: exact)
                guard !deadline.isExpired else { return Resolved() }
                switch anc {
                case .contained: installedContainment = .proven(tag: exact.tagName)
                case .notContained: installedContainment = .disproven(tag: exact.tagName)
                case .unknown: installedContainment = .unknown
                }
            } else {
                installedContainment = .unknown
            }
        }

        // 2. Check the exact offered release (F2) for appcast eligibility AND ancestry containment.
        var offeredContainment: OrchestratorEvidenceDelivery.InstalledObservation.Containment?
        if let offeredChannel, offeredChannel.accepts(targetChannel),
           let offeredVersion = Self.nonEmpty(offeredVersion) {
            if let exactOffer = snapshot.releases.first(where: { offeredChannel.accepts($0.channel) && $0.version == offeredVersion }) {
                let elig = await eligibility(of: exactOffer)
                guard !deadline.isExpired else { return Resolved() }
                switch elig {
                case .eligible:
                    let anc = await ancestry(of: exactOffer)
                    guard !deadline.isExpired else { return Resolved() }
                    switch anc {
                    case .contained: offeredContainment = .proven(tag: exactOffer.tagName)
                    case .notContained: offeredContainment = .disproven(tag: exactOffer.tagName)
                    case .unknown: offeredContainment = .unknown
                    }
                case .ineligible:
                    offeredContainment = .disproven(tag: exactOffer.tagName)
                case .unknown:
                    offeredContainment = .unknown
                }
            } else {
                offeredContainment = .unknown
            }
        }

        // 3. Determine publication on targetChannel respecting appcast eligibility, maintenance ordering, rollback, and coverage (F3).
        var newestEligible: (release: ReleaseTag, ancestry: AncestryResult)?
        var firstContainedEligible: ReleaseTag?
        var anyInconclusive = false
        var eligibleCountChecked = 0
        var totalMatchingVisited = 0

        for release in matchingReleases.prefix(Self.maxCandidateChecks) {
            guard !deadline.isExpired else { return Resolved() }
            totalMatchingVisited += 1
            let elig = await eligibility(of: release)
            guard !deadline.isExpired else { return Resolved() }
            switch elig {
            case .ineligible:
                continue
            case .unknown:
                anyInconclusive = true
                continue
            case .eligible:
                eligibleCountChecked += 1
                let anc = await ancestry(of: release)
                guard !deadline.isExpired else { return Resolved() }
                if newestEligible == nil {
                    newestEligible = (release, anc)
                }
                switch anc {
                case .contained:
                    if firstContainedEligible == nil { firstContainedEligible = release }
                case .notContained:
                    break
                case .unknown:
                    anyInconclusive = true
                }
                // Stop early if the newest eligible release itself contains mergeCommit.
                if newestEligible?.ancestry == .contained { break }
            }
        }

        let publication: OrchestratorEvidenceDelivery.PublicationObservation?
        if let newest = newestEligible, newest.ancestry == .contained {
            publication = .init(
                channel: newest.release.channel,
                mergeCommit: snapshot.mergeCommit,
                state: .published(version: newest.release.version, build: nil, tag: newest.release.tagName, draft: false)
            )
        } else if let earlier = firstContainedEligible, let newest = newestEligible, newest.ancestry == .notContained {
            // An earlier eligible release contained the commit, but a newer eligible release on the same channel does not (rollback / maintenance branch ordering).
            publication = .init(
                channel: earlier.channel,
                mergeCommit: snapshot.mergeCommit,
                state: .rolledBack(version: earlier.version, build: nil, reason: "absent from newer \(newest.release.tagName)")
            )
        } else if let hostMatchedRelease,
                  hostMatchedRelease.channel == targetChannel,
                  checkedAncestry[hostMatchedRelease.tagName] == .contained,
                  await eligibility(of: hostMatchedRelease) == .eligible {
            guard !deadline.isExpired else { return Resolved() }
            if let newest = newestEligible, newest.ancestry == .notContained {
                publication = .init(
                    channel: hostMatchedRelease.channel,
                    mergeCommit: snapshot.mergeCommit,
                    state: .rolledBack(version: hostMatchedRelease.version, build: nil, reason: "absent from newer \(newest.release.tagName)")
                )
            } else {
                publication = .init(
                    channel: hostMatchedRelease.channel,
                    mergeCommit: snapshot.mergeCommit,
                    state: .published(version: hostMatchedRelease.version, build: nil, tag: hostMatchedRelease.tagName, draft: false)
                )
            }
        } else if !snapshot.hasNextPage,
                  !anyInconclusive,
                  totalMatchingVisited == matchingReleases.count,
                  eligibleCountChecked > 0 {
            // Complete non-truncated release list, every eligible release checked and proven not to contain mergeCommit.
            publication = .init(
                channel: targetChannel,
                mergeCommit: snapshot.mergeCommit,
                state: .notPublished
            )
        } else {
            // Missing coverage, truncated release window, or inconclusive checks: prefer unknown.
            publication = nil
        }

        return Resolved(
            resolvedBaseBranch: effectiveBase,
            publication: publication,
            installedContainment: installedContainment,
            offeredContainment: offeredContainment
        )
    }

    // MARK: - GraphQL snapshot (PR mergeCommit + recent non-draft releases)

    private func fetchSnapshot(
        repo: String,
        prNumber: Int,
        runner: @escaping ForgeService.Runner,
        deadline: OrchestratorDeadlineFlag
    ) async -> Snapshot? {
        guard !deadline.isExpired else { return nil }
        let key = SnapshotKey(repo: repo.lowercased(), prNumber: prNumber)
        let now = clock()
        if let cached = snapshotCache[key], now.timeIntervalSince(cached.at) < ttl {
            return cached.snapshot
        }
        snapshotCache.removeValue(forKey: key)

        let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let command = Self.snapshotCommand(owner: parts[0], name: parts[1], prNumber: prNumber)
        let output = await runner(command)
        guard !deadline.isExpired else { return nil }
        guard let snapshot = Self.parseSnapshot(output, expectedRepo: repo, expectedNumber: prNumber) else {
            return nil
        }
        if snapshotCache.count >= Self.maxSnapshots,
           let oldest = snapshotCache.min(by: { $0.value.at < $1.value.at })?.key {
            snapshotCache.removeValue(forKey: oldest)
        }
        snapshotCache[key] = (now, snapshot)
        return snapshot
    }

    static func snapshotCommand(owner: String, name: String, prNumber: Int) -> ForgeCommand {
        let query = """
        query($owner:String!, $name:String!, $number:Int!) {
          repository(owner:$owner, name:$name) {
            nameWithOwner
            pullRequest(number:$number) {
              number
              state
              baseRefName
              mergeCommit { oid }
            }
            releases(first:12, orderBy:{field:CREATED_AT, direction:DESC}) {
              pageInfo { hasNextPage }
              nodes {
                tagName
                isDraft
                tag {
                  target {
                    __typename
                    ... on Commit { oid }
                    ... on Tag { target { ... on Commit { oid } } }
                  }
                }
                releaseAssets(first:10) {
                  nodes { name }
                }
              }
            }
          }
        }
        """
        return ForgeCommand([
            "gh", "api", "graphql", "--hostname", "github.com",
            "-f", "query=\(query)",
            "-f", "owner=\(owner)",
            "-f", "name=\(name)",
            "-F", "number=\(prNumber)",
        ])
    }

    private struct GraphQLAnswer: Decodable {
        struct Error: Decodable {}
        var errors: [Error]?
        struct Data: Decodable { var repository: Repository? }
        var data: Data?
        struct Repository: Decodable {
            var nameWithOwner: String
            var pullRequest: PullRequest?
            var releases: Releases?
        }
        struct PullRequest: Decodable {
            var number: Int
            var state: String
            var baseRefName: String?
            var mergeCommit: Commit?
        }
        struct Commit: Decodable { var oid: String }
        struct PageInfo: Decodable { var hasNextPage: Bool? }
        struct Releases: Decodable {
            var pageInfo: PageInfo?
            var nodes: [ReleaseNode]
        }
        struct ReleaseNode: Decodable {
            var tagName: String
            var isDraft: Bool
            var tag: TagRef?
            var releaseAssets: Assets?
        }
        struct TagRef: Decodable { var target: TagTarget? }
        struct TagTarget: Decodable {
            var oid: String?
            var target: Commit?
        }
        struct Assets: Decodable {
            struct Asset: Decodable { var name: String }
            var nodes: [Asset]
        }
    }

    static func parseSnapshot(_ output: ForgeOutput, expectedRepo: String, expectedNumber: Int) -> Snapshot? {
        guard output.status == 0,
              let answer = try? JSONDecoder().decode(GraphQLAnswer.self, from: output.output),
              answer.errors?.isEmpty != false,
              let repo = answer.data?.repository,
              repo.nameWithOwner.lowercased() == expectedRepo.lowercased(),
              let pr = repo.pullRequest,
              pr.number == expectedNumber,
              pr.state.uppercased() == "MERGED",
              let mergeCommit = pr.mergeCommit?.oid,
              OrchestratorWork.isCommitOID(mergeCommit) else {
            return nil
        }

        let releases: [ReleaseTag] = (repo.releases?.nodes ?? []).compactMap { node in
            guard !node.isDraft,
                  let parsed = parseTag(node.tagName) else { return nil }
            let assetNames = Set(node.releaseAssets?.nodes.map(\.name) ?? [])
            guard assetNames.contains(parsed.expectedAsset) else { return nil }
            let commitOID = node.tag?.target?.oid ?? node.tag?.target?.target?.oid
            guard let commitOID, OrchestratorWork.isCommitOID(commitOID) else { return nil }
            return ReleaseTag(
                tagName: node.tagName,
                channel: parsed.channel,
                version: parsed.version,
                expectedAsset: parsed.expectedAsset,
                commitOID: commitOID,
                hasAppcastPolicy: assetNames.contains("shepherd-appcast.json")
            )
        }

        // If pageInfo is absent, conservatively treat coverage as incomplete (hasNextPage = true).
        let hasNextPage = repo.releases?.pageInfo?.hasNextPage ?? true
        return Snapshot(mergeCommit: mergeCommit, baseRefName: nonEmpty(pr.baseRefName),
                        releases: releases, hasNextPage: hasNextPage)
    }

    // MARK: - Appcast eligibility (`shepherd-appcast.json` per `scripts/release.py`)

    private func verifyAppcastEligibility(
        repo: String,
        release: ReleaseTag,
        runner: @escaping ForgeService.Runner,
        deadline: OrchestratorDeadlineFlag
    ) async -> EligibilityResult {
        // Unmarked historical release without `shepherd-appcast.json`: eligible when DMG is present.
        guard release.hasAppcastPolicy else { return .eligible }
        guard !deadline.isExpired else { return .unknown }

        let key = EligibilityKey(repo: repo.lowercased(), tagName: release.tagName)
        let now = clock()
        if let cached = eligibilityCache[key], now.timeIntervalSince(cached.at) < ttl {
            return cached.eligible ? .eligible : .ineligible
        }
        eligibilityCache.removeValue(forKey: key)

        let tagOutput = await runner(Self.releaseByTagCommand(repo: repo, tag: release.tagName))
        guard !deadline.isExpired else { return .unknown }
        guard let assetID = Self.parsePolicyAssetID(tagOutput, expectedTag: release.tagName) else {
            return .unknown
        }

        let policyOutput = await runner(Self.releaseAssetCommand(repo: repo, assetID: assetID))
        guard !deadline.isExpired else { return .unknown }
        let result = Self.parseAppcastPolicy(policyOutput, expectedTag: release.tagName)
        switch result {
        case .eligible:
            storeEligibility(key, at: now, eligible: true)
        case .ineligible:
            storeEligibility(key, at: now, eligible: false)
        case .unknown:
            break
        }
        return result
    }

    private func storeEligibility(_ key: EligibilityKey, at now: Date, eligible: Bool) {
        if eligibilityCache.count >= Self.maxEligibilities,
           let oldest = eligibilityCache.min(by: { $0.value.at < $1.value.at })?.key {
            eligibilityCache.removeValue(forKey: oldest)
        }
        eligibilityCache[key] = (now, eligible)
    }

    static func releaseByTagCommand(repo: String, tag: String) -> ForgeCommand {
        ForgeCommand(["gh", "api", "--hostname", "github.com", "repos/\(repo)/releases/tags/\(tag)"])
    }

    static func releaseAssetCommand(repo: String, assetID: Int) -> ForgeCommand {
        ForgeCommand([
            "gh", "api", "--hostname", "github.com",
            "-H", "Accept: application/octet-stream",
            "repos/\(repo)/releases/assets/\(assetID)",
        ])
    }

    private struct RESTRelease: Decodable {
        var tag_name: String?
        var draft: Bool?
        struct Asset: Decodable {
            var id: Int?
            var name: String?
        }
        var assets: [Asset]?
    }

    static func parsePolicyAssetID(_ output: ForgeOutput, expectedTag: String) -> Int? {
        guard output.status == 0,
              let release = try? JSONDecoder().decode(RESTRelease.self, from: output.output),
              release.draft == false,
              release.tag_name == expectedTag,
              let asset = release.assets?.first(where: { $0.name == "shepherd-appcast.json" }),
              let id = asset.id, id > 0 else {
            return nil
        }
        return id
    }

    private struct AppcastPolicy: Decodable {
        var version: Int?
        var tag: String?
        var eligible: Bool?
    }

    /// Validates `shepherd-appcast.json` matching `scripts/release.py` (`version == 1`, exact `tag`, boolean `eligible`).
    static func parseAppcastPolicy(_ output: ForgeOutput, expectedTag: String) -> EligibilityResult {
        guard output.status == 0,
              let policy = try? JSONDecoder().decode(AppcastPolicy.self, from: output.output),
              policy.version == 1,
              policy.tag == expectedTag,
              let eligible = policy.eligible else {
            return .unknown
        }
        return eligible ? .eligible : .ineligible
    }

    // MARK: - Trusted repository ancestry via GitHub compare API (F6)

    private func checkAncestry(
        repo: String,
        mergeCommit: String,
        releaseCommit: String,
        runner: @escaping ForgeService.Runner,
        deadline: OrchestratorDeadlineFlag
    ) async -> AncestryResult {
        if mergeCommit == releaseCommit { return .contained }
        guard !deadline.isExpired else { return .unknown }
        let key = AncestryKey(repo: repo.lowercased(), mergeCommit: mergeCommit, releaseCommit: releaseCommit)
        if let cached = ancestryCache[key] {
            return cached ? .contained : .notContained
        }
        let command = Self.compareCommand(repo: repo, base: mergeCommit, head: releaseCommit)
        let output = await runner(command)
        guard !deadline.isExpired else { return .unknown }
        let result = Self.parseCompare(output)
        switch result {
        case .contained:
            storeAncestry(key, value: true)
        case .notContained:
            storeAncestry(key, value: false)
        case .unknown:
            break
        }
        return result
    }

    private func storeAncestry(_ key: AncestryKey, value: Bool) {
        if ancestryCache.count >= Self.maxAncestries, let first = ancestryCache.keys.first {
            ancestryCache.removeValue(forKey: first)
        }
        ancestryCache[key] = value
    }

    static func compareCommand(repo: String, base: String, head: String) -> ForgeCommand {
        ForgeCommand([
            "gh", "api", "--hostname", "github.com",
            "repos/\(repo)/compare/\(base)...\(head)",
        ])
    }

    private struct CompareAnswer: Decodable {
        var status: String?
        var ahead_by: Int?
        var behind_by: Int?
    }

    /// Strict compare parser (F6): missing `behind_by`, missing `ahead_by`, or partial/contradictory data
    /// can never prove containment and stays `.unknown`.
    static func parseCompare(_ output: ForgeOutput) -> AncestryResult {
        guard output.status == 0,
              let answer = try? JSONDecoder().decode(CompareAnswer.self, from: output.output),
              let status = answer.status?.lowercased(),
              let behind = answer.behind_by,
              let ahead = answer.ahead_by,
              behind >= 0, ahead >= 0 else {
            return .unknown
        }
        if status == "identical" && behind == 0 && ahead == 0 { return .contained }
        if status == "ahead" && behind == 0 && ahead > 0 { return .contained }
        if status == "behind" || status == "diverged" || behind > 0 { return .notContained }
        return .unknown
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
