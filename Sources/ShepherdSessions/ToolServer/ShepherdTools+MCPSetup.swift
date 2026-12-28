import Foundation

extension ShepherdTools {
    /// An interactive thread can ask Shepherd's app to open its normal MCP add sheet with a bounded draft.
    static let mcpSetup = ShepherdTool(
        name: "mcp_setup",
        description: "Ask Shepherd to open its existing Add MCP server flow with a reviewable draft. Choose global or your owning space. "
            + "Provide either a remote HTTP(S) URL or a local command with argv. The user sees the exact scope and server, may edit it, "
            + "then saves or cancels. This proposal never writes config, probes a URL, or starts a command. No headers, credentials, "
            + "environment values, config paths, or raw JSON are accepted.",
        parameters: #"{"type":"object","additionalProperties":false,"properties":{"name":{"type":"string","maxLength":64,"description":"Server name, letters/digits/hyphen/underscore, up to 64 bytes"},"destination":{"type":"string","enum":["global","owning_space"],"description":"Global MCP settings or the space that owns this thread"},"url":{"type":"string","maxLength":2048,"description":"Remote HTTP(S) MCP URL without embedded credentials, query or fragment; use this or command"},"command":{"type":"string","maxLength":1024,"description":"Local executable command; use this or url"},"args":{"type":"array","items":{"type":"string","maxLength":8192},"maxItems":64,"description":"Arguments for the local command (8,192 UTF-8 bytes total)"}},"required":["name","destination"]}"#
    ) { arguments, host in
        let name = try string(arguments, "name")
        let destination = try string(arguments, "destination")
        guard destination == "global" || destination == "owning_space" else {
            throw ToolFailure("destination must be global or owning_space.")
        }
        let url = arguments["url"] as? String
        let command = arguments["command"] as? String
        let rawArgs: [Any]
        if let value = arguments["args"] {
            guard let values = value as? [Any], values.allSatisfy({ $0 is String }) else {
                throw ToolFailure("args must be an array of strings.")
            }
            rawArgs = values
        } else { rawArgs = [] }
        var request: [String: Any] = [
            "name": name,
            "destination": destination,
            "args": rawArgs,
        ]
        if let url { request["url"] = url }
        if let command { request["command"] = command }
        let reply = try host.request(payload("mcpSetup", ["request": request]), timeout: 330,
                                     timeoutMessage: "MCP setup review timed out", codedResultsFail: false)
        guard reply["type"] as? String == "mcpSetup", let outcome = reply["outcome"] as? String else {
            throw ToolFailure("Shepherd returned an unexpected MCP setup response.")
        }
        let scope = reply["scope"] as? [String: Any] ?? [:]
        let scopeText: String
        if scope["kind"] as? String == "global" {
            scopeText = "Global MCP servers on This Mac"
        } else if scope["kind"] as? String == "space" {
            let space = (scope["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "the owning space"
            scopeText = "space \(space) on This Mac"
        } else {
            throw ToolFailure("Shepherd returned an invalid MCP setup scope.")
        }
        return switch outcome {
        case "dismissed", "cancelled": "The user dismissed MCP setup; nothing was saved."
        case "timedOut": "MCP setup review timed out; nothing was saved."
        case "needsSignIn": "Saved in \(scopeText). Sign-in is needed; live discovery and a first call are not verified."
        case "saved": "Saved in \(scopeText). This tool did not confirm a live refresh; discovery and a first call are not verified."
        case "refreshPending": "Saved in \(scopeText). Live refresh is pending; discovery and a first call are not verified for this thread."
        case "ready": "Verified ready in \(scopeText)."
        default: throw ToolFailure("Shepherd returned an unknown MCP setup status.")
        }
    }
}
