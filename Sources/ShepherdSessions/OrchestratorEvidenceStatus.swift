import Foundation
import ShepherdCore
import ShepherdProtocol

/// Isolated host-side helper that builds `OrchestratorWorkEvidence` from existing trusted sources only.
/// Keeps evidence assembly separate from objective models, PR scheduling, and persisted lead state.
enum OrchestratorEvidenceStatus {
    /// Bounds concurrent in-flight app-relay status reads so a stuck/noncooperative relay
    /// cannot pile up unbounded background work.
    actor RelaySlot {
        static let shared = RelaySlot()
        private let maxInFlight: Int
        private var inFlight = 0

        init(maxInFlight: Int = 2) {
            self.maxInFlight = max(1, maxInFlight)
        }

        func tryAcquire() -> Bool {
            guard inFlight < maxInFlight else { return false }
            inFlight += 1
            return true
        }

        func release() {
            inFlight = max(0, inFlight - 1)
        }
    }

    /// Resolves the canonical repository key for a work item from trusted metadata only.
    static func projectRepoKey(for item: OrchestratorWork, spaces: [Space]) -> String? {
        if let key = nonEmpty(item.repository?.key)?.lowercased() { return key }
        if let key = nonEmpty(item.placement?.remote?.repoKey)?.lowercased() { return key }
        if let spaceKey = nonEmpty(spaces.first(where: { $0.id == item.spaceID })?.repoKey)?.lowercased() {
            return spaceKey
        }
        if let url = item.pullRequest?.url, let ref = ForgeItemRef(link: url) {
            return "github.com/" + ref.repo.lowercased()
        }
        return nil
    }

    /// Assembles a trusted `OrchestratorEvidenceDelivery` from existing host/app update metadata.
    /// Separates the actual running host (`runningVersion`/`runningBuild`) from GUI/feed status (`hostUpdate`)
    /// and on-disk bundle (`diskBuild`). Never lets a newer GUI during handoff mask the running host.
    static func delivery(
        for item: OrchestratorWork,
        spaces: [Space],
        hostUpdate: HostUpdateStatus?,
        edition: ShepherdEdition,
        runningBuild: String?,
        runningVersion: String?,
        diskBuild: String?,
        previousBuild: String? = nil,
        device: OrchestratorEvidenceDelivery.InstalledObservation.DeviceScope = .thisHost(),
        resolvedBaseBranch: String? = nil,
        publication: OrchestratorEvidenceDelivery.PublicationObservation? = nil,
        installedContainment: OrchestratorEvidenceDelivery.InstalledObservation.Containment? = nil,
        offeredContainment: OrchestratorEvidenceDelivery.InstalledObservation.Containment? = nil,
        trackedRepoKey: String = OrchestratorEvidenceDelivery.shepherdRepoKey
    ) -> OrchestratorEvidenceDelivery {
        let repoKey = projectRepoKey(for: item, spaces: spaces)
        guard repoKey == trackedRepoKey.lowercased() else {
            return OrchestratorEvidenceDelivery(projectRepoKey: repoKey, trackedRepoKey: trackedRepoKey)
        }

        // F5: Keep actual running host identity strictly separate from GUI/feed metadata.
        let hostVersion = nonEmpty(runningVersion)
        let hostBuild = nonEmpty(runningBuild)
        let hostChannel = resolveHostChannel(edition: edition, hostUpdate: hostUpdate, runningVersion: hostVersion)

        let installed: OrchestratorEvidenceDelivery.InstalledObservation?
        if let hostChannel, hostBuild != nil || hostVersion != nil {
            installed = OrchestratorEvidenceDelivery.InstalledObservation(
                channel: hostChannel,
                version: hostVersion,
                build: hostBuild,
                diskBuild: nonEmpty(diskBuild),
                previousBuild: nonEmpty(previousBuild),
                device: device,
                containment: installedContainment
            )
        } else {
            installed = nil
        }

        let feedChannel = resolveFeedChannel(edition: edition, hostUpdate: hostUpdate, hostChannel: hostChannel)
        let guiMatchesHost = guiMatchesRunningHost(hostUpdate: hostUpdate, runningVersion: hostVersion, runningBuild: hostBuild)
        let availability = resolveAvailability(
            hostUpdate: hostUpdate,
            channel: feedChannel,
            guiMatchesHost: guiMatchesHost,
            runningVersion: hostVersion,
            runningBuild: hostBuild,
            offeredContainment: offeredContainment
        )

        return OrchestratorEvidenceDelivery(
            projectRepoKey: repoKey,
            trackedRepoKey: trackedRepoKey,
            resolvedBaseBranch: nonEmpty(resolvedBaseBranch),
            publication: publication,
            availability: availability,
            installed: installed
        )
    }

