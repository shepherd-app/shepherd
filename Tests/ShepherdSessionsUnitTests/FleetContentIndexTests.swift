import CoreServices
import Darwin
import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestKit

/// The content index over scratch folders: what it holds, what it leaves out, what a change does to it and to the
/// manifest, and what it does when it finds it was wrong. No git and no FSEvents: events are made by hand, and a stub
/// says which files git would track.
@Suite("Fleet content index")
struct FleetContentIndexTests {
    /// A checkout in a scratch folder and an index over it. `scan` walks it; events are fed with `event`.
    final class Checkout: @unchecked Sendable {
        let root: URL
        let storage: URL
        let index: FleetContentIndex
        let added = Locked<[[FleetHash]]>([])
        let removed = Locked<[[FleetHash]]>([])
        /// What the index is told when it asks whether its folder is a checkout, and how often it asked.
        let checks = Locked(0)

        init(files: [String: String] = [:], rules: FleetExclusions = FleetExclusions(), maxFiles: Int = FleetContentIndex.maxFiles,
             lostEventsInterval: TimeInterval = FleetContentIndex.lostEventsInterval,
             clock: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 4_000_000_000) }) throws {
            let base = try makeScratchDirectory("index")
            root = base.appendingPathComponent("acme-web", isDirectory: true)
            storage = base.appendingPathComponent("index", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let checks = checks
            index = FleetContentIndex(root: root.path, storage: storage, exclusions: rules,
                                       isCheckout: { _ in checks.withValue { $0 += 1 }; return true }, maxFiles: maxFiles,
                                       lostEventsInterval: lostEventsInterval, clock: clock)
            let (added, removed) = (added, removed)
            index.onDelta = { new, gone in added.withValue { $0.append(new) }; removed.withValue { $0.append(gone) } }
            for (path, content) in files { try write(path, content) }
        }

        deinit { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }

        func write(_ path: String, _ content: String, executable: Bool = false, modified: Date? = Date(timeIntervalSince1970: 1_700_000_000)) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
            if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
        }

        func remove(_ path: String) throws { try FileManager.default.removeItem(at: root.appendingPathComponent(path)) }

        func scan(initial: Bool = true) { index.queue.sync { index.rescan(initial: initial) } }

        var entries: [String: FleetIndexEntry] { index.queue.sync { index.entries } }

        /// A batch of events for `paths`, as FSEvents would report them.
        func event(_ paths: [String], flags: Int = kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile, id: UInt64 = 1) {
            let events = paths.map { FleetFSEvents.Event(path: index.root + ($0.isEmpty ? "" : "/" + $0), flags: UInt32(flags), id: id) }
            index.queue.sync { index.ingest(events) }
        }

        /// What the manifest would hold after the deltas so far.
        var manifest: FleetManifest {
            let manifest = FleetLocalManifest(repo: "github.com/acme/web")
            for (new, gone) in zip(added.current, removed.current) { manifest.add(new); manifest.remove(gone) }
            manifest.flush()
            return manifest.manifest
        }

        func hash(_ content: String) -> FleetHash { FleetHash(of: Data(content.utf8)) }
    }

    static let tree = [
        "README.md": "# acme-web\n", "package.json": "{\"name\":\"acme-web\"}\n", "src/app.ts": "export const app = 1\n", "src/lib/util.ts": "export const util = 2\n",
        "scripts/run.sh": "#!/bin/sh\necho hi\n", "debug.log": "noise\n", ".env": "TOKEN=made-up\n",
        "node_modules/left-pad/index.js": "module.exports = 1\n", "node_modules/left-pad/package.json": "{}\n",
    ]

    // MARK: The exclusion table

    @Test func onlyPathBoundCachesStayHome() {
        func reason(_ path: String, inside: Set<String> = [], beside: Set<String> = [], _ rules: FleetExclusions = FleetExclusions()) -> FleetExclusions.Reason? {
            rules.reason(forDirectory: path, probe: .init(inside: { inside.contains($0) }, beside: { beside.contains($0) }))
        }
        #expect(reason(".build") == .swiftBuild)
        #expect(reason("Packages/Core/.build") == .swiftBuild)
        #expect(reason("DerivedData") == .derivedData)
        #expect(reason(".venv", inside: ["pyvenv.cfg"]) == .pythonVirtualenv)
        #expect(reason("tools/env", inside: ["pyvenv.cfg", "bin"]) == .pythonVirtualenv)
        #expect(reason("build", inside: ["CMakeCache.txt"]) == .cmakeBuild)
        #expect(reason("out/debug", inside: ["CMakeCache.txt"]) == .cmakeBuild)
        // `target` is a Cargo build directory only beside a Cargo.toml.
        #expect(reason("target", beside: ["Cargo.toml", "src"]) == .cargoTarget)
        #expect(reason("crates/core/target", beside: ["Cargo.toml"]) == .cargoTarget)
        #expect(reason("target", beside: ["pom.xml"]) == nil)
        #expect(reason("target") == nil)
        // A name that merely looks like a cache is not one: no marker, it travels.
        #expect(reason("venv") == nil && reason("build") == nil && reason("env") == nil)
        #expect(reason("node_modules") == nil && reason("node_modules/.bin") == nil && reason("dist") == nil && reason("Pods") == nil && reason(".next") == nil)
    }

    @Test func aSpaceAddsAndRemovesExclusions() throws {
        let rules = FleetExclusions(overrides: .init(excluded: ["packages/web/dist", "coverage", ".env.local"], included: [".build", "tools/env"]))
        func reason(_ path: String, inside: Set<String> = []) -> FleetExclusions.Reason? {
            rules.reason(forDirectory: path, probe: .init(inside: { inside.contains($0) }, beside: { _ in false }))
        }
        // A path matches itself; a bare name matches at any depth.
        #expect(reason("packages/web/dist") == .space && reason("packages/api/dist") == nil)
        #expect(reason("coverage") == .space && reason("packages/web/coverage") == .space)
        // A default rule a space switched off.
        #expect(reason(".build") == nil && reason("Sub/.build") == nil)
        #expect(reason("tools/env", inside: ["pyvenv.cfg"]) == nil && reason("other/env", inside: ["pyvenv.cfg"]) == .pythonVirtualenv)
        #expect(rules.excludes(file: ".env.local") && rules.excludes(file: "app/.env.local") && !rules.excludes(file: ".env"))
        // A change of rules changes the key an index is kept under, so it is walked again.
        #expect(rules.key != FleetExclusions().key && FleetExclusions().key == FleetExclusions(overrides: .init()).key)
        let decoded = try JSONDecoder().decode(FleetExclusions.Overrides.self, from: Data("{}".utf8))
        #expect(decoded.isEmpty)
    }

    // MARK: What makes a folder a checkout

    @Test func changesToGitsOwnFilesAskNothingAboutTheCheckout() throws {
        let checkout = try Checkout(files: Self.tree)
        checkout.scan()
        let asked = checkout.checks.current
        try checkout.write(".git/index", "changed")
        try checkout.write(".gitignore", "*.log\n")
        try checkout.write("src/new.ts", "new\n")
        checkout.event([".git/index", ".gitignore", "src/new.ts"])
        let drifted = checkout.index.queue.sync { checkout.index.verify(sample: 1_000) }
        #expect(!drifted)
        #expect(checkout.checks.current == asked)
        #expect(checkout.entries["src/new.ts"] != nil)
    }

    /// An index of `folder` under a scratch base, with the real check, scanned once.
    private func scanned(_ folder: String, repositories: [String], deleting: Bool = false) throws -> (state: FleetContentIndex.State, files: Set<String>) {
        let base = try makeScratchDirectory("checkout")
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: root.appendingPathComponent("a.txt"))
        for repository in repositories {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(repository + "/.git"), withIntermediateDirectories: true)
        }
        let index = FleetContentIndex(root: root.path, storage: base.appendingPathComponent("index", isDirectory: true))
        if deleting { try FileManager.default.removeItem(at: root) }
        return index.queue.sync {
            index.rescan(initial: true)
            return (index.state, Set(index.entries.keys))
        }
    }

    @Test func aFolderInsideARepositoryIsACheckoutAndOthersAreNot() throws {
        let subfolder = try scanned("acme/web", repositories: ["acme"])
        #expect(subfolder.state == .ready && subfolder.files == ["a.txt"])
        #expect(try scanned("acme/web", repositories: []).state == .notGit)
        #expect(try scanned("acme/web", repositories: ["acme"], deleting: true).state == .notGit, "a deleted worktree inside another repository")
    }

    @Test(arguments: [FleetGitClass.tracked, .untracked, .ignored])
    func aSavedIndexWithAnyGitClassLoads(state: FleetGitClass) throws {
        let base = try makeScratchDirectory("saved")
        defer { try? FileManager.default.removeItem(at: base) }
        let storage = FleetIndexStorage(directory: base)
        let content = Data("x".utf8)
        let entry = FleetIndexEntry(kind: .file, size: 1, modified: 1, hash: FleetHash(of: content), gitID: FleetGitBlobID.of(content), state: state)
        try storage.writeSnapshot(["a.txt": entry])
        try storage.writeMeta(.init(version: FleetIndexStorage.version, root: "/tmp/acme", rules: "rules", eventID: 1, volume: "v", directories: [:]))
        #expect(storage.load(root: "/tmp/acme", rules: "rules")?.entries == ["a.txt": entry])
    }

    // MARK: What the index holds

    @Test func theIndexHoldsEveryFileWithItsHashes() throws {
        let checkout = try Checkout(files: Self.tree)
        try FileManager.default.createDirectory(at: checkout.root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("ref".utf8).write(to: checkout.root.appendingPathComponent(".git/HEAD"))
        try FileManager.default.createSymbolicLink(atPath: checkout.root.appendingPathComponent("latest").path, withDestinationPath: "src/app.ts")
        try checkout.write("scripts/run.sh", Self.tree["scripts/run.sh"]!, executable: true)
        checkout.scan()
        let entries = checkout.entries
        // Everything but .git; node_modules and .env included.
        #expect(Set(entries.keys) == Set(Self.tree.keys).union(["latest"]))
        let readme = try #require(entries["README.md"])
        #expect(readme.hash == checkout.hash("# acme-web\n") && readme.size == 11 && readme.kind == .file)
        #expect(readme.gitID == FleetGitBlobID.of(Data("# acme-web\n".utf8)))
        #expect(entries["scripts/run.sh"]?.kind == .executable)
        // A link is its target text, never followed.
        #expect(entries["latest"]?.kind == .symlink && entries["latest"]?.hash == checkout.hash("src/app.ts"))
        // The manifest has every content hash and every directory's.
        let manifest = checkout.manifest
        let modules = try #require(checkout.index.queue.sync { checkout.index.hash(ofDirectory: "node_modules/left-pad") })
        #expect(manifest.contains(readme.hash) && manifest.contains(modules))
        // The root's hash too: a target whose checkout is this one holds it.
        #expect(manifest.contains(checkout.index.queue.sync { checkout.index.rootHash }))
        #expect(checkout.index.queue.sync { checkout.index.state } == .ready)
    }

    @Test func catchingUpReadsAgainWhateverTheEventsHaveNotYetReportedAndNothingElse() throws {
        let checkout = try Checkout(files: Self.tree)
        checkout.scan()
        // Nothing changed: nothing is read again, and the manifest is as it was.
        #expect(checkout.index.queue.sync { checkout.index.catchUp() } == 0)
        let before = checkout.manifest
        // Changes with no event for any: an edit in place (another size), one that only moves the time, a new file, a new folder with files in it, a
        // deleted file and a deleted folder.
        let later = Date(timeIntervalSince1970: 1_700_000_500)
        try checkout.write("README.md", "# acme-web, edited in place\n", modified: later)
        try checkout.write("src/app.ts", Self.tree["src/app.ts"]!, modified: later)
        try checkout.write("src/new.ts", "export const fresh = 1\n")
        try checkout.write("generated/out/a.txt", "a\n")
        try checkout.write("generated/out/b.txt", "b\n")
        try checkout.remove("package.json")
        try checkout.remove("node_modules")
        let fixed = checkout.index.queue.sync { checkout.index.catchUp() }
        #expect(fixed > 0)
        let entries = checkout.entries
        #expect(entries["README.md"]?.hash == checkout.hash("# acme-web, edited in place\n") && entries["src/new.ts"]?.hash == checkout.hash("export const fresh = 1\n"))
        #expect(entries["generated/out/a.txt"] != nil && entries["generated/out/b.txt"] != nil)
        #expect(entries["package.json"] == nil && !entries.keys.contains { $0.hasPrefix("node_modules/") })
        #expect(entries["src/app.ts"]?.modified == Int64(later.timeIntervalSince1970 * 1_000_000_000))
        // What is in the index is what a scan from nothing would hold, with the same directory hashes, and the manifest followed.
        let rescanned = try Checkout(files: [:])
        try FileManager.default.removeItem(at: rescanned.root)
        try FileManager.default.copyItem(at: checkout.root, to: rescanned.root)
        rescanned.scan()
        #expect(Set(entries.keys) == Set(rescanned.entries.keys))
        #expect(entries.mapValues(\.hash) == rescanned.entries.mapValues(\.hash))
        #expect(checkout.index.queue.sync { checkout.index.rootHash } == rescanned.index.queue.sync { rescanned.index.rootHash })
        #expect(checkout.manifest != before && checkout.manifest.contains(checkout.hash("export const fresh = 1\n")))
        // And it is quiet again.
        #expect(checkout.index.queue.sync { checkout.index.catchUp() } == 0)
    }

    @Test func pathBoundCachesAreNotIndexedAndNodeModulesIs() throws {
        let checkout = try Checkout(files: [
            "src/main.swift": "print(1)\n", "Package.swift": "// swift-tools-version: 6.0\n", "Cargo.toml": "[package]\n",
            ".build/debug/app": "binary\n", "Sub/.build/x": "x\n", "DerivedData/Build/Products/app": "binary\n",
            ".venv/pyvenv.cfg": "home = /usr/bin\n", ".venv/lib/site.py": "py\n", "env/pyvenv.cfg": "home = /usr/bin\n", "env/bin/python": "py\n",
            "cmake-out/CMakeCache.txt": "cache\n", "cmake-out/obj.o": "obj\n",
            "target/debug/app": "rust binary\n", "service/target/classes/App.class": "java class\n", "service/pom.xml": "<project/>\n",
            "node_modules/pkg/index.js": "1\n", "build/output.js": "built, no marker\n", "venv/readme.txt": "not a venv\n",
        ])
        checkout.scan()
        let held = Set(checkout.entries.keys)
        #expect(held == ["src/main.swift", "Package.swift", "Cargo.toml", "service/target/classes/App.class", "service/pom.xml", "node_modules/pkg/index.js",
                         "build/output.js", "venv/readme.txt"])
        // Cargo's `target` beside a Cargo.toml is left out; the same name beside none is a plain directory.
        #expect(!held.contains("target/debug/app") && held.contains("service/target/classes/App.class"))
    }

    @Test func aSpacesRulesChangeWhatIsIndexed() throws {
        let files = ["src/a.ts": "a\n", "dist/bundle.js": "bundle\n", ".build/x": "x\n", "secrets.local": "s\n"]
        let rules = FleetExclusions(overrides: .init(excluded: ["dist", "secrets.local"], included: [".build"]))
        let checkout = try Checkout(files: files, rules: rules)
        checkout.scan()
        #expect(Set(checkout.entries.keys) == ["src/a.ts", ".build/x"])
        // New rules, a new walk: the files that came back are in, and the hashes of those that left are out.
        checkout.index.queue.sync { checkout.index.setExclusions(FleetExclusions()) }
        #expect(Set(checkout.entries.keys) == ["src/a.ts", "dist/bundle.js", "secrets.local"] as Set)
    }

    // MARK: Changes between scans

    @Test func aRescanFindsAddedRemovedRenamedTouchedAndRechmoddedFiles() throws {
        let checkout = try Checkout(files: Self.tree)
        checkout.scan()
        let before = checkout.entries
        try checkout.write("src/new.ts", "export const fresh = 3\n")
        try checkout.remove("debug.log")
        try FileManager.default.moveItem(at: checkout.root.appendingPathComponent("README.md"), to: checkout.root.appendingPathComponent("docs-readme.md"))
        try checkout.write("package.json", "{\"name\":\"acme-web\",\"private\":true}\n")
        // Touched: the same bytes with another time. Chmod: the same bytes and time with another mode.
        try checkout.write("src/app.ts", "export const app = 1\n", modified: Date(timeIntervalSince1970: 1_700_000_500))
        chmod(checkout.root.appendingPathComponent("src/lib/util.ts").path, 0o755)
        checkout.scan(initial: false)
        let diff = FleetIndexDiff.between(before, checkout.entries)
        #expect(diff.added == ["docs-readme.md", "src/new.ts"])
        #expect(diff.removed == ["README.md", "debug.log"])
        #expect(diff.renamed.map { [$0.from, $0.to] } == [["README.md", "docs-readme.md"]])
        #expect(diff.changed == ["package.json", "src/lib/util.ts"])
        #expect(diff.touched == ["src/app.ts"])
        // The manifest followed: the new content is in, what went is out, and a touch changed nothing.
        let manifest = checkout.manifest
        #expect(manifest.contains(checkout.hash("export const fresh = 3\n")) && !manifest.contains(checkout.hash("noise\n")))
        #expect(manifest.contains(checkout.hash("export const app = 1\n")))
    }

    @Test func theManifestIsExactlyTheContentsAndTheDirectoryHashes() throws {
        let checkout = try Checkout(files: Self.tree)
        checkout.scan()
        let expected = FleetManifest((checkout.index.queue.sync { checkout.index.allHashes }).map(\.prefix))
        #expect(checkout.manifest.digest == expected.digest && checkout.manifest == expected)
        // Two files with one content are one hash, and removing one of them leaves it held.
        try checkout.write("copy-of-readme.md", "# acme-web\n")
        checkout.scan(initial: false)
        try checkout.remove("README.md")
        checkout.scan(initial: false)
        #expect(checkout.manifest.contains(checkout.hash("# acme-web\n")))
        #expect(checkout.manifest == FleetManifest((checkout.index.queue.sync { checkout.index.allHashes }).map(\.prefix)))
    }

    @Test func aFileWrittenInsideTheClocksGranularityIsReadAgainEvenIfItsSizeAndTimeMatch() throws {
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        // The clock says it is a moment after the write: the time can't be trusted yet.
        let racy = try Checkout(files: ["a.txt": "aaaa\n"], clock: { stamp.addingTimeInterval(0.5) })
        racy.scan()
        try racy.write("a.txt", "bbbb\n", modified: stamp)
        racy.scan(initial: false)
        #expect(racy.entries["a.txt"]?.hash == racy.hash("bbbb\n"))
        // Long after, a matching size and time is trusted: nothing is read.
        let settled = try Checkout(files: ["a.txt": "aaaa\n"])
        settled.scan()
        try settled.write("a.txt", "bbbb\n", modified: stamp)
        settled.scan(initial: false)
        #expect(settled.entries["a.txt"]?.hash == settled.hash("aaaa\n"))
    }

    @Test func aCheckoutOverTheLimitIsNotIndexedAndSaysSo() throws {
        let checkout = try Checkout(files: ["a": "1", "b": "2", "c": "3", "d": "4"], maxFiles: 3)
        checkout.scan()
        #expect(checkout.index.queue.sync { checkout.index.state } == .tooLarge)
        #expect(checkout.entries.isEmpty && checkout.manifest.count == 0)
    }

    // MARK: Events

    @Test func anEditedFileIsReadAgainAndOnlyItsHashesMoveInTheManifest() throws {
        let checkout = try Checkout(files: Self.tree)
        checkout.scan()
        let first = checkout.added.current.count
        try checkout.write("src/app.ts", "export const app = 2\n", modified: Date(timeIntervalSince1970: 1_700_000_900))
        checkout.event(["src/app.ts"])
        let added = Set(checkout.added.current.dropFirst(first).flatMap { $0 }), removed = Set(checkout.removed.current.dropFirst(first).flatMap { $0 })
        #expect(added.contains(checkout.hash("export const app = 2\n")) && removed.contains(checkout.hash("export const app = 1\n")))
        // The file and the directories above it (src, the root): nothing else moved.
        #expect(added.count == 3 && removed.count == 3)
        #expect(checkout.entries["src/app.ts"]?.hash == checkout.hash("export const app = 2\n"))
    }

    @Test func aTouchWithNoChangeOfContentMovesNothing() throws {
        let checkout = try Checkout(files: Self.tree)
        checkout.scan()
        let deltas = checkout.added.current.count
        try checkout.write("README.md", "# acme-web\n", modified: Date(timeIntervalSince1970: 1_700_000_900))
        checkout.event(["README.md"])
        #expect(checkout.added.current.count == deltas)
        #expect(checkout.entries["README.md"]?.modified == 1_700_000_900_000_000_000)
    }

    @Test func createdRemovedAndRenamedPathsAndWholeNewDirectoriesFollowTheirEvents() throws {
        let checkout = try Checkout(files: Self.tree)
        checkout.scan()
        // A file in a directory the index knows, one in a directory it has never seen (its own event never came).
        try checkout.write("src/lib/more.ts", "more\n")
        try checkout.write("packages/api/src/index.ts", "api\n")
        try checkout.write("packages/api/package.json", "{}\n")
        checkout.event(["src/lib/more.ts", "packages/api/src/index.ts"], flags: kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile)
        #expect(Set(checkout.entries.keys).isSuperset(of: ["src/lib/more.ts", "packages/api/src/index.ts", "packages/api/package.json"]))
        // A directory renamed: its old path is gone, its new one is a directory event.
        try FileManager.default.moveItem(at: checkout.root.appendingPathComponent("packages"), to: checkout.root.appendingPathComponent("libs"))
        checkout.event(["packages", "libs"], flags: kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsDir)
        #expect(checkout.entries["packages/api/package.json"] == nil && checkout.entries["libs/api/package.json"] != nil)
        // A file removed.
        try checkout.remove("scripts/run.sh")
        checkout.event(["scripts/run.sh"], flags: kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile)
        #expect(checkout.entries["scripts/run.sh"] == nil)
        // After all that, the index is what a fresh walk finds, and so is the manifest.
        let live = checkout.entries
        let fresh = try Checkout(files: [:])
        try FileManager.default.removeItem(at: fresh.root)
        try FileManager.default.copyItem(at: checkout.root, to: fresh.root)
        fresh.scan()
        #expect(FleetIndexDiff.between(fresh.entries, live).changed.isEmpty && Set(fresh.entries.keys) == Set(live.keys))
        #expect(checkout.manifest == FleetManifest((checkout.index.queue.sync { checkout.index.allHashes }).map(\.prefix)))
    }

    @Test func eventsInsideAnExcludedDirectoryAreIgnoredAndAMarkerThatAppearsExcludesItsDirectory() throws {
        let checkout = try Checkout(files: ["src/a.ts": "a\n", ".build/debug/app": "x\n", "tools/env/bin/python": "py\n", "tools/env/lib/site.py": "py\n"])
        checkout.scan()
        // The venv has no pyvenv.cfg yet: it is indexed like any directory.
        #expect(checkout.entries["tools/env/bin/python"] != nil && checkout.entries[".build/debug/app"] == nil)
        try checkout.write(".build/debug/more", "y\n")
        checkout.event([".build/debug/more"], flags: kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile)
        #expect(checkout.entries[".build/debug/more"] == nil)
        // `python -m venv` writes its marker: the directory leaves the index, and its hashes leave the manifest.
        try checkout.write("tools/env/pyvenv.cfg", "home = /usr/bin\n")
        checkout.event(["tools/env/pyvenv.cfg"], flags: kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile)
        #expect(Set(checkout.entries.keys) == ["src/a.ts"], "\(checkout.entries.keys.sorted())")
        #expect(checkout.manifest == FleetManifest((checkout.index.queue.sync { checkout.index.allHashes }).map(\.prefix)))
        // And its removal brings it back.
        try checkout.remove("tools/env/pyvenv.cfg")
        checkout.event(["tools/env/pyvenv.cfg"], flags: kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile)
        #expect(checkout.entries["tools/env/bin/python"] != nil)
    }

    @Test func eventsThatSayTheyWereLostRescanTheTree() throws {
        let checkout = try Checkout(files: Self.tree)
        checkout.scan()
        let reasons = Locked<[String]>([])
        checkout.index.onDrift = { reason in reasons.withValue { $0.append(reason) } }
        try checkout.write("src/quiet.ts", "arrived without an event\n")
        checkout.event([""], flags: kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagMustScanSubDirs)
        #expect(checkout.entries["src/quiet.ts"] != nil && reasons.current.first == "events lost")
        // A must-scan flag on a directory looks at that directory deeply.
        try checkout.write("src/lib/also-quiet.ts", "this one too\n")
        checkout.event(["src"], flags: kFSEventStreamEventFlagMustScanSubDirs)
        #expect(checkout.entries["src/lib/also-quiet.ts"] != nil)
    }

    /// A build overflowing the stream loses events batch after batch. The tree is walked once for the first loss and once more for
    /// the rest (when the interval ends, or at once when a dispatch catches up), never once per batch.
    @Test func aStormOfLostEventsWalksTheTreeOnceAndACatchUpPaysTheWalkItOwes() throws {
        let checkout = try Checkout(files: Self.tree, lostEventsInterval: 600)
        checkout.scan()
        let before = checkout.index.queue.sync { checkout.index.rescans }
        for i in 0..<20 {
            try checkout.write("src/storm-\(i).ts", "written while the stream overflowed\n")
            checkout.event([""], flags: kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagMustScanSubDirs, id: UInt64(2 + i))
        }
        let (storm, lost) = checkout.index.queue.sync { (checkout.index.rescans - before, checkout.index.lostEvents) }
        #expect(storm == 1, "20 batches of lost events walked the tree \(storm) times")
        #expect(lost == 20)
        #expect(checkout.entries["src/storm-19.ts"] == nil, "the walk for the later losses is owed, not made per batch")

        checkout.index.queue.sync { _ = checkout.index.catchUp() }
        #expect(checkout.index.queue.sync { checkout.index.rescans } - before == 2)
        #expect((0..<20).allSatisfy { checkout.entries["src/storm-\($0).ts"] != nil })
    }

    // MARK: Checking

    @Test func aCheckWithNothingNewBuildsNoTree() throws {
        let checkout = try Checkout(files: Self.tree)
        checkout.scan()
        /// Trees rebuilt by one periodic check.
        func check() -> Int {
            let before = checkout.index.queue.sync { checkout.index.treeRebuilds }
            #expect(!checkout.index.queue.sync { checkout.index.verify() })
            return checkout.index.queue.sync { checkout.index.treeRebuilds } - before
        }
        #expect(check() == 1, "the first check after a walk looks at it")
        #expect(check() == 0)
        try checkout.write("src/app.ts", "export const app = 3\n", modified: Date(timeIntervalSince1970: 1_700_001_000))
        checkout.event(["src/app.ts"])
        #expect(check() == 1)
    }

    @Test func aSpotCheckFindsWhatTheIndexMissedAndRepairsItWithARescan() throws {
        let checkout = try Checkout(files: Self.tree)
        checkout.scan()
        #expect(!checkout.index.queue.sync { checkout.index.verify(sample: 1_000) })
        // A file changed with no event.
        try checkout.write("src/app.ts", "export const app = 99\n", modified: Date(timeIntervalSince1970: 1_700_001_000))
        #expect(checkout.index.queue.sync { checkout.index.verify(sample: 1_000) })
        #expect(checkout.entries["src/app.ts"]?.hash == checkout.hash("export const app = 99\n"))
        // A file that arrived with no event: the directory's time moved.
        try checkout.write("src/lib/arrived.ts", "arrived\n")
        #expect(checkout.index.queue.sync { checkout.index.verify(sample: 1_000) })
        #expect(checkout.entries["src/lib/arrived.ts"] != nil)
        // A file that went.
        try checkout.remove("README.md")
        #expect(checkout.index.queue.sync { checkout.index.verify(sample: 1_000) })
        #expect(checkout.entries["README.md"] == nil)
        // Clean again.
        #expect(!checkout.index.queue.sync { checkout.index.verify(sample: 1_000) })
    }
}
