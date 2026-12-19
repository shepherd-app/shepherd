import Foundation

extension ShepherdTools {
    // A Goal loop works toward a goal in cycles (Suggest, Solutions, Pick, Build, Reflect), each step its own thread; a Run loop
    // starts one thread per event, as automations always have. Shepherd validates everything; a nil field keeps the saved value.
    // A loop's step thread (`SHEPHERD_LOOP_STEP`) is an automation agent: it gets only its own step's tools. (`shepherd-panes.ts`.)
    static func loops(_ context: Context) -> [ShepherdTool] {
        let loopProperty = Schema.string("Loop id from loop_list")
        let byLoop = Schema.object([("loopID", loopProperty)], required: ["loopID"])
        let inStep = !context.loopStep.isEmpty
        var tools: [ShepherdTool] = []

        @Sendable func ask(_ type: String, _ host: HostSocket, _ fields: [String: Any?] = [:]) throws -> String {
            replyText(try host.request(payload(type, fields)))
        }

        // loop_signal: any thread, a run loop's too (a watcher that saw something wakes a goal loop), never a step's.
        if !inStep {
            tools.append(ShepherdTool(
                name: "loop_signal",
                description: "Drop a signal (a bug report, a log excerpt, a note) in a goal loop's inbox; its next Suggest step reads it as data. "
                    + "A loop that starts on signals starts a cycle for it.",
                parameters: Schema.object([("loopID", loopProperty), ("text", Schema.string()), ("name", Schema.string("A short name for the signal"))], required: ["loopID", "text"])
            ) { arguments, host in
                try ask("loopSignal", host, ["automationID": try string(arguments, "loopID"), "name": try optionalString(arguments, "name"), "text": try text(arguments, "text")])
            })
        }

        if !context.automation {
            tools.append(ShepherdTool(
                name: "loop_list",
                description: "List the user's Shepherd loops: id, name, run or goal loop, on or off, and a goal loop's current cycle.",
                parameters: Schema.object([])
            ) { _, host in try ask("loopList", host) })

            tools.append(ShepherdTool(
                name: "loop_create",
                description: "Create a Shepherd loop. Without goal fields it is a run loop: each trigger firing starts one thread with the prompt "
                    + "(the same as automation_create with a trigger). With a goal it is a goal loop: each firing starts a cycle in which separate "
                    + "threads suggest what to do, offer options, wait for the user's pick, build a pull request (never merged by the loop) and "
                    + "reflect after it merges. The prompt is the brief every step gets. A goal loop needs a trigger (schedule, github), a metric or onSignal. "
                    + "It reads and acts on any service through its MCP servers (mcpServers, sources), and its steps get only those servers.",
                parameters: Schema.object([
                    ("name", Schema.string("Short sidebar title")),
                    ("prompt", Schema.string("What each run or step works from")),
                    ("cwd", Schema.string("Absolute folder the loop works in")),
                    ("enabled", Schema.boolean("Default true")),
                ] + triggerProperties + loopProperties, required: ["name", "prompt", "cwd"])
            ) { arguments, host in
                try ask("createLoop", host, [
                    "name": try text(arguments, "name"), "prompt": try text(arguments, "prompt"), "cwd": try text(arguments, "cwd"),
                    "enabled": try optionalBool(arguments, "enabled") != false, "settings": try loopSettings(arguments, agentID: host.agentID),
                ])
            })

            tools.append(ShepherdTool(
                name: "loop_update",
                description: "Update a Shepherd loop's name, prompt, cwd, on/off, triggers or goal section. Omitted fields keep their value.",
                parameters: Schema.object([
                    ("loopID", loopProperty), ("name", Schema.string()), ("prompt", Schema.string()), ("cwd", Schema.string()), ("enabled", Schema.boolean()),
                ] + triggerProperties + loopProperties, required: ["loopID"])
            ) { arguments, host in
                try ask("updateLoop", host, [
                    "automationID": try string(arguments, "loopID"), "name": try optionalString(arguments, "name"),
                    "prompt": try optionalString(arguments, "prompt"), "cwd": try optionalString(arguments, "cwd"),
                    "enabled": try optionalBool(arguments, "enabled"), "settings": try loopSettings(arguments, agentID: host.agentID),
                ])
            })

            for (name, type, words, done) in [
                ("loop_delete", "deleteAutomation", "Delete a Shepherd loop and stop its running thread.", "deleted"),
                ("loop_start", "startAutomation", "Run a Shepherd loop now: one run, or a new cycle of a goal loop (refused while one is still before Pick).", "started"),
                ("loop_stop", "stopAutomation", "Stop a Shepherd loop: a watcher's thread stops; a loop with triggers pauses them.", "stopped"),
            ] {
                tools.append(ShepherdTool(name: name, description: words, parameters: byLoop) { arguments, host in
                    let id = try string(arguments, "loopID")
                    _ = try host.request(payload(type, ["automationID": id]))
                    return "\(done) loop \(id)"
                })
            }

            for (name, paused) in [("loop_pause", true), ("loop_resume", false)] {
                tools.append(ShepherdTool(
                    name: name,
                    description: paused ? "Pause a loop's triggers; nothing fires until it resumes." : "Resume a paused loop's triggers; only what happens from now on fires.",
                    parameters: byLoop
                ) { arguments, host in
                    let id = try string(arguments, "loopID")
                    _ = try host.request(payload("updateLoop", ["automationID": id, "paused": paused]))
                    return "\(paused ? "paused" : "resumed") loop \(id)"
                })
            }

            tools.append(ShepherdTool(
                name: "loop_pick",
                description: "Answer a goal loop cycle's Pick for the user, only when they told you which: an optionID from loop_read, or their own words in text. "
                    + "Pass the cycle's id and revision from loop_read; a cycle that changed since is refused.",
                parameters: Schema.object([
                    ("loopID", loopProperty), ("cycleID", Schema.string()), ("revision", Schema.number()),
                    ("optionID", Schema.string()), ("text", Schema.string("What to build, in the user's words")),
                ], required: ["loopID", "cycleID", "revision"])
            ) { arguments, host in
                try ask("loopPick", host, [
                    "automationID": try string(arguments, "loopID"), "cycleID": try text(arguments, "cycleID"),
                    "revision": try requiredNumber(arguments, "revision"),
                    "optionID": try optionalString(arguments, "optionID"), "text": try optionalString(arguments, "text"),
                ])
            })
        }

        // loop_read: any thread, and every step thread for its own loop.
        if !context.automation || inStep {
            let stepLoop = context.loopID
            tools.append(ShepherdTool(
                name: "loop_read",
                description: "Read a Shepherd loop: its goal, metric and trend, current cycle (suggestions, options, what a pick needs), open pull requests, and its journal digest.",
                parameters: Schema.object([("loopID", inStep ? Schema.string("Default: this thread's own loop") : loopProperty)], required: inStep ? [] : ["loopID"])
            ) { arguments, host in
                let id = try optionalString(arguments, "loopID") ?? stepLoop
                if !inStep && id.isEmpty { throw ToolFailure("loopID is required.") }
                return try ask("loopRead", host, ["automationID": id])
            })
        }

        // A step thread's report ends its step; only the host knows which cycle, and hears only this thread.
        if inStep {
            tools.append(ShepherdTool(
                name: "loop_note",
                description: "Add a short note to this loop's journal for later cycles (something worth remembering that isn't your report).",
                parameters: Schema.object([("text", Schema.string())], required: ["text"])
            ) { arguments, host in try ask("loopNote", host, ["text": try text(arguments, "text")]) })
        }
        if context.loopStep == "suggest" {
            tools.append(ShepherdTool(
                name: "loop_suggest",
                description: "End the Suggest step: report 0 to 3 suggestions, the most valuable first. No suggestions means nothing is worth doing this cycle.",
                parameters: Schema.object([("suggestions", Schema.array(of: Schema.object([
                    ("title", Schema.string()),
                    ("evidence", Schema.array(of: Schema.string(), "Links or short quotes")),
                    ("impact", Schema.string("The expected effect on the goal")),
                    ("confidence", Schema.string("low, medium or high")),
                ], required: ["title"]), maxItems: 3))], required: ["suggestions"])
            ) { arguments, host in
                guard let suggestions = try optionalObjects(arguments, "suggestions"), suggestions.count <= 3 else {
                    throw ToolFailure("suggestions is required, with at most 3 items.")
                }
                return try ask("loopSuggest", host, ["suggestions": try suggestions.enumerated().map { index, suggestion -> [String: Any] in
                    ["id": "s\(index + 1)", "title": try text(suggestion, "title"), "evidence": try optionalStrings(suggestion, "evidence") ?? [],
                     "impact": try optionalString(suggestion, "impact") ?? "", "confidence": try optionalString(suggestion, "confidence") ?? "medium"]
                }])
            })
        }
        if context.loopStep == "solutions" {
            tools.append(ShepherdTool(
                name: "loop_options",
                description: "End the Solutions step: report 2 or 3 options for the suggestion, exactly one recommended.",
                parameters: Schema.object([("options", Schema.array(of: Schema.object([
                    ("title", Schema.string()), ("summary", Schema.string()),
                    ("pros", Schema.array(of: Schema.string())), ("cons", Schema.array(of: Schema.string())),
                    ("scope", Schema.string("Files and size")), ("risk", Schema.string()),
                    ("expect", Schema.string("What it should do to the goal or metric")),
                    ("designRef", Schema.string("A mockup design's name, for an option that changes UI")),
                    ("recommended", Schema.boolean()),
                ], required: ["title", "summary"]), minItems: 2, maxItems: 3))], required: ["options"])
            ) { arguments, host in
                guard let options = try optionalObjects(arguments, "options"), (2...3).contains(options.count) else {
                    throw ToolFailure("options is required, with 2 or 3 items.")
                }
                return try ask("loopOptions", host, ["options": try options.enumerated().map { index, option -> [String: Any] in
                    var row: [String: Any] = [
                        "id": "o\(index + 1)", "suggestionID": "", "letter": "",
                        "title": try text(option, "title"), "summary": try text(option, "summary"),
                        "pros": try optionalStrings(option, "pros") ?? [], "cons": try optionalStrings(option, "cons") ?? [],
                        "scope": try optionalString(option, "scope") ?? "", "risk": try optionalString(option, "risk") ?? "",
                        "expect": try optionalString(option, "expect") ?? "",
                    ]
                    if let designRef = truthy(try optionalString(option, "designRef")) { row["designRef"] = designRef }
                    row["recommended"] = try optionalBool(option, "recommended") == true
                    return row
                }])
            })
        }
        if context.loopStep == "reflect" {
            tools.append(ShepherdTool(
                name: "loop_reflect",
                description: "End the Reflect step: the outcome, one paragraph the loop should remember, and whether the goal is met.",
                parameters: Schema.object([
                    ("outcome", Schema.string("helped, noChange, hurt or rejected")),
                    ("lesson", Schema.string("One paragraph for later cycles")),
                    ("goalMet", Schema.boolean()),
                    ("before", Schema.number("The metric before the change")),
                    ("after", Schema.number("The metric after it")),
                ], required: ["outcome", "lesson", "goalMet"])
            ) { arguments, host in
                guard let goalMet = try optionalBool(arguments, "goalMet") else { throw ToolFailure("goalMet is required.") }
                let reflection: [String: Any?] = ["outcome": try text(arguments, "outcome"), "lesson": try text(arguments, "lesson"), "goalMet": goalMet,
                                                  "before": try optionalNumber(arguments, "before"), "after": try optionalNumber(arguments, "after")]
                return try ask("loopReflect", host, ["reflection": reflection.compactMapValues { $0 }])
            })
            tools.append(ShepherdTool(
                name: "loop_metric",
                description: "Report the loop's metric as you measured it (only for a metric Shepherd can't read itself).",
                parameters: Schema.object([("value", Schema.number())], required: ["value"])
            ) { arguments, host in try ask("loopMetric", host, ["value": try requiredNumber(arguments, "value")]) })
        }
        return tools
    }