    /// Whether a work item needs host-relay / GitHub publication lookups (F1: skip irrelevant relays).
    static func needsDeliveryLookup(
        for item: OrchestratorWork,
        spaces: [Space],
        trackedRepoKey: String = OrchestratorEvidenceDelivery.shepherdRepoKey
    ) -> Bool {
        guard item.kind == .change,
              !item.needsOutcomeValidation,
              item.state == .merged,
              let pull = item.pullRequest,
              pull.merged,
              pull.number > 0,
              let repoKey = projectRepoKey(for: item, spaces: spaces),
              repoKey == trackedRepoKey.lowercased() else {
            return false
        }
        if let baseBranch = nonEmpty(pull.baseRefName), OrchestratorReleaseChannel(branch: baseBranch) == nil {
            return false
        }
        return true
    }

    /// Full production assembly path (runs off main and server queues).
    /// Queries trusted read-only GitHub release tags, appcast eligibility, and repository ancestry ONLY on demand
    /// for merged Shepherd changes targeting a release branch, bounded and cached via `OrchestratorPublicationLookup`.
    static func assemble(
        _ item: OrchestratorWork,
        in lead: OrchestratorLead,
        agents: [Agent],
        spaces: [Space],
        hostUpdate: HostUpdateStatus?,
        edition: ShepherdEdition,
        runningBuild: String?,
        runningVersion: String?,
        diskBuild: String?,
        previousBuild: String? = nil,
        device: OrchestratorEvidenceDelivery.InstalledObservation.DeviceScope = .thisHost(),
        runner: ForgeService.Runner?,
        lookup: OrchestratorPublicationLookup = .shared,
        trackedRepoKey: String = OrchestratorEvidenceDelivery.shepherdRepoKey
    ) async -> OrchestratorWorkEvidence {
        guard item.kind == .change, !item.needsOutcomeValidation else {
            return OrchestratorWorkEvidence.evaluate(item, in: lead, agents: agents)
        }
        let repoKey = projectRepoKey(for: item, spaces: spaces)
        guard repoKey == trackedRepoKey.lowercased() else {
            let delivery = OrchestratorEvidenceDelivery(projectRepoKey: repoKey, trackedRepoKey: trackedRepoKey)
            return OrchestratorWorkEvidence.evaluate(item, in: lead, agents: agents, delivery: delivery)
        }

        let baseDelivery = delivery(
            for: item,
            spaces: spaces,
            hostUpdate: hostUpdate,
            edition: edition,
            runningBuild: runningBuild,
            runningVersion: runningVersion,
            diskBuild: diskBuild,
            previousBuild: previousBuild,
            device: device,
            trackedRepoKey: trackedRepoKey
        )

        var resolvedBaseBranch = baseDelivery.resolvedBaseBranch
        var publication = baseDelivery.publication
        var installedContainment = baseDelivery.installed?.containment
        var offeredContainment = baseDelivery.availability?.containment

        if needsDeliveryLookup(for: item, spaces: spaces, trackedRepoKey: trackedRepoKey),
           let pull = item.pullRequest,
           let runner,
           let repoKey,
           repoKey.hasPrefix("github.com/") {
            let repo = String(repoKey.dropFirst("github.com/".count))
            let isThisHost: Bool = {
                if case .thisHost = device { return true }
                return false
            }()
            let offeredVersion: String? = {
                guard case .available(let version, _) = baseDelivery.availability?.state else { return nil }
                return version
            }()
            let offeredChannel: OrchestratorReleaseChannel? = {
                guard offeredVersion != nil else { return nil }
                return baseDelivery.availability?.channel
            }()
            let resolved = await lookup.resolve(
                repo: repo,
                prNumber: pull.number,
                storedBaseBranch: pull.baseRefName,
                installedChannel: isThisHost ? baseDelivery.installed?.channel : nil,
                installedVersion: isThisHost ? baseDelivery.installed?.version : nil,
                offeredChannel: offeredChannel,
                offeredVersion: offeredVersion,
                runner: runner
            )
            resolvedBaseBranch = resolved.resolvedBaseBranch
            publication = resolved.publication
            if isThisHost {
                installedContainment = resolved.installedContainment
            }
            if offeredVersion != nil {
                offeredContainment = resolved.offeredContainment
            }
        }

        var finalDelivery = baseDelivery
        finalDelivery.resolvedBaseBranch = resolvedBaseBranch
        finalDelivery.publication = publication
        if finalDelivery.installed != nil {
            finalDelivery.installed?.containment = installedContainment
        }
        if finalDelivery.availability != nil {
            finalDelivery.availability?.containment = offeredContainment
        }
        return OrchestratorWorkEvidence.evaluate(item, in: lead, agents: agents, delivery: finalDelivery)
    }

