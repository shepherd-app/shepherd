import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdSidebar

// The Automations and Hosts pages' models, derived from the workspace and each host's
// connection, and what their buttons do. This Mac is a host among the others here
// (`PageHost.localID`); a key on it acts on this Mac's workspace (through its background host,
// as its client), any other on its host.

extension ShepherdViewModel {
    // MARK: Automations

    /// This Mac, then every configured host, as the shared automations presentation reads them.
    var automationHosts: [AutomationHost] {
        [AutomationHost(id: PageHost.localID, name: PageHost.localName, connected: true, manageable: true, state: state, triggers: true)]
            + remoteHosts.connections.map { connection in
                AutomationHost(id: connection.id, name: connection.config.name, connected: connection.phase == .connected,
                               manageable: connection.supportsAutomations, state: connection.state,
                               triggers: connection.supportsAutomationTriggers)
            }
    }

    /// Every host's runs as last read, by automation.
    var automationRunsByKey: [AutomationKey: [AutomationRun]] {
        var runs = remoteAutomationRuns
        for (id, list) in localAutomationRuns {
            runs[AutomationKey(host: PageHost.localID, automation: id)] = list
        }
        return runs
    }

    /// The Loops list's loops and digest.
    var loopsPageInput: LoopsPageInput {
        LoopsPageInput(records: loopRecords, digest: loopDigest)
    }

    /// The page as its view draws it: derived again only when what it reads changed (a run's
    /// "6h ago" moves on at most once a minute).
    var automationsPage: AutomationsPageModel {
        let now = Date()
        let inputs = AutomationsPageInputs(
            hosts: automationHosts, runs: automationRunsByKey, selection: automationsPageSelection,
            filter: automationsPageFilter, pending: remoteAutomationsPending,
            triggers: automationTriggersByKey, allPaused: automationTriggersAllPaused,
            runProblems: automationRunProblems, loops: loopsPageInput, minute: Int(now.timeIntervalSince1970 / 60),
            names: ModelNames.shared.lookup)
        if let cached = automationsPageCache, cached.inputs == inputs { return cached.model }
        let model = AutomationsPageModel.make(hosts: inputs.hosts, runs: inputs.runs, selection: inputs.selection,
                                              filter: inputs.filter, pending: inputs.pending, triggers: inputs.triggers,
                                              allPaused: inputs.allPaused, runProblems: inputs.runProblems, loops: inputs.loops, now: now,
                                              names: inputs.names)
        automationsPageCache = (inputs, model)
        return model
    }

    /// Every host's trigger states (This Mac's and each trigger host's), keyed as the page keys automations.
    var automationTriggersByKey: [AutomationKey: AutomationTriggerStatus] {
        remoteAutomationTriggerStatuses.merging(
            automationTriggerStatuses.map { (AutomationKey(host: PageHost.localID, automation: $0.key), $0.value) },
            uniquingKeysWith: { _, local in local })
    }

    /// Changes whenever a run may have started, settled or ended, or an automation came or went:
    /// the page reads the runs again then.
    var automationRunsSignature: [String] {
        automationHosts.flatMap { host in
            host.state.automations.map { automation in
                let status = automation.agentID.flatMap { id in host.state.agents.first { $0.id == id } }?.status
                return "\(host.id)/\(automation.id.rawValue)/\(host.connected)/\(automation.agentID?.rawValue ?? "")/\(status?.rawValue ?? "")"
            }
        }
    }

    /// Reads every automation's runs: this Mac's from its run log, each connected host's from
    /// the host.
    func loadAutomationPageRuns() async {
        await loadLocalAutomationRuns()
        for connection in remoteHosts.connections where connection.phase == .connected {
            for automation in connection.state.automations {
                await loadRemoteAutomationRuns(AutomationKey(host: connection.id, automation: automation.id))
            }
        }
    }

    func setAutomationEnabled(_ key: AutomationKey, _ enabled: Bool) {
        if key.host == PageHost.localID {
            setAutomationEnabled(key.automation, enabled)
        } else {
            performRemoteAutomation(key, .setEnabled(enabled: enabled))
        }
    }

    /// Run Now: a settled run is replaced, a live one refuses.
    func runAutomation(_ key: AutomationKey) {
        requestDelivery(key, .run)
    }

    private func review(_ key: AutomationKey, _ request: RemoteAutomationRequest) -> AutomationDeliveryReview? {
        guard automationRunProblems[key] == nil else { return nil }
        return AutomationDeliveryReview(key: key, request: request, automation: savedAutomation(key),
                                        runs: automationRunsByKey[key], record: loopRecords[key])
    }

    func requestDelivery(_ key: AutomationKey, _ request: RemoteAutomationRequest) {
        guard let saved = savedAutomation(key) else { return }
        if let current = review(key, request), current.required {
            automationDeliveryReview = current
            return
        }
        // A sidebar can be used before the first history read, or while a
        // different client has just started a run. Unknown is not clear.
        Task {
            if saved.isGoalLoop { await loadLoop(key) }
            let host = key.host == PageHost.localID ? localAutomationKey(key.automation) : key
            guard let host, let runs = await readAutomationRuns(host, page: key),
                  savedAutomation(key) == saved else {
                remoteActionError = AutomationDeliveryReview.changed
                return
            }
            if key.host == PageHost.localID { localAutomationRuns[key.automation] = runs }
            else { remoteAutomationRuns[key] = runs }
            guard let current = review(key, request) else {
                remoteActionError = AutomationDeliveryReview.changed
                return
            }
            if current.required { automationDeliveryReview = current }
            else { confirmDelivery(current) }
        }
    }

