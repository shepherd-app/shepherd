import Foundation

/// Release channel for delivery-lifecycle evidence (publication, availability, installed version).
public enum OrchestratorReleaseChannel: String, Codable, Hashable, Sendable {
    case nightly, beta, stable

    /// Maps a merged base branch to its automatic release channel in Shepherd.
    /// Feature or unknown branches return nil so they are never misclassified as shipping channels.
    public init?(branch: String?) {
        guard let raw = branch?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return nil }
        let name = raw.hasPrefix("refs/heads/") ? String(raw.dropFirst("refs/heads/".count)) : raw
        switch name {
        case "nightly": self = .nightly
        case "master": self = .stable
        default: return nil
        }
    }

    public init?(channelName: String?) {
        guard let raw = channelName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return nil }
        switch raw {
        case "nightly": self = .nightly
        case "beta": self = .beta
        case "stable": self = .stable
        default: return nil
        }
    }

    /// Whether a host or feed riding `self` can receive or run a release from `releaseChannel`.
    /// Per `docs/releases.md`, Beta is a superset carrying both beta and stable; Nightly is isolated.
    public func accepts(_ releaseChannel: OrchestratorReleaseChannel) -> Bool {
        switch (self, releaseChannel) {
        case (.nightly, .nightly), (.stable, .stable), (.beta, .beta), (.beta, .stable):
            return true
        default:
            return false
        }
    }
}

/// Trusted delivery observations gathered by the host from existing sources.
/// Absent fields stay unknown; never populate these from worker prose or unverified claims.
public struct OrchestratorEvidenceDelivery: Equatable, Hashable, Sendable {
    public static let shepherdRepoKey = "github.com/shepherd-app/shepherd"

    public struct PublicationObservation: Equatable, Hashable, Sendable {
        public enum State: Equatable, Hashable, Sendable {
            case notPublished
            case building(runID: String?)
            case failed(reason: String?)
            case published(version: String?, build: String?, tag: String?, draft: Bool)
            case rolledBack(version: String?, build: String?, reason: String?)
        }

        public var channel: OrchestratorReleaseChannel
        /// Optional PR head guard when the caller binds the observation to a specific PR head.
        /// For squash merges, `mergeCommit` holds the actual base-branch merge commit SHA (never the PR head).
        public var commit: String?
        /// Verified GitHub `mergeCommit.oid` proven contained in the release tag commit via repository ancestry.
        public var mergeCommit: String?
        public var state: State

        public init(channel: OrchestratorReleaseChannel, commit: String? = nil, mergeCommit: String? = nil, state: State) {
            self.channel = channel
            self.commit = commit
            self.mergeCommit = mergeCommit
            self.state = state
        }
    }

    public struct AvailabilityObservation: Equatable, Hashable, Sendable {
        public enum State: Equatable, Hashable, Sendable {
            case available(version: String?, build: String?)
            case upToDate(version: String?, build: String?)
            case failed(reason: String?)
            case rolledBack(version: String?, build: String?)
            case unavailable(reason: String?)
        }

        public var channel: OrchestratorReleaseChannel
        public var state: State
        /// Direct appcast-eligibility + ancestry proof for the offered release, when resolved.
        public var containment: InstalledObservation.Containment?

        public init(channel: OrchestratorReleaseChannel, state: State,
                    containment: InstalledObservation.Containment? = nil) {
            self.channel = channel
            self.state = state
            self.containment = containment
        }
    }

    public struct InstalledObservation: Equatable, Hashable, Sendable {
        public enum DeviceScope: Equatable, Hashable, Sendable {
            case thisHost(name: String? = nil)
            case otherDevice(name: String)
        }

        public enum Containment: Equatable, Hashable, Sendable {
            /// Trusted repository ancestry proved this host's exact release tag commit contains the merged commit.
            case proven(tag: String?)
            /// Trusted repository ancestry proved this host's exact release tag commit does not contain the merged commit.
            case disproven(tag: String?)
            /// Containment could not be proven (e.g. unknown release tag, diverged/unverified build, or lookup unavailable).
            case unknown
        }

        public var channel: OrchestratorReleaseChannel
        public var version: String?
        public var build: String?
        /// Fresh on-disk CFBundleVersion if read from the app bundle (detects bundle downgrade).
        public var diskBuild: String?
        /// Previously observed running build, when tracked (detects downgrade/rollback).
        public var previousBuild: String?
        /// Which device this installed observation describes.
        public var device: DeviceScope
        /// Direct ancestry proof for this host's exact running release, when resolved.
        public var containment: Containment?

        public init(channel: OrchestratorReleaseChannel, version: String? = nil, build: String? = nil,
                    diskBuild: String? = nil, previousBuild: String? = nil,
                    device: DeviceScope = .thisHost(), containment: Containment? = nil) {
            self.channel = channel
            self.version = version
            self.build = build
            self.diskBuild = diskBuild
            self.previousBuild = previousBuild
            self.device = device
            self.containment = containment
        }
    }

