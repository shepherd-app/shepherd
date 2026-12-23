import Foundation
import ShepherdProtocol

/// Installs the publisher of Shepherd-owned child runs as setAgentChildren messages.
public enum SubagentsExtension {
    public static func installedPath() throws -> String {
        let url = ShepherdPaths.supportDirectory().appendingPathComponent("shepherd-subagents.ts")
        return try EmbeddedExtensions.install("shepherd-subagents.ts", at: url).path
    }
}
