import Darwin
import Foundation
import ShepherdProtocol

/// `shepherd_workflow`: a script of helpers, run in a disposable worker (`WorkflowWorker`) whose calls the runtime serves.
extension HostChildren {
    static let workflowKey = #/[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}/#

    func workflowAsks(_ workflow: Workflow) -> [Run] {
        workflow.keys.map(\.run).filter { $0.workflowID == workflow.id && $0.needsReply && $0.questionID != nil }
    }

    func workflowSummary(_ workflow: Workflow) -> [String: Any] {
        lock.withLock {
            let asking = workflowAsks(workflow)
            var value: [String: Any] = ["id": workflow.id, "state": workflow.state,
                                        "children": workflow.keys.map { key, run -> [String: Any] in
                                            var row: [String: Any] = ["key": key, "id": run.id, "state": run.state]
                                            if asking.contains(where: { $0 === run }) {
                                                row["needsReply"] = true; row["questionID"] = run.questionID; row["question"] = run.questionText
                                            }
                                            return row
                                        }]
            if let output = workflow.output { value["output"] = output }
            if let error = workflow.error { value["error"] = error }
            if !asking.isEmpty {
                value["parentAction"] = "\(asking.count == 1 ? "A child" : "\(asking.count) children") of this workflow asked you a question and wait on you, never on the user. Answer each yourself if you can with shepherd_child_resume {id, message, questionID}; ask the USER yourself, in one message, only what you cannot answer, and pass their answer down the same way."
            }
            return value
        }
    }

    func cancelWorkflow(_ workflow: Workflow) {
        lock.withLock {
            guard workflow.state == "running", !workflow.cancellation.isCancelled else { return }
            workflow.explicitCancel = true
        }
        workflow.cancellation.cancel()
    }

    func runWorkflow(_ params: [String: Any], cancellation: ToolCallCancellation?, toolCallID: String?) throws -> [String: Any] {
        let allowed: Set<String> = ["delivery", "action", "id", "workflowScript", "task", "async", "timeoutSeconds"]
        if let stray = params.keys.first(where: { !allowed.contains($0) }) {
            throw Failure("Validation failed for tool \"shepherd_workflow\":\n  - \(stray): must NOT have additional properties")
        }
        let action = params["action"] as? String ?? "start"
        guard ["start", "status", "cancel", "wait"].contains(action) else { throw Failure("Validation failed: action must be one of start, status, cancel, wait") }
        guard lock.withLock({ active }) else { throw Failure("No active parent session") }
        try cancellation?.check()
        if action != "start" {
            guard let workflow = lock.withLock({ workflows[params["id"] as? String ?? ""] }) else { throw Failure("Unknown workflow in this parent session") }
            if action == "cancel" { cancelWorkflow(workflow); workflow.done.wait() }
            if action == "wait" {
                let deadline = Date().addingTimeInterval(min((params["timeoutSeconds"] as? Double) ?? 30, 60))
                let version = lock.withLock { parentInputVersion }
                while lock.withLock({ workflow.state == "running" }), Date() < deadline {
                    try cancellation?.check()
                    if lock.withLock({ userInputWaiting || parentInputVersion != version }) {
                        var summary = workflowSummary(workflow)
                        summary["waitInterrupted"] = "user_input"
                        return summary
                    }
                    workflow.done.wait(timeout: 0.05)
                }
            }
            dropNotice(workflow.id)
            return workflowSummary(workflow)
        }
        guard let script = params["workflowScript"] as? String, !script.isEmpty else { throw Failure("workflowScript is required") }
        guard script.count <= 32768 else { throw Failure("Validation failed: workflowScript must NOT have more than 32768 characters") }
        let timeout = (params["timeoutSeconds"] as? Double) ?? 1800
        guard timeout >= 0.1, timeout <= 1800 else { throw Failure("Validation failed: timeoutSeconds must be between 0.1 and 1800") }
        let projectScope = try authorizeScope()
        try checkScope(projectScope)
        try cancellation?.check()
        let workflow: Workflow = try lock.withLock {
            if workflows.values.filter({ $0.state == "running" }).count >= 4 { throw Failure("Workflow limit reached: four active, 32 retained per parent") }
            if workflows.count >= 32 {
                guard let done = workflowOrder.compactMap({ workflows[$0] }).first(where: { $0.state != "running" && $0.cleaned && pending[$0.id] == nil }) else {
                    throw Failure("Workflow limit reached: 32 retained per parent and every one is still running or unread. Cancel a running workflow or read a finished one with shepherd_workflow {action: \"status\"}, then try again.")
                }
                workflows.removeValue(forKey: done.id)
                workflowOrder.removeAll { $0 == done.id }
            }
            let workflow = Workflow(id: "workflow-\(UUID().uuidString.lowercased())", owner: configuration.owner, async: params["async"] as? Bool != false)
            workflow.delivery = params["delivery"] as? String
            workflow.projectScope = projectScope
            workflows[workflow.id] = workflow
            workflowOrder.append(workflow.id)
            return workflow
        }
        Thread.detachNewThread { [weak self] in self?.execute(workflow, script: script, timeout: timeout, toolCallID: toolCallID) }
        if params["async"] as? Bool == false {
            let watch = cancellation?.onCancel { workflow.cancellation.cancel() }
            defer { if let watch { cancellation?.remove(watch) } }
            let version = lock.withLock { parentInputVersion }
            while !lock.withLock({ workflow.cleaned }) {
                if lock.withLock({ userInputWaiting || parentInputVersion != version }) {
                    lock.withLock { workflow.async = true }
                    var summary = workflowSummary(workflow)
                    summary["waitInterrupted"] = "user_input"
                    return summary
                }
                workflow.done.wait(timeout: 0.05)
            }
        }
        return workflowSummary(workflow)
    }

