import Foundation
import ShepherdCore
import ShepherdProtocol

/// Isolated host-side helper that builds `OrchestratorWorkEvidence` from existing trusted sources only.
/// Keeps evidence assembly separate from objective models, PR scheduling, and persisted lead state.
enum OrchestratorEvidenceStatus {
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
    /// Unknown or unavailable sources stay nil; never infers installed state from publication.
    static func delivery(
        for item: OrchestratorWork,
        spaces: [Space],
        hostUpdate: HostUpdateStatus?,
        edition: ShepherdEdition,
        runningBuild: String?,
        runningVersion: String?,
        diskBuild: String?,
        previousBuild: String? = nil,
        publication: OrchestratorEvidenceDelivery.PublicationObservation? = nil,
        trackedRepoKey: String = OrchestratorEvidenceDelivery.shepherdRepoKey
    ) -> OrchestratorEvidenceDelivery {
        let repoKey = projectRepoKey(for: item, spaces: spaces)
        guard repoKey == trackedRepoKey.lowercased() else {
            return OrchestratorEvidenceDelivery(projectRepoKey: repoKey, trackedRepoKey: trackedRepoKey)
        }

        let effectiveVersion = nonEmpty(hostUpdate?.version) ?? nonEmpty(runningVersion)
        let effectiveBuild = nonEmpty(hostUpdate?.build) ?? nonEmpty(runningBuild)
        let channel = resolveChannel(edition: edition, hostUpdate: hostUpdate, version: effectiveVersion)

        let installed: OrchestratorEvidenceDelivery.InstalledObservation?
        if let channel, effectiveBuild != nil || effectiveVersion != nil {
            installed = OrchestratorEvidenceDelivery.InstalledObservation(
                channel: channel,
                version: effectiveVersion,
                build: effectiveBuild,
                diskBuild: nonEmpty(diskBuild),
                previousBuild: nonEmpty(previousBuild)
            )
        } else {
            installed = nil
        }

        let availability = resolveAvailability(hostUpdate: hostUpdate, channel: channel)

        return OrchestratorEvidenceDelivery(
            projectRepoKey: repoKey,
            trackedRepoKey: trackedRepoKey,
            publication: publication,
            availability: availability,
            installed: installed
        )
    }

    /// Evaluates compact per-work evidence on the host using only existing trusted sources.
    @MainActor
    static func evaluate(
        _ item: OrchestratorWork,
        in lead: OrchestratorLead,
        on server: SessionServer,
        hostUpdate: (@Sendable () async -> HostUpdateStatus?)? = nil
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

        let updateStatus: HostUpdateStatus?
        if let hostUpdate {
            updateStatus = await hostUpdate()
        } else {
            updateStatus = await readHostUpdateStatus(on: server)
        }

        let info = Bundle.main.infoDictionary
        let runningVersion = info?["CFBundleShortVersionString"] as? String
        let bundleURL = Bundle.main.bundleURL
        let diskBuild = bundleURL.pathExtension == "app" ? BundleVersionWatch.version(of: bundleURL) : nil

        let delivery = self.delivery(
            for: item,
            spaces: state.spaces,
            hostUpdate: updateStatus,
            edition: .current,
            runningBuild: server.hostBuild,
            runningVersion: runningVersion,
            diskBuild: diskBuild
        )
        return OrchestratorWorkEvidence.evaluate(item, in: lead, agents: state.agents, delivery: delivery)
    }

    /// Non-destructive, bounded read of the connected app's `HostUpdateStatus`.
    /// Never launches the app, never triggers a Sparkle check, and never stalls status queries.
    private static func readHostUpdateStatus(on server: SessionServer) async -> HostUpdateStatus? {
        let connected = (try? await server.enqueue { server.appRelayConnected }) ?? false
        guard connected else { return nil }
        return await withTaskGroup(of: HostUpdateStatus?.self) { group in
            group.addTask { await server.relayHostUpdate(.status) }
            group.addTask {
                try? await Task.sleep(for: .seconds(1))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func resolveChannel(
        edition: ShepherdEdition,
        hostUpdate: HostUpdateStatus?,
        version: String?
    ) -> OrchestratorReleaseChannel? {
        if edition == .nightly { return .nightly }
        if let fromUpdate = OrchestratorReleaseChannel(channelName: hostUpdate?.channel) {
            return fromUpdate
        }
        if let version, version.contains("-beta.") {
            return .beta
        }
        return nil
    }

    private static func resolveAvailability(
        hostUpdate: HostUpdateStatus?,
        channel: OrchestratorReleaseChannel?
    ) -> OrchestratorEvidenceDelivery.AvailabilityObservation? {
        guard let hostUpdate, let channel else { return nil }
        switch hostUpdate.phase {
        case .available:
            guard let offered = nonEmpty(hostUpdate.offeredVersion) else { return nil }
            return .init(channel: channel, state: .available(version: offered, build: nil))
        case .upToDate:
            return .init(channel: channel, state: .upToDate(version: nonEmpty(hostUpdate.version), build: nonEmpty(hostUpdate.build)))
        case .failed:
            return .init(channel: channel, state: .failed(reason: nonEmpty(hostUpdate.error)))
        case .unsupported, .idle, .checking, .downloading, .installing:
            return nil
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
