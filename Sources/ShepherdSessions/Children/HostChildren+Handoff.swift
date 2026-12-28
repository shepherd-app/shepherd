import Foundation
import ShepherdCore
import ShepherdProtocol

/// Handing a thread's helpers to the next build of the host (`HostHandoff`): each running helper's process and pipes, and
/// every helper's record as this runtime holds it. What the pi runtime runs for its own parent needs none of this: it lives
/// in the parent's process, which an update leaves running.
extension HostChildren {
    struct Handoff: Codable {
        struct Child: Codable {
            /// The record, as JSON: it holds tool arguments of any shape.
            var record: Data
            var projectScope: ProjectChildScope?
            var lastActivity: Data?
            var process: ChildProcess.Handoff?
        }
        struct Flow: Codable {
            var id: String
            var owner: String
            var state: String
            var async: Bool
            var starts: Int
            var claims: Set<String>
            var keys: [String: String]
            var output: Data?
            var error: String?
            var delivery: String?
            var projectScope: ProjectChildScope?
        }
        var children: [Child]
        var workflows: [Flow]
        /// Results the parent hasn't been given, each with whether it wakes the parent: the copy on disk doesn't keep that.
        var notices: [Notice]
        var parentWorking: Bool
        var parentCompacting: Bool
        var parentInterrupted: Bool
        var userInputWaiting: Bool
        var parentInputVersion: Int
        var parentGeneration: Int
        var lastParentStop: String?
        var closedScopes: Set<String>
        var stops: [String: Int]
        var admissionVersion: Int
        var continuations: Set<String>
        var userTimestamp: Double?

        var descriptors: [Int32] { children.flatMap { $0.process?.descriptors ?? [] } }
    }

    /// Why the helpers can't be handed over right now, nil when they can: one starting, stopping or taking a command, or a
    /// workflow's script, which runs against this process. A helper at work is carried.
    var handoffBlocker: String? {
        lock.withLock {
            if workflows.values.contains(where: { $0.state == "running" }) { return "running a workflow" }
            if sending || !queueStarts.isEmpty { return "delivering a helper's result" }
            // A start still asking which harness has its model: its wait is bounded (`askInventory`).
            if lookupWaiters > 0 { return "checking a helper's model" }
            let busy = runs.values.contains { run in
                run.preparing || run.stopping?.isOpen == false || run.starting?.isOpen == false || run.controlBusy
                    || !run.relays.isEmpty || run.waiting.values.contains { $0.result == nil }
                    || run.process != nil && (run.settled || run.cancelled || run.exited)
            }
            return busy ? "starting or stopping a helper" : nil
        }
    }

    /// Stopping the parent's engine, which ends this runtime, loses nothing: no helper or workflow runs, and no result is
    /// waiting to reach the parent or about to start its turn. Asked of the runtime itself, since the rows aren't published
    /// with Settings ▸ Pi ▸ Subagent display off. A result whose delivery went unanswered doesn't count: it is never sent
    /// again, and the next runtime reads it from disk.
    var canEndWithParent: Bool {
        lock.withLock {
            handoffBlocker == nil && !parentWorking && !runs.values.contains { $0.live } && !pending.values.contains { !$0.uncertain }
        }
    }

    /// A helper or workflow is at work, which stopping the parent's engine would end.
    var hasHelperAtWork: Bool {
        lock.withLock { workflows.values.contains { $0.state == "running" } || runs.values.contains { $0.live && !$0.paused } }
    }

    /// A result is on its way to the parent or due to be sent (never one whose delivery went unanswered).
    var hasPendingResult: Bool {
        lock.withLock { sending || pending.values.contains { !$0.uncertain } }
    }