    private func guardWorkflow(_ workflow: Workflow) throws {
        try checkScope(workflow.projectScope)
        if workflow.cancellation.isCancelled { throw Failure("This operation was aborted") }
        try lock.withLock { if !active || workflow.state != "running" { throw Failure("Workflow is no longer accepting calls") } }
    }

    private func runChild(_ workflow: Workflow, key: String, params: [String: Any], toolCallID: String?) throws -> [String: Any] {
        guard key.wholeMatch(of: Self.workflowKey) != nil else { throw Failure("Validation failed: key must match ^[a-zA-Z0-9][a-zA-Z0-9._-]*$") }
        _ = try checkStart(params)
        try guardWorkflow(workflow)
        let step: Int = try lock.withLock {
            if workflow.claims.contains(key) { throw Failure("Duplicate workflow key: \(key)") }
            if workflow.claims.count >= 64 { throw Failure("64 workflow children reached") }
            workflow.claims.insert(key)
            return workflow.claims.count
        }
        var receipt: [String: Any]?
        while receipt == nil {
            while lock.withLock({ runs.values.filter(\.live).count >= configuration.defaults.concurrency }) {
                guard admission.wait(cancellation: workflow.cancellation) else { throw Failure("This operation was aborted") }
                try guardWorkflow(workflow)
            }
            try guardWorkflow(workflow)
            lock.withLock { workflow.starts += 1 }
            defer { lock.withLock { workflow.starts -= 1 } }
            do { receipt = try start(params, cancellation: workflow.cancellation, workflowID: workflow.id, toolCallID: toolCallID, stepIndex: step) }
            catch let failure as Failure where failure.code == "capacity" { continue }
        }
        let run = try get(receipt!["id"] as? String ?? "")
        lock.withLock { workflow.keys.append((key, run)) }
        admission.notify()
        try guardWorkflow(workflow)
        run.closed.wait(cancellation: workflow.cancellation)
        try guardWorkflow(workflow)
        return try lock.withLock {
            var value: [String: Any] = ["key": key, "id": run.id, "runId": run.id, "agent": run.role, "ok": run.state == "complete",
                                        "state": run.state, "output": run.output]
            if let name = run.name { value["name"] = name }
            if let note = receipt?["note"] { value["note"] = note }
            if let error = run.error { value["error"] = error }
            if run.needsReply { value["needsReply"] = true; value["questionID"] = run.questionID; value["question"] = run.questionText }
            if run.state != "complete" { throw Failure("Child \(key) \(run.state): \(run.error ?? run.output)") }
            return value
        }
    }

