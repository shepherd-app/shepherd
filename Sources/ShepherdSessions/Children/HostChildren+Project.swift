import Foundation
import ShepherdCore
import ShepherdProtocol

/// A Project worker's helpers belong to its current activation (`ProjectChildScope`): each start is authorized by the host,
/// and the host stops them (pause, cancel, a deadline, a takeover) or waits for them (drain) by scope. As the pi runtime's
/// `authorizeScope` and `projectChildren`.
extension HostChildren {
    static func scopeKey(_ scope: ProjectChildScope?) -> String? {
        guard let scope else { return nil }
        return [scope.key.ownerID.uuidString, scope.key.projectID.rawValue, scope.key.operationID.uuidString, scope.workerAgentID.rawValue,
                scope.sessionID, scope.generation, String(scope.epoch)].joined(separator: ":")
    }

    private static func activationKey(_ scope: ProjectChildScope) -> String? {
        var first = scope
        first.epoch = 0
        return scopeKey(first)
    }

    /// Refuses a start a coordinator or a closed activation may not make. Lock held or not.
    func checkScope(_ scope: ProjectChildScope?) throws {
        if configuration.projectCoordinator { throw Failure("Project coordinators cannot create helpers; use typed Project assignments.") }
        if let key = Self.scopeKey(scope), lock.withLock({ project.closed.contains(key) }) {
            throw Failure("Project helper admission is closed for this activation.")
        }
    }

    /// The activation a helper started now belongs to, from the host; nil outside one (or outside a Project worker).
    func authorizeScope() throws -> ProjectChildScope? {
        try checkScope(nil)
        guard configuration.projectWorker else { return nil }
        let (timestamp, version) = lock.withLock { (project.userTimestamp, project.admissionVersion) }
        let scope = try host.authorizeScope(timestamp)
        if lock.withLock({ project.userTimestamp }) != timestamp { throw Failure("Native user turn changed during helper admission.") }
        if let scope, let key = Self.activationKey(scope), lock.withLock({ project.stops[key] ?? 0 }) > version {
            throw Failure("Project helper admission closed while authorization was pending.")
        }
        try checkScope(scope)
        return scope
    }

    /// The parent's user message started: the turn a helper is authorized in.
    func noteUserMessage(_ timestamp: Double?) {
        lock.withLock { project.userTimestamp = timestamp }
    }

    /// Stops or waits for an activation's helpers and workflows; returns once none of them runs.
    func projectChildren(scope: ProjectChildScope, action: ProjectChildAction, sweep: Bool) throws {
        guard scope.workerAgentID == configuration.agentID, scope.sessionID == configuration.owner, !scope.generation.isEmpty,
              let key = Self.scopeKey(scope) else { throw Failure("Wrong Project helper scope.") }
        let matches = { (value: ProjectChildScope?) in Self.scopeKey(value) == key }
        let stopping = action == .stop
        if stopping {
            lock.withLock {
                if !project.closed.contains(key), let first = Self.activationKey(scope) {
                    project.admissionVersion += 1
                    project.stops[first] = project.admissionVersion
                }
                project.closed.insert(key)
                for id in pendingOrder where matches(runs[id]?.projectScope ?? workflows[id]?.projectScope) { pending.removeValue(forKey: id) }
                pendingOrder.removeAll { pending[$0] == nil }
                project.continuations.remove(key)
            }
            project.settled.notify()
        }
        let flows = lock.withLock { workflows.values.filter { matches($0.projectScope) } }
        if stopping {
            for workflow in flows {
                dropNotice(workflow.id)
                if sweep { cancelWorkflow(workflow) } else { workflow.cancellation.cancel() }
            }
        }
        for workflow in flows { workflow.done.wait() }
        while true {
            let scoped = lock.withLock { runs.values.filter { matches($0.projectScope) } }
            if stopping { for run in scoped where run.process != nil || run.state == "queued" { stop(run, reason: "Project activation stopped", sweep: sweep) } }
            for run in scoped { run.starting?.wait() }
            let live = lock.withLock { scoped.filter { $0.process != nil } }
            if stopping {
                for run in live { stop(run, reason: "Project activation stopped", sweep: sweep) }
                for run in scoped { dismissQuestion(run, sweep: false); dropNotice(run.id) }
            } else {
                for run in live { run.closed.wait() }
            }
            let busy = lock.withLock {
                runs.values.contains { matches($0.projectScope) && ($0.process != nil || $0.state == "queued") }
                    || workflows.values.contains { matches($0.projectScope) && !$0.cleaned }
            }
            if !busy {
                // A drain also waits out the parent's turn that a helper's result started, so the activation's task settles
                // after the work its helpers asked for.
                let wait = lock.withLock { () -> Bool in
                    let noticeWillWake = !userInputWaiting && pendingOrder.contains { id in
                        pending[id]?.wake == true && pending[id]?.uncertain != true && matches(runs[id]?.projectScope ?? workflows[id]?.projectScope)
                    }
                    return action == .drain && !project.closed.contains(key) && !parentInterrupted
                        && (parentWorking || project.continuations.contains(key) || noticeWillWake)
                }
                if wait { _ = project.settled.wait(timeout: 1, cancellation: nil); continue }
                return
            }
            let open = lock.withLock { workflows.values.filter { matches($0.projectScope) && !$0.cleaned } }
            for workflow in open { workflow.done.wait() }
        }
    }

    /// A notice that starts the parent's turn: the activation the helper belongs to continues in it.
    func noteContinuation(_ ids: [String]) {
        for id in ids {
            if let key = Self.scopeKey(runs[id]?.projectScope ?? workflows[id]?.projectScope) { project.continuations.insert(key) }
        }
    }

    /// The parent's turn ended: a drain waiting on it looks again.
    func parentSettledForProject() {
        lock.withLock { project.continuations.removeAll() }
        project.settled.notify()
    }

    func scopeClosed(_ scope: ProjectChildScope?) -> Bool {
        guard let key = Self.scopeKey(scope) else { return false }
        return lock.withLock { project.closed.contains(key) }
    }
}

extension HostChildren {
    /// The runtime's Project state: activations closed to new helpers, their stop order, and those a parent's turn continues.
    final class ProjectState {
        var closed: Set<String> = []
        var stops: [String: Int] = [:]
        var admissionVersion = 0
        var continuations: Set<String> = []
        var userTimestamp: Double?
        let settled = ChildWaiters()
    }
}
