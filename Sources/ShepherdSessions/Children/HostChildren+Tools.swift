import Foundation
import ShepherdProtocol

/// The child runtime's tools, as a thread whose harness takes host tools (Kestrel) is offered them: the names, words and
/// schemas of the pi runtime's (`shepherd-children.ts`), answered by the parent's `HostChildren`.
extension HostChildren {
    /// The runtime of each parent thread that has one, by agent id.
    private static let lockedRegistry = NSLock()
    nonisolated(unsafe) private static var registered: [String: HostChildren] = [:]

    static func register(_ runtime: HostChildren) {
        lockedRegistry.withLock { registered[runtime.configuration.agentID.rawValue] = runtime }
    }

    static func unregister(_ runtime: HostChildren) {
        lockedRegistry.withLock {
            if registered[runtime.configuration.agentID.rawValue] === runtime { registered.removeValue(forKey: runtime.configuration.agentID.rawValue) }
        }
    }

    static func runtime(for agentID: String) -> HostChildren? { lockedRegistry.withLock { registered[agentID] } }

    /// In a launch's environment: the host runs this thread's helpers (`SessionServer` makes its `HostChildren`).
    static let environmentKey = "SHEPHERD_HOST_CHILDREN"

    /// The tools, when native subagents are on for the thread.
    static func tools(environment: [String: String]) -> [ShepherdTool] {
        guard environment[environmentKey] == "1", environment["SHEPHERD_NATIVE_CHILDREN"] == "1" else { return [] }
        return toolList
    }

    static func result(_ value: Any) -> String { json(value) }

    private static func runtime(_ host: HostSocket) throws -> HostChildren {
        guard let runtime = runtime(for: host.agentID) else { throw ToolFailure("Native subagents are unavailable for this thread.") }
        return runtime
    }

    private static let idSchema = #"{"type":"string","minLength":1,"maxLength":80}"#
    private static let textSchema = #"{"type":"string","minLength":1,"maxLength":16384}"#

    static let modelRoutes = "Use harness:provider/id on a ready harness: pi:provider/id, codex:openai/id, claude:anthropic/id, kestrel:provider/id or muse:meta/id. Use the requested model’s actual IDs; ask before switching."
    static let startDescription = "Start an owned background helper on Pi, Codex, Claude Code, Kestrel or Muse Code in this thread, not a separate visible agent_spawn thread. Never substitute another harness or model. Optional speed: standard or fast (higher cost; listed Codex only, requires host approval). Never retry a refusal. Explicit call overrides profile, then Shepherd defaults, then parent model/thinking. Fresh or fork context; tools intersect the parent allowlist. Cwd is not a sandbox. Progress stays in the child record. A child never reaches the user: when it is blocked it asks you (needsReply, in a notice and result with a questionID): answer it yourself if you can with shepherd_child_resume and that questionID, else ask the user in your own reply and pass their answer down. Result reads consume pending notices. For dependent work use delivery:continue and end your turn; completion resumes you. Do not poll child_result. No nested delegation or automatic worktrees."

    static let startParameters = """
        {"type":"object","properties":{"task":\(textSchema),\
        "delivery":{"type":"string","enum":["report","continue"],"description":"report stores the result without starting a parent turn; continue resumes the parent to finish dependent work (default). Blocking questions may notify in either mode."},\
        "agent":{"type":"string","minLength":1,"maxLength":80,"description":"Profile: scout, reviewer, planner, worker (default), or one from shepherd_child_agents. Labels go in name."},\
        "name":{"type":"string","minLength":1,"maxLength":80,"description":"Label, e.g. card-network-rules."},\
        "context":{"type":"string","enum":["fresh","fork"]},"cwd":{"type":"string","maxLength":4096},"model":{"type":"string","maxLength":256,"description":"\(modelRoutes)"},\
        "speed":{"type":"string","enum":["standard","fast"]},"thinking":{"type":"string","enum":["off","minimal","low","medium","high","xhigh","max"]}},"required":["task"]}
        """

    static let workflowDescription = "Start a background JavaScript statement body with runs.run(key,{agent,name,task,speed,...}), runs.all([{key,agent,name,task,speed,...}]), runs.steer(key,message,{mode}), runs.status(key), runs.cancel(key). Await or return calls. Use ordinary sequencing/branching; no imports, process or filesystem API. This is restricted execution, NOT an OS sandbox. Children retain their normal tools. Default 30-minute deadline. delivery:report records completion without waking the parent; continue resumes dependent work. A child that is blocked asks you instead of finishing: its runs.run result then has needsReply:true, questionID and question (its output is not a result); once the workflow ends, answer it yourself with shepherd_child_resume {id, message, questionID} or ask the user and pass their answer down. A question wakes you in either delivery. async:false waits; new user input interrupts action:wait without stopping children. status/wait/cancel target this parent's workflow id. No automatic retries, worktrees or scheduling."

    static let workflowParameters = """
        {"type":"object","additionalProperties":false,"properties":{"delivery":{"type":"string","enum":["report","continue"]},\
        "action":{"type":"string","enum":["start","status","cancel","wait"]},"id":\(idSchema),\
        "workflowScript":{"type":"string","minLength":1,"maxLength":32768},"task":\(textSchema),"async":{"type":"boolean"},\
        "timeoutSeconds":{"type":"number","minimum":0.1,"maximum":1800}}}
        """

