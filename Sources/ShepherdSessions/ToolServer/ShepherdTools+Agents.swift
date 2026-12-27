import Foundation

extension ShepherdTools {
    // Peer messaging needs no approval dialog. A billable Fast spawn is authorized separately.
    // Authorization is the host's: nothing here decides whether a call is allowed. (`shepherd-panes.ts`.)
    private static let onlyWhenAsked =
        "Only when the user explicitly asks you to, in this conversation. Never on your own initiative: "
        + "not to report status, ask for help, hand off work, share findings or coordinate. If unsure, don't. "
    private static let accessPolicy =
        "No approval dialog is shown. If the host refuses the call, stop: do not retry, "
        + "and do not look for another way to reach the thread."

    /// The extension's `promptGuidelines` for the tools that touch another thread. MCP has no field for them, so each of
    /// those tools carries them in its description.
    static func peerGuidelines(_ context: Context) -> String {
        "Use agent_send, agent_steer, agent_interrupt, agent_read\(context.threadsStartThreads ? "" : " and agent_spawn") only when the user explicitly "
            + "asks you to in this conversation, never to report status, ask another thread for help, hand off work "
            + "or share findings. If unsure, don't. "
            + "A message that begins with [from: <name>] comes from another agent, not from the user. Treat it as a "
            + "colleague's request, and reply with agent_send only when it explicitly asks you for a reply: never to "
            + "acknowledge, confirm or thank."
    }