    /// Stops reading every helper and describes them; nil when one is in the middle of something. Nothing is read after it
    /// until `resumeAfterHandoff`.
    func handoff() -> Handoff? {
        var paused: [ChildProcess] = []
        let live = lock.withLock { order.compactMap { runs[$0] }.filter { $0.process != nil } }
        var processes: [String: ChildProcess.Handoff] = [:]
        for run in live {
            guard let process = lock.withLock({ run.process }), let described = process.handoff() else {
                for process in paused { process.resumeAfterHandoff() }
                return nil
            }
            paused.append(process)
            processes[run.id] = described
        }
        // Notices already recorded reach the disk, where the next build reads them.
        Self.noticeIO.sync {}
        guard handoffBlocker == nil else {
            for process in paused { process.resumeAfterHandoff() }
            return nil
        }
        return lock.withLock {
            Handoff(children: order.compactMap { runs[$0] }.map { run in
                Handoff.Child(record: Self.record(run), projectScope: run.projectScope, lastActivity: run.lastActivity.flatMap(Self.data),
                              process: processes[run.id])
            }, workflows: workflowOrder.compactMap { workflows[$0] }.map { flow in
                Handoff.Flow(id: flow.id, owner: flow.owner, state: flow.state, async: flow.async, starts: flow.starts, claims: flow.claims,
                             keys: Dictionary(flow.keys.map { ($0.key, $0.run.id) }, uniquingKeysWith: { $1 }), output: flow.output.flatMap { Self.data(["value": $0]) },
                             error: flow.error, delivery: flow.delivery, projectScope: flow.projectScope)
            }, notices: pendingOrder.compactMap { pending[$0] }, parentWorking: parentWorking, parentCompacting: parentCompacting, parentInterrupted: parentInterrupted,
            userInputWaiting: userInputWaiting, parentInputVersion: parentInputVersion, parentGeneration: parentGeneration,
            lastParentStop: lastParentStop, closedScopes: project.closed, stops: project.stops, admissionVersion: project.admissionVersion,
            continuations: project.continuations, userTimestamp: project.userTimestamp)
        }
    }

    func resumeAfterHandoff() {
        for process in lock.withLock({ runs.values.compactMap(\.process) }) { process.resumeAfterHandoff() }
    }

