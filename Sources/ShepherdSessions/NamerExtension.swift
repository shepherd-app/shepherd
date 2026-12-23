import Foundation
import ShepherdProtocol

/// Installs the per-session pi extension that proposes a short title for an
/// agent from its opening prompt and first reply, and reports it over the extension socket.
/// Only passed to agents whose name is still provisional.
public enum NamerExtension {
    public static func installedPath() throws -> String {
        let directory = ShepherdPaths.supportDirectory()
        try EmbeddedExtensions.install("shepherd-lines.mjs", at: directory.appendingPathComponent("shepherd-lines.mjs"))
        return try EmbeddedExtensions.install("shepherd-namer.ts", at: directory.appendingPathComponent("shepherd-namer.ts")).path
    }
    public static var extensionSource: String { EmbeddedExtensions.source("shepherd-namer.ts") }
}