    /// Evaluates compact per-work evidence on the host using only existing trusted sources.
    @MainActor
    static func evaluate(
        _ item: OrchestratorWork,
        in lead: OrchestratorLead,
        on server: SessionServer,
        hostUpdate: (@Sendable () async -> HostUpdateStatus?)? = nil,
        relayTimeout: Duration = .seconds(1),
        relaySlot: RelaySlot = .shared,
        lookup: OrchestratorPublicationLookup = .shared
    ) async -> OrchestratorWorkEvidence {
        let state = server.state
        guard item.kind == .change, !item.needsOutcomeValidation else {
            return OrchestratorWorkEvidence.evaluate(item, in: lead, agents: state.agents)
        }
        let repoKey = projectRepoKey(for: item, spaces: state.spaces)
        guard repoKey == OrchestratorEvidenceDelivery.shepherdRepoKey else {
            let delivery = OrchestratorEvidenceDelivery(projectRepoKey: repoKey)
            return OrchestratorWorkEvidence.evaluate(item, in: lead, agents: state.agents, delivery: delivery)
        }

        // F1: Skip irrelevant relay for unmerged, closed, or non-release-branch work.
        let updateStatus: HostUpdateStatus?
        if needsDeliveryLookup(for: item, spaces: state.spaces) {
            if let hostUpdate {
                updateStatus = await readBoundedRelay(timeout: relayTimeout, slot: relaySlot, fetch: hostUpdate)
            } else {
                updateStatus = await readHostUpdateStatus(on: server, timeout: relayTimeout, slot: relaySlot)
            }
        } else {
            updateStatus = nil
        }

        let info = Bundle.main.infoDictionary
        let runningVersion = info?["CFBundleShortVersionString"] as? String
        let bundleURL = Bundle.main.bundleURL
        let diskBuild = bundleURL.pathExtension == "app" ? BundleVersionWatch.version(of: bundleURL) : nil
        let runner = server.pullRequestLinks?.workerRead
        let runningBuild = server.hostBuild
        let edition = ShepherdEdition.current

        return await assemble(
            item,
            in: lead,
            agents: state.agents,
            spaces: state.spaces,
            hostUpdate: updateStatus,
            edition: edition,
            runningBuild: runningBuild,
            runningVersion: runningVersion,
            diskBuild: diskBuild,
            runner: runner,
            lookup: lookup
        )
    }

    /// Bounded, non-blocking relay wrapper that enforces a real caller deadline even if the
    /// underlying relay continuation never resumes.
    static func readBoundedRelay(
        timeout: Duration = .seconds(1),
        slot: RelaySlot = .shared,
        fetch: @escaping @Sendable () async -> HostUpdateStatus?
    ) async -> HostUpdateStatus? {
        guard await slot.tryAcquire() else { return nil }
        let result = await raceWithRealDeadline(timeout) { _ in
            defer { Task { await slot.release() } }
            return await fetch()
        }
        return result ?? nil
    }

