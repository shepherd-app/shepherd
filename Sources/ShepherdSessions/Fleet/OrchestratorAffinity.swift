import Foundation
import ShepherdCore
import ShepherdProtocol

extension FleetWorkerDependency {
    /// Both sides bind the same receipt independently. The receiver may have
    /// advanced from delivering to done after the lead saved its projection.
    func matches(_ record: FleetDispatchRecord, sender: UUID, owner: AgentID, target: UUID, key: String, acknowledged: UInt64? = nil) -> Bool {
        guard let current = record.workerRevision, current >= revision,
              let facts = record.resultBranchFacts, facts.ahead > 0, facts.branch == branch, facts.head == head else { return false }
        return record.id == dispatchID && record.kind == .agentDispatch && record.orchestratorWork == work &&
        record.parentHostID == sender && record.parentAgentID == owner && record.targetHostID == target &&
        record.remoteAgentID == agentID && record.repoKey == key && record.commitSHA == base &&
        record.movedOn == nil && record.resultText != nil && record.workerStarted == true &&
        [.delivering, .done].contains(record.state) && revision > 0 &&
        (current == revision || (record.state == .done && acknowledged == revision)) &&
        record.branch == branch &&
        branch.hasPrefix("fleet/") && ChangesService.isSafeName(branch) &&
        FleetDispatchGit.isCommit(base) && FleetDispatchGit.isCommit(head) && head != base
    }

    /// Off queue, on the producer only. No origin fetch, revision expressions,
    /// replacement objects or fallback to the worker's current checkout.
    func verified(in repo: String) -> Bool {
        let ref = "refs/heads/" + branch
        guard FleetDispatchGit.run(["check-ref-format", ref], in: repo)?.status == 0,
              let tip = FleetDispatchGit.run(["show-ref", "--verify", "--hash", ref], in: repo),
              tip.status == 0, tip.output == head,
              FleetDispatchGit.run(["--no-replace-objects", "merge-base", "--is-ancestor", base, head], in: repo)?.status == 0,
              let replacements = FleetDispatchGit.run(["replace", "-l"], in: repo),
              replacements.status == 0, replacements.output.isEmpty else { return false }
        return true
    }
}

extension OrchestratorDesk {
    func verifiesSource(_ dependency: FleetWorkerDependency, owner: AgentID, target: UUID,
                        project: Space, repository: OrchestratorRepository) async -> Bool {
        guard await server.queue.run({ [server] in
            guard let engine = server.fleet?.dispatch, (try? engine.checkOrchestrator(owner)) != nil else { return false }
            return engine.authorizedSource(dependency, owner: owner, target: target, project: project)
        }) else { return false }
        return await Task.detached { OrchestratorRepository.verified(project) }.value == repository
    }
}

extension FleetDispatch {
    func authorizedSource(_ dependency: FleetWorkerDependency, owner: AgentID, target: UUID, project: Space) -> Bool {
        guard target != hostID, let key = project.repoKey, !project.hidden, !project.holdsThreads,
              peers().contains(where: { $0.hostID == target && $0.connected }),
              capabilities(of: target)?.contains(RemoteProtocol.fleetWorkerAffinityCapability) == true,
              let source = outbound[dependency.dispatchID], source.spaceID == project.id,
              source.checkingDelivery != true else { return false }
        return dependency.matches(source, sender: hostID, owner: owner, target: target, key: key)
    }

    func acceptsDependency(_ dependency: FleetWorkerDependency, sender: UUID, owner: AgentID?, key: String) -> Bool {
        guard !stopped, sender != hostID, let owner,
              peers().contains(where: { $0.hostID == sender && $0.connected }),
              capabilities(of: sender)?.contains(RemoteProtocol.fleetWorkerAffinityCapability) == true,
              let source = inbound[dependency.dispatchID], !source.cancelledBySender, source.startedWorking, !source.expectsResult,
              host.state().spaces.contains(where: {
                  $0.id == source.spaceID && $0.path == source.workerProjectPath && $0.repoKey == key && !$0.hidden && !$0.holdsThreads
              }) else { return false }
        return dependency.matches(source.record, sender: sender, owner: owner, target: hostID, key: key,
                                  acknowledged: source.acknowledgedWorkerRevision)
    }
}
