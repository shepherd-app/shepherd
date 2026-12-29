import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension HostChildren {
    // MARK: - Records

    func fileChanges(_ run: Run) -> [[String: Any]] {
        run.files.prefix(32).map { ["path": $0.path, "added": $0.added, "removed": $0.removed] }
    }

    /// The helper's own session id, from its file's first line once it has one.
    func sessionID(_ run: Run) -> String? {
        if let id = run.sessionID { return id }
        guard run.engine == .pi, let handle = FileHandle(forReadingAtPath: run.sessionFile) else {
            return run.engine == .kestrel || run.engine == .claude || run.engine.helperUsesAdapter ? "session" : nil
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        if let line = head.split(separator: 10).first, let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
            run.sessionID = object["id"] as? String
        }
        return run.sessionID
    }

    func summary(_ run: Run) -> [String: Any] {
        var value: [String: Any] = ["id": run.id, "role": run.role, "state": run.state, "task": run.task, "startedAt": run.startedAt,
                                    "model": run.model, "cwd": run.cwd, "delivery": run.delivery, "settled": run.settled,
                                    "context": run.context, "tools": run.tools, "sessionFile": run.sessionFile, "output": run.output,
                                    "needsReply": run.needsReply, "turns": run.turns, "toolCalls": run.toolCalls, "tokens": run.tokens,
                                    "files": fileChanges(run), "added": run.added, "removed": run.removed]
        func put(_ key: String, _ item: Any?) { if let item { value[key] = item } }
        put("thinking", run.thinking)
        put("speed", run.speed?.rawValue)
        put("name", run.name); put("endedAt", run.endedAt); put("currentTool", run.currentTool); put("latestTool", run.latestTool)
        put("workflowId", run.workflowID); put("error", run.error); put("stopReason", run.lastStop); put("omittedInFlight", run.omittedInFlight)
        put("contextPercent", run.contextPercent); put("lastActivity", run.lastActivity); put("questionOptions", run.questionOptions)
        put("questionText", run.questionText); put("questionShort", run.questionShort); put("attempt", run.attempt); put("questionID", run.questionID)
        put("exitCode", run.exitCode.map { Int($0) }); put("toolCallID", run.toolCallID); put("stepIndex", run.stepIndex)
        put("uncertainty", run.uncertainty?.rawValue)
        return value
    }

    /// What start, resume and cancel hand back: the record with its task cut short and a little of its output.
    func brief(_ run: Run) -> [String: Any] {
        var value = summary(run)
        value["task"] = Self.clip(run.task, 200)
        value["output"] = run.output.isEmpty ? run.output : Self.clip(run.output, 1000)
        if run.output.utf8.count > 1000 { value["outputNote"] = "Cut short here; shepherd_child_result returns up to 16 KiB of it." }
        return value
    }

    func forParent(_ run: Run) -> [String: Any] {
        var value = summary(run)
        if run.needsReply, run.questionID != nil { value["parentAction"] = Self.parentAction(run) }
        return value
    }

    /// The row the thread draws (`ChildRun`).
    func card(_ run: Run) -> [String: Any] {
        let workflow = run.workflowID.flatMap { workflows[$0] }
        var value: [String: Any] = ["runID": run.id, "label": "\(run.name ?? run.role): \(Self.clip(run.task, 100))", "state": run.state,
                                    "startedAt": run.startedAt, "needsAttention": run.needsReply, "asyncDir": run.dir.path,
                                    "role": run.role, "model": run.model,
                                    "context": workflow?.async == true ? "async" : "background",
                                    "turns": run.turns, "toolCalls": run.toolCalls, "tokens": run.tokens, "paused": run.paused,
                                    "task": Self.clip(run.task, 600), "sessionFile": run.sessionFile, "cwd": run.cwd]
        func put(_ key: String, _ item: Any?) { if let item { value[key] = item } }
        put("thinking", run.thinking)
        put("attempt", run.attempt); put("name", run.name); put("endedAt", run.endedAt); put("currentTool", run.currentTool)
        put("attentionText", run.needsReply ? Self.clip(run.questionText ?? run.output, 160) : nil)
        if let workflow, let index = run.stepIndex { value["step"] = ["index": index, "total": max(workflow.claims.count, index)] }
        put("contextPercent", run.contextPercent); put("lastActivity", run.lastActivity)
        if run.needsReply {
            var question: [String: Any] = ["text": run.questionText ?? Self.clip(run.output, 600)]
            question["options"] = run.questionOptions
            question["short"] = run.questionShort
            value["question"] = question
        }
        if run.state == "complete" {
            value["result"] = ["files": run.files.count, "added": run.added, "removed": run.removed, "tools": run.toolCalls, "tokens": run.tokens]
            value["output"] = Self.clip(run.output, 600)
            put("summary", Self.summarize(run.output))
        }
        if run.state == "failed" {
            value["exitReason"] = [run.exitCode.flatMap { $0 != 0 ? "exit \($0)" : nil }, run.error.map { Self.clip($0, 200) }]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        }
        put("toolCallID", run.toolCallID)
        put("projectScope", run.projectScope.flatMap { try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) })
        if !run.files.isEmpty { value["files"] = fileChanges(run) }
        if ["complete", "failed", "stopped"].contains(run.state) { put("sessionID", sessionID(run)) }
        return value
    }

    /// Publishes the parent's rows, coalesced, the live and asking first; at most twenty.
    func publish() {
        lock.withLock {
            guard active, configuration.display, !publishPending else { syncTick(); return }
            publishPending = true
            ticks.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.flushRows() }
            syncTick()
        }
    }

    func flushRows(force: Bool = false) {
        let rows: [ChildRun] = lock.withLock {
            publishPending = false
            let sorted = order.compactMap { runs[$0] }.sorted { a, b in
                if a.live != b.live { return a.live }
                if a.needsReply != b.needsReply { return a.needsReply }
                return a.startedAt > b.startedAt
            }.prefix(20)
            let cards = sorted.map(card)
            guard let data = try? JSONSerialization.data(withJSONObject: cards, options: [.sortedKeys]),
                  let decoded = try? JSONDecoder().decode([ChildRun].self, from: data) else { return [] }
            if !force && data == lastRows { return decoded }
            lastRows = data
            return decoded
        }
        host.publish(rows)
        // The host keeps rows that are settled, asking nothing and have a transcript; others need refreshing.
        lock.withLock {
            let kept = rows.allSatisfy { $0.isTerminal && !$0.needsAttention && $0.sessionFile != nil }
            if !kept, refresh == nil, active {
                let source = DispatchSource.makeTimerSource(queue: ticks)
                source.schedule(deadline: .now() + 5, repeating: 5)
                source.setEventHandler { [weak self] in self?.flushRows(force: true) }
                source.resume()
                refresh = source
            } else if kept, let source = refresh {
                source.cancel()
                refresh = nil
            }
        }
    }

    /// Writes the helper's status file beside its session, as the inspector and a restore read it, and republishes.
    func save(_ run: Run) {
        lock.withLock {
            admission.notify()
            var status = summary(run)
            status["runId"] = run.id
            status["owner"] = run.owner
            if let notice = run.controlNotice { status["controlNotice"] = notice }
            if let request = run.controlRequestID { status["controlRequestID"] = request }
            status["steps"] = [["label": run.task, "agent": run.role, "model": run.model, "status": run.state, "sessionFile": run.sessionFile,
                                "startedAt": run.startedAt, "endedAt": run.endedAt as Any? ?? NSNull(),
                                "recentTools": run.currentTool.map { [["tool": $0]] } ?? []]]
            do {
                let data = try JSONSerialization.data(withJSONObject: status, options: [.withoutEscapingSlashes])
                try PiHome.write(data, to: run.dir.appendingPathComponent("status.json"), mode: 0o600)
            } catch { run.error = "Cannot persist child status: \(Self.clip(String(describing: error)))" }
        }
        publish()
    }

    // MARK: - The parent's record of its helpers

    var index: URL { configuration.root.appendingPathComponent("host-\(configuration.owner).jsonl") }

    func appendIndex(_ entry: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.withoutEscapingSlashes]) else { return }
        try? FileManager.default.createDirectory(at: configuration.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(index.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let line = data + Data([10])
        _ = line.withUnsafeBytes { write(fd, $0.baseAddress, line.count) }
    }

    func descriptor(_ run: Run) -> [String: Any] {
        var value = summary(run)
        value["owner"] = run.owner
        value["engine"] = run.engine.rawValue
        value["requestedThinking"] = run.requestedThinking
        value["profileSource"] = run.profileSource
        value["systemPromptMode"] = run.systemPromptMode
        value["inheritProjectContext"] = run.inheritProjectContext
        value["skills"] = run.skills
        value["extensions"] = run.extensions
        value["queueRequestID"] = run.queueRequestID
        value["projectScope"] = run.projectScope.flatMap { try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
        value.removeValue(forKey: "output")
        value.removeValue(forKey: "files")
        return value.compactMapValues { $0 is NSNull ? nil : $0 }
    }

    /// The helpers this parent's conversation started before, as the pi runtime restores them at session start: settled
    /// ones as they were, and one that was running when the host last stopped as stopped, to be resumed explicitly.
    func restore() {
        let data = FileManager.default.contents(atPath: index.path) ?? Data()
        let entries = data.split(separator: 10).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        lock.withLock {
            for entry in entries where entry["kind"] as? String == "dropped" {
                if let id = entry["id"] as? String { noteDropped(id, sessionFile: entry["sessionFile"] as? String ?? "") }
            }
            for entry in entries where entry["kind"] as? String == "child" {
                guard let data = entry["child"] as? [String: Any], let id = data["id"] as? String, id.wholeMatch(of: #/native-[\w-]+/#) != nil,
                      let role = data["role"] as? String, dropped[id] == nil, runs[id] == nil else { continue }
                let dir = configuration.root.appendingPathComponent(id, isDirectory: true)
                guard let raw = FileManager.default.contents(atPath: dir.appendingPathComponent("status.json").path),
                      let status = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { continue }
                let engine = AgentEngine(rawValue: data["engine"] as? String ?? "pi")
                let run = Run(id: id, dir: dir, owner: configuration.owner, role: role, name: data["name"] as? String,
                              model: data["model"] as? String ?? "", engine: engine, cwd: data["cwd"] as? String ?? configuration.cwd,
                              thinking: data["thinking"] as? String ?? (engine == .claude ? nil : "off"), task: data["task"] as? String ?? "",
                              context: data["context"] as? String ?? "fresh", delivery: data["delivery"] as? String ?? "continue",
                              tools: data["tools"] as? [String] ?? [], sessionFile: ChildLauncher.sessionFile(dir: dir, engine: engine).path)
                run.speed = (data["speed"] as? String).flatMap(ServiceTier.init(rawValue:))
                run.requestedThinking = data["requestedThinking"] as? String
                run.profileSource = data["profileSource"] as? String
                run.systemPromptMode = data["systemPromptMode"] as? String
                run.inheritProjectContext = data["inheritProjectContext"] as? Bool
                run.skills = data["skills"] as? [String] ?? []
                run.extensions = data["extensions"] as? [String] ?? []
                run.workflowID = data["workflowId"] as? String
                run.queueRequestID = data["queueRequestID"] as? String
                run.toolCallID = data["toolCallID"] as? String
                run.stepIndex = data["stepIndex"] as? Int
                run.projectScope = (data["projectScope"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                    .flatMap { try? JSONDecoder().decode(ProjectChildScope.self, from: $0) }
                run.output = Self.clip(status["output"] as? String)
                run.error = status["error"] as? String
                run.needsReply = status["needsReply"] as? Bool == true
                run.lastStop = status["stopReason"] as? String
                run.turns = status["turns"] as? Int ?? 0
                run.toolCalls = status["toolCalls"] as? Int ?? 0
                run.tokens = status["tokens"] as? Int ?? 0
                run.contextPercent = status["contextPercent"] as? Double
                run.added = status["added"] as? Int ?? 0
                run.removed = status["removed"] as? Int ?? 0
                run.files = (status["files"] as? [[String: Any]] ?? []).compactMap { file in
                    (file["path"] as? String).map { ($0, file["added"] as? Int ?? 0, file["removed"] as? Int ?? 0) }
                }
                if var activity = status["lastActivity"] as? [String: Any] {
                    if activity["kind"] as? String == "running" { activity["kind"] = "tool" }
                    run.lastActivity = activity
                }
                run.questionOptions = status["questionOptions"] as? [String]
                run.questionText = status["questionText"] as? String
                run.questionShort = Self.shortReason(status["questionShort"])
                run.attempt = status["attempt"] as? String
                run.questionID = status["questionID"] as? String
                run.exitCode = (status["exitCode"] as? Int).map(Int32.init)
                if let available = status["tools"] as? [String] { run.tools = run.tools.filter(available.contains) }
                let state = status["state"] as? String ?? "stopped"
                let interrupted = !["complete", "failed", "stopped"].contains(state) && leaseOwner(run) != .live
                run.state = ["complete", "failed", "stopped"].contains(state) ? state : "stopped"
                run.startedAt = status["startedAt"] as? Double ?? run.startedAt
                run.endedAt = status["endedAt"] as? Double
                run.latestTool = status["latestTool"] as? String
                runs[id] = run
                order.append(id)
                if interrupted {
                    run.endedAt = run.endedAt ?? Self.now()
                    run.error = "Interrupted with previous parent; explicit resume required"
                    save(run)
                }
            }
            restoreNotices()
        }
        publish()
    }

    func noteDropped(_ id: String, sessionFile: String) {
        if dropped[id] == nil { droppedOrder.append(id) }
        dropped[id] = sessionFile
        while droppedOrder.count > 512 { dropped.removeValue(forKey: droppedOrder.removeFirst()) }
    }

    // MARK: - Writer lease

    private enum LeaseOwner { case live, gone, unknown }

    private static func bootedAt() -> Date? {
        var name = [CTL_KERN, KERN_BOOTTIME], time = timeval(), size = MemoryLayout<timeval>.stride
        guard sysctl(&name, 2, &time, &size, nil, 0) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(time.tv_sec))
    }

    /// Whether the process a lease names still writes. One written before this boot names a pid that may be another
    /// process by now; a folder with no owner file is a launch cut off before it wrote one, once it is not brand new.
    private func leaseOwner(_ run: Run) -> LeaseOwner {
        let folder = run.dir.appendingPathComponent("writer"), file = folder.appendingPathComponent("owner.json")
        func modified(_ url: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        guard FileManager.default.fileExists(atPath: file.path) else {
            return modified(folder).map { Date().timeIntervalSince($0) > 10 } == true ? .gone : .unknown
        }
        guard let data = FileManager.default.contents(atPath: file.path),
              let lease = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let pid = lease["pid"] as? Int else { return .unknown }
        if let written = modified(file), let booted = Self.bootedAt(), written < booted { return .gone }
        return kill(pid_t(pid), 0) == 0 || errno != ESRCH ? .live : .gone
    }

    func takeWriter(_ run: Run) throws {
        let lease = run.dir.appendingPathComponent("writer", isDirectory: true)
        if mkdir(lease.path, 0o700) != 0 {
            guard errno == EEXIST else { throw Failure(String(cString: strerror(errno))) }
            let owner = leaseOwner(run)
            if owner == .live { throw Failure("Child session already has a live writer") }
            // A crash or power loss left it: take it over.
            if owner == .gone { unlink(lease.appendingPathComponent("owner.json").path) }
            guard owner == .gone, rmdir(lease.path) == 0, mkdir(lease.path, 0o700) == 0 else {
                throw Failure("Child has an interrupted writer lease at \(lease.path). Verify the old process has exited before removing that lease directory.")
            }
        }
        run.token = UUID().uuidString.lowercased()
        do { try writeLease(run, pid: getpid()) }
        catch {
            run.token = nil
            rmdir(lease.path)
            throw error
        }
    }

    func writeLease(_ run: Run, pid: Int32) throws {
        guard let token = run.token else { throw Failure("No writer lease") }
        let data = try JSONSerialization.data(withJSONObject: ["pid": Int(pid), "token": token])
        try PiHome.write(data, to: run.dir.appendingPathComponent("writer/owner.json"), mode: 0o600)
    }

    func releaseWriter(_ run: Run) {
        let lease = run.dir.appendingPathComponent("writer/owner.json")
        guard let token = run.token else { return }
        run.token = nil
        guard let data = FileManager.default.contents(atPath: lease.path),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object["token"] as? String == token, unlink(lease.path) == 0 else { return }
        rmdir(run.dir.appendingPathComponent("writer").path)
    }

    // MARK: - Talking to a helper

    /// One command to the helper, answered by its `response`; throws its error, or a timeout.
    @discardableResult
    func command(_ run: Run, _ type: String, _ fields: [String: Any] = [:], timeout: TimeInterval = 10, expected: ChildGate? = nil,
                 resuming question: String? = nil) throws -> [String: Any]? {
        let id = UUID().uuidString.lowercased()
        let gate = ChildGate()
        let waiter = CommandWaiter(gate)
        let isLaunchPrompt = type == "prompt" && fields["streamingBehavior"] == nil && question == nil
        let isSteerPrompt = type == "prompt" && fields["streamingBehavior"] != nil && question == nil
        let process: ChildProcess = try lock.withLock {
            guard expected == nil || run.closed === expected, let process = run.process, !run.exited,
                  !run.cancelled || type == "clear_queue" || type == "abort" else { throw Failure("Child is not running") }
            guard run.waiting.count < 20 else { throw Failure("Child command queue is full") }
            if let question {
                try checkQuestion(run, question)
                run.resumePrompt = (id, question)
                run.resumeRejection = nil
            }
            if isLaunchPrompt { run.launchPromptID = id }
            run.waiting[id] = waiter
            if isSteerPrompt, let launchID = run.launchPromptID, run.waiting[launchID]?.result == nil {
                run.launchSteerOutcomes[id] = .pending
            }
            return process
        }
        defer {
            lock.withLock {
                if run.launchPromptID == id {
                    run.launchPromptID = nil
                    run.launchSteerOutcomes.removeAll()
                    run.launchUntaggedEvidenceCandidates.removeAll()
                }
            }
        }
        var frame = fields
        frame["id"] = id
        frame["type"] = type
        let deadline = DispatchTime.now() + timeout
        guard process.send(frame, timeout: min(timeout, 2)) else {
            lock.withLock {
                run.waiting[id] = nil
                if run.launchPromptID == id {
                    run.launchPromptID = nil
                    run.launchSteerOutcomes.removeAll()
                    run.launchUntaggedEvidenceCandidates.removeAll()
                }
                if run.resumePrompt?.command == id { run.resumePrompt = nil }
                if run.resumeRejection?.command == id { run.resumeRejection = nil }
                if run.launchSteerOutcomes[id] != nil {
                    run.launchSteerOutcomes[id] = .rejected
                    settleAttributedLaunchEvidence(run)
                }
            }
            throw Failure("Child is not running")
        }
        let remaining = Double(deadline.uptimeNanoseconds) - Double(DispatchTime.now().uptimeNanoseconds)
        _ = gate.wait(timeout: max(0, remaining / 1e9))
        let (result, held, uncertainty): (Result<[String: Any]?, Failure>?, Failure?, String?) = lock.withLock {
            let result = waiter.result
            guard result == nil, run.waiting[id] === waiter else {
                if run.waiting[id] === waiter { run.waiting[id] = nil }
                return (result, nil, nil)
            }
            // A launch rejection held for turn evidence is delivered only here, at the wait's end: the waiter
            // never wakes for it early, so a failure can never mask a turn that proves the task was taken.
            if isLaunchPrompt, !run.cancelled, let held = run.launchRejection {
                run.error = held.description
                run.stalled = true
                run.launchRejection = nil
                run.waiting[id] = nil
                return (nil, held, nil)
            }
            if !isLaunchPrompt, !run.cancelled, let rejected = run.resumeRejection, rejected.command == id {
                run.resumeRejection = nil
                run.resumePrompt = nil
                run.waiting[id] = nil
                return (nil, rejected.failure, nil)
            }
            // Commit timeout diagnosis and waiter removal together. Otherwise finish() could publish a generic
            // exit between those operations while this caller later reports uncertainty.
            var uncertainty: String?
            if current(run) {
                if isLaunchPrompt, !run.cancelled {
                    let message = Self.promptTimeoutMessage(harness: Self.harnessName(run.engine), sessionFile: run.sessionFile)
                    run.error = message; run.uncertainty = .launch; run.stalled = true
                    uncertainty = message
                } else if run.resumePrompt?.command == id, run.resumeRejection?.command != id {
                    let message = Self.interruptedAnswerMessage(harness: Self.harnessName(run.engine), sessionFile: run.sessionFile)
                    run.error = message; run.uncertainty = .resumeAnswer
                    if !run.cancelled { run.stalled = true }
                    run.needsReply = false; run.questionID = nil; run.questionText = nil
                    run.questionShort = nil; run.questionOptions = nil; run.questionNotified = false
                    dropNotice(run.id)
                    save(run)
                    uncertainty = message
                }
            }
            run.waiting[id] = nil
            return (nil, nil, uncertainty)
        }
        if let held { throw held }
        if let uncertainty { throw Failure(uncertainty, code: Self.unanswered) }
        guard let result else {
            throw Failure("Child \(type) acknowledgement timed out", code: Self.unanswered)
        }
        switch result {
        case .success(let data): return data
        case .failure(let failure): throw failure
        }
    }

    func cancel(_ run: Run, reason: String = "Cancelled") { stop(run, reason: reason, sweep: true) }

    /// Stops the helper's process (asking first, then signals) and waits for it to close.
    func stop(_ run: Run, reason: String = "Cancelled", sweep: Bool = false, expected: ChildGate? = nil) {
        let gate: ChildGate? = lock.withLock {
            let closed = run.closed
            guard expected == nil || expected === closed else { return nil }
            if let stopping = run.stopping { return stopping }
            if run.preparing {
                run.cancelled = true; run.error = reason
                return closed
            }
            guard let process = run.process else { return nil }
            run.cancelled = true; run.paused = false; run.error = reason; run.state = "running"
            let gate = ChildGate()
            run.stopping = gate
            let attempt = run.attempt
            Thread.detachNewThread { [weak self] in
                guard let self else { return }
                _ = try? self.command(run, "clear_queue", timeout: 0.5, expected: closed)
                _ = try? self.command(run, "abort", timeout: 1, expected: closed)
                if process.isRunning {
                    for target in ChildProcess.descendants(of: process.pid) { kill(target, SIGKILL) }
                    process.signal(SIGTERM)
                    if !closed.wait(timeout: 0.5), process.isRunning {
                        for target in ChildProcess.descendants(of: process.pid) { kill(target, SIGKILL) }
                        process.signal(SIGKILL)
                    }
                }
                closed.wait()
                if sweep, let attempt { self.host.sweep(attempt) }
                gate.open()
            }
            return gate
        }
        gate?.wait()
    }

    /// A stopped helper that finished its turn to ask has no process: Stop closes its question instead.
    func dismissQuestion(_ run: Run, sweep: Bool = true) {
        lock.withLock {
            guard run.process == nil, run.needsReply else { return }
            if sweep, !run.cancelled, let attempt = run.attempt { host.sweep(attempt) }
            run.needsReply = false; run.questionID = nil; run.questionText = nil; run.questionShort = nil; run.questionOptions = nil
            run.pendingAnswer = nil; run.questionNotified = false
            run.state = "stopped"; run.error = "Cancelled"; run.endedAt = run.endedAt ?? Self.now()
            dropNotice(run.id)
            save(run)
        }
    }

    /// A stopped or failed helper's last answer goes with its error; one that failed before any work says it was its model.
    func noticeBody(_ run: Run) -> String {
        if run.uncertainty != nil, let error = run.error { return error }
        let body: String
        if let error = run.error, !error.isEmpty, !run.output.isEmpty, run.output != error {
            body = "\(error)\nIts last message before that:\n\(run.output)"
        } else {
            body = run.error.flatMap { $0.isEmpty ? nil : $0 } ?? (run.output.isEmpty ? "No text result" : run.output)
        }
        let idle = run.uncertainty == nil && !run.promptMayHaveBeenConsumed && run.state == "failed" && run.lastStop == "error"
            && run.toolCalls == run.launchCounts.toolCalls && run.turns == run.launchCounts.turns
        return idle ? "\(body)\nIt failed before doing any work, so the cause is its model or provider (sign-in, version, model id), not the task. Starting it again with the same model fails the same way: tell the user, or use another model they named." : body
    }

    /// A launch prompt the helper died before answering: it may have read the task first. Composed once, at
    /// the exit, so the notice, the record and the caller agree on possible execution and where to inspect.
    static func promptTimeoutMessage(harness: String, sessionFile: String) -> String {
        clip("The helper's start is uncertain: whether it began the task is unknown. \(harness) did not acknowledge before Shepherd stopped it. It may have read or changed files. Inspect \(sessionFile) and the working folder before deciding what to do next.", 2_048)
    }

    static func exitBeforeAckMessage(harness: String, sessionFile: String) -> String {
        clip("The helper's start is uncertain: whether it began the task is unknown. \(harness) exited before acknowledging and may have read or changed files. Inspect \(sessionFile) and the working folder before deciding what to do next.", 2_048)
    }

    static func interruptedAnswerMessage(harness: String, sessionFile: String) -> String {
        clip("The answer may have been consumed: \(harness) exited before acknowledging the answer to its pending question. Inspect \(sessionFile) before sending it again.", 2_048)
    }

    func finish(_ run: Run, code: Int32?, signal: Int32?, expected: ChildGate? = nil) {
        lock.withLock {
            guard !run.exited, expected == nil || run.closed === expected else { return }
            run.exited = true
            run.drainTimer?.cancel()
            run.exitCode = code
            let launchWaiter = run.launchPromptID.flatMap { run.waiting[$0] }
            let interruptedResume = run.resumePrompt
            let resumeWaiter = interruptedResume.flatMap { run.waiting[$0.command] }
            let launchUnanswered = launchWaiter.map { $0.result == nil } ?? false
            let resumeRejected = interruptedResume != nil && run.resumeRejection?.command == interruptedResume?.command
            let resumeUnanswered = interruptedResume != nil && (resumeWaiter?.result == nil) && !resumeRejected
            if launchUnanswered && !run.cancelled && run.launchRejection == nil {
                run.uncertainty = .launch
                run.error = Self.exitBeforeAckMessage(harness: Self.harnessName(run.engine), sessionFile: run.sessionFile)
            }
            if resumeUnanswered {
                run.uncertainty = .resumeAnswer
                run.error = Self.interruptedAnswerMessage(harness: Self.harnessName(run.engine), sessionFile: run.sessionFile)
            }
            if run.cancelled && !run.stalled { run.state = "stopped" }
            else if run.stalled || !run.settled || run.error != nil || (code != nil && code != 0) || signal != nil
                || launchUnanswered || resumeUnanswered || run.launchRejection != nil {
                run.state = "failed"
                if run.error?.isEmpty ?? true {
                    // A held launch rejection is the start's outcome; the exit is incidental.
                    if let rejection = run.launchRejection { run.error = rejection.description }
                    else if launchUnanswered {
                        run.error = Self.exitBeforeAckMessage(harness: Self.harnessName(run.engine), sessionFile: run.sessionFile)
                    } else if resumeUnanswered {
                        run.error = Self.interruptedAnswerMessage(harness: Self.harnessName(run.engine), sessionFile: run.sessionFile)
                    } else {
                        let how = signal.map { "SIG\(String(cString: strsignal($0)).uppercased())" } ?? code.map(String.init) ?? "null"
                        run.error = "Child exited before clean settlement (\(how))"
                    }
                }
            } else { run.state = "complete" }
            let waiting = Array(run.waiting)
            for (id, waiter) in waiting where waiter.result == nil {
                // A launch rejection held for turn evidence stands: the helper answered, then died. Its waiter is
                // woken below to deliver it, rather than an exit failure.
                if !run.cancelled, id == run.launchPromptID, let rejection = run.launchRejection {
                    waiter.result = .failure(rejection)
                } else if !run.cancelled, run.resumeRejection?.command == id, let rejection = run.resumeRejection?.failure {
                    waiter.result = .failure(rejection)
                } else {
                    waiter.result = .failure(Failure(run.error ?? "Child exited", code: Self.exitedUnanswered))
                }
                run.waiting[id] = nil
            }
            run.waiting.removeAll(keepingCapacity: true)
            run.endedAt = Self.now(); run.currentTool = nil; run.runningTools = []; run.paused = false
            let interruptedAnswer = resumeUnanswered
            let unconsumed = run.pendingAnswer != nil || interruptedAnswer
            run.pendingAnswer = nil; run.resumePrompt = nil; run.resumeRejection = nil
            run.launchPromptID = nil; run.launchRejection = nil
            run.launchSteerOutcomes.removeAll(); run.launchUntaggedEvidenceCandidates.removeAll()
            if interruptedAnswer {
                run.needsReply = false; run.questionID = nil; run.questionText = nil
                run.questionShort = nil; run.questionOptions = nil; run.questionNotified = false
                dropNotice(run.id)
            }
            if run.lastActivity?["kind"] as? String == "running" { run.lastActivity?["kind"] = "tool" }
            run.process = nil
            for call in run.relays.values { call.cancel() }
            run.relays = [:]
            save(run)
            releaseWriter(run)
            run.closed.open()
            for (_, waiter) in waiting where waiter.result != nil { waiter.gate.open() }
            if run.needsReply {
                // A failure must not replace the question with a result. A steer the harness never
                // consumed needs another invitation to answer, even if the parent saw the first one.
                if unconsumed || !run.questionNotified { notifyQuestion(run) }
                return
            }
            notify(run, "\(run.state)\n\(Self.clipAnswer(noticeBody(run), run))\nSession: \(run.sessionFile)")
        }
    }

    /// One frame from a helper (the pi runtime's `receive`).
    private func settleLaunchEvidence(_ run: Run, id: String, waiter: CommandWaiter) {
        if let prompt = run.resumePrompt, prompt.command == id {
            run.resumePrompt = nil
            run.resumeRejection = nil
            clearQuestion(run, matching: prompt.question)
        }
        run.promptMayHaveBeenConsumed = true
        run.launchRejection = nil
        run.launchUntaggedEvidenceCandidates.removeAll()
        waiter.result = .success(nil)
        waiter.gate.open()
    }

    /// Resolve only evidence whose exact competing steers have all been rejected. An accepted steer makes its
    /// untagged turn ineligible to prove that the opening prompt was accepted.
    private func settleAttributedLaunchEvidence(_ run: Run) {
        guard let launchID = run.launchPromptID, let waiter = run.waiting[launchID], waiter.result == nil else { return }
        var remaining: [Set<String>] = []
        var launchWasStarted = false
        for candidates in run.launchUntaggedEvidenceCandidates {
            let outcomes = candidates.compactMap { run.launchSteerOutcomes[$0] }
            if outcomes.contains(.accepted) { continue }
            if outcomes.count == candidates.count && outcomes.allSatisfy({ $0 == .rejected }) {
                launchWasStarted = true
                break
            }
            remaining.append(candidates)
        }
        run.launchUntaggedEvidenceCandidates = remaining
        if launchWasStarted { settleLaunchEvidence(run, id: launchID, waiter: waiter) }
    }

    func receive(_ run: Run, _ event: [String: Any], expected: ChildGate? = nil) {
        lock.withLock {
            let closed = run.closed
            guard !run.exited, expected == nil || expected === closed else { return }
            run.lastOutputAt = configuration.awakeClock()
            // The first turn on this process proves it consumed the launch prompt. Settle the
            // waiter and its answer together, before finish() can publish the previous question.
            let turnEvidence = ["agent_start", "turn_start", "tool_execution_start", "tool_execution_end", "message_start", "message_end", "agent_settled"]
                .contains(event["type"] as? String ?? "")
            if !run.cancelled, turnEvidence, let id = run.launchPromptID, let waiter = run.waiting[id], waiter.result == nil {
                if event["operationID"] as? String == id {
                    settleLaunchEvidence(run, id: id, waiter: waiter)
                } else if event["operationID"] == nil {
                    let acceptedSteer = run.launchSteerOutcomes.values.contains(.accepted)
                    let pendingSteers = Set(run.launchSteerOutcomes.compactMap { $0.value == .pending ? $0.key : nil })
                    if !acceptedSteer {
                        if pendingSteers.isEmpty { settleLaunchEvidence(run, id: id, waiter: waiter) }
                        else { run.launchUntaggedEvidenceCandidates.append(pendingSteers) }
                    }
                }
            }
            if !run.cancelled, let prompt = run.resumePrompt, let waiter = run.waiting[prompt.command], waiter.result == nil,
               ["agent_start", "turn_start", "tool_execution_start", "tool_execution_end", "message_start", "message_end", "agent_settled"].contains(event["type"] as? String ?? ""),
               event["operationID"] == nil || event["operationID"] as? String == prompt.command {
                run.resumePrompt = nil
                run.resumeRejection = nil
                clearQuestion(run, matching: prompt.question)
                waiter.result = .success(nil)
                run.promptMayHaveBeenConsumed = true
                waiter.gate.open()
            }
            switch event["type"] as? String {
            case "response":
                guard let id = event["id"] as? String, let waiter = run.waiting[id], waiter.result == nil else { return }
                if id == run.launchPromptID, event["success"] as? Bool != true {
                    // A negative acknowledgement is not proof the task wasn't taken: the helper may still send
                    // turn evidence. Hold it without waking the waiter, which keeps sleeping within its bound; a
                    // later acceptance or turn settles instead, and the bound delivers this rejection.
                    run.launchRejection = Failure(Self.clip(event["error"] as? String ?? "failed"))
                    return
                }
                if id == run.launchPromptID {
                    run.launchRejection = nil
                    run.promptMayHaveBeenConsumed = true
                }
                if run.launchSteerOutcomes[id] == .pending {
                    run.launchSteerOutcomes[id] = event["success"] as? Bool == true ? .accepted : .rejected
                    if event["success"] as? Bool == true {
                        run.launchUntaggedEvidenceCandidates.removeAll { $0.contains(id) }
                    } else {
                        settleAttributedLaunchEvidence(run)
                    }
                }
                let result: Result<[String: Any]?, Failure> = event["success"] as? Bool == true
                    ? .success(event["data"] as? [String: Any]) : .failure(Failure(Self.clip(event["error"] as? String ?? "failed")))
                if let prompt = run.resumePrompt, prompt.command == id {
                    if case .success = result {
                        run.resumePrompt = nil
                        run.resumeRejection = nil
                        run.promptMayHaveBeenConsumed = true
                        clearQuestion(run, matching: prompt.question)
                    } else {
                        run.resumeRejection = (id, prompt.question, Failure(Self.clip(event["error"] as? String ?? "failed")))
                        return
                    }
                }
                waiter.result = result
                waiter.gate.open()
            case "tool_execution_start":
                let name = Self.clip(event["toolName"] as? String, 160)
                run.currentTool = name; run.latestTool = name
                let args = event["args"] as? [String: Any]
                let id = event["toolCallId"] as? String ?? ""
                var activity: [String: Any] = ["kind": "running", "tool": Self.clip(event["toolName"] as? String, 80), "at": Self.now()]
                activity["preview"] = Self.toolPreview(args)
                if !id.isEmpty { run.runningTools.removeAll { $0.id == id } }
                run.runningTools.append((id, name, args ?? [:], activity))
                run.lastActivity = activity
                saveSoon(run)
            case "tool_execution_end":
                run.toolCalls += 1
                let id = event["toolCallId"] as? String ?? ""
                let name = event["toolName"] as? String ?? ""
                let index = run.runningTools.firstIndex { $0.id == id && (!id.isEmpty || $0.name == name) }
                let args = index.map { run.runningTools.remove(at: $0).args }
                run.currentTool = run.runningTools.last?.name
                let result = event["result"] as? [String: Any]
                let text = (result?["content"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
                let isError = event["isError"] as? Bool == true
                let diff = name == "edit" && !isError ? Self.editDiff(args) : nil
                if let diff { run.added += diff.added; run.removed += diff.removed }
                if ["edit", "write"].contains(name), !isError, let path = args?["path"] as? String {
                    if let index = run.files.firstIndex(where: { $0.path == path }) {
                        run.files[index].added += diff?.added ?? 0; run.files[index].removed += diff?.removed ?? 0
                    } else if run.files.count < 32 {
                        run.files.append((path, diff?.added ?? 0, diff?.removed ?? 0))
                    }
                }
                var activity: [String: Any] = ["kind": "tool", "tool": Self.clip(name, 80), "at": Self.now()]
                activity["preview"] = Self.toolPreview(args, text)
                if let diff { activity["diff"] = ["added": diff.added, "removed": diff.removed] }
                run.lastActivity = run.runningTools.last?.activity ?? activity
                if name == "shepherd_parent_message", !isError, !run.cancelled {
                    // pi carries the record as the result's details; a harness that has none, as its text.
                    let details = (result?["details"] as? [String: Any])
                        ?? (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
                    if let message = details?["shepherdParentMessage"] as? String {
                        run.output = Self.clipAnswer(message, run)
                        if details?["needsReply"] as? Bool == true {
                            run.needsReply = true
                            run.pendingAnswer = nil
                            run.questionID = "\(run.attempt ?? "")/\(id.isEmpty ? UUID().uuidString : id)"
                            run.questionOptions = (details?["options"] as? [Any])?.compactMap { $0 as? String }.prefix(6).map { $0 }
                            run.questionText = Self.clip(run.output, 600)
                            run.questionShort = Self.shortReason(details?["short"])
                            run.questionNotified = true
                            notifyQuestion(run)
                        }
                    }
                    save(run)
                } else { saveSoon(run) }
            case "message_start", "message_end":
                guard let message = event["message"] as? [String: Any] else { return }
                let text = message["content"] as? String ?? (message["content"] as? [[String: Any]] ?? []).compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
                if message["role"] as? String == "user", let answer = run.pendingAnswer, answer.message == text {
                    clearQuestion(run, matching: answer.question)
                    return
                }
                guard event["type"] as? String == "message_end", message["role"] as? String == "assistant" else { return }
                let stop = message["stopReason"] as? String
                if !text.isEmpty || !["error", "aborted"].contains(stop ?? "") { run.output = Self.clipAnswer(text, run) }
                if !run.cancelled {
                    run.error = ["error", "aborted"].contains(stop ?? "") ? Self.clip((message["errorMessage"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? stop) : nil
                }
                run.lastStop = stop
                run.turns += 1
                let usage = message["usage"] as? [String: Any]
                func count(_ key: String) -> Int? { (usage?[key] as? Double).map { Int($0) } ?? usage?[key] as? Int }
                if let total = count("totalTokens") {
                    run.tokens += total
                    run.launchTokens += max(0, total - (count("cacheRead") ?? 0))
                }
                Thread.detachNewThread { [weak self] in
                    guard let self, let stats = try? self.command(run, "get_session_stats", timeout: 2, expected: closed),
                          let percent = (stats["contextUsage"] as? [String: Any])?["percent"] as? Double, percent.isFinite else { return }
                    self.lock.withLock {
                        guard run.closed === closed, !run.exited else { return }
                        run.contextPercent = percent
                        self.saveSoon(run)
                    }
                }
                save(run)
            case "extension_ui_request":
                let method = event["method"] as? String
                if method == "notify" {
                    if let message = event["message"] as? String {
                        if relayCancel(run, message) { return }
                        if let data = (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any],
                           let tools = data["shepherdChildTools"] as? [String] { run.availableTools = tools }
                    }
                } else if method == "input", (event["title"] as? String)?.hasPrefix(Self.relayTitle) == true {
                    // A design tool its profile listed, relayed through this parent (`HostChildren+DesignRelay`).
                    serveRelay(run, event)
                } else if ["select", "confirm", "input", "editor"].contains(method ?? "") {
                    let title = Self.clip(event["title"] as? String, 200)
                    let id = event["id"] as? String ?? ""
                    Thread.detachNewThread { [weak self, weak process = run.process] in
                        process?.send(["type": "extension_ui_response", "id": id, "cancelled": true], timeout: 0.25)
                        self?.stop(run, reason: "Child requested unsupported human interaction (\(method!)): \(title). \(Self.uiRefusal)", expected: closed)
                    }
                }
            case "tool_request":
                // A Kestrel helper's relayed design tool (`HostChildren+DesignRelay`).
                serveRelayedTool(run, event)
            case "tool_cancel":
                cancelRelayedTool(run, event)
            case "agent_settled":
                guard !run.cancelled, !run.settled else { return }
                run.settled = true
                if run.lastStop == "length" { run.error = run.error ?? "Incomplete answer: child reached its output token limit; resume to continue" }
                else if run.lastStop != "stop" { run.error = run.error ?? "Child settled without a final assistant response" }
                // EOF shuts RPC down and flushes its session. Resume only after it exits.
                run.process?.closeInput()
                let drain = DispatchWorkItem { [weak self] in
                    Thread.detachNewThread { self?.stop(run, reason: "Child did not exit after settlement", expected: closed) }
                }
                run.drainTimer = drain
                DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: drain)
            default:
                break
            }
        }
    }

    /// A busy helper's tool starts and ends save at most every 250 ms; transitions and questions save at once.
    func saveSoon(_ run: Run) {
        let closed = run.closed
        ticks.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.lock.withLock {
                guard run.closed === closed, !run.exited else { return }
                self?.save(run)
            }
        }
    }

    // MARK: - Notices to the parent

    func current(_ run: Run) -> Bool { active && run.owner == configuration.owner }

    func notify(_ run: Run, _ message: String) {
        guard current(run), run.workflowID == nil, !scopeClosed(run.projectScope) else { return }
        let content = "Child \(run.id) (\(Self.title(run))): \(message)\nAttempt: \(run.attempt ?? "unknown")\nUse this result to continue the task. Do not acknowledge receipt or repeat it unless it changes the user's outcome."
        enqueueNotice(run.id, content, wake: run.delivery != "report")
    }

    /// A question goes to the parent in either delivery and wakes an idle one; it notifies once.
    func notifyQuestion(_ run: Run) {
        guard current(run), run.workflowID == nil, !scopeClosed(run.projectScope) else { return }
        enqueueNotice(run.id, "\(Self.askLine(run))\nDo not acknowledge receipt: act on it.", wake: true, question: true)
    }

    func enqueueNotice(_ id: String, _ content: String, wake: Bool = true, question: Bool = false) {
        lock.withLock {
            guard active else { return }
            if pending[id] == nil { pendingOrder.append(id) }
            pending[id] = Notice(id: id, token: UUID(), attempt: runs[id]?.attempt, queuedAt: Self.now(),
                                 content: content, wake: wake, question: question)
            checkpointNotices()
        }
        ticks.async { [weak self] in self?.flushNotices() }
    }

    func dropNotice(_ id: String) {
        lock.withLock {
            guard pending.removeValue(forKey: id) != nil else { return }
            pendingOrder.removeAll { $0 == id }
            checkpointNotices()
        }
    }

    static func compose(_ notices: [Notice]) -> String {
        notices.map(\.content).joined(separator: "\n\n") + (notices.contains { $0.question } ? "\n\n\(parentQuestionGuide)" : "")
    }

    func continuationNotices(forNewInput: Bool = false) -> [Notice] {
        lock.withLock {
            guard active, !sending, forNewInput || (parentWorking && !parentInterrupted && !userInputWaiting) else { return [] }
            return pendingOrder.compactMap { pending[$0] }.filter { !$0.uncertain }
        }
    }

    private func acceptedAtBoundary(_ message: RPCMessage) {
        guard case .array(let receipts) = message.details?["childReceipts"] else { return }
        let tokens = Set(receipts.compactMap(\.stringValue))
        lock.withLock {
            let accepted = pendingOrder.filter { id in
                guard let notice = pending[id] else { return false }
                return tokens.contains(notice.token.uuidString)
            }
            guard !accepted.isEmpty else { return }
            noteContinuation(accepted)
            for id in accepted { pending[id] = nil }
            pendingOrder.removeAll { pending[$0] == nil }
            checkpointNotices()
        }
    }

    /// A session-local outbox. Serialize replacements off the server queue; never revive a Project activation.
    private var noticesFile: URL { configuration.root.appendingPathComponent("host-\(configuration.owner).notices.json") }

    private func checkpointNotices() {
        guard active, !configuration.projectWorker else { return }
        let notices = pendingOrder.compactMap { pending[$0] }
        if let replacement = Self.runtime(for: configuration.agentID.rawValue), replacement !== self { return }
        Self.noticeIO.async { [self] in
            do {
                // An empty workflow can post before the first helper creates its directory.
                try FileManager.default.createDirectory(at: configuration.root, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try PiHome.write(JSONEncoder().encode(notices), to: noticesFile, mode: 0o600)
            } catch {
                ShepherdLog.warning("Cannot persist \(notices.count) pending child notices")
            }
        }
    }

    private func restoreNotices() {
        guard active, !configuration.projectWorker, let data = try? Data(contentsOf: noticesFile),
              let notices = try? JSONDecoder().decode([Notice].self, from: data) else { return }
        for var notice in notices where pending[notice.id] == nil {
            if let attempt = notice.attempt {
                guard let run = runs[notice.id], run.attempt == attempt, !notice.question || run.needsReply else { continue }
            }
            // Recovery supplies context only. Never restart a turn or repeat side effects on launch.
            notice.wake = false
            notice.uncertain = false
            pendingOrder.append(notice.id)
            pending[notice.id] = notice
        }
        if !pending.isEmpty { ticks.async { [weak self] in self?.flushNotices() } }
    }

    /// One batch in flight. A new attempt or a question can replace an entry before its acknowledgement arrives.
    /// `moving`: what a Stop or a waiting message holds goes in too, as context that starts no turn.
    func flushNotices(moving: Bool = false) {
        let batch: ([Notice], Int, Bool)? = lock.withLock {
            let held = parentInterrupted || userInputWaiting
            guard active, !sending, !parentWorking, !parentCompacting, moving || !held else { return nil }
            let notices = pendingOrder.compactMap { pending[$0] }.filter { !$0.uncertain }
            guard !notices.isEmpty else { return nil }
            sending = true
            return (notices, parentGeneration, !held && notices.contains { $0.wake })
        }
        guard let (notices, generation, trigger) = batch else { return }
        let content = Self.compose(notices)
        host.deliver(content, trigger) { [weak self] result in
            guard let self else { return }
            self.lock.withLock {
                self.sending = false
                guard self.active else { return }
                if case .rejected = result {
                    let delay = self.retryDelay
                    self.retryDelay = min(5, delay * 2)
                    self.ticks.asyncAfter(deadline: .now() + delay) { [weak self] in self?.flushNotices() }
                    return
                }
                self.retryDelay = 0.1
                if case .accepted = result, trigger, generation == self.parentGeneration {
                    self.noteContinuation(notices.filter(\.wake).map(\.id))
                    self.parentWorking = true
                }
                for notice in notices where self.pending[notice.id]?.token == notice.token {
                    if case .unknown = result {
                        // A missing acknowledgement is not proof of rejection. Keep for inspection, not automatic retry.
                        self.pending[notice.id]?.uncertain = true
                    } else {
                        self.pending[notice.id] = nil
                    }
                }
                self.pendingOrder.removeAll { self.pending[$0] == nil }
                self.checkpointNotices()
                self.ticks.async { [weak self] in self?.flushNotices() }
            }
        }
    }

    /// The idle parent is about to change harness, which ends this runtime: a result waiting for the parent's next turn
    /// would hold the move with no end, so it goes into the conversation first.
    func deliverForMove() {
        ticks.async { [weak self] in self?.flushNotices(moving: true) }
    }

    // MARK: - The parent's run

    /// What the parent's harness reports (`RPCEvent`), as the pi runtime's hooks see its own pi.
    func parentEvent(_ event: RPCEvent) {
        switch event {
        case .agentStart:
            lock.withLock {
                parentGeneration += 1
                parentWorking = true; parentInterrupted = false; userInputWaiting = false; lastParentStop = nil
            }
        case .compactionStart:
            lock.withLock { parentCompacting = true }
        case .compactionEnd:
            lock.withLock { parentCompacting = false }
            ticks.async { [weak self] in self?.flushNotices() }
        case .messageStart(let message) where message.role == "user":
            noteUserMessage(message.timestamp)
        case .messageEnd(let message) where message.customType == "shepherd-child":
            acceptedAtBoundary(message)
        case .messageEnd(let message) where message.role == "assistant":
            lock.withLock { lastParentStop = message.stopReason }
        case .agentSettled:
            lock.withLock {
                parentGeneration += 1
                parentWorking = false
                if lastParentStop == "aborted" { parentInterrupted = true }
            }
            parentSettledForProject()
            ticks.async { [weak self] in self?.flushNotices() }
        default:
            break
        }
    }

    /// The person wrote while the parent works: a waiting `workflow` yields to it.
    func parentInput(waiting: Bool = true) {
        lock.withLock {
            if waiting { parentInputVersion += 1 }
            userInputWaiting = waiting
        }
        if !waiting { ticks.async { [weak self] in self?.flushNotices() } }
    }

    /// Stop on the parent's thread stops the helpers its running tool calls started.
    func parentStopped(explicit: Bool) {
        guard explicit else { return }
        let (live, flows): ([(Run, ChildGate)], [Workflow]) = lock.withLock {
            parentInterrupted = true
            let starting = order.compactMap { runs[$0] }.filter { $0.toolCallID != nil && $0.workflowID == nil && $0.starting?.isOpen == false }
            return (starting.map { ($0, $0.closed) }, workflowOrder.compactMap { workflows[$0] }.filter { !$0.async })
        }
        for (run, closed) in live { Thread.detachNewThread { [weak self] in self?.stop(run, sweep: true, expected: closed) } }
        for workflow in flows { cancelWorkflow(workflow) }
    }

    // MARK: - The tick

    func syncTick() {
        lock.withLock {
            let live = active && runs.values.contains { $0.live }
            if live, timer == nil {
                let source = DispatchSource.makeTimerSource(queue: ticks)
                source.schedule(deadline: .now() + 1, repeating: 1)
                source.setEventHandler { [weak self] in self?.tick() }
                source.resume()
                timer = source
            } else if !live, let source = timer {
                source.cancel()
                timer = nil
            }
            if active {
                for run in runs.values where watchers[run.id] == nil { watchControls(run) }
            }
        }
    }

    func tick() {
        let snapshot: [Run] = lock.withLock { order.compactMap { runs[$0] } }
        let now = Self.now()
        for run in snapshot {
            let (closed, reason) = lock.withLock {
                let limit = queuedLimit(run, now: now)
                let stalled = limit == nil ? stalledReason(run) : nil
                // Either way the host stopped it, so it failed and its row says why.
                if limit != nil || stalled != nil { run.stalled = true }
                return (run.closed, limit ?? stalled)
            }
            if let reason {
                Thread.detachNewThread { [weak self] in self?.stop(run, reason: reason, expected: closed) }
            } else { controls(run) }
        }
        publish()
    }

    /// A user-started queued helper's bounds.
    func queuedLimit(_ run: Run, now: Double) -> String? {
        guard run.queueRequestID != nil, run.live else { return nil }
        if now - run.startedAt >= 30 * 60 * 1000 { return "Queued subagent reached its 30-minute limit" }
        if run.turns - run.launchCounts.turns >= 256 { return "Queued subagent reached its 256-turn limit" }
        if run.launchTokens >= 1_000_000 { return "Queued subagent reached its 1,000,000-token limit" }
        return nil
    }

    /// A running helper that has written nothing for the bound, with no tool running, not paused and not asking, is stuck.
    func stalledReason(_ run: Run) -> String? {
        guard run.state == "running", run.process != nil, !run.exited, run.stopping == nil, !run.paused, run.currentTool == nil, !run.needsReply else { return nil }
        let bound = configuration.stallBound
        guard configuration.awakeClock() - run.lastOutputAt >= bound * 1000 else { return nil }
        let span = bound >= 60 ? "\(Int((bound / 60).rounded())) minutes" : "\(Int(bound.rounded())) seconds"
        return "No response from the model in \(span), so Shepherd stopped waiting. Start it again to retry."
    }

    // MARK: - Shutting down

    /// The parent's thread ended: every helper and workflow stops, as when pi's session shuts down.
    func shutdown() {
        let (all, flows, lookups): ([Run], [Workflow], [LaunchAnswer]) = lock.withLock {
            active = false
            pending.removeAll(); pendingOrder.removeAll()
            timer?.cancel(); timer = nil
            refresh?.cancel(); refresh = nil
            for watcher in watchers.values { watcher.cancel() }
            watchers.removeAll()
            let lookups = Array(resolving.values)
            resolving.removeAll()
            return (order.compactMap { runs[$0] }, Array(workflows.values), lookups)
        }
        for lookup in lookups {
            lookup.task?.cancel()
            lookup.gate.open()
        }
        for workflow in flows { workflow.cancellation.cancel() }
        for workflow in flows { workflow.done.wait(timeout: 10) }
        let group = DispatchGroup()
        for run in all {
            group.enter()
            Thread.detachNewThread { [weak self] in self?.stop(run, reason: "Parent session ended"); group.leave() }
        }
        _ = group.wait(timeout: .now() + 10)
    }
}