    /// Canonical repository key of the work's project (e.g. "github.com/shepherd-app/shepherd").
    public var projectRepoKey: String?
    /// Canonical repository key that owns the host's publication/availability/installed pipeline.
    public var trackedRepoKey: String
    /// Base branch observed from a trusted PR lookup when the stored PR lacked `baseRefName`.
    public var resolvedBaseBranch: String?
    public var publication: PublicationObservation?
    public var availability: AvailabilityObservation?
    public var installed: InstalledObservation?

    public init(projectRepoKey: String? = nil, trackedRepoKey: String = Self.shepherdRepoKey,
                resolvedBaseBranch: String? = nil,
                publication: PublicationObservation? = nil, availability: AvailabilityObservation? = nil,
                installed: InstalledObservation? = nil) {
        self.projectRepoKey = projectRepoKey
        self.trackedRepoKey = trackedRepoKey
        self.resolvedBaseBranch = resolvedBaseBranch
        self.publication = publication
        self.availability = availability
        self.installed = installed
    }
}

/// Compact per-work lifecycle evidence derived strictly from trusted sources.
/// Pure value type kept separate from objective models, PR scheduling, and persisted lead state.
public struct OrchestratorWorkEvidence: Equatable, Hashable, Sendable {
    public enum ProofSource: String, Codable, Hashable, Sendable {
        case github, local, both
    }

    public enum NotApplicableReason: Equatable, Hashable, Sendable {
        case nonChangeWork
        case unrelatedProject
        case nonReleaseBranch(String)
    }

    public struct HostVersion: Equatable, Hashable, Sendable {
        public var channel: OrchestratorReleaseChannel
        public var version: String?
        public var build: String?

        public init(channel: OrchestratorReleaseChannel, version: String? = nil, build: String? = nil) {
            self.channel = channel
            self.version = version
            self.build = build
        }

        public var compactLabel: String {
            var parts = [channel.rawValue]
            if let version = OrchestratorWorkEvidence.nonEmpty(version) { parts.append(version) }
            if let build = OrchestratorWorkEvidence.nonEmpty(build) { parts.append("#\(build)") }
            return parts.joined(separator: " ")
        }
    }

    public enum TestProof: Equatable, Hashable, Sendable {
        case notApplicable
        case unknown
        case movedHead(previousHead: String, currentHead: String)
        case failed(head: String, source: ProofSource)
        case pending(head: String)
        case unproven(head: String, checks: OrchestratorPullRequest.Checks)
        case verified(head: String, source: ProofSource, summary: String?)
    }

    public enum ReviewStatus: Equatable, Hashable, Sendable {
        case notApplicable
        case unknown
        case reviewing(reviewer: Int, head: String?, rounds: Int, limit: Int)
        case changesRequested(head: String, summary: String, rounds: Int, limit: Int)
        case verifying(head: String, summary: String, waitingOn: Int?, rounds: Int, limit: Int)
        case ready(head: String, proof: OrchestratorReviewMark.Proof?, summary: String, rounds: Int, limit: Int)
        case stale(reviewedHead: String?, currentHead: String?, rounds: Int, limit: Int)
        case capReached(rounds: Int, limit: Int)
        case none(rounds: Int, limit: Int)
        case reviewWorkCurrent(target: Int, head: String?)
        case reviewWorkStale(target: Int, reviewedHead: String?, currentHead: String?)
    }

    public enum MergeStatus: Equatable, Hashable, Sendable {
        case notApplicable
        case unknown
        case unmerged(prNumber: Int?, draft: Bool)
        case closedUnmerged(prNumber: Int)
        case confirmed(prNumber: Int, head: String?, baseBranch: String?)
    }

    public enum PublicationStatus: Equatable, Hashable, Sendable {
        case notApplicable(NotApplicableReason)
        case unknown
        case notPublished
        case building(channel: OrchestratorReleaseChannel, runID: String?)
        case failed(channel: OrchestratorReleaseChannel, reason: String?)
        case differentChannel(expected: OrchestratorReleaseChannel, observed: OrchestratorReleaseChannel, version: String?, build: String?)
        case rolledBack(channel: OrchestratorReleaseChannel, version: String?, build: String?, reason: String?)
        case published(channel: OrchestratorReleaseChannel, version: String?, build: String?, tag: String?)
    }

    public enum AvailabilityStatus: Equatable, Hashable, Sendable {
        case notApplicable(NotApplicableReason)
        case unknown
        case notAvailable(reason: String?)
        case failed(channel: OrchestratorReleaseChannel, reason: String?)
        case differentChannel(expected: OrchestratorReleaseChannel, observed: OrchestratorReleaseChannel)
        case rolledBack(channel: OrchestratorReleaseChannel, version: String?, build: String?)
        case available(channel: OrchestratorReleaseChannel, version: String?, build: String?)
    }

    public enum InstalledStatus: Equatable, Hashable, Sendable {
        case notApplicable(NotApplicableReason)
        case unknown(host: HostVersion?)
        case notInstalled(host: HostVersion?, expectedVersion: String?, expectedBuild: String?)
        case differentChannel(expected: OrchestratorReleaseChannel, host: HostVersion)
        case differentDevice(device: String, host: HostVersion)
        case rolledBack(host: HostVersion, previousBuild: String?)
        case verified(host: HostVersion)
    }