    func confirmDelivery(_ decision: AutomationDeliveryReview) {
        let key = decision.key
        guard decision == review(key, decision.request) else {
            remoteActionError = AutomationDeliveryReview.changed
            return
        }
        switch decision.request {
        case .retryStep: sendReviewedLoopControl(key, decision.request)
        case .runEvent(let id): sendReviewedEvent(key, eventID: id)
        case .run: sendReviewedRun(key)
        default: break
        }
    }

    private func sendReviewedRun(_ key: AutomationKey) {
        if key.host == PageHost.localID {
            startReviewedAutomation(key.automation)
        } else {
            performRemoteAutomation(key, .run)
        }
    }

    func pauseAutomationTrigger(_ key: AutomationKey) {
        if key.host == PageHost.localID { pauseAutomationTrigger(key.automation) } else { performRemoteAutomation(key, .pause) }
    }

    func resumeAutomationTrigger(_ key: AutomationKey) {
        if key.host == PageHost.localID { resumeAutomationTrigger(key.automation) } else { performRemoteAutomation(key, .resume) }
    }

    /// Run now on a pending event: past the limits.
    func runPendingAutomationEvent(_ key: AutomationKey, eventID: String) {
        requestDelivery(key, .runEvent(eventID: eventID))
    }

    private func sendReviewedEvent(_ key: AutomationKey, eventID: String) {
        if key.host == PageHost.localID {
            runPendingAutomationEvent(key.automation, eventID: eventID)
        } else {
            performRemoteAutomation(key, .runEvent(eventID: eventID))
        }
    }

    func dismissAutomationEvent(_ key: AutomationKey, eventID: String) {
        if key.host == PageHost.localID {
            dismissAutomationEvent(key.automation, eventID: eventID)
        } else {
            performRemoteAutomation(key, .dismissEvent(eventID: eventID))
        }
    }

    /// Pause all triggers on one host.
    func setAllAutomationTriggersPaused(host: UUID, _ paused: Bool) {
        if host == PageHost.localID { setAllAutomationTriggersPaused(paused) } else { setRemoteAutomationTriggersPaused(host, paused) }
    }

    func stopAutomation(_ key: AutomationKey) {
        if key.host == PageHost.localID {
            stopAutomation(key.automation)
        } else {
            performRemoteAutomation(key, .stop)
        }
    }

    /// Stops its run and removes it.
    func deleteAutomation(_ key: AutomationKey) {
        if automationsPageSelection == key { automationsPageSelection = nil }
        if key.host == PageHost.localID {
            deleteAutomation(key.automation)
        } else {
            performRemoteAutomation(key, .delete)
        }
    }

    /// Opens a run's thread, on this Mac or its host.
    func openThread(_ ref: FleetRef) {
        if ref.host == PageHost.localID {
            guard state.agents.contains(where: { $0.id == ref.agent }) else { return }
            selectAgent(ref.agent)
        } else {
            selectRemoteAgent(hostID: ref.host, agentID: ref.agent)
        }
    }

    /// The automation as saved on its host, for the editor; nil once it is gone.
    func automationDraft(_ key: AutomationKey) -> RemoteAutomationDraft? {
        guard let automation = automationHosts.first(where: { $0.id == key.host })?.state.automations
            .first(where: { $0.id == key.automation }) else { return nil }
        return RemoteAutomationDraft(name: automation.name, prompt: automation.prompt, cwd: automation.cwd,
                                     enabled: automation.enabled, settings: AutomationSettings(of: automation))
    }

    /// Hosts a new automation can be saved on: this Mac, and each connected host that serves
    /// automations.
    var automationEditorHosts: [(id: UUID, name: String)] {
        [(PageHost.localID, PageHost.localName)] + remoteHosts.connections
            .filter { $0.phase == .connected && $0.supportsAutomations }
            .map { ($0.id, $0.config.name) }
    }

    /// Saves the editor's draft on its host (`key` nil: a new automation on `host`) and selects
    /// it. Throws what the host said, worded for the sheet.
    func saveAutomation(_ key: AutomationKey?, host: UUID, draft: RemoteAutomationDraft) async throws {
        if host == PageHost.localID {
            let id = try await saveAutomation(key?.automation, draft: draft)
            automationsPageSelection = AutomationKey(host: host, automation: id)
            return
        }
        let target = key ?? AutomationKey(host: host, automation: AutomationID())
        let request: RemoteAutomationRequest = key == nil ? .create(draft: draft) : .update(draft: draft)
        do {
            try await remoteHosts.automation(target, request: request)
        } catch {
            throw AgentStartFailure(message: AutomationsModel.failureText(request, error))
        }
        automationsPageSelection = target
    }
}

/// What the Automations page is derived from.
struct AutomationsPageInputs: Equatable {
    var hosts: [AutomationHost]
    var runs: [AutomationKey: [AutomationRun]]
    var selection: AutomationKey?
    var filter: String
    var pending: Set<AutomationKey>
    var triggers: [AutomationKey: AutomationTriggerStatus]
    var allPaused: Bool
    var runProblems: [AutomationKey: String]
    var loops: LoopsPageInput
    /// The minute its relative times were worded in.
    var minute: Int
    /// What the run threads' models are called (`ModelNames`).
    var names: ModelNameLookup
}

