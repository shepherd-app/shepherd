import Foundation

/// A tool call as agy has described it so far.
struct AntigravityTool {
    var title: String?
    var kind: String?
    var status: String?
    var content: [AntigravityFrame] = []
    var locations: [AntigravityFrame] = []
    var input: Any?
    var output: Any?
    var started = false

    mutating func merge(_ update: AntigravityFrame) {
        title = update["title"] as? String ?? title
        kind = update["kind"] as? String ?? kind
        status = update["status"] as? String ?? status
        // Each of these replaces what came before.
        content = update["content"] as? [AntigravityFrame] ?? content
        locations = update["locations"] as? [AntigravityFrame] ?? locations
        input = update.given("rawInput") ?? input
        output = update.given("rawOutput") ?? output
    }

    /// An MCP server's tool, which agy runs through a tool of its own that says which one.
    private var served: (server: String, tool: String, arguments: AntigravityFrame)? {
        guard let fields = input as? AntigravityFrame, let server = fields["ServerName"] as? String, !server.isEmpty,
              let tool = fields["ToolName"] as? String, !tool.isEmpty else { return nil }
        return (server, tool, fields["Arguments"] as? AntigravityFrame ?? [:])
    }

    /// Shepherd's row name, so a read, an edit, a command, a search and an MCP tool look as any thread's do.
    var name: String {
        if let served { return served.server == "shepherd" ? served.tool : "mcp__\(served.server)__\(served.tool)" }
        return switch kind {
        case "read": "read"
        case "edit": "edit"
        case "execute": "bash"
        case "search": "grep"
        default: title ?? kind ?? "tool"
        }
    }

    private func word(_ keys: [String]) -> String? {
        guard let fields = input as? AntigravityFrame else { return nil }
        return keys.lazy.compactMap { fields[$0] as? String }.first { !$0.isEmpty }
    }

    var diffs: [AntigravityFrame] { content.filter { $0["type"] as? String == "diff" } }

    var path: String? {
        locations.first?["path"] as? String ?? diffs.first?["path"] as? String
            ?? word(["path", "file_path", "AbsolutePath", "TargetFile", "filePath"])
    }

    var command: String? { word(["command", "CommandLine", "cmd"]) }

    var arguments: AntigravityFrame {
        if let served { return served.arguments }
        var result = input as? AntigravityFrame ?? [:]
        if let input, !(input is AntigravityFrame) { result["input"] = input }
        if let path { result["path"] = path }
        if let command { result["command"] = command }
        let edits = diffs.compactMap { diff -> AntigravityFrame? in
            guard let new = diff["newText"] as? String else { return nil }
            return ["oldText": diff["oldText"] as? String ?? "", "newText": new]
        }
        if edits.count == 1 { result.merge(edits[0]) { _, new in new } }
        else if !edits.isEmpty { result["edits"] = edits }
        return result
    }

    var text: String {
        let words = content.compactMap { item -> String? in
            guard item["type"] as? String == "content", let block = item["content"] as? AntigravityFrame else { return nil }
            return block["text"] as? String
        }.joined(separator: "\n")
        // Only the end of a long output is kept.
        return String((words.isEmpty ? output as? String ?? "" : words).suffix(64 << 10))
    }

    /// Enough to show a row: a call still pending that names nothing waits for the update that does.
    var described: Bool { !arguments.isEmpty || (status != nil && status != "pending") }
    var ended: Bool { status == "completed" || status == "failed" }
}

extension AntigravityBridge {
    func event(_ update: AntigravityFrame) throws {
        let kind = update["sessionUpdate"] as? String
        // Nothing said while the conversation is being opened is new, but usage and choices are current.
        switch kind {
        case "usage_update": return try usage(update)
        case "config_option_update":
            configOptions = update.given("configOptions") ?? configOptions
            return
        default: break
        }
        guard ready else { return }
        switch kind {
        case "agent_message_chunk": try words("text", update)
        case "agent_thought_chunk": try words("thinking", update)
        case "tool_call", "tool_call_update": try toolCall(update)
        default: break
        }
    }

    private func usage(_ update: AntigravityFrame) throws {
        guard let used = update["used"] as? Int else { return }
        var usage: AntigravityFrame = ["tokens": used]
        if let window = update["size"] as? Int, window > 0 {
            usage["contextWindow"] = window
            usage["percent"] = Double(used) * 100 / Double(window)
        }
        stats["contextUsage"] = usage
        if let cost = update["cost"] as? AntigravityFrame, cost["currency"] as? String == "USD" { stats["cost"] = cost["amount"] }
        try host(["type": "session_stats_changed"])
    }