    /// The goal-loop fields of loop_create and loop_update.
    static var loopProperties: [(String, String)] {
        return [
            ("goal", Schema.string("Makes it a goal loop: the outcome in one or two sentences. Passing it (or any goal-loop field) replaces the loop's whole goal section; omit them all to keep it.")),
            ("metric", Schema.object([
                ("source", Schema.string("command (prints a number or {\"value\": n}), ci (a GitHub Actions workflow), githubCount (a search's count), mcp (a tool of one of the loop's MCP servers, called by Shepherd) or agent (Reflect measures it)")),
                ("command", Schema.string()), ("workflow", Schema.string()),
                ("server", Schema.string("mcp: the MCP server")), ("tool", Schema.string("mcp: its tool")),
                ("arguments", Schema.object([], "mcp: the tool's arguments", open: true)),
                ("path", Schema.string("mcp: dot path to the number in its JSON result (a list there counts its items); default: the last number it answers")),
                ("measure", Schema.string("ci: passRate (default) or medianDuration")),
                ("runs", Schema.number("ci: over the last N runs (default 20)")),
                ("query", Schema.string("githubCount: a GitHub search, e.g. is:issue is:open label:bug")),
                ("description", Schema.string("agent: what to measure and how")),
                ("unit", Schema.string()), ("better", Schema.string("lower (default) or higher")),
                ("target", Schema.number()), ("intervalMinutes", Schema.number("Minutes between readings, at least 5 (default 60)")),
            ], required: ["source", "target"], "A goal loop's measured value")),
            ("buildWithoutAsking", Schema.boolean("Build the recommended option without waiting for a pick (default false). Only when the user asked.")),
            ("exploreAll", Schema.boolean("Solve every suggestion, not just the top one (default false; costs more threads)")),
            ("mcpServers", Schema.array(of: Schema.string(), "The MCP servers the loop reads and acts on: its step threads get only these")),
            ("sources", Schema.array(of: Schema.object([
                ("server", Schema.string()), ("tool", Schema.string("A search or list tool")),
                ("arguments", Schema.object([], "Its arguments; \"{{since}}\" (ISO 8601) and \"{{sinceUnix}}\" become the time of the previous poll", open: true)),
                ("items", Schema.string("Dot path to the list of items in its JSON result (default: the first list)")),
                ("id", Schema.string("Dot path in an item to its stable id (default id)")),
                ("intervalMinutes", Schema.number("Minutes between polls, at least 1 (default 5)")),
            ], required: ["server", "tool"]), "MCP tools Shepherd polls for new items (messages, issues): each new one lands in the loop's inbox")),
            ("onSignal", Schema.boolean("Start a cycle for each signal or batch of new source items (default false: they wait for the next cycle)")),
            ("stepModels", Schema.object(["suggest", "solutions", "build", "reflect"].map { step in
                (step, Schema.object([("model", Schema.string()), ("thinking", Schema.string())]))
            }, "A model (and thinking level) per step over the loop's own, e.g. a cheap one for suggest")),
            ("writes", Schema.object([
                ("steps", Schema.array(of: Schema.string(), "Steps where write tools may run (default build, reflect: after Pick)")),
                ("tools", Schema.array(of: Schema.string(), "Write tools as server/tool patterns, e.g. chat/post_*; default: every tool its server doesn't mark read-only")),
            ])),
            ("onSlip", Schema.boolean("Start a cycle when the metric misses its target (default true with a metric)")),
            ("continues", Schema.boolean("Start the next cycle when one ends, up to cyclesPerDay (default false)")),
            ("cyclesPerDay", Schema.number("Cycles a day, 1-200 (default 6)")),
        ]
    }

