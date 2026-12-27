import Foundation
import ShepherdSessions
import ShepherdProtocol

/// The one piece of MCP that runs in an agent's pi: registers the servers of a repo's `.mcp.json`
/// with pi's own MCP while Settings ▸ MCP servers ▸ Also use a repo's .mcp.json is on.
/// pi reads `.shepherd/mcp.json` only in a project it trusts; a project's `.pi/mcp.json` is standalone pi's.
enum MCPProjectExtension {
    static func installedPath() throws -> String {
        try EmbeddedExtensions.install("shepherd-mcp-project.ts",
                                       at: ShepherdPaths.supportDirectory().appendingPathComponent("shepherd-mcp-project.ts")).path
    }
}