    public let workID: Int
    public let kind: OrchestratorWork.Kind
    public let head: String?
    public let testProof: TestProof
    public let review: ReviewStatus
    public let merge: MergeStatus
    public let publication: PublicationStatus
    public let availability: AvailabilityStatus
    public let installed: InstalledStatus

    public init(workID: Int, kind: OrchestratorWork.Kind, head: String?, testProof: TestProof,
                review: ReviewStatus, merge: MergeStatus, publication: PublicationStatus,
                availability: AvailabilityStatus, installed: InstalledStatus) {
        self.workID = workID
        self.kind = kind
        self.head = head
        self.testProof = testProof
        self.review = review
        self.merge = merge
        self.publication = publication
        self.availability = availability
        self.installed = installed
    }

    // MARK: Evaluation

    /// Evaluates compact per-work evidence from existing trusted lead/work state and optional trusted delivery observations.
    public static func evaluate(_ item: OrchestratorWork, in lead: OrchestratorLead, agents: [Agent],
                                delivery: OrchestratorEvidenceDelivery? = nil) -> OrchestratorWorkEvidence {
        if item.needsOutcomeValidation {
            return OrchestratorWorkEvidence(
                workID: item.id, kind: item.kind, head: nil,
                testProof: .unknown, review: .unknown, merge: .unknown,
                publication: .unknown, availability: .unknown, installed: .unknown(host: nil)
            )
        }
        switch item.kind {
        case .research:
            return OrchestratorWorkEvidence(
                workID: item.id, kind: .research, head: nil,
                testProof: .notApplicable, review: .notApplicable, merge: .notApplicable,
                publication: .notApplicable(.nonChangeWork),
                availability: .notApplicable(.nonChangeWork),
                installed: .notApplicable(.nonChangeWork)
            )
        case .review:
            let reviewStatus = evaluateReviewWork(item, in: lead)
            return OrchestratorWorkEvidence(
                workID: item.id, kind: .review, head: item.reviewingHead,
                testProof: .notApplicable, review: reviewStatus, merge: .notApplicable,
                publication: .notApplicable(.nonChangeWork),
                availability: .notApplicable(.nonChangeWork),
                installed: .notApplicable(.nonChangeWork)
            )
        case .change:
            let head = currentHead(of: item)
            let testProof = evaluateTestProof(item, currentHead: head)
            let reviewStatus = evaluateChangeReview(item, in: lead, agents: agents, currentHead: head)
            let mergeStatus = evaluateMerge(item)
            let (publication, availability, installed) = evaluateDelivery(item, merge: mergeStatus, delivery: delivery)
            return OrchestratorWorkEvidence(
                workID: item.id, kind: .change, head: head,
                testProof: testProof, review: reviewStatus, merge: mergeStatus,
                publication: publication, availability: availability, installed: installed
            )
        }
    }

    // MARK: Test proof bound to SHA

    private static func currentHead(of item: OrchestratorWork) -> String? {
        if let prHead = nonEmpty(item.pullRequest?.head) { return prHead }
        if let remoteHead = nonEmpty(item.placement?.remote?.head) { return remoteHead }
        if let verified = nonEmpty(item.verifiedCommit) { return verified }
        return nil
    }

    private static func evaluateTestProof(_ item: OrchestratorWork, currentHead: String?) -> TestProof {
        let prHead = nonEmpty(item.pullRequest?.head)
        let localVerified = nonEmpty(item.verifiedCommit)
        let remoteHead = nonEmpty(item.placement?.remote?.head)

        // Detect head divergence between the PR head and the live verified commit on open work.
        if item.state != .merged, let prHead, let localVerified, prHead != localVerified {
            return .movedHead(previousHead: prHead, currentHead: localVerified)
        }
        if item.state != .merged, let prHead, let remoteHead, prHead != remoteHead {
            return .movedHead(previousHead: prHead, currentHead: remoteHead)
        }

        let activeMark = item.state == .merged ? item.settledReview : item.reviewMark
        guard let head = currentHead else { return .unknown }

        // A review mark bound to an older SHA is stale if the head moved.
        if let mark = activeMark, !mark.head.isEmpty, mark.head != head {
            if item.pullRequest?.checks == .failed {
                return .failed(head: head, source: .github)
            }
            return .movedHead(previousHead: mark.head, currentHead: head)
        }

        let checks = item.pullRequest?.checks
        if checks == .failed {
            return .failed(head: head, source: .github)
        }
        if checks == .pending {
            return .pending(head: head)
        }

        let hasLocalProof: Bool = {
            guard let mark = activeMark, mark.action == .readyToMerge, mark.proof == .local,
                  mark.head == head, !mark.evidence.isEmpty else { return false }
            // On open work, require a fresh open non-draft PR (lookupUnavailable revokes readiness).
            if item.state != .merged {
                return item.pullRequest?.allowsReadiness(.local) == true
            }
            return true
        }()

        if checks == .passed {
            if hasLocalProof {
                return .verified(head: head, source: .both, summary: activeMark?.evidence)
            }
            return .verified(head: head, source: .github, summary: activeMark?.proof == .github ? activeMark?.evidence : nil)
        }

        if hasLocalProof {
            return .verified(head: head, source: .local, summary: activeMark?.evidence)
        }

        if let checks, checks == .skipped || checks == .absent {
            return .unproven(head: head, checks: checks)
        }

        if let mark = activeMark, mark.action == .verifying, mark.head == head {
            return .pending(head: head)
        }

        return .unknown
    }

