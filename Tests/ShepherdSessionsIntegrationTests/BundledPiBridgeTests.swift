import CryptoKit
import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

struct BundledPiBridgeTests {
    private let scratch = ScratchDirectories()

    private struct Fixture {
        let support, contents, root: URL
        let files = FileManager.default
        static let node = Data("fixture Node".utf8)
        static let hash = Data(repeating: 1, count: 20)
        var store: HarnessRuntimeStore { HarnessRuntimeStore(root: root) }

        // Independent scripts/pi_engine.py:sdk_digest over the six stock fixture files.
        static let digest = "8c8018f7dddde8d2353742f6d6512b19bb5ddc1e20e1b926d3414c7b957450ef"

        init(_ folder: URL, sdk: Bool = true, version: String = "1.10.0", pinned: Bool = true, patched: Bool = false) throws {
            // Foundation re-shortens /private/tmp to /tmp; the bridge forbids symlinks in *any* component.
            let canonical = try #require(realpath(folder.path, nil))
            defer { free(canonical) }
            support = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
            root = support.appendingPathComponent("harnesses")
            contents = support.appendingPathComponent("Fixture.app/Contents")
            var seal = ["Helpers/node": ["cdhash": Self.hash]]
            let package = #"{"name":"@earendil-works/pi-coding-agent","version":"\#(version)","piConfig":{"configDir":".pi"}}"#
            var resources = ["package.json": package, "dist/bundle/cli.js": "cli", "dist/cli.js": "modular-cli",
                             "dist/index.js": "modular-sdk", "node_modules/example/index.js": "dependency", "NODE-LICENSE": "notice"]
            if pinned {
                var pin: [String: Any] = ["pi": ["name": "@earendil-works/pi-coding-agent", "version": version], "sdkSha256": Self.digest]
                if patched { pin["patch"] = ["file": "legacy"] }
                let data = try JSONSerialization.data(withJSONObject: pin)
                seal["Resources/pi-stock.json"] = ["hash2": Data(SHA256.hash(data: data))]
                try write("Resources/pi-stock.json", data)
            }
            if sdk { resources["dist/bundle/index.js"] = "sdk" }
            for (name, value) in resources {
                let path = "Resources/pi-engine/\(name)"
                let data = Data(value.utf8)
                seal[path] = ["hash2": Data(SHA256.hash(data: data))]
                try write(path, data)
            }
            try write("Resources/pi-engine/not-sealed.js", Data("do not copy".utf8))
            try write("Helpers/node", Self.node)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: contents.appendingPathComponent("Helpers/node").path)
            try write("_CodeSignature/CodeResources", PropertyListEncoder().encode(["files2": seal]))
        }

        func write(_ name: String, _ data: Data) throws {
            let file = contents.appendingPathComponent(name)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }

        func seed(verifyApp: () throws -> Void = {}) throws -> Bool {
            try BundledPiBridge.seed(support: support, contents: contents, verifyApp: verifyApp) { copy, hash in
                guard try Data(contentsOf: copy) == Self.node, hash == Self.hash else { throw HarnessFailure.signature }
            }
        }
    }

    @Test func installsOnlySealedRuntimeOnceAndRespectsUninstall() async throws {
        let fixture = try Fixture(scratch.make())
        let userFiles = ["pi/auth.json", "pi/settings.json", "pi/sessions/session.jsonl", "pi/your-extensions/local.js",
                         "skills/installed/example/SKILL.md", "state.json"].map { fixture.support.appendingPathComponent($0) }
        for file in userFiles {
            try fixture.files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("keep".utf8).write(to: file)
        }
        #expect(try fixture.seed())
        // Sparkle replaces the original app, including the SDK, Node and its resource seal.
        try fixture.files.removeItem(at: fixture.contents)
        let tree = try #require(fixture.store.active("pi"))
        let engine = try #require(BundledPiEngine(contents: tree))
        #expect(engine.version == "1.10.0")
        #expect(try Data(contentsOf: engine.node) == Fixture.node)
        #expect(try Data(contentsOf: engine.packageDirectory.appendingPathComponent("dist/index.js")) == Data("modular-sdk".utf8))
        #expect(fixture.store.previous("pi") == nil)
        let package = tree.appendingPathComponent("Resources/pi-engine")
        #expect(try Data(contentsOf: package.appendingPathComponent("node_modules/example/index.js")) == Data("dependency".utf8))
        #expect(!fixture.files.fileExists(atPath: package.appendingPathComponent("not-sealed.js").path))
        #expect(try !fixture.seed(verifyApp: { throw HarnessFailure.signature }))
        let installer = HarnessInstaller(root: fixture.root, catalog: fixture.root, key: Data())
        try await installer.uninstall("pi")
        #expect(try !fixture.seed())
        #expect(fixture.store.active("pi") == nil)
        for file in userFiles { #expect(try Data(contentsOf: file) == Data("keep".utf8)) }
    }

    @Test func neverRepairsAnExistingManagedPointer() throws {
        let fixture = try Fixture(scratch.make())
        let destination = fixture.root.appendingPathComponent("pi")
        let pointer = destination.appendingPathComponent("current.json")
        try fixture.files.createDirectory(at: destination, withIntermediateDirectories: true)
        for contents in [#"{"active":"9.0.0","previous":"8.0.0"}"#, "broken"] {
            try Data(contents.utf8).write(to: pointer)
            #expect(try !fixture.seed(verifyApp: { throw HarnessFailure.signature }))
            #expect(try Data(contentsOf: pointer) == Data(contents.utf8))
            #expect(try fixture.files.contentsOfDirectory(atPath: destination.path) == ["current.json"])
        }
    }

    @Test func appReplacementDuringValidationDoesNotPublish() throws {
        let fixture = try Fixture(scratch.make())
        #expect(throws: HarnessFailure.changed) {
            try fixture.seed { try fixture.write("_CodeSignature/CodeResources", Data("new seal".utf8)) }
        }
        #expect(!fixture.files.fileExists(atPath: fixture.root.path))
    }

    @Test func concurrentInstallerAlwaysWins() throws {
        let fixture = try Fixture(scratch.make())
        let destination = fixture.root.appendingPathComponent("pi")
        let pointer = destination.appendingPathComponent("current.json")
        let newer = Data(#"{"active":"9.0.0"}"#.utf8)
        let installed = try fixture.seed {
            try fixture.files.createDirectory(at: destination, withIntermediateDirectories: true)
            try newer.write(to: pointer)
        }
        #expect(!installed)
        #expect(try Data(contentsOf: pointer) == newer)
        #expect(try fixture.files.contentsOfDirectory(atPath: fixture.root.path) == ["pi"])
    }

    @Test func rejectsUnauthenticatedAndChangedInputsWithoutActivating() throws {
        let fixture = try Fixture(scratch.make())
        #expect(throws: HarnessFailure.signature) { try fixture.seed { throw HarnessFailure.signature } }
        try fixture.write("Helpers/node", Data("replacement".utf8))
        #expect(throws: HarnessFailure.signature) { try fixture.seed() }
        try fixture.write("Helpers/node", Fixture.node)
        try fixture.write("Resources/pi-engine/dist/bundle/cli.js", Data("replacement".utf8))
        #expect(throws: HarnessFailure.digest) { try fixture.seed() }
        #expect(try fixture.files.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
        try fixture.write("Resources/pi-engine/dist/bundle/cli.js", Data("cli".utf8))
        #expect(try fixture.seed())
    }

    @Test func refusesIncompleteUnsafeAndLinkedLayouts() throws {
        let missing = try Fixture(scratch.make(), sdk: false)
        #expect(throws: HarnessFailure.digest) { try missing.seed() }
        let unpinned = try Fixture(scratch.make(), pinned: false)
        #expect(throws: HarnessFailure.layout) { try unpinned.seed() }
        let patched = try Fixture(scratch.make(), patched: true)
        #expect(throws: HarnessFailure.manifest) { try patched.seed() }
        let invalid = try Fixture(scratch.make(), version: "../outside")
        #expect(throws: HarnessFailure.manifest) { try invalid.seed() }
        let linked = try Fixture(scratch.make())
        let other = try scratch.make()
        try linked.files.createSymbolicLink(at: linked.root, withDestinationURL: other)
        #expect(throws: HarnessFailure.layout) { try linked.seed() }
        #expect(try linked.files.contentsOfDirectory(atPath: other.path).isEmpty)
        let source = try Fixture(scratch.make())
        let cli = source.contents.appendingPathComponent("Resources/pi-engine/dist/bundle/cli.js")
        let real = other.appendingPathComponent("cli.js")
        try source.files.moveItem(at: cli, to: real)
        try source.files.createSymbolicLink(at: cli, withDestinationURL: real)
        #expect(throws: HarnessFailure.layout) { try source.seed() }
        #expect(source.store.active("pi") == nil)
        let nodeLink = try Fixture(scratch.make())
        let node = nodeLink.contents.appendingPathComponent("Helpers/node")
        let outside = other.appendingPathComponent("node")
        try nodeLink.files.moveItem(at: node, to: outside)
        try nodeLink.files.createSymbolicLink(at: node, withDestinationURL: outside)
        #expect(throws: HarnessFailure.layout) { try nodeLink.seed() }
        #expect(nodeLink.store.active("pi") == nil)
    }
}
