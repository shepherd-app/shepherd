import Foundation
import ShepherdProtocol

/// Installs the per-session pi extension that lets an agent open a native
/// diff-review pane and wait for the user's formatted review.
public enum ReviewExtension {
    public static func installedPath() throws -> String {
        let directory = ShepherdPaths.supportDirectory()
        try EmbeddedExtensions.install("shepherd-lines.mjs", at: directory.appendingPathComponent("shepherd-lines.mjs"))
        return try EmbeddedExtensions.install("shepherd-review.ts", at: directory.appendingPathComponent("shepherd-review.ts")).path
    }
}