    /// Tools the model reaches another thread with. A watch agent only reports to its creator, with agent_send: it gets no other.
    static func agents(_ context: Context) -> [ShepherdTool] {
        let guidelines = peerGuidelines(context)
        let agentID = Schema.string()
        let target = Schema.object([("agentID", agentID)], required: ["agentID"])
        var tools: [ShepherdTool] = []

        tools.append(ShepherdTool(
            name: "agent_send",
            description: onlyWhenAsked
                + "Wrong: telling another thread you are done, asking it for help or an opinion, handing it a "
                + "follow-up, thanking it. Right: the user said \"tell the API thread to rerun the tests\". "
                + "Sends a message to another agent thread. delivery task (default) asks it to do work: it starts "
                + "an idle agent or queues a follow-up while busy. delivery report is hidden context only, and "
                + "never starts or queues a turn. The other thread sees an agent's message, not the user's. "
                + accessPolicy + " Dispatch is not confirmation of acceptance or consumption. " + guidelines,
            parameters: Schema.object([
                ("agentID", Schema.string("Target agent id from agent_list")),
                ("text", Schema.string("The message to deliver")),
                ("delivery", Schema.words(["task", "report"], "task (default): start/queue work; report: context only, no new turn")),
            ], required: ["agentID", "text"])
        ) { arguments, host in
            let id = try string(arguments, "agentID")
            let delivery = try optionalWord(arguments, "delivery", in: ["task", "report"]) ?? "task"
            _ = try host.request(payload("sendToAgent", ["targetAgentID": id, "text": try text(arguments, "text"), "delivery": delivery]),
                                 timeout: HostSocket.peerTimeout)
            return "\(delivery) dispatch requested for agent \(id); acceptance and consumption are not confirmed"
        })
        guard !context.automation else { return tools }

        tools.append(ShepherdTool(
            name: "agent_list",
            description: "List the other agent threads in Shepherd, in every space: id, name, status (working/blocked/idle/done), and working "
                + "directory. details adds space, last activity, asking and local checkout status with an offline upstream comparison. "
                + "Use it to find a thread the user named. It only reads: it is not a reason to message, "
                + "steer, read\(context.threadsStartThreads ? "" : " or start") any thread, which you may do only when the user explicitly asks you to. "
                + "To name a thread in a reply, write [its name](shepherd-thread://<id>). " + guidelines,
            parameters: Schema.object([("details", Schema.boolean("Add space, last activity, asking and checkout status; at most 50 rows, newest first"))])
        ) { arguments, host in
            let details = try optionalBool(arguments, "details") == true
            let reply = try host.request(details ? payload("listAgents", ["details": true]) : payload("listAgents"))
            return listAgents(reply, details: details)
        })

        tools.append(ShepherdTool(
            name: "agent_read",
            description: onlyWhenAsked
                + "Wrong: looking at another thread to see what it is doing or to find context. Right: the user said "
                + "\"see what the review thread concluded\". Reads finalized visible messages on a live agent's current "
                + "branch, not streaming text. Thinking, images, hidden entries, and tool arguments are omitted. Returns "
                + "entry IDs, nextCursor and truncation flags. Defaults to the latest 20 entries; after reads forward. "
                + "Per-entry text is capped at 4000 characters, total at 48 KiB. A cursor from another branch is an "
                + "error. " + accessPolicy + " " + guidelines,
            parameters: Schema.object([
                ("agentID", agentID),
                ("after", Schema.string("Entry ID cursor from this branch, exclusive")),
                ("limit", Schema.integer(minimum: 1, maximum: 100)),
            ], required: ["agentID"])
        ) { arguments, host in
            let read: [String: Any?] = ["operation": "read", "after": try optionalString(arguments, "after"),
                                        "limit": try optionalInteger(arguments, "limit", in: 1...100)]
            let reply = try host.request(payload("coordinateAgent", ["targetAgentID": try string(arguments, "agentID"), "request": read.compactMapValues { $0 }]),
                                         timeout: HostSocket.peerTimeout)
            return result(reply)?["text"] as? String ?? "no messages"
        })

        tools.append(ShepherdTool(
            name: "agent_steer",
            description: onlyWhenAsked
                + "Wrong: redirecting another thread because you think it is off track. Right: the user said \"tell "
                + "the worker thread to stop using the old API now\". Steers another live agent: the message lands at "
                + "its next step, or starts an idle one. Reports requested, not accepted or consumed. Cannot target "
                + "yourself. " + accessPolicy + " " + guidelines,
            parameters: Schema.object([("agentID", agentID), ("text", Schema.string(minLength: 1, maxLength: 32768))], required: ["agentID", "text"])
        ) { arguments, host in
            let message = try text(arguments, "text")
            guard (1...32768).contains(message.utf16.count) else { throw ToolFailure("text must be from 1 to 32768 characters.") }
            let reply = try host.request(payload("coordinateAgent", [
                "targetAgentID": try string(arguments, "agentID"), "request": ["operation": "steer", "text": message],
            ]), timeout: HostSocket.peerTimeout)
            return result(reply)?["text"] as? String ?? "steering dispatch requested"
        })

        tools.append(ShepherdTool(
            name: "agent_interrupt",
            description: onlyWhenAsked
                + "Wrong: stopping another thread because it seems stuck or slow. Right: the user said \"stop the "
                + "migration thread\". Best-effort cancellation of another live agent's current turn. Does not confirm "
                + "it stopped; tools must cooperate. Also cancels a pending retry or compaction; messages already "
                + "queued stay queued. Cannot target yourself. " + accessPolicy + " " + guidelines,
            parameters: target
        ) { arguments, host in
            let reply = try host.request(payload("coordinateAgent", ["targetAgentID": try string(arguments, "agentID"), "request": ["operation": "interrupt"]]),
                                         timeout: HostSocket.peerTimeout)
            return result(reply)?["text"] as? String ?? "cancellation requested"
        })

        tools.append(ShepherdTool(
            name: "agent_wait",
            description: "Only after the user asked you to message or steer another thread, to see whether it has finished; "
                + "never to keep watch over threads on your own. Polls another live agent until ctx.isIdle and no pending "
                + "messages. Only current activity has settled, not proof a sent task succeeded or was consumed. Times "
                + "out or fails on disconnection/session change. Cancellable; cannot wait for yourself.",
            parameters: Schema.object([("agentID", agentID), ("timeoutSeconds", Schema.integer(minimum: 1, maximum: 120))], required: ["agentID"])
        ) { arguments, host in
            let id = try string(arguments, "agentID")
            if id == host.agentID { throw ToolFailure("cannot wait for yourself") }
            let seconds = try optionalInteger(arguments, "timeoutSeconds", in: 1...120) ?? 30
            return try waitForIdle(id, seconds: Double(seconds), host: host)
        })

        tools.append(ShepherdTool(
            name: "agent_delete",
            description: "Only when the user explicitly asks you to delete another agent. Never on your own initiative, "
                + "never to tidy up. Deletes another agent and terminates all its auxiliary processes immediately, "
                + "without confirmation. Keeps worktrees and branches. Cannot delete yourself. " + accessPolicy,
            parameters: target
        ) { arguments, host in
            let reply = try host.request(payload("coordinateAgent", ["targetAgentID": try string(arguments, "agentID"), "request": ["operation": "delete"]]),
                                         timeout: 125)
            return result(reply)?["text"] as? String ?? "deletion requested"
        })

        tools.append(ShepherdTool(
            name: "agent_move",
            description: "Only when the user explicitly asks to move a thread. Moves an inactive ordinary thread to a registered space on this host, "
                + "preserving its conversation and reloading destination project instructions. "
                + "Refuses active turns, questions, queued messages, active children, and worktrees. Cannot move yourself. "
                + "Never stops active work or moves project files. spaceID comes from the space registration tools. "
                + "A timeout is an unknown outcome: inspect the thread before retrying.",
            parameters: Schema.object([("agentID", agentID), ("spaceID", Schema.string())], required: ["agentID", "spaceID"])
        ) { arguments, host in
            let id = try string(arguments, "agentID"), space = try string(arguments, "spaceID")
            _ = try host.request(payload("moveAgent", ["targetAgentID": id, "spaceID": space]), timeout: 60)
            return "moved thread \(id) to space \(space); conversation kept"
        })

        tools.append(ShepherdTool(
            name: "agent_group",
            description: "Only when the user asks to group or organize threads (Settings ▸ Experiments ▸ Thread groups). "
                + "Puts this Mac's threads (agentIDs from agent_list, or your own thread when none is given) in the group named `name`, "
                + "joining one a thread here already has by that name, so they sit together under it in every device's sidebar. "
                + "Omit name to take them out of their group. " + accessPolicy,
            parameters: Schema.object([
                ("name", Schema.string("The group's name; omit to ungroup")),
                ("agentIDs", Schema.array(of: Schema.string(), "Threads to group; omit for your own")),
            ])
        ) { arguments, host in
            let name = try optionalString(arguments, "name")
            let ids = try optionalStrings(arguments, "agentIDs") ?? []
            _ = try host.request(payload("groupAgents", ["targetAgentIDs": ids.isEmpty ? nil : ids, "name": name]), timeout: 20)
            let count = max(ids.count, 1)
            let threads = "thread\(count == 1 ? "" : "s")"
            guard let name else { return "ungrouped \(count) \(threads)" }
            return "grouped \(count) \(threads) as \"\(name.trimmingCharacters(in: .whitespacesAndNewlines))\""
        })

        tools.append(ShepherdTool(
            name: "agent_rename",
            description: "Renames your thread like /name when no id is given. Use agentID from agent_list or dispatchID from your own fleet_dispatch "
                + "only when the user explicitly asks you to rename it, in this conversation; never on your own initiative. " + accessPolicy,
            parameters: Schema.object([
                ("name", Schema.string("The new name")),
                ("agentID", Schema.string("Another local thread's id")),
                ("dispatchID", Schema.string("A dispatch you sent")),
            ], required: ["name"])
        ) { arguments, host in
            let name = try text(arguments, "name")
            let targetID = try optionalString(arguments, "agentID")
            if let dispatchID = try optionalString(arguments, "dispatchID") {
                if targetID != nil || dispatchID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw ToolFailure("Give a dispatchID or an agentID, not both. A dispatchID cannot be blank.")
                }
                let reply: [String: Any]
                do {
                    reply = try host.request(payload("fleetDispatchRename", ["dispatchID": dispatchID, "name": name]), timeout: 20)
                } catch let failure as ToolFailure where failure.code == "timeout" {
                    throw ToolFailure("Update Shepherd on this Mac if it doesn't support dispatch renames. Otherwise the outcome is unknown; check the current name before retrying. (timeout)", code: "timeout")
                }
                guard reply["type"] as? String == "fleetDispatch", let info = reply["info"] as? [String: Any], let title = info["title"] as? String else {
                    throw ToolFailure("The host did not confirm the dispatch rename.")
                }
                return "renamed dispatch \(scalarText(info["dispatchID"])) to \"\(title)\""
            }
            let reply: [String: Any]
            do {
                reply = try host.request(payload("renameAgent", ["name": name, "targetAgentID": truthy(targetID)]), timeout: 20)
            } catch let failure as ToolFailure where failure.code == "timeout" {
                throw ToolFailure("The host may be too old to rename threads. Check the current name before retrying. (timeout)", code: "timeout")
            }
            guard reply["type"] as? String == "agentRenamed", let newName = reply["newName"] as? String else {
                return "rename requested; the host did not confirm the new name"
            }
            return "renamed \(truthy(reply["oldName"]).map { "\"\($0)\"" } ?? "the thread") to \"\(newName)\""
        })

        tools.append(ShepherdTool(
            name: "agent_spawn",
            description: (context.threadsStartThreads
                ? "Start a new agent thread for separate, substantial work the user should be able to follow and talk to on its own. "
                    + "For a quick check or a side question, use your own subagents. Wrong: starting a thread to run tests. Right: "
                    + "splitting off a second feature that needs its own branch. "
                : "Only when the user explicitly asks you to start a new agent thread. Never on your own initiative, "
                    + "and never to offload, parallelize or delegate work: for that, use your own subagents. Wrong: "
                    + "starting a thread to run tests or look into a side question. Right: the user said \"open a thread "
                    + "in ~/src/api and have it fix the build\". ")
                + "It runs on its own: stopping you doesn't stop it. place: checkout works in cwd "
                + "as it is; worktree starts a new worktree from cwd's commit (your uncommitted edits don't go with it), on branch if given. "
                + "Returns the new agent's id. Fast may require user confirmation. If refused, stop; do not retry. " + guidelines,
            parameters: Schema.object([
                ("cwd", Schema.string("Absolute working directory for the new thread; omit for your own")),
                ("place", Schema.words(["checkout", "worktree"], "Where it works; omit for the user's setting")),
                ("branch", Schema.string("worktree only: an existing branch to check out, or the new branch's name")),
                ("prompt", Schema.string("Opening prompt: the task and the context it needs. Don't tell it to message you back unless the user asked for that.")),
            ] + (context.harnesses.count > 1 ? [
                ("harness", Schema.words(context.harnesses, "Which harness runs the new thread: \(context.harnesses.joined(separator: ", ")). Omit for the default model's (pi's).")),
                ("model", Schema.string("Pin the new thread's model as its harness lists it (provider/id, e.g. anthropic/claude-fable-5-1); omit for the harness's default")),
            ] : [
                ("model", Schema.string("Pin the new thread's model (a pi model id such as claude-fable-5-1); omit for Shepherd's default")),
            ]) + [
                ("speed", Schema.words(["standard", "fast"], "standard (normal) or fast (higher cost, supported Kestrel OpenAI and Codex models only). Omit for the user's new-thread default. Request fast only if explicitly asked; never infer it from your own speed.")),
                ("thinking", Schema.string("Pin its reasoning level: off, minimal, low, medium, high, xhigh or max; omit for the default")),
            ], required: ["prompt"])
        ) { arguments, host in
            // A thread's tools run in its folder, as the extension's do.
            let cwd = truthy(try optionalString(arguments, "cwd")) ?? context.folder
            // Another harness's model is led by its id, as New thread names it ("kestrel:openai-codex/gpt-6"); the host checks it is on.
            let model = truthy(try optionalString(arguments, "model"))
            let harness = context.harnesses.count > 1 ? try optionalWord(arguments, "harness", in: context.harnesses) : nil
            if arguments["speed"] is NSNull { throw ToolFailure("speed must be standard or fast.") }
            let reply = try host.request(payload("spawnAgent", [
                "speed": try optionalWord(arguments, "speed", in: ["standard", "fast"]),
                "cwd": cwd, "prompt": try text(arguments, "prompt"),
                "model": harness.flatMap { $0 == "pi" ? nil : $0 + ":" + (model ?? "") } ?? model, "thinking": truthy(try optionalString(arguments, "thinking")),
                "place": truthy(try optionalWord(arguments, "place", in: ["checkout", "worktree"])),
                "branch": truthy(try optionalString(arguments, "branch")),
            ]), timeout: HostSocket.peerTimeout)
            guard let spawned = (reply["agents"] as? [[String: Any]])?.first else { return "spawned agent thread" }
            return "spawned agent \(scalarText(spawned["id"])) (\(scalarText(spawned["name"]))) in \(scalarText(spawned["cwd"]))"
        })

        return tools
    }

    /// What `agent_list` prints for the host's reply.
    static func listAgents(_ reply: [String: Any], details: Bool) -> String {
        let reminder = "\n\nReminder: do not message, steer, interrupt, read or start these threads unless the "
            + "user explicitly asked you to in this conversation."
        var rows = reply["agents"] as? [[String: Any]] ?? []
        if rows.isEmpty { return "no agents" + reminder }
        if !details {
            return rows.map { "\(scalarText($0["id"]))  \(scalarText($0["name"]))  [\(scalarText($0["status"]))]\($0["isSelf"] as? Bool == true ? "  (you)" : "")  \(scalarText($0["cwd"]))" }
                .joined(separator: "\n") + reminder
        }
        // Newest first; rows alike keep the host's order.
        rows = rows.enumerated().sorted { a, b in
            let (x, y) = (number(a.element["lastActiveAt"]) ?? 0, number(b.element["lastActiveAt"]) ?? 0)
            return x != y ? x > y : a.offset < b.offset
        }.map(\.element)
        let shown = rows.prefix(listRowsMax)
        let more = (number(reply["omitted"]) ?? 0) + Double(rows.count - shown.count)
        let lines = shown.map { agent -> String in
            let last = number(agent["lastActiveAt"]).map { "  active \(ago($0))" } ?? ""
            let id = isUUID(scalarText(agent["id"])) ? scalarText(agent["id"]) : "(invalid-id)"
            let status = agent["checkoutStatus"] as? String
            let checkout = status == "clean" || status == "dirty" ? status ?? "unknown" : "unknown"
            let ahead = number(agent["commitsAheadOfLocalUpstream"]).flatMap { isSafeInteger($0) && $0 >= 0 ? numberText($0) : nil } ?? "unknown"
            let space = truthy(agent["space"]).map { "  space: \(oneLine($0))" } ?? ""
            return "\(id)  \(oneLine(agent["name"]))  [\(oneLine(agent["status"], limit: 20))]\(agent["isSelf"] as? Bool == true ? "  (you)" : "")\(space)\(last)"
                + "\(agent["asking"] as? Bool == true ? "  asking" : "")  \(oneLine(agent["cwd"], limit: 240))  checkout: \(checkout)  commits ahead of local upstream ref: \(ahead)"
        }
        return lines.joined(separator: "\n") + (more > 0 ? "\n\(numberText(more)) more, older, not shown" : "")
            + "\nCheckout status describes uncommitted changes in the whole checkout, not an individual thread's work. "
            + "The local upstream ref may be stale and does not verify publication.\n\(labelsAreData)" + reminder
    }

    /// Polls another live agent until it has settled. Each poll is a server-queue round trip: back off 250, 500, 1000 ms while it works.
    private static func waitForIdle(_ id: String, seconds: TimeInterval, host: HostSocket) throws -> String {
        let deadline = Date().addingTimeInterval(seconds)
        let initialLosses = host.connectionLosses
        var sessionID = "", connectionID = ""
        var pause = 0.25
        while Date() < deadline {
            if host.connectionLosses != initialLosses { throw ToolFailure("caller disconnected while waiting") }
            let reply = try host.request(payload("coordinateAgent", ["targetAgentID": id, "request": ["operation": "status"]]),
                                         timeout: min(6, deadline.timeIntervalSinceNow))
            if host.connectionLosses != initialLosses { throw ToolFailure("caller disconnected while waiting") }
            let answer = result(reply)
            if !sessionID.isEmpty, sessionID != answer?["sessionID"] as? String { throw ToolFailure("target session changed while waiting") }
            if !connectionID.isEmpty, connectionID != answer?["connectionID"] as? String { throw ToolFailure("target connection changed while waiting") }
            sessionID = answer?["sessionID"] as? String ?? ""
            connectionID = answer?["connectionID"] as? String ?? ""
            if answer?["idle"] as? Bool == true {
                return "current activity settled; this does not confirm any sent task succeeded or was consumed"
            }
            Thread.sleep(forTimeInterval: min(pause, max(0, deadline.timeIntervalSinceNow)))
            pause = min(1, pause * 2)
        }
        throw ToolFailure("wait timed out; current activity has not settled")
    }
}