    // MARK: Review

    private static func evaluateReviewWork(_ item: OrchestratorWork, in lead: OrchestratorLead) -> ReviewStatus {
        guard let target = item.reviews else { return .unknown }
        if item.reviewStorageFailed == true { return .unknown }
        let targetHead = lead[target].flatMap(currentHead(of:))
        if lead.isCurrentReviewer(item) {
            return .reviewWorkCurrent(target: target, head: item.reviewingHead)
        }
        return .reviewWorkStale(target: target, reviewedHead: item.reviewingHead, currentHead: targetHead)
    }

    private static func evaluateChangeReview(_ item: OrchestratorWork, in lead: OrchestratorLead,
                                             agents: [Agent], currentHead: String?) -> ReviewStatus {
        if item.reviewStorageFailed == true { return .unknown }
        let rounds = item.reviewRounds
        let limit = OrchestratorLead.reviewLimit

        if let reviewer = lead.pendingReviewer(for: item.id) {
            return .reviewing(reviewer: reviewer.id, head: reviewer.reviewingHead, rounds: rounds, limit: limit)
        }

        let activeMark = item.state == .merged ? item.settledReview : item.reviewMark
        if let mark = activeMark {
            if let currentHead, mark.head != currentHead {
                return .stale(reviewedHead: mark.head, currentHead: currentHead, rounds: rounds, limit: limit)
            }
            switch mark.action {
            case .changesRequested:
                return .changesRequested(head: mark.head, summary: mark.evidence, rounds: rounds, limit: limit)
            case .verifying:
                return .verifying(head: mark.head, summary: mark.evidence, waitingOn: mark.waitingOn, rounds: rounds, limit: limit)
            case .readyToMerge:
                if item.state == .merged || item.pullRequest?.allowsReadiness(mark.proof) == true {
                    return .ready(head: mark.head, proof: mark.proof, summary: mark.evidence, rounds: rounds, limit: limit)
                }
                return .stale(reviewedHead: mark.head, currentHead: currentHead, rounds: rounds, limit: limit)
            }
        }

        // Check for a moved head relative to prior reviewers.
        let priorReviewers = lead.work.filter { $0.reviews == item.id }
        if let latestStale = priorReviewers.last(where: {
            $0.obsoleteReview == true || (currentHead != nil && $0.reviewingHead != nil && $0.reviewingHead != currentHead)
        }) {
            if item.state == .inReview && rounds >= limit {
                return .capReached(rounds: rounds, limit: limit)
            }
            return .stale(reviewedHead: latestStale.reviewingHead, currentHead: currentHead, rounds: rounds, limit: limit)
        }

        if item.state == .inReview && rounds >= limit {
            return .capReached(rounds: rounds, limit: limit)
        }
        return .none(rounds: rounds, limit: limit)
    }

    // MARK: Merge

    private static func evaluateMerge(_ item: OrchestratorWork) -> MergeStatus {
        if item.state == .merged {
            guard let pull = item.pullRequest, pull.merged else { return .unknown }
            return .confirmed(prNumber: pull.number, head: nonEmpty(pull.head), baseBranch: nonEmpty(pull.baseRefName))
        }
        guard let pull = item.pullRequest else {
            return .unmerged(prNumber: nil, draft: false)
        }
        if pull.merged {
            // Pull request claims merged while work state has not settled: treat as unknown until confirmed.
            return .unknown
        }
        switch pull.availability {
        case .closed: return .closedUnmerged(prNumber: pull.number)
        case .draft: return .unmerged(prNumber: pull.number, draft: true)
        case .open: return .unmerged(prNumber: pull.number, draft: false)
        case nil: return .unknown
        }
    }

    // MARK: Publication, Availability, Installed Version

    private static func resolvedRepoKey(for item: OrchestratorWork, delivery: OrchestratorEvidenceDelivery?) -> String? {
        if let key = nonEmpty(delivery?.projectRepoKey)?.lowercased() { return key }
        if let key = nonEmpty(item.repository?.key)?.lowercased() { return key }
        if let key = nonEmpty(item.placement?.remote?.repoKey)?.lowercased() { return key }
        return nil
    }

