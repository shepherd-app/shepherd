import Darwin
import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

/// The helpers Shepherd's pi uses for the extensions kept in its own home, and how a copy is
/// made: whole, as plain files, with links followed and nothing outside the copy linked.
/// Shepherd never reads standalone pi's home; these copies are of folders a person chose in
/// Shepherd (Settings \u25b8 Tools \u25b8 Extensions).
@Suite("Shepherd-home files, copied")
struct YourPiResourcesTests {
    /// A scratch "your pi" (`agent/`) and home folder (`home/`), laid out from `files` (path:
    /// text), with `settings` as its settings.json.
    struct Layout {
        let root: URL
        var agent: URL { root.appendingPathComponent("agent", isDirectory: true) }
        var home: URL { root.appendingPathComponent("home", isDirectory: true) }

        init(_ files: [String: String], settings: String? = nil) throws {
            root = try makeScratchDirectory("res")
            for (path, text) in files { try write(text, path) }
            try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            if let settings { try write(settings, "agent/settings.json") }
        }

        func write(_ text: String, _ path: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    static func skill(_ name: String) -> String { "---\nname: \(name)\ndescription: The \(name) skill.\n---\n" }

    /// An extension names the files pi loads from its copy: its package.json's `pi.extensions`,
    /// else `index.ts`/`index.js`, else (for a package) what its `extensions/` folder holds. An
    /// entry leading out of the folder is left out, however the path gets there.
    @Test func extensionEntriesKeepTheirShapeAndStayInside() throws {
        let layout = try Layout([
            "agent/extensions/notify/index.ts": "n",
            "agent/npm/node_modules/web/package.json": #"{"pi": {"extensions": ["./src/main.ts", "../escape.ts", "src/../src/main.ts", "."]}}"#,
            "agent/npm/node_modules/web/src/main.ts": "w",
            "agent/npm/node_modules/conv/extensions/a.ts": "a",
            "agent/npm/node_modules/conv/package.json": "{}",
        ])
        defer { layout.remove() }
        #expect(YourPiResources.extensionEntries(layout.agent.appendingPathComponent("extensions/notify")) == ["index.ts"])
        #expect(YourPiResources.extensionEntries(layout.agent.appendingPathComponent("npm/node_modules/web")) == ["src/main.ts"])
        #expect(YourPiResources.packageExtensionEntries(layout.agent.appendingPathComponent("npm/node_modules/conv")) == ["extensions/a.ts"])
    }

    /// Packages pi hands every extension itself are never copied as dependencies: an extension's
    /// peer dependency on pi would drag pi's whole tree along.
    @Test func piItselfIsNeverACopiedDependency() {
        #expect(YourPiResources.providedByPi("@earendil-works/pi-coding-agent"))
        #expect(YourPiResources.providedByPi("@mariozechner/pi-agent-core"))
        #expect(YourPiResources.providedByPi("typebox"))
        #expect(!YourPiResources.providedByPi("left-pad"))
    }

    // MARK: Copies

    /// A skill folder holding links: a link to a file or a folder is copied as their bytes, one
    /// that leads nowhere or back up its own folder is left out, and `.git` stays behind. The copy
    /// holds no link at all.
    @Test func aSkillFolderWithLinksIsCopiedAsPlainFiles() throws {
        let layout = try Layout(["agent/skills/linked/SKILL.md": Self.skill("linked"), "shared/helper.sh": "#!/bin/sh\necho hi\n",
                                 "shared/lib/util.py": "print(1)\n", "agent/skills/linked/.git/HEAD": "ref"])
        defer { layout.remove() }
        let skill = layout.agent.appendingPathComponent("skills/linked")
        chmod(layout.root.appendingPathComponent("shared/helper.sh").path, 0o755)
        let files = FileManager.default
        try files.createSymbolicLink(atPath: skill.appendingPathComponent("helper.sh").path, withDestinationPath: layout.root.path + "/shared/helper.sh")
        try files.createSymbolicLink(atPath: skill.appendingPathComponent("lib").path, withDestinationPath: layout.root.path + "/shared/lib")
        try files.createSymbolicLink(atPath: skill.appendingPathComponent("dangling").path, withDestinationPath: layout.root.path + "/nowhere")
        try files.createSymbolicLink(atPath: skill.appendingPathComponent("loop").path, withDestinationPath: ".")
        let destination = layout.root.appendingPathComponent("out/skills/linked")

        let result = try YourPiTree.copy(skill, to: destination, staging: layout.root.appendingPathComponent("out/.staging"),
                                         limits: YourPiTree.skillLimits)

        #expect(result.files == 3 && Set(result.leftOut) == ["dangling", "loop"])
        #expect(try String(contentsOf: destination.appendingPathComponent("lib/util.py"), encoding: .utf8) == "print(1)\n")
        #expect(!files.fileExists(atPath: destination.appendingPathComponent(".git").path))
        for path in try files.subpathsOfDirectory(atPath: destination.path) {
            let type = try files.attributesOfItem(atPath: destination.appendingPathComponent(path).path)[.type] as? FileAttributeType
            #expect(type != .typeSymbolicLink, "\(path) is a link")
        }
        #expect(files.isExecutableFile(atPath: destination.appendingPathComponent("helper.sh").path), "a script stays runnable")
    }

    /// A link inside a skill to `/`, or to a folder above the skill, is left out of its copy
    /// rather than copying the disk; the skill itself is copied.
    @Test func aLinkToTheRootInsideASkillIsLeftOut() throws {
        let layout = try Layout(["agent/skills/odd/SKILL.md": Self.skill("odd")])
        defer { layout.remove() }
        let skill = layout.agent.appendingPathComponent("skills/odd")
        try FileManager.default.createSymbolicLink(atPath: skill.path + "/disk", withDestinationPath: "/")
        try FileManager.default.createSymbolicLink(atPath: skill.path + "/pi", withDestinationPath: layout.agent.path)
        let result = try YourPiTree.copy(skill, to: layout.root.appendingPathComponent("out/odd"),
                                         staging: layout.root.appendingPathComponent("out/.staging"), limits: YourPiTree.skillLimits)
        #expect(Set(result.leftOut) == ["disk", "pi"] && result.files == 1)
    }

    /// A tree of empty folders is refused like one of too many files.
    @Test func tooManyFoldersAreRefusedLikeTooManyFiles() throws {
        let layout = try Layout(["agent/skills/deep/SKILL.md": Self.skill("deep")])
        defer { layout.remove() }
        let skill = layout.agent.appendingPathComponent("skills/deep")
        for name in ["a", "b", "c"] { try FileManager.default.createDirectory(at: skill.appendingPathComponent(name), withIntermediateDirectories: true) }
        #expect(throws: YourPiFileError.self) {
            try YourPiTree.copy(skill, to: layout.root.appendingPathComponent("out/deep"),
                                staging: layout.root.appendingPathComponent("out/.staging"), limits: .init(bytes: 1 << 20, files: 3))
        }
    }

