import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions

/// pi loads the copies the app installs from `Extensions/`, which ships in ShepherdSessions'
/// resource bundle through a symlink. These tests fail when a file is missing from the bundle,
/// when it is not the repository's copy, or when an installer stops writing it.
@Suite("Embedded extensions")
struct EmbeddedExtensionTests {
    private static let extensionsDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Extensions", isDirectory: true)

    /// Every file under Extensions/, as the installers name it.
    private static var canonical: [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: extensionsDirectory.path)) ?? []
        return files.filter { $0.hasSuffix(".ts") || $0.hasSuffix(".mjs") }.sorted()
            + ["design-skill/SKILL.md", "design-skill/format.md"]
            + PanesExtension.skillFiles.map { "shepherd-skill/\($0.source)" }
    }

    @Test(arguments: canonical)
    func theBundledCopyIsByteIdenticalToTheRepositorysFile(name: String) throws {
        let repository = try Data(contentsOf: Self.extensionsDirectory.appendingPathComponent(name))
        #expect(EmbeddedExtensions.data(name) == repository, "the bundle's Extensions/\(name) is not the repository's")
    }

    /// A file added to the built-in skill's folder is installed too, and its entry lands as SKILL.md.
    @Test func theShepherdSkillInstallsEveryFileOfItsFolder() throws {
        let folder = Self.extensionsDirectory.appendingPathComponent("shepherd-skill")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        #expect(PanesExtension.skillFiles.map(\.source).sorted() == files)
        #expect(PanesExtension.skillFiles.filter { $0.installed == "SKILL.md" }.map(\.source) == ["shepherd.md"])
    }

    @Test func installingWritesTheFileOnceAndRewritesItWhenItDiffers() throws {
        let directory = try makeScratchDirectory()
        let url = directory.appendingPathComponent("shepherd-panes.ts")
        try EmbeddedExtensions.install("shepherd-panes.ts", at: url)
        let installed = try Data(contentsOf: url)
        #expect(installed == EmbeddedExtensions.data("shepherd-panes.ts"))
        let before = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        try EmbeddedExtensions.install("shepherd-panes.ts", at: url)
        let unchanged = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        #expect(before == unchanged, "an identical file is not rewritten")
        try Data("stale".utf8).write(to: url)
        try EmbeddedExtensions.install("shepherd-panes.ts", at: url)
        #expect(try Data(contentsOf: url) == installed, "a drifted file is put back")
    }

}