    private static func evaluateDelivery(
        _ item: OrchestratorWork, merge: MergeStatus, delivery: OrchestratorEvidenceDelivery?
    ) -> (PublicationStatus, AvailabilityStatus, InstalledStatus) {
        let tracked = (delivery?.trackedRepoKey ?? OrchestratorEvidenceDelivery.shepherdRepoKey).lowercased()
        guard let repoKey = resolvedRepoKey(for: item, delivery: delivery) else {
            // Unknown project identity: never attach host app version or publication state.
            switch merge {
            case .unmerged, .closedUnmerged:
                return (.notPublished, .notAvailable(reason: "not merged"), .notInstalled(host: nil, expectedVersion: nil, expectedBuild: nil))
            default:
                return (.unknown, .unknown, .unknown(host: nil))
            }
        }
        guard repoKey == tracked else {
            return (.notApplicable(.unrelatedProject), .notApplicable(.unrelatedProject), .notApplicable(.unrelatedProject))
        }

        let hostSummary = delivery?.installed.map {
            HostVersion(channel: $0.channel, version: nonEmpty($0.version), build: nonEmpty($0.build))
        }

        switch merge {
        case .notApplicable:
            return (.notApplicable(.nonChangeWork), .notApplicable(.nonChangeWork), .notApplicable(.nonChangeWork))
        case .unknown:
            return (.unknown, .unknown, .unknown(host: hostSummary))
        case .unmerged, .closedUnmerged:
            return (.notPublished, .notAvailable(reason: "not merged"), .notInstalled(host: hostSummary, expectedVersion: nil, expectedBuild: nil))
        case .confirmed(_, let mergedHead, let storedBaseBranch):
            let effectiveBaseBranch = storedBaseBranch ?? nonEmpty(delivery?.resolvedBaseBranch)
            let expectedChannel: OrchestratorReleaseChannel?
            if let effectiveBaseBranch {
                if let mapped = OrchestratorReleaseChannel(branch: effectiveBaseBranch) {
                    expectedChannel = mapped
                } else {
                    let reason = NotApplicableReason.nonReleaseBranch(effectiveBaseBranch)
                    return (.notApplicable(reason), .notApplicable(reason), .notApplicable(reason))
                }
            } else {
                expectedChannel = nil
            }

            let publication = evaluatePublication(expectedChannel: expectedChannel, mergedHead: mergedHead, observation: delivery?.publication)
            let availability = evaluateAvailability(expectedChannel: expectedChannel, publication: publication,
                                                    installed: delivery?.installed, observation: delivery?.availability)
            let installed = evaluateInstalled(expectedChannel: expectedChannel, publication: publication,
                                              observation: delivery?.installed)
            return (publication, availability, installed)
        }
    }

    private static func evaluatePublication(
        expectedChannel: OrchestratorReleaseChannel?, mergedHead: String?,
        observation: OrchestratorEvidenceDelivery.PublicationObservation?
    ) -> PublicationStatus {
        guard let obs = observation else { return .unknown }
        // If the publication record is bound to a different commit SHA, do not attach it to this work.
        if let obsCommit = nonEmpty(obs.commit), let mergedHead, obsCommit != mergedHead {
            return .unknown
        }
        if let expectedChannel, obs.channel != expectedChannel {
            switch obs.state {
            case .published(let version, let build, _, let draft):
                if draft { return .notPublished }
                return .differentChannel(expected: expectedChannel, observed: obs.channel, version: nonEmpty(version), build: nonEmpty(build))
            default:
                return .differentChannel(expected: expectedChannel, observed: obs.channel, version: nil, build: nil)
            }
        }
        switch obs.state {
        case .notPublished:
            return .notPublished
        case .building(let runID):
            return .building(channel: obs.channel, runID: nonEmpty(runID))
        case .failed(let reason):
            return .failed(channel: obs.channel, reason: nonEmpty(reason))
        case .rolledBack(let version, let build, let reason):
            return .rolledBack(channel: obs.channel, version: nonEmpty(version), build: nonEmpty(build), reason: nonEmpty(reason))
        case .published(let version, let build, let tag, let draft):
            guard !draft else { return .notPublished }
            return .published(channel: obs.channel, version: nonEmpty(version), build: nonEmpty(build), tag: nonEmpty(tag))
        }
    }

