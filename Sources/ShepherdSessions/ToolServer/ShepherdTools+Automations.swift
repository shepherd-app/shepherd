import Foundation

extension ShepherdTools {
    // A watch agent must do the watching itself, never breed further watchers: automation agents get the terminal tools and
    // notify but no automation_* tools. (`shepherd-panes.ts`.)
    static func automations(_ context: Context) -> [ShepherdTool] {
        guard !context.automation else { return [] }
        let automationID = Schema.object([("automationID", Schema.string("Automation id from automation_list"))], required: ["automationID"])

        return [
            ShepherdTool(
                name: "automation_create",
                description: alias("loop_create") + "Create a Shepherd automation. With a trigger (schedule or github), Shepherd starts each run itself "
                    + "when the trigger fires; the prompt says only what one run does (e.g. 'run speckit on it, "
                    + "implement it, open a PR'), and the GitHub event (number, title, body, link) is attached to the run as untrusted data. "
                    + "Without a trigger it is a watch task run by a dedicated agent. For a watch task the prompt "
                    + "should tell that agent what to poll (exact commands), how often (a single bash loop "
                    + "with sleep between checks), the exact success/failure conditions, and to call its "
                    + "notify tool then stop when a condition is met. The watch agent does the watching "
                    + "itself — its prompt must never instruct it to create further automations. Enabled "
                    + "automations restart when Shepherd relaunches unless deleteAfterRun is true. Set replyToCreator only when the user asked to hear "
                    + "the result back in this thread: the watch agent then sends it to your thread with agent_send "
                    + "(delivery report), which works only while the user allows agent messages from automations; "
                    + "otherwise it just notifies.",
                parameters: Schema.object([
                    ("name", Schema.string("Short sidebar title, e.g. 'pr-watch #4821'")),
                    ("prompt", Schema.string("Full instructions for the watch agent")),
                    ("deleteAfterRun", Schema.boolean("Delete the saved automation after the watcher's turn actually settles (success or failure), not while blocked or retrying (default false). Never auto-restarts after app relaunch, even if enabled. Stop does not count. Its watch thread and the automation's run log go with it, so notify or reply with the result first.")),
                    ("replyToCreator", Schema.boolean("Only when the user asked to hear the result in this thread: asks the watch agent to report completion or failure back to it (default false). Adds instructions, not a guaranteed delivery hook.")),
                    ("cwd", Schema.string("Absolute working directory for the watch agent")),
                    ("enabled", Schema.boolean("Restart the watch when Shepherd relaunches (default true)")),
                    ("start", Schema.boolean("Start the watch agent immediately (default true; ignored with a trigger)")),
                ] + triggerProperties, required: ["name", "prompt", "cwd"])
            ) { arguments, host in
                let name = try text(arguments, "name")
                let prompt = try text(arguments, "prompt")
                _ = try host.request(payload("createAutomation", [
                    "settings": try triggerSettings(arguments, agentID: host.agentID),
                    "name": name,
                    "prompt": try optionalBool(arguments, "replyToCreator") == true ? completionReport(prompt, creator: host.agentID) : prompt,
                    "cwd": try text(arguments, "cwd"),
                    "enabled": try optionalBool(arguments, "enabled") != false,
                    "start": try optionalBool(arguments, "start") != false,
                    "deleteAfterRun": try optionalBool(arguments, "deleteAfterRun") == true,
                ]))
                return "created automation: \(name)"
            },
            ShepherdTool(
                name: "automation_list",
                description: alias("loop_list") + "List the user's Shepherd automations: id, name, cwd, enabled, trigger limits, and run state "
                    + "(the watch agent's status, or stopped).",
                parameters: Schema.object([])
            ) { _, host in
                let rows = try host.request(payload("listAutomations"))["automations"] as? [[String: Any]] ?? []
                return rows.isEmpty ? "no automations" : rows.map(describeAutomation).joined(separator: "\n")
            },
            ShepherdTool(
                name: "automation_update",
                description: alias("loop_update") + "Update a Shepherd automation's name, prompt, cwd, enabled flag, or trigger settings. Omitted fields "
                    + "keep their value. A running watch keeps its old prompt until restarted. Changing a trigger only "
                    + "fires on activity after the change.",
                parameters: Schema.object([
                    ("automationID", Schema.string("Automation id from automation_list")),
                    ("name", Schema.string()), ("prompt", Schema.string()), ("cwd", Schema.string()), ("enabled", Schema.boolean()),
                ] + triggerProperties, required: ["automationID"])
            ) { arguments, host in
                let id = try text(arguments, "automationID")
                _ = try host.request(payload("updateAutomation", [
                    "settings": try triggerSettings(arguments, agentID: host.agentID), "automationID": id,
                    "name": try optionalString(arguments, "name"), "prompt": try optionalString(arguments, "prompt"),
                    "cwd": try optionalString(arguments, "cwd"), "enabled": try optionalBool(arguments, "enabled"),
                ]))
                return "updated automation \(id)"
            },
            ShepherdTool(
                name: "automation_delete",
                description: alias("loop_delete") + "Delete a Shepherd automation and stop its watch agent if running.",
                parameters: automationID
            ) { arguments, host in
                let id = try text(arguments, "automationID")
                _ = try host.request(payload("deleteAutomation", ["automationID": id]))
                return "deleted automation \(id)"
            },
            ShepherdTool(
                name: "automation_start",
                description: alias("loop_start") + "Start a Shepherd automation's run. A finished run is replaced by the new one; a run still working or waiting on the user is refused.",
                parameters: automationID
            ) { arguments, host in
                let id = try text(arguments, "automationID")
                _ = try host.request(payload("startAutomation", ["automationID": id]))
                return "started automation \(id)"
            },
            ShepherdTool(
                name: "automation_stop",
                description: alias("loop_stop") + "Stop a running Shepherd automation's watch agent. The automation stays saved.",
                parameters: automationID
            ) { arguments, host in
                let id = try text(arguments, "automationID")
                _ = try host.request(payload("stopAutomation", ["automationID": id]))
                return "stopped automation \(id)"
            },
        ]
    }

