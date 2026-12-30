import Foundation
import ShepherdProtocol

/// Installs an ordinary thread's design references tools (`shepherd-design-refs.ts`: design_show, design_get, design_note)
/// from its embedded literal into the support directory.
/// A design's agent never loads it. Design tools expose design_show immediately. Reading
/// and annotating a sent copy still require a reference.
public enum DesignReferencesExtension {
    public static func installedPath() throws -> String {
        let directory = ShepherdPaths.supportDirectory()
        try EmbeddedExtensions.install("shepherd-lines.mjs", at: directory.appendingPathComponent("shepherd-lines.mjs"))
        return try EmbeddedExtensions.install("shepherd-design-refs.ts", at: directory.appendingPathComponent("shepherd-design-refs.ts")).path
    }
}