    private static func evaluateAvailability(
        expectedChannel: OrchestratorReleaseChannel?, publication: PublicationStatus,
        installed: OrchestratorEvidenceDelivery.InstalledObservation?,
        observation: OrchestratorEvidenceDelivery.AvailabilityObservation?
    ) -> AvailabilityStatus {
        switch publication {
        case .notPublished:
            return .notAvailable(reason: "not published")
        case .building:
            return .notAvailable(reason: "build in progress")
        case .failed:
            return .notAvailable(reason: "publication failed")
        case .rolledBack(let channel, let version, let build, _):
            return .rolledBack(channel: channel, version: version, build: build)
        case .differentChannel(let expected, let observed, _, _):
            return .differentChannel(expected: expected, observed: observed)
        case .notApplicable(let reason):
            return .notApplicable(reason)
        case .unknown, .published:
            break
        }

        guard let obs = observation else { return .unknown }
        let targetChannel = expectedChannel ?? {
            if case .published(let channel, _, _, _) = publication { return channel }
            return nil
        }()
        if let targetChannel, !obs.channel.accepts(targetChannel) {
            return .differentChannel(expected: targetChannel, observed: obs.channel)
        }

        switch obs.state {
        case .rolledBack(let version, let build):
            return .rolledBack(channel: obs.channel, version: nonEmpty(version), build: nonEmpty(build))
        case .failed(let reason):
            return .failed(channel: obs.channel, reason: nonEmpty(reason))
        case .unavailable(let reason):
            return .notAvailable(reason: nonEmpty(reason))
        case .available(let version, let build):
            // Unknown publication can never prove availability.
            guard case .published(let pubChannel, let pubVersion, let pubBuild, _) = publication,
                  obs.channel.accepts(pubChannel) else {
                return .unknown
            }
            let offeredVersion = nonEmpty(version)
            let offeredBuild = nonEmpty(build)
            // Direct appcast-eligibility + ancestry proof for the exact offered release wins.
            if let containment = obs.containment {
                switch containment {
                case .proven:
                    return .available(channel: obs.channel, version: offeredVersion, build: offeredBuild)
                case .disproven:
                    return .notAvailable(reason: "offered release does not contain change")
                case .unknown:
                    return .unknown
                }
            }
            // Without explicit ancestry proof, require an exact version/build match against the proven release.
            if let pubInt = parseBuildNumber(pubBuild), let offeredInt = parseBuildNumber(offeredBuild), offeredInt < pubInt {
                return .notAvailable(reason: "feed offers #\(offeredInt), need #\(pubInt)")
            }
            let versionMatches = pubVersion != nil && offeredVersion != nil && pubVersion == offeredVersion
            let buildMatches = pubBuild != nil && offeredBuild != nil && pubBuild == offeredBuild
            let versionConflicts = pubVersion != nil && offeredVersion != nil && pubVersion != offeredVersion
            let buildConflicts = pubBuild != nil && offeredBuild != nil && pubBuild != offeredBuild
            if (versionMatches || buildMatches) && !versionConflicts && !buildConflicts {
                return .available(channel: obs.channel, version: offeredVersion, build: offeredBuild)
            }
            return .unknown
        case .upToDate(let version, let build):
            // Up-to-date means the feed offers nothing newer than the running host.
            // Never infer availability from unknown publication or increasing build numbers alone.
            guard case .published(let pubChannel, let pubVersion, let pubBuild, _) = publication,
                  obs.channel.accepts(pubChannel) else {
                return .unknown
            }
            let effectiveVersion = nonEmpty(version ?? installed?.version)
            let effectiveBuild = nonEmpty(build ?? installed?.build)
            if case .proven = installed?.containment {
                return .available(channel: obs.channel, version: effectiveVersion, build: effectiveBuild)
            }
            if case .disproven = installed?.containment {
                let expected = pubBuild.map { "#\($0)" } ?? pubVersion ?? "published release"
                return .notAvailable(reason: "feed does not yet offer \(expected)")
            }
            if let pubVersion, let effectiveVersion, pubVersion == effectiveVersion,
               pubBuild == nil || effectiveBuild == nil || pubBuild == effectiveBuild {
                return .available(channel: obs.channel, version: effectiveVersion, build: effectiveBuild)
            }
            if let pubInt = parseBuildNumber(pubBuild), let hostInt = parseBuildNumber(effectiveBuild) {
                if hostInt == pubInt, pubVersion == nil || effectiveVersion == nil || pubVersion == effectiveVersion {
                    return .available(channel: obs.channel, version: effectiveVersion, build: effectiveBuild)
                }
                if hostInt < pubInt {
                    return .notAvailable(reason: "feed does not yet offer #\(pubInt)")
                }
            }
            return .unknown
        }
    }