    /// The agent has started on the oldest prompt, so it holds what went with it.
    private func produced() throws { try delivered(0) }

    private func words(_ kind: String, _ update: AntigravityFrame) throws {
        guard let content = update["content"] as? AntigravityFrame, let text = content["text"] as? String, !text.isEmpty else { return }
        try produced()
        let messageID = update["messageId"] as? String
        if let chunk, chunk.kind != kind || chunk.messageID != messageID { try flush() }
        if chunk == nil {
            chunk = (kind, messageID, "")
            try host(["type": "message_start", "message": assistant([])])
        }
        chunk?.text += text
        let delta: AntigravityFrame = ["type": kind == "text" ? "text_delta" : "thinking_delta", "contentIndex": 0, "delta": text]
        try host(["type": "message_update", "assistantMessageEvent": delta])
        // Work that woke agy outside a prompt has no end to close its words.
        chunkDeadline = running ? nil : now().advanced(by: .milliseconds(500))
    }

    /// Saves the words or thought under way.
    func flush() throws {
        chunkDeadline = nil
        guard let chunk else { return }
        self.chunk = nil
        try finish(assistant([["type": chunk.kind, chunk.kind: chunk.text]]))
    }

    func toolCall(_ update: AntigravityFrame) throws {
        guard let id = update["toolCallId"] as? String else { return }
        try produced()
        var tool = tools[id] ?? AntigravityTool()
        let wasEnded = tool.ended
        tool.merge(update)
        tools[id] = tool
        // A call reported again after its end has nothing more to show.
        if wasEnded { return }
        if !tool.started {
            guard tool.described else { return }
            try start(id)
        } else if !tool.ended {
            try host(["type": "tool_execution_update", "toolName": tool.name, "toolCallId": id, "args": tool.arguments,
                      "partialResult": ["content": [["type": "text", "text": tool.text]]]])
        }
        if tool.ended { try end(id, failed: tool.status == "failed") }
    }

    private func call(_ id: String, _ tool: AntigravityTool) -> AntigravityFrame {
        assistant([["type": "toolCall", "name": tool.name, "id": id, "arguments": tool.arguments]], stop: "toolUse")
    }

    private func result(_ id: String, _ tool: AntigravityTool, failed: Bool) -> AntigravityFrame {
        ["role": "toolResult", "toolName": tool.name, "toolCallId": id, "isError": failed,
         "content": [["type": "text", "text": tool.text]], "timestamp": timestamp()]
    }

    private func start(_ id: String) throws {
        guard var tool = tools[id] else { return }
        try flush()
        tool.started = true
        tools[id] = tool
        // Its message is announced when it is saved (`end`): the host matches the two by their time.
        try host(["type": "tool_execution_start", "toolName": tool.name, "toolCallId": id, "args": tool.arguments])
    }

    private func end(_ id: String, failed: Bool) throws {
        guard let tool = tools[id], tool.started else { return }
        // Words said while it ran are a message of their own, before the call's.
        try flush()
        // Saved now, with everything agy came to say about the call.
        try finish(call(id, tool))
        try host(["type": "tool_execution_end", "toolName": tool.name, "toolCallId": id,
                  "result": ["content": [["type": "text", "text": tool.text]]], "isError": failed])
        try finish(result(id, tool, failed: failed))
    }

    /// Ends the rows a turn left open.
    func closeTools() throws {
        for id in tools.keys.sorted() where tools[id]?.ended == false {
            if tools[id]?.started == false { try start(id) }
            tools[id]?.status = "failed"
            try end(id, failed: true)
        }
    }

    /// The process is ending: the words and calls still under way go to Shepherd's copy alone, as the host may be gone.
    func saveUnfinished() {
        if let chunk { try? history.append(assistant([["type": chunk.kind, chunk.kind: chunk.text]])) }
        chunk = nil
        for (id, tool) in tools.sorted(by: { $0.key < $1.key }) where tool.started && !tool.ended {
            try? history.append(call(id, tool))
            try? history.append(result(id, tool, failed: true))
        }
        tools.removeAll()
    }
}
