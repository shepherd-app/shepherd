import Foundation
import ShepherdProtocol

/// Shared resource surface. Only include connected, authorized servers; the revision
/// changes when a server disappears or is replaced. No arbitrary RPC methods on the wire.
struct ThreadMCPResources: Sendable {
    struct Source: Sendable {
        let name: String
        let revision: String
        let exposure: String
        let connection: any ThreadMCPConnection
    }
    let sources: [Source]
    let requiresServer: Bool
    private typealias Failure = LoopMCP.Failure
    private static let list = "list_mcp_resources", templates = "list_mcp_resource_templates", read = "read_mcp_resource"
    var revision: String { "resources:" + sources.map(\.revision).joined(separator: ":") }

    var row: JSONValue? {
        guard let route = ["direct", "codemode", "deferred"].first(where: { exposure in sources.contains { $0.exposure == exposure } }) else { return nil }
        func definition(_ name: String, _ description: String) -> JSONValue {
            let read = name == Self.read
            let props: [String: JSONValue] = [
                "server": .object(["type": .string("string"), "enum": .array(sources.map { .string($0.name) })]),
                read ? "uri" : "cursor": .object(["type": .string("string")]),
            ]
            let required: [String] = read ? ["server", "uri"] : requiresServer ? ["server"] : []
            return .object(["name": .string(name), "original": .string(name), "label": .string(name), "description": .string(description),
                "exposure": .string(route), "annotations": .object(["readOnlyHint": .bool(true)]),
                "inputSchema": .object(["type": .string("object"), "properties": .object(props),
                    "required": .array(required.map(JSONValue.string)), "additionalProperties": .bool(false)])])
        }
        return .object(["revision": .string(revision), "tools": .array([
            definition(Self.list, "List available MCP resources. Specify a server to get one page, then pass its cursor to continue."),
            definition(Self.templates, "List MCP resource URI templates. A cursor continues the named server's listing."),
            definition(Self.read, "Read a resource by server and URI. Use list_mcp_resources to find resource URIs."),
        ])])
    }

    func call(_ name: String, arguments: [String: JSONValue]) async throws -> JSONValue {
        guard !sources.isEmpty, [Self.list, Self.templates, Self.read].contains(name) else { throw Failure("MCP resource tool unavailable.") }
        let target = arguments["server"]?.stringValue
        let selected = sources.filter { target == nil || target == $0.name }
        guard !selected.isEmpty, target != nil || (!requiresServer && arguments["server"] == nil && arguments["cursor"] == nil && name != Self.read) else {
            throw Failure("Name an available MCP resource server.")
        }
        if name == Self.read {
            guard let uri = arguments["uri"]?.stringValue, !uri.isEmpty, !Self.isApp(uri: uri, mime: nil) else { throw Failure("Unsupported MCP resource URI.") }
            return try await read(uri, on: selected[0])
        }
        let field = name == Self.list ? "resources" : "resourceTemplates"
        let method = name == Self.list ? "resources/list" : "resources/templates/list"
        var result: [String: JSONValue] = [:], items = [JSONValue](), budget = LoopMCP.outputLimit
        if let target { result["server"] = .string(target) }
        for source in selected {
            var cursor = arguments["cursor"]?.stringValue, seen = Set<String>()
            repeat {
                try Task.checkCancellation()
                var params: [String: JSONValue] = [:]
                if let cursor { params["cursor"] = .string(cursor) }
                let data = try await source.connection.request(method: method, params: JSONEncoder().encode(params))
                budget -= data.count
                guard budget >= 0 else { throw Failure("The MCP resource listing exceeded the output limit.") }
                let page = try JSONDecoder().decode(JSONValue.self, from: data)
                guard let entries = page[field]?.arrayValue else { throw Failure("Invalid MCP resource listing.") }
                for entry in entries {
                    guard case .object(var object) = entry,
                          let uri = (object["uri"] ?? object["uriTemplate"])?.stringValue,
                          !Self.isApp(uri: uri, mime: object["mimeType"]?.stringValue) else { continue }
                    object["icons"] = nil
                    object["server"] = .string(source.name)
                    items.append(.object(object))
                }
                guard let next = page["nextCursor"]?.stringValue, !next.isEmpty else { break }
                guard seen.count < 1024, seen.insert(next).inserted else { throw Failure("The MCP server repeated a page of resources.") }
                if target != nil { result["nextCursor"] = .string(next); break }
                cursor = next
            } while true
        }
        result[field] = .array(items)
        let json = try JSONEncoder().encode(result)
        guard json.count <= LoopMCP.outputLimit else { throw Failure("The MCP resource listing exceeded the output limit.") }
        return .object(["content": .array([Self.text(String(decoding: json, as: UTF8.self))]), "structuredContent": .object(result)])
    }

    private static func text(_ value: String) -> JSONValue { .object(["type": .string("text"), "text": .string(value)]) }

    private static func isApp(uri: String, mime: String?) -> Bool {
        let type = (mime ?? "").lowercased().filter { !$0.isWhitespace && $0 != "\"" }
        return uri.lowercased().hasPrefix("ui://") || (type.hasPrefix("text/html;") && type.contains("profile=mcp-app"))
    }

    private func read(_ uri: String, on source: Source) async throws -> JSONValue {
        let data = try await source.connection.request(method: "resources/read", params: JSONEncoder().encode(["uri": uri]))
        let reply = try JSONDecoder().decode(JSONValue.self, from: data)
        guard let contents = reply["contents"]?.arrayValue else { throw Failure("Invalid MCP resource reply.") }
        var blocks = [JSONValue](), safe = [JSONValue]()
        for item in contents {
            let mime = item["mimeType"]?.stringValue ?? "application/octet-stream"
            guard !Self.isApp(uri: item["uri"]?.stringValue ?? uri, mime: mime) else { continue }
            if let text = item["text"]?.stringValue { blocks.append(Self.text(text)) }
            else if let blob = item["blob"]?.stringValue, let bytes = Data(base64Encoded: blob) {
                if mime.hasPrefix("image/") {
                    blocks.append(.object(["type": .string("image"), "data": .string(blob), "mimeType": .string(mime)]))
                } else {
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("shepherd-resource-" + UUID().uuidString)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                    let file = folder.appendingPathComponent("resource")
                    try bytes.write(to: file, options: .withoutOverwriting)
                    blocks.append(Self.text("Binary MCP resource saved to \(file.path)"))
                }
            } else { throw Failure("Invalid MCP resource contents.") }
            safe.append(item)
        }
        guard !safe.isEmpty else { throw Failure("No supported MCP resource content.") }
        return .object(["content": .array(blocks), "structuredContent": .object([
            "server": .string(source.name), "uri": .string(uri), "contents": .array(safe)])])
    }
}