    private static func evaluateInstalled(
        expectedChannel: OrchestratorReleaseChannel?, publication: PublicationStatus,
        observation: OrchestratorEvidenceDelivery.InstalledObservation?
    ) -> InstalledStatus {
        guard let obs = observation else { return .unknown(host: nil) }
        let host = HostVersion(channel: obs.channel, version: nonEmpty(obs.version), build: nonEmpty(obs.build))

        // Distinguish a different device from this host.
        if case .otherDevice(let name) = obs.device {
            return .differentDevice(device: name, host: host)
        }

        let targetChannel = expectedChannel ?? {
            if case .published(let channel, _, _, _) = publication { return channel }
            return nil
        }()
        if let targetChannel, !obs.channel.accepts(targetChannel) {
            return .differentChannel(expected: targetChannel, host: host)
        }

        // Detect rollback from on-disk bundle downgrade or previously observed higher build.
        if let runningInt = parseBuildNumber(obs.build), let diskInt = parseBuildNumber(obs.diskBuild), diskInt < runningInt {
            let diskHost = HostVersion(channel: obs.channel, version: host.version, build: nonEmpty(obs.diskBuild))
            return .rolledBack(host: diskHost, previousBuild: host.build)
        }
        if let runningInt = parseBuildNumber(obs.build), let prevInt = parseBuildNumber(obs.previousBuild), runningInt < prevInt {
            return .rolledBack(host: host, previousBuild: nonEmpty(obs.previousBuild))
        }

        switch publication {
        case .notApplicable(let reason):
            return .notApplicable(reason)
        case .notPublished, .building, .failed:
            return .notInstalled(host: host, expectedVersion: nil, expectedBuild: nil)
        case .rolledBack:
            return .rolledBack(host: host, previousBuild: nonEmpty(obs.previousBuild))
        case .differentChannel(let expected, _, _, _):
            return .differentChannel(expected: expected, host: host)
        case .unknown:
            if case .disproven = obs.containment {
                return .notInstalled(host: host, expectedVersion: nil, expectedBuild: nil)
            }
            // Without a verified publication tying this commit to a release, never infer installed.
            return .unknown(host: host)
        case .published(let pubChannel, let pubVersion, let pubBuild, _):
            // 1. Direct ancestry proof on the host's exact running release wins.
            if case .proven = obs.containment {
                return .verified(host: host)
            }
            if case .disproven = obs.containment {
                return .notInstalled(host: host, expectedVersion: pubVersion, expectedBuild: pubBuild)
            }
            // 2. Exact release version + compatible channel match (never infer from increasing build numbers or dates alone).
            if obs.channel.accepts(pubChannel) {
                if let pubVersion = nonEmpty(pubVersion), let hostVersion = nonEmpty(obs.version),
                   hostVersion == pubVersion,
                   pubBuild == nil || host.build == nil || host.build == pubBuild {
                    return .verified(host: host)
                }
                if let pubInt = parseBuildNumber(pubBuild), let hostInt = parseBuildNumber(obs.build) {
                    if hostInt == pubInt,
                       pubVersion == nil || host.version == nil || host.version == pubVersion {
                        return .verified(host: host)
                    }
                    if hostInt < pubInt {
                        return .notInstalled(host: host, expectedVersion: pubVersion, expectedBuild: pubBuild)
                    }
                    // Strictly newer build without ancestry proof stays unknown.
                    return .unknown(host: host)
                }
            }
            return .unknown(host: host)
        }
    }

    // MARK: Compact rendering for lead work detail

    /// Single compact line for `orchestrator_status(work: N)`.
    public var compactLine: String {
        switch kind {
        case .research:
            return "Evidence: n/a (research)"
        case .review:
            return "Evidence: review \(reviewLabel)"
        case .change:
            let parts = [
                "tests \(testProofLabel)",
                "review \(reviewLabel)",
                "merge \(mergeLabel)",
                "publish \(publicationLabel)",
                "available \(availabilityLabel)",
                "installed \(installedLabel)",
            ]
            return "Evidence: " + parts.joined(separator: " | ")
        }
    }

    private var testProofLabel: String {
        switch testProof {
        case .notApplicable: "n/a"
        case .unknown: "unknown"
        case .movedHead(let previous, let current): "moved head (\(Self.shortSHA(previous)) -> \(Self.shortSHA(current)))"
        case .failed(let head, let source): "failed (\(source.rawValue) @\(Self.shortSHA(head)))"
        case .pending(let head): "pending (@\(Self.shortSHA(head)))"
        case .unproven(let head, let checks): "unproven (\(checks.rawValue) CI @\(Self.shortSHA(head)))"
        case .verified(let head, let source, _): "verified (\(source.rawValue) @\(Self.shortSHA(head)))"
        }
    }

    private var reviewLabel: String {
        switch review {
        case .notApplicable: return "n/a"
        case .unknown: return "unknown"
        case .reviewing(let reviewer, let head, let rounds, let limit):
            let sha = head.map { " @\(Self.shortSHA($0))" } ?? ""
            return "in progress (W\(reviewer)\(sha), \(rounds)/\(limit))"
        case .changesRequested(let head, _, let rounds, let limit):
            return "changes requested (@\(Self.shortSHA(head)), \(rounds)/\(limit))"
        case .verifying(let head, _, let waitingOn, let rounds, let limit):
            let hold = waitingOn.map { ", waits on W\($0)" } ?? ""
            return "verifying (@\(Self.shortSHA(head))\(hold), \(rounds)/\(limit))"
        case .ready(let head, _, _, let rounds, let limit):
            return "ready (@\(Self.shortSHA(head)), \(rounds)/\(limit))"
        case .stale(let reviewed, let current, let rounds, let limit):
            let transition: String
            if let reviewed, let current { transition = "\(Self.shortSHA(reviewed)) -> \(Self.shortSHA(current)), " }
            else if let reviewed { transition = "was @\(Self.shortSHA(reviewed)), " }
            else { transition = "" }
            return "stale (\(transition)\(rounds)/\(limit))"
        case .capReached(let rounds, let limit):
            return "cap reached (\(rounds)/\(limit))"
        case .none(let rounds, let limit):
            return "none (\(rounds)/\(limit))"
        case .reviewWorkCurrent(let target, let head):
            let sha = head.map { " @\(Self.shortSHA($0))" } ?? ""
            return "current (W\(target)\(sha))"
        case .reviewWorkStale(let target, let reviewed, let current):
            let transition: String
            if let reviewed, let current { transition = " \(Self.shortSHA(reviewed)) -> \(Self.shortSHA(current))" }
            else if let reviewed { transition = " was @\(Self.shortSHA(reviewed))" }
            else { transition = "" }
            return "stale (W\(target)\(transition))"
        }
    }