    /// A skill too large to copy (a 65 MB file, sparse so the test stays quick) fails whole: no
    /// part of it lands, and what was there stays.
    @Test func aHugeSkillIsRefusedWhole() throws {
        let layout = try Layout(["agent/skills/huge/SKILL.md": Self.skill("huge"), "out/skills/huge/SKILL.md": "Shepherd's earlier copy"])
        defer { layout.remove() }
        let big = layout.agent.appendingPathComponent("skills/huge/weights.bin").path
        let fd = open(big, O_WRONLY | O_CREAT, 0o644)
        #expect(fd >= 0 && ftruncate(fd, 65 << 20) == 0)
        close(fd)
        let destination = layout.root.appendingPathComponent("out/skills/huge")

        #expect(throws: YourPiFileError.self) {
            try YourPiTree.copy(layout.agent.appendingPathComponent("skills/huge"), to: destination,
                                staging: layout.root.appendingPathComponent("out/.staging"), limits: YourPiTree.skillLimits)
        }
        #expect(try String(contentsOf: destination.appendingPathComponent("SKILL.md"), encoding: .utf8) == "Shepherd's earlier copy")
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("weights.bin").path))

        // Too many files, the same way.
        #expect(throws: YourPiFileError.self) {
            try YourPiTree.copy(layout.agent.appendingPathComponent("skills/huge"), to: destination,
                                staging: layout.root.appendingPathComponent("out/.staging"), limits: .init(bytes: 1 << 30, files: 1))
        }
    }

    /// A FIFO inside a skill is never opened (a read would block the first launch): it is left out.
    @Test func aFIFOInsideASkillIsLeftOut() throws {
        let layout = try Layout(["agent/skills/odd/SKILL.md": Self.skill("odd")])
        defer { layout.remove() }
        #expect(mkfifo(layout.agent.appendingPathComponent("skills/odd/pipe").path, 0o644) == 0)
        let result = try YourPiTree.copy(layout.agent.appendingPathComponent("skills/odd"), to: layout.root.appendingPathComponent("out/odd"),
                                         staging: layout.root.appendingPathComponent("out/.staging"), limits: YourPiTree.skillLimits)
        #expect(result.leftOut == ["pipe"] && result.files == 1)
    }
}