    static let toolList: [ShepherdTool] = [
        ShepherdTool(name: "shepherd_child_agents",
                     description: "List effective agent profiles, sources and unsupported-field diagnostics. Reads only Shepherd's pi/agents folder. Invalid files stay visible as diagnostics and cannot run.",
                     parameters: #"{"type":"object","properties":{}}"#) { _, host in
            let runtime = try runtime(host)
            let catalog = ChildProfiles.discover(shared: runtime.configuration.subagents, cwd: runtime.configuration.cwd, userHome: runtime.configuration.userHome)
            return result(["defaults": runtime.configuration.defaults.json, "agents": catalog.agents.map(\.json), "diagnostics": catalog.diagnostics])
        },
        ShepherdTool(name: "shepherd_child_start", description: startDescription, parameters: startParameters) { arguments, host in
            let cancellation = ToolCallCancellation.current
            return result(try runtime(host).start(arguments, cancellation: cancellation, toolCallID: cancellation?.toolCallID))
        },
        ShepherdTool(name: "shepherd_child_message",
                     description: "Message a child. Acceptance is not completion. A running child takes it as steer (after current tools) or followUp (after its turn); a finished one is resumed with it. To answer a child's question (needsReply), pass its questionID: it waits for the child to finish the turn it asked in, then resumes it with the answer.",
                     parameters: """
                        {"type":"object","properties":{"id":\(idSchema),"message":\(textSchema),"mode":{"type":"string","enum":["steer","followUp"]},\
                        "questionID":{"type":"string","description":"Question identity returned by child_result or its notice. Rejects an answer to an obsolete question or attempt."}},"required":["id","message"]}
                        """) { arguments, host in
            let runtime = try runtime(host)
            let (run, message) = try runtime.idAndMessage(arguments)
            let mode = arguments["mode"] as? String
            if let question = arguments["questionID"] as? String {
                return result(try runtime.answer(run, message, question: question, mode: mode, cancellation: ToolCallCancellation.current))
            }
            // A finished child takes no messages: the message continues its session, as shepherd_child_resume would.
            if runtime.lock.withLock({ run.process == nil || run.exited || run.cancelled || run.settled }) {
                var receipt = try runtime.resume(run, message, cancellation: ToolCallCancellation.current)
                receipt["delivery"] = "resumed"
                return result(receipt)
            }
            return result(try runtime.send(run, message, mode: mode ?? "steer"))
        },
        ShepherdTool(name: "shepherd_child_result",
                     description: "Read one child result or list this parent's retained children. Output is capped at 16 KiB per result and may be truncated; full conversation is in sessionFile. No live work survives parent shutdown.",
                     parameters: #"{"type":"object","properties":{"id":\#(idSchema)}}"#) { arguments, host in
            let runtime = try runtime(host)
            if let id = arguments["id"] as? String {
                runtime.dropNotice(id)
                if let file = runtime.lock.withLock({ runtime.runs[id] == nil ? runtime.dropped[id] : nil }) {
                    return result(["id": id, "dropped": true, "sessionFile": file, "note": runtime.droppedNote(id)])
                }
                let run = try runtime.get(id)
                return result(runtime.lock.withLock { runtime.forParent(run) })
            }
            return result(runtime.lock.withLock {
                runtime.order.compactMap { runtime.runs[$0] }.map { run -> [String: Any] in
                    var row: [String: Any] = ["id": run.id, "role": run.role, "state": run.state, "task": clip(run.task, 160)]
                    if let name = run.name { row["name"] = name }
                    if run.needsReply { row["needsReply"] = true; row["questionID"] = run.questionID; row["question"] = run.questionText }
                    return row
                }
            })
        },
        ShepherdTool(name: "shepherd_child_cancel",
                     description: "Clear queued work, abort, and terminate an owned child. Returns only after its process exits. Session history remains available for explicit continuation.",
                     parameters: #"{"type":"object","properties":{"id":\#(idSchema)},"required":["id"]}"#) { arguments, host in
            let runtime = try runtime(host)
            let run = try runtime.get(arguments["id"] as? String ?? "")
            runtime.cancel(run)
            runtime.dismissQuestion(run)
            runtime.dropNotice(run.id)
            return result(runtime.lock.withLock { runtime.brief(run) })
        },
        ShepherdTool(name: "shepherd_child_resume",
                     description: "Continue a completed, failed, or stopped child session with a new task or answer. This is how you answer a child's question (needsReply): pass its questionID. Keeps its role, model, cwd, and history. Rejects concurrent writers and missing transcripts. Does not replay interrupted work automatically.",
                     parameters: """
                        {"type":"object","properties":{"id":\(idSchema),"message":\(textSchema),\
                        "questionID":{"type":"string","description":"Question identity returned by child_result or its notice; refuses stale answers."}},"required":["id","message"]}
                        """) { arguments, host in
            let runtime = try runtime(host)
            let (run, message) = try runtime.idAndMessage(arguments)
            if let question = arguments["questionID"] as? String {
                return result(try runtime.answer(run, message, question: question, mode: nil, cancellation: ToolCallCancellation.current))
            }
            return result(try runtime.resume(run, message, cancellation: ToolCallCancellation.current))
        },
        ShepherdTool(name: "shepherd_workflow", description: workflowDescription, parameters: workflowParameters) { arguments, host in
            let cancellation = ToolCallCancellation.current
            return result(try runtime(host).runWorkflow(arguments, cancellation: cancellation, toolCallID: cancellation?.toolCallID))
        },
    ]

    func idAndMessage(_ arguments: [String: Any]) throws -> (Run, String) {
        guard let message = arguments["message"] as? String, !message.isEmpty, message.utf8.count <= Self.maxText else {
            throw Failure("Validation failed for tool \"shepherd\":\n  - message: must be a string of 1 to 16384 characters")
        }
        return (try get(arguments["id"] as? String ?? ""), message)
    }

    func checkQuestion(_ run: Run, _ question: String) throws {
        try lock.withLock {
            guard run.needsReply, question == run.questionID else { throw Failure("Child question changed; read its current result before answering") }
        }
    }
}