    /// The `settings` the host takes for a loop: its trigger settings and its goal section. A goal-loop field replaces the
    /// whole goal section; the host validates it.
    static func loopSettings(_ arguments: [String: Any], agentID: String) throws -> [String: Any]? {
        var settings = try triggerSettings(arguments, agentID: agentID) ?? [:]
        let goalFields = ["goal", "metric", "buildWithoutAsking", "exploreAll", "mcpServers", "onSlip", "continues", "cyclesPerDay",
                          "sources", "onSignal", "stepModels", "writes"]
        if goalFields.contains(where: { present(arguments, $0) != nil }) {
            var loop: [String: Any] = ["goal": try optionalString(arguments, "goal") ?? ""]
            let metric = try optionalObject(arguments, "metric")
            var servers = try optionalStrings(arguments, "mcpServers") ?? []
            func named(_ server: String) { if !server.isEmpty && !servers.contains(server) { servers.append(server) } }
            if let metric {
                loop["metric"] = try metricSettings(metric)
                loop["doneCheck"] = ["type": "metric"]
                loop["afterDone"] = "keepWatching"
            }
            if let explicit = try optionalBool(arguments, "buildWithoutAsking") { loop["pick"] = explicit ? "recommended" : "ask" }
            if let all = try optionalBool(arguments, "exploreAll") { loop["explore"] = all ? "all" : "top" }
            if metric?["source"] as? String == "mcp" { named(try optionalString(metric ?? [:], "server") ?? "") }
            if let sources = try optionalObjects(arguments, "sources") {
                // Signals are GitHub's by default; sources replace that only with GitHub named too.
                var signals: [[String: Any]] = [["type": "github", "github": [String: Any]()]]
                for source in sources {
                    let server = try text(source, "server")
                    named(server)
                    var mcp: [String: Any] = [
                        "call": ["server": server, "tool": try text(source, "tool"), "arguments": jsonText(try optionalObject(source, "arguments") ?? [:])],
                        "id": try optionalString(source, "id") ?? "id",
                        "intervalSeconds": scriptRound((try optionalNumeric(source, "intervalMinutes") ?? 5) * 60),
                    ]
                    if let items = truthy(try optionalString(source, "items")) { mcp["items"] = items }
                    signals.append(["type": "mcp", "mcp": mcp])
                }
                loop["signals"] = signals
            }
            if !servers.isEmpty { loop["mcpServers"] = servers }
            if let onSignal = try optionalBool(arguments, "onSignal") { loop["onSignal"] = onSignal }
            if let stepModels = try optionalObject(arguments, "stepModels") { loop["stepModels"] = stepModels }
            if let writes = try optionalObject(arguments, "writes") {
                loop["writes"] = ["steps": try optionalStrings(writes, "steps") ?? ["build", "reflect"], "tools": try optionalStrings(writes, "tools") ?? []] as [String: Any]
            }
            loop["onSlip"] = try optionalBool(arguments, "onSlip") ?? (metric != nil)
            if let continues = try optionalBool(arguments, "continues") { loop["continues"] = continues }
            if let perDay = try optionalNumber(arguments, "cyclesPerDay") { loop["budget"] = ["cyclesPerDay": perDay] }
            settings["loop"] = loop
        }
        return settings.isEmpty ? nil : settings
    }

