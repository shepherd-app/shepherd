import Foundation
import ShepherdCore
import ShepherdProtocol

/// Read-only, bounded, cached trusted publication and ancestry resolver for merged Shepherd PRs.
/// Uses the existing authorized `ForgeService.Runner` (`gh api graphql` and `gh api repos/.../compare/...`),
/// runs off main and server queues, never uses PR head as the squash merge SHA, and never infers
/// containment from increasing build numbers or release dates.
actor OrchestratorPublicationLookup {
    static let shared = OrchestratorPublicationLookup()

    struct Resolved: Equatable, Sendable {
        var publication: OrchestratorEvidenceDelivery.PublicationObservation?
        var installedContainment: OrchestratorEvidenceDelivery.InstalledObservation.Containment?
    }

    struct ReleaseTag: Equatable, Sendable {
        let tagName: String
        let channel: OrchestratorReleaseChannel
        let version: String
        let expectedAsset: String
        let commitOID: String
    }

    struct Snapshot: Equatable, Sendable {
        let mergeCommit: String
        let baseRefName: String?
        let releases: [ReleaseTag]
    }

    enum AncestryResult: Equatable, Sendable {
        case contained
        case notContained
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

    private let ttl: TimeInterval
    private let timeout: Duration
    private let clock: @Sendable () -> Date
    private var snapshotCache: [SnapshotKey: (at: Date, snapshot: Snapshot)] = [:]
    private var ancestryCache: [AncestryKey: Bool] = [:]
    private static let maxSnapshots = 64
    private static let maxAncestries = 256

    init(ttl: TimeInterval = ForgeService.ttl, timeout: Duration = .seconds(6), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.ttl = ttl
        self.timeout = timeout
        self.clock = clock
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

    /// Resolves trusted publication and exact host-version containment for a merged PR, bounded by `timeout`.
    /// Never throws; unavailable or timed-out lookups return empty results so unknown stays unknown.
    func resolve(
        repo: String,
        prNumber: Int,
        expectedChannel: OrchestratorReleaseChannel?,
        installedChannel: OrchestratorReleaseChannel?,
        installedVersion: String?,
        runner: @escaping ForgeService.Runner
    ) async -> Resolved {
        guard ForgeItemRef.isValidRepo(repo), prNumber > 0 else { return Resolved() }
        let timeoutDuration = timeout
        return await withTaskGroup(of: Resolved?.self) { group in
            group.addTask {
                await self.resolveUnbounded(
                    repo: repo,
                    prNumber: prNumber,
                    expectedChannel: expectedChannel,
                    installedChannel: installedChannel,
                    installedVersion: installedVersion,
                    runner: runner
                )
            }
            group.addTask {
                try? await Task.sleep(for: timeoutDuration)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? Resolved()
        }
    }

    private func resolveUnbounded(
        repo: String,
        prNumber: Int,
        expectedChannel: OrchestratorReleaseChannel?,
        installedChannel: OrchestratorReleaseChannel?,
        installedVersion: String?,
        runner: @escaping ForgeService.Runner
    ) async -> Resolved {
        guard let snapshot = await fetchSnapshot(repo: repo, prNumber: prNumber, runner: runner) else {
            return Resolved()
        }

        let targetChannel = expectedChannel ?? OrchestratorReleaseChannel(branch: snapshot.baseRefName)
        let matchingReleases = snapshot.releases.filter { release in
            guard let targetChannel else { return true }
            return release.channel == targetChannel
        }

        var checkedContainment: [String: AncestryResult] = [:]

        // 1. Check the host's exact running (channel, version) release if it exists among published non-draft releases.
        var installedContainment: OrchestratorEvidenceDelivery.InstalledObservation.Containment?
        var hostMatchedRelease: ReleaseTag?
        if let installedChannel, let installedVersion = Self.nonEmpty(installedVersion) {
            let compatible = targetChannel == nil
                || installedChannel == targetChannel
                || (installedChannel == .beta && targetChannel == .stable)
            if compatible {
                if let exact = snapshot.releases.first(where: { $0.channel == installedChannel && $0.version == installedVersion }) {
                    hostMatchedRelease = exact
                    let result = await checkAncestry(repo: repo, mergeCommit: snapshot.mergeCommit,
                                                     releaseCommit: exact.commitOID, runner: runner)
                    checkedContainment[exact.tagName] = result
                    switch result {
                    case .contained: installedContainment = .proven(tag: exact.tagName)
                    case .notContained: installedContainment = .disproven(tag: exact.tagName)
                    case .unknown: installedContainment = .unknown
                    }
                } else {
                    // Running version is not a verified published non-draft release in the snapshot:
                    // never infer containment from newer version numbers or dates alone.
                    installedContainment = .unknown
                }
            }
        }

        // 2. Determine publication status on the target channel using ancestry proof against mergeCommit.
        // If the host's exact release on the target channel already proved containment, reuse it without an extra API call.
        if let hostMatchedRelease,
           checkedContainment[hostMatchedRelease.tagName] == .contained,
           targetChannel == nil || hostMatchedRelease.channel == targetChannel {
            let pub = OrchestratorEvidenceDelivery.PublicationObservation(
                channel: hostMatchedRelease.channel,
                mergeCommit: snapshot.mergeCommit,
                state: .published(version: hostMatchedRelease.version, build: nil, tag: hostMatchedRelease.tagName, draft: false)
            )
            return Resolved(publication: pub, installedContainment: installedContainment)
        }

        guard let newest = matchingReleases.first else {
            return Resolved(publication: nil, installedContainment: installedContainment)
        }

        let newestResult: AncestryResult
        if let already = checkedContainment[newest.tagName] {
            newestResult = already
        } else {
            newestResult = await checkAncestry(repo: repo, mergeCommit: snapshot.mergeCommit,
                                               releaseCommit: newest.commitOID, runner: runner)
        }

        switch newestResult {
        case .contained:
            let pub = OrchestratorEvidenceDelivery.PublicationObservation(
                channel: newest.channel,
                mergeCommit: snapshot.mergeCommit,
                state: .published(version: newest.version, build: nil, tag: newest.tagName, draft: false)
            )
            return Resolved(publication: pub, installedContainment: installedContainment)
        case .notContained:
            let pub = OrchestratorEvidenceDelivery.PublicationObservation(
                channel: newest.channel,
                mergeCommit: snapshot.mergeCommit,
                state: .notPublished
            )
            return Resolved(publication: pub, installedContainment: installedContainment)
        case .unknown:
            return Resolved(publication: nil, installedContainment: installedContainment)
        }
    }

    // MARK: - GraphQL snapshot (PR mergeCommit + recent non-draft releases)

    private func fetchSnapshot(repo: String, prNumber: Int, runner: @escaping ForgeService.Runner) async -> Snapshot? {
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
        struct Releases: Decodable { var nodes: [ReleaseNode] }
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
                commitOID: commitOID
            )
        }

        return Snapshot(mergeCommit: mergeCommit, baseRefName: nonEmpty(pr.baseRefName), releases: releases)
    }

    // MARK: - Trusted repository ancestry via GitHub compare API

    private func checkAncestry(
        repo: String,
        mergeCommit: String,
        releaseCommit: String,
        runner: @escaping ForgeService.Runner
    ) async -> AncestryResult {
        if mergeCommit == releaseCommit { return .contained }
        let key = AncestryKey(repo: repo.lowercased(), mergeCommit: mergeCommit, releaseCommit: releaseCommit)
        if let cached = ancestryCache[key] {
            return cached ? .contained : .notContained
        }
        let command = Self.compareCommand(repo: repo, base: mergeCommit, head: releaseCommit)
        let output = await runner(command)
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
        var status: String
        var behind_by: Int?
    }

    static func parseCompare(_ output: ForgeOutput) -> AncestryResult {
        guard output.status == 0,
              let answer = try? JSONDecoder().decode(CompareAnswer.self, from: output.output) else {
            return .unknown
        }
        let status = answer.status.lowercased()
        let behind = answer.behind_by ?? 0
        if status == "identical" { return .contained }
        if status == "ahead" && behind == 0 { return .contained }
        if status == "behind" || status == "diverged" || behind > 0 { return .notContained }
        return .unknown
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