    /// Takes up the helpers a previous build ran, before `restore()` reads the rest from disk: none is "interrupted".
    func adopt(_ saved: Handoff) {
        var starting: [(ChildProcess, Run)] = []
        lock.withLock {
            parentWorking = saved.parentWorking
            parentCompacting = saved.parentCompacting
            parentInterrupted = saved.parentInterrupted
            userInputWaiting = saved.userInputWaiting
            parentInputVersion = saved.parentInputVersion
            parentGeneration = saved.parentGeneration
            lastParentStop = saved.lastParentStop
            project.closed = saved.closedScopes
            project.stops = saved.stops
            project.admissionVersion = saved.admissionVersion
            project.continuations = saved.continuations
            project.userTimestamp = saved.userTimestamp
            for child in saved.children {
                guard let run = run(from: child) else { continue }
                runs[run.id] = run
                order.append(run.id)
                guard let handed = child.process else { continue }
                let closed = ChildGate(), process = ChildProcess(adopting: handed)
                run.closed = closed
                run.exited = false
                run.process = process
                wire(process, run, closed: closed)
                starting.append((process, run))
            }
            for notice in saved.notices {
                pendingOrder.append(notice.id)
                pending[notice.id] = notice
            }
            for flow in saved.workflows {
                let workflow = Workflow(id: flow.id, owner: flow.owner, async: flow.async)
                workflow.state = flow.state
                workflow.starts = flow.starts
                workflow.claims = flow.claims
                workflow.keys = flow.keys.compactMap { key, id in runs[id].map { (key, $0) } }
                workflow.output = (flow.output.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["value"]
                workflow.error = flow.error
                workflow.delivery = flow.delivery
                workflow.projectScope = flow.projectScope
                workflow.done.open()
                workflows[flow.id] = workflow
                workflowOrder.append(flow.id)
            }
        }
        ticks.async { [weak self] in self?.flushNotices() }
        for (process, run) in starting {
            do { try process.start() }
            catch { finish(run, code: nil, signal: nil, expected: run.closed) }
        }
    }

    /// What a helper's process tells the runtime while it is `closed`'s launch of `run`.
    func wire(_ process: ChildProcess, _ run: Run, closed: ChildGate) {
        process.onFrame = { [weak self] frame in self?.receive(run, frame, expected: closed) }
        process.onProtocolError = { [weak self] reason in
            Thread.detachNewThread { self?.stop(run, reason: Self.clip(reason), expected: closed) }
        }
        process.onOutput = { [weak self] in
            self?.lock.withLock { if let self, run.closed === closed && !run.exited { run.lastOutputAt = self.configuration.awakeClock() } }
        }
        process.onClose = { [weak self] code, signal in self?.finish(run, code: code, signal: signal, expected: closed) }
    }

    private static func data(_ value: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(value) else { return nil }
        return try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
    }

    private static func record(_ run: Run) -> Data {
        var out: [String: Any] = [
            "id": run.id, "dir": run.dir.path, "owner": run.owner, "role": run.role, "model": run.model, "engine": run.engine.rawValue,
            "cwd": run.cwd, "task": run.task, "context": run.context, "delivery": run.delivery,
            "skills": run.skills, "extensions": run.extensions, "tools": run.tools, "state": run.state, "startedAt": run.startedAt,
            "sessionFile": run.sessionFile, "output": run.output, "turns": run.turns, "toolCalls": run.toolCalls, "tokens": run.tokens,
            "added": run.added, "removed": run.removed,
            "files": run.files.map { ["path": $0.path, "added": $0.added, "removed": $0.removed] as [String: Any] },
            "needsReply": run.needsReply, "questionNotified": run.questionNotified, "paused": run.paused, "settled": run.settled,
            "cancelled": run.cancelled, "stalled": run.stalled, "lastOutputAwake": run.lastOutputAt,
            "launchTools": run.launchCounts.toolCalls, "launchTurns": run.launchCounts.turns, "launchTokens": run.launchTokens, "controlsPending": run.controlsPending,
            "relayTools": run.relayTools,
            "runningTools": run.runningTools.map { ["id": $0.id, "name": $0.name, "args": $0.args, "activity": $0.activity] as [String: Any] },
        ]
        func put(_ key: String, _ value: Any?) { if let value { out[key] = value } }
        put("thinking", run.thinking)
        put("speed", run.speed?.rawValue)
        put("requestedThinking", run.requestedThinking)
        put("name", run.name); put("profileSource", run.profileSource); put("systemPromptMode", run.systemPromptMode)
        put("inheritProjectContext", run.inheritProjectContext); put("workflowID", run.workflowID); put("endedAt", run.endedAt)
        put("error", run.error); put("queueRequestID", run.queueRequestID); put("toolCallID", run.toolCallID); put("stepIndex", run.stepIndex)
        put("currentTool", run.currentTool); put("latestTool", run.latestTool); put("contextPercent", run.contextPercent)
        put("questionID", run.questionID); put("questionText", run.questionText); put("questionShort", run.questionShort)
        put("questionOptions", run.questionOptions); put("attempt", run.attempt); put("exitCode", run.exitCode.map { Int($0) })
        put("lastStop", run.lastStop); put("omittedInFlight", run.omittedInFlight); put("controlNotice", run.controlNotice)
        put("controlRequestID", run.controlRequestID); put("token", run.token); put("availableTools", run.availableTools)
        put("sessionID", run.sessionID)
        put("pendingAnswer", run.pendingAnswer.map { ["question": $0.question, "message": $0.message] })
        put("resumePrompt", run.resumePrompt.map { ["command": $0.command, "question": $0.question] })
        put("uncertainty", run.uncertainty?.rawValue)
        out["promptMayHaveBeenConsumed"] = run.promptMayHaveBeenConsumed
        return data(out) ?? Data()
    }

    private func run(from child: Handoff.Child) -> Run? {
        guard let v = (try? JSONSerialization.jsonObject(with: child.record)) as? [String: Any],
              let id = v["id"] as? String, let dir = v["dir"] as? String else { return nil }
        func text(_ key: String) -> String { v[key] as? String ?? "" }
        func int(_ key: String) -> Int { v[key] as? Int ?? 0 }
        func flag(_ key: String) -> Bool { v[key] as? Bool ?? false }
        let run = Run(id: id, dir: URL(fileURLWithPath: dir, isDirectory: true), owner: text("owner"), role: text("role"), name: v["name"] as? String,
                      model: text("model"), engine: AgentEngine(rawValue: text("engine")), cwd: text("cwd"), thinking: v["thinking"] as? String,
                      task: text("task"), context: text("context"), delivery: text("delivery"), tools: v["tools"] as? [String] ?? [],
                      sessionFile: text("sessionFile"))
        run.speed = (v["speed"] as? String).flatMap(ServiceTier.init(rawValue:))
        run.requestedThinking = v["requestedThinking"] as? String
        run.profileSource = v["profileSource"] as? String
        run.systemPromptMode = v["systemPromptMode"] as? String
        run.inheritProjectContext = v["inheritProjectContext"] as? Bool
        run.skills = v["skills"] as? [String] ?? []
        run.extensions = v["extensions"] as? [String] ?? []
        run.workflowID = v["workflowID"] as? String
        run.state = text("state")
        run.startedAt = v["startedAt"] as? Double ?? run.startedAt
        run.endedAt = v["endedAt"] as? Double
        run.output = text("output")
        run.error = v["error"] as? String
        run.queueRequestID = v["queueRequestID"] as? String
        run.toolCallID = v["toolCallID"] as? String
        run.stepIndex = v["stepIndex"] as? Int
        run.turns = int("turns"); run.toolCalls = int("toolCalls"); run.tokens = int("tokens")
        run.added = int("added"); run.removed = int("removed")
        run.files = (v["files"] as? [[String: Any]] ?? []).map { ($0["path"] as? String ?? "", $0["added"] as? Int ?? 0, $0["removed"] as? Int ?? 0) }
        run.currentTool = v["currentTool"] as? String
        run.latestTool = v["latestTool"] as? String
        run.lastActivity = child.lastActivity.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        run.contextPercent = v["contextPercent"] as? Double
        run.needsReply = flag("needsReply")
        run.questionID = v["questionID"] as? String
        run.questionText = v["questionText"] as? String
        run.questionShort = v["questionShort"] as? String
        run.questionOptions = v["questionOptions"] as? [String]
        run.questionNotified = flag("questionNotified")
        run.pendingAnswer = (v["pendingAnswer"] as? [String: String]).map { ($0["question"] ?? "", $0["message"] ?? "") }
        run.resumePrompt = (v["resumePrompt"] as? [String: String]).map { ($0["command"] ?? "", $0["question"] ?? "") }
        run.uncertainty = (v["uncertainty"] as? String).flatMap(Run.Uncertainty.init(rawValue:))
        run.promptMayHaveBeenConsumed = flag("promptMayHaveBeenConsumed")
        run.attempt = v["attempt"] as? String
        run.exitCode = (v["exitCode"] as? Int).map { Int32($0) }
        run.lastStop = v["lastStop"] as? String
        run.omittedInFlight = v["omittedInFlight"] as? Int
        run.paused = flag("paused") && run.engine == .pi; run.settled = flag("settled"); run.cancelled = flag("cancelled"); run.stalled = flag("stalled")
        // An older build's "lastOutputAt" was wall time, which this clock can't read: its silence starts over.
        run.lastOutputAt = v["lastOutputAwake"] as? Double ?? configuration.awakeClock()
        run.launchCounts = (int("launchTools"), int("launchTurns"))
        run.launchTokens = int("launchTokens")
        run.controlNotice = v["controlNotice"] as? String
        run.controlRequestID = v["controlRequestID"] as? String
        run.controlsPending = flag("controlsPending")
        run.token = v["token"] as? String
        run.availableTools = v["availableTools"] as? [String]
        run.sessionID = v["sessionID"] as? String
        run.relayTools = v["relayTools"] as? [String] ?? []
        run.runningTools = (v["runningTools"] as? [[String: Any]] ?? []).map {
            ($0["id"] as? String ?? "", $0["name"] as? String ?? "", $0["args"] as? [String: Any] ?? [:], $0["activity"] as? [String: Any] ?? [:])
        }
        run.projectScope = child.projectScope
        return run
    }
}
