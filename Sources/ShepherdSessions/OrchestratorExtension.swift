import Foundation
import ShepherdProtocol

/// Installs the extension an Orchestrator's own thread loads: its tools and its way of working. Nothing else about the thread
/// differs. An assigned worker loads only its consultation tool.
public enum OrchestratorExtension {
    public static let environmentKey = "SHEPHERD_ORCHESTRATOR"
    private static let entry = "shepherd-orchestrator.ts", specName = "shepherd-orchestrator.json"

    public static func installedPath() throws -> String {
        try installedPath(in: ShepherdPaths.supportDirectory(), snapshot: EmbeddedExtensions.snapshot)
    }

    static func installedPath(in directory: URL, snapshot: EmbeddedExtensions.Snapshot) throws -> String {
        // What it reads goes first, so a pi starting now never finds the entry without them.
        for name in ["shepherd-lines.mjs", specName] { try snapshot.install(name, at: directory.appendingPathComponent(name)) }
        return try snapshot.install(entry, at: directory.appendingPathComponent(entry)).path
    }

    struct Spec {
        struct Tool { let name: String, call: String, description: String, parameters: String }
        let instructions: String
        let tools: [Tool]
        let worker: Tool
    }

    /// The one source of the tools and instructions, shared by pi and every other harness.
    static let spec: Spec = {
        guard let root = try? JSONSerialization.jsonObject(with: EmbeddedExtensions.data(specName)) as? [String: Any],
              let lines = root["instructions"] as? [String], let tools = root["tools"] as? [[String: Any]] else {
            preconditionFailure("Extensions/\(specName) is not readable")
        }
        func read(_ tool: [String: Any]) -> Spec.Tool {
            guard let name = tool["name"] as? String, let call = tool["call"] as? String, let description = tool["description"] as? String,
                  let parameters = tool["parameters"] as? [String: Any] else { preconditionFailure("Extensions/\(specName) has an incomplete tool") }
            return .init(name: name, call: call, description: description, parameters: ShepherdTools.jsonText(parameters))
        }
        guard let worker = root["worker"] as? [String: Any] else { preconditionFailure("Missing worker tool") }
        return Spec(instructions: lines.joined(separator: "\n"), tools: tools.map(read), worker: read(worker))
    }()
}