    /// The automation tools are loop tools' aliases.
    static func alias(_ loopTool: String) -> String { "Alias of \(loopTool). " }

    static let githubEvents = ["issueOpened", "issueLabeled", "issueComment", "pullRequestOpened", "pullRequestLabeled",
                               "pullRequestReview", "pullRequestComment", "pullRequestCommits", "pullRequestMerged"]

    /// Trigger settings shared by automation_create, automation_update, loop_create and loop_update.
    /// Shepherd validates them; a nil field keeps the saved value.
    static var triggerProperties: [(String, String)] {
        [
            ("trigger", Schema.object([
                ("type", Schema.words(["manual", "schedule", "github"], "manual (Run now / a watcher started at launch), schedule, or github")),
                ("rrule", Schema.string("schedule: RFC 5545 RRULE in local time, e.g. FREQ=WEEKLY;BYDAY=MO,WE,FR;BYHOUR=9;BYMINUTE=0 or FREQ=MINUTELY;INTERVAL=30. Runs at least 5 minutes apart.")),
                ("triggers", Schema.array(of: Schema.object([
                    ("repo", Schema.string("owner/name; omit for the cwd's GitHub origin")),
                    ("events", Schema.array(of: Schema.string(), "Any of: \(githubEvents.joined(separator: ", "))")),
                    ("labels", Schema.array(of: Schema.string(), "For *Labeled events the label just added must be one of these; otherwise the item must carry one")),
                    ("authors", Schema.array(of: Schema.string(), "Only items opened by these logins")),
                    ("titleContains", Schema.string()),
                    ("number", Schema.number("One item number only")),
                ], required: ["events"]), "github: 1 to 5 triggers; any one firing starts a run")),
            ], required: ["type"], "When runs start. The prompt says what each run does.")),
            ("destination", Schema.string("newThread (default: one new thread per run, receiving the event) or thisThread (every firing is sent to this thread as a message)")),
            ("workspace", Schema.string("worktree (default: a fresh worktree per run off the default branch) or local (the cwd itself)")),
            ("authorGate", Schema.string("Whose GitHub activity fires: collaborators (default: owners, members, collaborators), contributors, or anyone. Widen only when the user asks.")),
            ("maxConcurrent", Schema.number("Runs at once, 1-10 (default 2), or 0 for no concurrency limit. No limit can increase simultaneous resource usage and model spending; any configured daily run limit still applies.")),
            ("maxPerDay", Schema.number("Runs started per day, 1-200, or 0 for no daily limit (default 20). Does not change maxConcurrent.")),
            ("model", Schema.string("Pin a model for runs; empty string clears (runs use the default)")),
            ("thinking", Schema.string("Pin a thinking level; empty string clears")),
        ]
    }

