import Foundation
import ShepherdProtocol

/// Registers MCP servers from the host-authorized owning space or a trusted parent project.
/// The canonical extension enforces the checkout binding and project-trust rules.
public enum MCPParentExtension {
    public static func installedPath() throws -> String {
        let directory = ShepherdPaths.supportDirectory()
        return try EmbeddedExtensions.install("shepherd-mcp-parent.ts", at: directory.appendingPathComponent("shepherd-mcp-parent.ts")).path
    }
}
