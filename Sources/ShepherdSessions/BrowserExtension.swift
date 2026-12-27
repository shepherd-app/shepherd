import Foundation
import ShepherdProtocol

/// Installs the per-session pi extension behind an agent's browser tools (`shepherd-browser.ts`:
/// browser_open, browser_read, browser_click, …) from its embedded literal into the support
/// directory. It is inert without `SHEPHERD_EXT_BROWSER`, in a native subagent
/// and in a design's agent.
public enum BrowserExtension {
    public static func installedPath() throws -> String {
        let directory = ShepherdPaths.supportDirectory()
        try EmbeddedExtensions.install("shepherd-lines.mjs", at: directory.appendingPathComponent("shepherd-lines.mjs"))
        return try EmbeddedExtensions.install("shepherd-browser.ts", at: directory.appendingPathComponent("shepherd-browser.ts")).path
    }
}