    /// One call of the script's (`runs.*`).
    private func call(_ workflow: Workflow, method: String, args: [String: Any], toolCallID: String?) throws -> Any {
        try guardWorkflow(workflow)
        switch method {
        case "run":
            guard Set(args.keys).isSubset(of: ["key", "params"]), let key = args["key"] as? String, let params = args["params"] as? [String: Any] else {
                throw Failure("Validation failed: run takes a key and params")
            }
            return try runChild(workflow, key: key, params: params, toolCallID: toolCallID)
        case "all":
            guard let items = args["items"] as? [[String: Any]], (1...16).contains(items.count) else { throw Failure("Validation failed: all takes 1 to 16 items") }
            var results = [Any](repeating: NSNull(), count: items.count)
            let group = DispatchGroup(), resultLock = NSLock()
            for (index, item) in items.enumerated() {
                group.enter()
                Thread.detachNewThread { [weak self] in
                    defer { group.leave() }
                    var params = item
                    let key = params.removeValue(forKey: "key") as? String ?? ""
                    let value: Any
                    do { value = try self?.runChild(workflow, key: key, params: params, toolCallID: toolCallID) ?? NSNull() }
                    catch { value = ["key": key, "ok": false, "state": "failed", "error": Self.clip(String(describing: error))] }
                    resultLock.withLock { results[index] = value }
                }
            }
            group.wait()
            return results
        case "steer", "status", "cancel":
            guard let key = args["key"] as? String else { throw Failure("Validation failed: key is required") }
            // Keys are claimed before a helper starts, so a steer may wait for it.
            while lock.withLock({ workflow.claims.contains(key) && !workflow.keys.contains { $0.key == key }
                                  && runs.values.contains { $0.workflowID == workflow.id && $0.live } }) {
                guard admission.wait(cancellation: workflow.cancellation) else { throw Failure("This operation was aborted") }
                try guardWorkflow(workflow)
            }
            guard let run = lock.withLock({ workflow.keys.first { $0.key == key }?.run }) else { throw Failure("Unknown workflow child key") }
            try guardWorkflow(workflow)
            if method == "steer" {
                guard let message = args["message"] as? String, !message.isEmpty else { throw Failure("Validation failed: message is required") }
                if lock.withLock({ run.process == nil || run.exited || run.cancelled || run.settled }) {
                    throw Failure("Child \(key) has finished (\(run.state)) and takes no more messages. Its result is what runs.run returned; for more work, start another key with the follow-up task.")
                }
                let mode = (args["options"] as? [String: Any])?["mode"] as? String
                return try send(run, message, mode: ["follow_up", "followUp"].contains(mode ?? "") ? "followUp" : "steer")
            }
            if method == "cancel" { cancel(run) }
            return lock.withLock {
                var value: [String: Any] = ["key": key, "id": run.id, "state": run.state, "output": run.output]
                if let error = run.error { value["error"] = error }
                return value
            }
        default:
            throw Failure("Unsupported workflow operation")
        }
    }