    private var mergeLabel: String {
        switch merge {
        case .notApplicable: return "n/a"
        case .unknown: return "unknown"
        case .unmerged(let number, let draft):
            guard let number else { return "unmerged (no PR)" }
            return draft ? "unmerged (PR #\(number) draft)" : "unmerged (PR #\(number))"
        case .closedUnmerged(let number):
            return "closed unmerged (PR #\(number))"
        case .confirmed(let number, _, let baseBranch):
            let target = baseBranch.map { " -> \($0)" } ?? ""
            return "confirmed (PR #\(number)\(target))"
        }
    }

    private var publicationLabel: String {
        switch publication {
        case .notApplicable(let reason): return Self.naLabel(reason)
        case .unknown: return "unknown"
        case .notPublished: return "not published"
        case .building(let channel, let runID):
            let suffix = runID.map { " run \($0)" } ?? ""
            return "building (\(channel.rawValue)\(suffix))"
        case .failed(let channel, let reason):
            let suffix = reason.map { ": \($0)" } ?? ""
            return "failed (\(channel.rawValue)\(suffix))"
        case .differentChannel(let expected, let observed, _, let build):
            let b = build.map { " #\($0)" } ?? ""
            return "different channel (expected \(expected.rawValue), got \(observed.rawValue)\(b))"
        case .rolledBack(let channel, _, let build, let reason):
            let b = build.map { " #\($0)" } ?? ""
            let r = reason.map { ": \($0)" } ?? ""
            return "rolled back (\(channel.rawValue)\(b)\(r))"
        case .published(let channel, let version, let build, let tag):
            var parts = [channel.rawValue]
            if let version { parts.append(version) }
            if let build { parts.append("#\(build)") }
            else if let tag { parts.append(tag) }
            return "published (\(parts.joined(separator: " ")))"
        }
    }

    private var availabilityLabel: String {
        switch availability {
        case .notApplicable(let reason): return Self.naLabel(reason)
        case .unknown: return "unknown"
        case .notAvailable(let reason):
            return reason.map { "not available (\($0))" } ?? "not available"
        case .failed(let channel, let reason):
            let suffix = reason.map { ": \($0)" } ?? ""
            return "failed (\(channel.rawValue)\(suffix))"
        case .differentChannel(let expected, let observed):
            return "different channel (expected \(expected.rawValue), host \(observed.rawValue))"
        case .rolledBack(let channel, let version, let build):
            var parts = [channel.rawValue]
            if let version { parts.append(version) }
            if let build { parts.append("#\(build)") }
            return "rolled back (\(parts.joined(separator: " ")))"
        case .available(let channel, let version, let build):
            var parts = [channel.rawValue]
            if let version { parts.append(version) }
            if let build { parts.append("#\(build)") }
            return "available (\(parts.joined(separator: " ")))"
        }
    }

    private var installedLabel: String {
        switch installed {
        case .notApplicable(let reason): return Self.naLabel(reason)
        case .unknown(let host):
            return host.map { "unknown (host \($0.compactLabel))" } ?? "unknown"
        case .notInstalled(let host, let expectedVersion, let expectedBuild):
            var details: [String] = []
            if let host { details.append("host \(host.compactLabel)") }
            if let expectedBuild { details.append("need #\(expectedBuild)") }
            else if let expectedVersion { details.append("need \(expectedVersion)") }
            return details.isEmpty ? "not installed" : "not installed (\(details.joined(separator: ", ")))"
        case .differentChannel(let expected, let host):
            return "different channel (expected \(expected.rawValue), host \(host.compactLabel))"
        case .differentDevice(let device, let host):
            return "other device \(device) (\(host.compactLabel))"
        case .rolledBack(let host, let previousBuild):
            let prev = previousBuild.map { ", was #\($0)" } ?? ""
            return "rolled back (host \(host.compactLabel)\(prev))"
        case .verified(let host):
            return "verified (this host \(host.compactLabel))"
        }
    }

    private static func naLabel(_ reason: NotApplicableReason) -> String {
        switch reason {
        case .nonChangeWork: "n/a"
        case .unrelatedProject: "n/a (unrelated project)"
        case .nonReleaseBranch(let branch): "n/a (branch \(branch))"
        }
    }

    static func shortSHA(_ sha: String) -> String {
        sha.count > 7 ? String(sha.prefix(7)) : sha
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func parseBuildNumber(_ value: String?) -> Int? {
        guard let raw = nonEmpty(value), let number = Int(raw), number > 0 else { return nil }
        return number
    }
}