    /// The `settings` the host takes for a trigger, or nil when the call sets none.
    static func triggerSettings(_ arguments: [String: Any], agentID: String) throws -> [String: Any]? {
        var settings: [String: Any] = [:]
        if let trigger = try optionalObject(arguments, "trigger") {
            // An unknown word is refused: read as a default, it would quietly change when or where runs go.
            _ = try text(trigger, "type")
            switch try optionalWord(trigger, "type", in: ["manual", "schedule", "github"]) {
            case "schedule": settings["trigger"] = ["type": "schedule", "rrule": try optionalString(trigger, "rrule") ?? ""]
            case "github":
                let triggers = try optionalObjects(trigger, "triggers") ?? []
                for github in triggers {
                    for event in try optionalStrings(github, "events") ?? [] where !githubEvents.contains(event) {
                        throw ToolFailure("event must be one of: \(githubEvents.joined(separator: ", ")).")
                    }
                }
                settings["trigger"] = ["type": "github", "triggers": triggers] as [String: Any]
            default: settings["trigger"] = ["type": "manual"]
            }
        }
        switch try optionalWord(arguments, "destination", in: ["newThread", "thisThread"]) {
        case "thisThread": settings["destination"] = ["type": "thread", "agentID": agentID]
        case "newThread": settings["destination"] = ["type": "newThread"]
        default: break
        }
        if let workspace = truthy(try optionalString(arguments, "workspace")) { settings["workspace"] = workspace }
        if let gate = truthy(try optionalString(arguments, "authorGate")) { settings["authorGate"] = gate }
        let concurrent = try optionalNumber(arguments, "maxConcurrent"), perDay = try optionalNumber(arguments, "maxPerDay")
        // Only the limits named: the host keeps the other.
        var limits: [String: Any] = [:]
        if let concurrent { limits["maxConcurrent"] = concurrent }
        if let perDay { limits["maxPerDay"] = perDay }
        if !limits.isEmpty { settings["limits"] = limits }
        if let model = try optionalString(arguments, "model") { settings["model"] = model }
        if let thinking = try optionalString(arguments, "thinking") { settings["thinking"] = thinking }
        return settings.isEmpty ? nil : settings
    }

    /// What replyToCreator adds to a watch agent's prompt.
    static func completionReport(_ prompt: String, creator: String) -> String {
        "\(prompt)\n\nCompletion report: Before stopping, on success, failure, or a blocked watch, call agent_send with agentID \(jsonText(creator)), "
            + "delivery \"report\", and a concise result including relevant links. This is the creator thread, not an agent to find by name. "
            + "Also call notify. If the creator no longer exists or delivery fails, include that in the notification and stop; "
            + "do not retry indefinitely or send to another thread. This requests dispatch, not confirmation that the creator read it."
    }

    /// `id  name  [status]  cwd`, then the trigger's line.
    static func describeAutomation(_ automation: [String: Any]) -> String {
        let status = truthy(automation["agentStatus"]) ?? (automation["agentStatus"] is String ? "" : "stopped")
        return "\(scalarText(automation["id"]))  \(scalarText(automation["name"]))  [\(status)\(automation["enabled"] as? Bool == true ? "" : ", disabled")]  \(scalarText(automation["cwd"]))\(triggerLine(automation))"
    }

    static func triggerLine(_ automation: [String: Any]) -> String {
        let settings = automation["settings"] as? [String: Any]
        guard let trigger = settings?["trigger"] as? [String: Any] else { return "" }
        let type = trigger["type"] as? String
        if type == "manual" { return "" }
        let what: String
        if type == "schedule" {
            what = "schedule \(scalarText(trigger["rrule"]))"
        } else {
            let triggers = (trigger["triggers"] as? [[String: Any]] ?? []).map { github -> String in
                let labels = (github["labels"] as? [Any] ?? []).map { scalarText($0) }
                let events = (github["events"] as? [Any] ?? []).map { scalarText($0) }
                return "\(github["repo"].map { scalarText($0) } ?? "origin"):\(events.joined(separator: "/"))\(labels.isEmpty ? "" : "[\(labels.joined(separator: ","))]")"
            }
            what = "github \(triggers.joined(separator: "; "))"
        }
        var state = ""
        if let status = automation["triggerStatus"] as? [String: Any] {
            let reason = truthy(status["reason"]).map { " (\($0))" } ?? ""
            state = "\(scalarText(status["state"]))\(reason), \((status["pending"] as? [Any])?.count ?? 0) pending, \(numberText(number(status["runsToday"]) ?? 0)) today"
        }
        var cap = ""
        if let limits = settings?["limits"] as? [String: Any] {
            let concurrent = number(limits["maxConcurrent"]) == 0 ? "no concurrency limit" : "\(scalarText(limits["maxConcurrent"])) at once"
            let perDay = number(limits["maxPerDay"]) == 0 ? "no daily limit" : "\(scalarText(limits["maxPerDay"])) a day"
            cap = "\n    limits: \(concurrent), \(perDay)"
        }
        return "\n    trigger: \(what)\(state.isEmpty ? "" : " [\(state)]")\(cap)"
    }
}