    private func execute(_ workflow: Workflow, script: String, timeout: TimeInterval, toolCallID: String?) {
        do {
            let value = try runScript(workflow, script: script, timeout: timeout, toolCallID: toolCallID)
            try guardWorkflow(workflow)
            if lock.withLock({ workflow.starts > 0 || runs.values.contains { $0.workflowID == workflow.id && $0.live } }) {
                throw Failure("Workflow returned with unfinished children")
            }
            lock.withLock { workflow.output = value; workflow.state = "complete" }
        } catch {
            lock.withLock {
                workflow.state = workflow.cancellation.isCancelled ? "stopped" : "failed"
                workflow.error = Self.clip(String(describing: error))
            }
        }
        workflow.cancellation.cancel()
        while lock.withLock({ workflow.starts > 0 }) { Thread.sleep(forTimeInterval: 0.02) }
        let members = lock.withLock { runs.values.filter { $0.workflowID == workflow.id } }
        for run in members { stop(run, reason: "Workflow ended", sweep: workflow.explicitCancel) }
        lock.withLock {
            workflow.cleaned = true
            if active, configuration.owner == workflow.owner, workflow.async, !scopeClosed(workflow.projectScope) {
                let asking = workflowAsks(workflow)
                let output = workflow.error ?? Self.clipMarked(workflow.output.map(Self.json) ?? "null",
                    rest: "shepherd_workflow {action: \"status\", id: \"\(workflow.id)\"} returns the whole output.")
                enqueueNotice(workflow.id, "Workflow \(workflow.id): \(workflow.state)\n\(output)\(asking.map { "\n\(Self.askLine($0))" }.joined())\nUse this result to continue the task; do not acknowledge receipt.",
                              wake: workflow.delivery != "report" || !asking.isEmpty, question: !asking.isEmpty)
            }
        }
        workflow.done.open()
        publish()
    }

    /// The worker process: the script's calls in, their answers out, until it is done, the deadline or a cancel.
    private func runScript(_ workflow: Workflow, script: String, timeout: TimeInterval, toolCallID: String?) throws -> Any {
        let process = Process(), input = Pipe(), output = Pipe()
        let command = configuration.workflowWorker
        process.executableURL = URL(fileURLWithPath: command[0])
        process.arguments = Array(command.dropFirst())
        process.environment = [:]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let writer = NSLock()
        func send(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
            writer.withLock { try? input.fileHandleForWriting.write(contentsOf: data + Data([10])) }
        }
        let finished = ChildGate()
        var outcome: Result<Any, Failure> = .failure(Failure("Workflow worker exited"))
        let outcomeLock = NSLock()
        func end(_ result: Result<Any, Failure>) {
            outcomeLock.withLock { if !finished.isOpen { outcome = result } }
            finished.open()
        }
        let deadline = DispatchWorkItem { end(.failure(Failure("Workflow deadline exceeded"))) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        let watch = workflow.cancellation.onCancel { end(.failure(Failure("Workflow cancelled"))) }
        defer {
            deadline.cancel()
            workflow.cancellation.remove(watch)
            if process.isRunning { process.terminate() }
            try? input.fileHandleForWriting.close()
        }
        send(["script": script, "stateEnabled": false])
        Thread.detachNewThread {
            var count = 0
            var buffer = Data()
            let handle = output.fileHandleForReading
            while !finished.isOpen {
                let chunk = handle.availableData
                if chunk.isEmpty { end(.failure(Failure("Workflow worker exited (\(process.isRunning ? 0 : Int(process.terminationStatus)))"))); return }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 10) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard line.count <= 128 * 1024, let frame = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                          let text = frame["text"] as? String, let data = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
                        end(.failure(Failure("Invalid workflow frame"))); return
                    }
                    if frame["type"] as? String == "done" {
                        if let error = data["error"] as? String { end(.failure(Failure(error))) } else { end(.success(data["value"] ?? NSNull())) }
                        return
                    }
                    count += 1
                    guard frame["type"] as? String == "call", count <= 512 else { end(.failure(Failure("Workflow call limit exceeded"))); return }
                    let id = data["id"] ?? NSNull(), method = data["method"] as? String ?? "", args = data["args"] as? [String: Any] ?? [:]
                    Thread.detachNewThread { [weak self] in
                        guard let self else { return }
                        var reply: [String: Any] = ["id": id]
                        do { reply["value"] = try self.call(workflow, method: method, args: args, toolCallID: toolCallID) }
                        catch { reply["error"] = String(String(describing: error).prefix(16384)) }
                        guard let encoded = try? JSONSerialization.data(withJSONObject: reply), encoded.count <= 512 * 1024 else {
                            end(.failure(Failure("Workflow response exceeds 512 KiB"))); return
                        }
                        if !finished.isOpen { send(reply) }
                    }
                }
            }
        }
        finished.wait()
        return try outcomeLock.withLock { try outcome.get() }
    }
}
