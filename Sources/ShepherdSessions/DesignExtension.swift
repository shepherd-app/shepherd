import Foundation
import ShepherdProtocol

/// Installs the design agent's pi extension (`shepherd-design.ts`: design_read, board_write,
/// board_edit, boards_edit, board_search, board_render, board_extract, the checkpoint tools,
/// canvas_update, design_check, the comment tools, system_read and system_write) and the bundled
/// design skill it hands pi, both from embedded
/// literals into the support directory. Only an agent that draws a design loads them
/// (`SHEPHERD_DESIGN_ID`), or an ordinary thread explicitly targeting designs (`SHEPHERD_DESIGN_TOOLS`); the user's `~/.pi/agent` is never touched.
public enum DesignExtension {
    public static func installedPath() throws -> String {
        let directory = ShepherdPaths.supportDirectory()
        try EmbeddedExtensions.install("shepherd-lines.mjs", at: directory.appendingPathComponent("shepherd-lines.mjs"))
        return try EmbeddedExtensions.install("shepherd-design.ts", at: directory.appendingPathComponent("shepherd-design.ts")).path
    }

    /// `<support>/design-skill/`: `SKILL.md` and `format.md`, rewritten whenever they differ
    /// from the literals.
    public static func installedSkillDirectory() throws -> String {
        let directory = ShepherdPaths.supportDirectory().appendingPathComponent("design-skill", isDirectory: true)
        try writeSkill(into: directory)
        return directory.path
    }

    /// A folder whose one skill is the design skill (`<support>/design-skills/shepherd-design/`: `SKILL.md` and `format.md`),
    /// for a harness that reads folders of skills (Kestrel's `--skills`), as pi is handed `installedSkillDirectory`.
    public static func installedSkillFolder() throws -> URL {
        let folder = skillFolder
        let directory = folder.appendingPathComponent(skillName, isDirectory: true)
        try writeSkill(into: directory)
        return folder
    }

    /// Where `installedSkillFolder` puts the skill, without writing it.
    static var skillFolder: URL { ShepherdPaths.supportDirectory().appendingPathComponent("design-skills", isDirectory: true) }
    /// The skill's name, as its `SKILL.md` names it.
    static let skillName = "shepherd-design"

    private static func writeSkill(into directory: URL) throws {
        try EmbeddedExtensions.install("design-skill/SKILL.md", at: directory.appendingPathComponent("SKILL.md"))
        try EmbeddedExtensions.install("design-skill/format.md", at: directory.appendingPathComponent("format.md"))
    }

    public static var extensionSource: String { EmbeddedExtensions.source("shepherd-design.ts") }
    public static var skillSource: String { EmbeddedExtensions.source("design-skill/SKILL.md") }
    public static var formatSource: String { EmbeddedExtensions.source("design-skill/format.md") }
}