    /// A number argument as a Double, nil when left out.
    private static func optionalNumeric(_ arguments: [String: Any], _ key: String) throws -> Double? {
        try optionalNumber(arguments, key).flatMap { number($0) }
    }

    private static func metricSettings(_ metric: [String: Any]) throws -> [String: Any] {
        let source: [String: Any]
        switch try text(metric, "source") {
        case "ci":
            source = ["type": "ci", "workflow": try optionalString(metric, "workflow") ?? "", "measure": try optionalString(metric, "measure") ?? "passRate",
                      "runs": try optionalNumber(metric, "runs") ?? 20]
        case "githubCount":
            source = ["type": "githubCount", "query": try optionalString(metric, "query") ?? ""]
        case "agent":
            source = ["type": "agent", "description": try optionalString(metric, "description") ?? ""]
        case "mcp":
            var mcp: [String: Any] = ["type": "mcp", "call": [
                "server": try optionalString(metric, "server") ?? "", "tool": try optionalString(metric, "tool") ?? "",
                "arguments": jsonText(try optionalObject(metric, "arguments") ?? [:]),
            ]]
            if let path = truthy(try optionalString(metric, "path")) { mcp["path"] = path }
            source = mcp
        default:
            source = ["type": "command", "command": try optionalString(metric, "command") ?? ""]
        }
        return ["source": source, "unit": try optionalString(metric, "unit") ?? "", "better": try optionalString(metric, "better") ?? "lower",
                "target": try requiredNumber(metric, "target"),
                "intervalSeconds": scriptRound((try optionalNumeric(metric, "intervalMinutes") ?? 60) * 60)]
    }
}