    /// Non-destructive, bounded read of the connected app's `HostUpdateStatus`.
    /// Never launches the app, never triggers a Sparkle check, and enforces a real caller deadline.
    private static func readHostUpdateStatus(
        on server: SessionServer,
        timeout: Duration,
        slot: RelaySlot
    ) async -> HostUpdateStatus? {
        let connected = (try? await server.enqueue { server.appRelayConnected }) ?? false
        guard connected else { return nil }
        return await readBoundedRelay(timeout: timeout, slot: slot) {
            await server.relayHostUpdate(.status)
        }
    }

    /// Resolves the running host's channel without letting a GUI-closed state hide a tagged stable build
    /// or letting a mismatched feed override Nightly isolation (F5).
    private static func resolveHostChannel(
        edition: ShepherdEdition,
        hostUpdate: HostUpdateStatus?,
        runningVersion: String?
    ) -> OrchestratorReleaseChannel? {
        if edition == .nightly { return .nightly }
        if let runningVersion {
            if runningVersion.contains("-beta.") { return .beta }
            if isTaggedStableVersion(runningVersion) {
                // Beta feed is a superset carrying stable: if GUI explicitly reports beta channel, honor beta;
                // otherwise (including when GUI is closed), a tagged stable binary runs on stable.
                if OrchestratorReleaseChannel(channelName: hostUpdate?.channel) == .beta {
                    return .beta
                }
                return .stable
            }
        }
        if let fromUpdate = OrchestratorReleaseChannel(channelName: hostUpdate?.channel) {
            return fromUpdate
        }
        return nil
    }

    private static func resolveFeedChannel(
        edition: ShepherdEdition,
        hostUpdate: HostUpdateStatus?,
        hostChannel: OrchestratorReleaseChannel?
    ) -> OrchestratorReleaseChannel? {
        guard let hostUpdate else { return nil }
        if edition == .nightly { return .nightly }
        return OrchestratorReleaseChannel(channelName: hostUpdate.channel) ?? hostChannel
    }

    /// Checks whether the GUI's reported version/build matches the actual running host.
    /// During an in-place update/handoff, the GUI can be newer than the still-running host.
    private static func guiMatchesRunningHost(
        hostUpdate: HostUpdateStatus?,
        runningVersion: String?,
        runningBuild: String?
    ) -> Bool {
        guard let hostUpdate else { return false }
        let guiVersion = nonEmpty(hostUpdate.version)
        let guiBuild = nonEmpty(hostUpdate.build)
        if let guiVersion, let runningVersion, guiVersion != runningVersion { return false }
        if let guiBuild, let runningBuild, guiBuild != runningBuild { return false }
        return runningVersion != nil || runningBuild != nil
    }

    private static func resolveAvailability(
        hostUpdate: HostUpdateStatus?,
        channel: OrchestratorReleaseChannel?,
        guiMatchesHost: Bool,
        runningVersion: String?,
        runningBuild: String?,
        offeredContainment: OrchestratorEvidenceDelivery.InstalledObservation.Containment?
    ) -> OrchestratorEvidenceDelivery.AvailabilityObservation? {
        guard let hostUpdate, let channel else { return nil }
        switch hostUpdate.phase {
        case .available:
            guard let offered = nonEmpty(hostUpdate.offeredVersion) else { return nil }
            return .init(channel: channel, state: .available(version: offered, build: nil), containment: offeredContainment)
        case .upToDate:
            // If GUI is newer than the running host during handoff, GUI's upToDate does not prove
            // the running host's version is up to date on the feed.
            guard guiMatchesHost else { return nil }
            return .init(channel: channel, state: .upToDate(version: runningVersion, build: runningBuild))
        case .failed:
            return .init(channel: channel, state: .failed(reason: nonEmpty(hostUpdate.error)))
        case .unsupported, .idle, .checking, .downloading, .installing:
            return nil
        }
    }

    private static func isTaggedStableVersion(_ version: String) -> Bool {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
