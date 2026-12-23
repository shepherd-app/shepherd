import Foundation
import ShepherdProtocol

/// Installs the per-session pi extension that keeps the old, bulky parts of a long run out of what
/// the model is sent (`shepherd-context.ts`: clips any one tool result, and in batches clears the
/// oldest tool output, tool-call contents, reasoning payloads, screenshots and hidden notices
/// before the context fills; docs/context-budget.md) from its embedded literal into the support
/// directory. It is inert without `SHEPHERD_EXT_CONTEXT`, which the app sets while Settings ▸
/// Agents ▸ Trim old tool output is on, and it changes only the request: the thread, the session
/// file and every result in them stay whole.
public enum ContextExtension {
    public static func installedPath() throws -> String {
        let directory = ShepherdPaths.supportDirectory()
        return try EmbeddedExtensions.install("shepherd-context.ts", at: directory.appendingPathComponent("shepherd-context.ts")).path
    }
    public static var extensionSource: String { EmbeddedExtensions.source("shepherd-context.ts") }
}
