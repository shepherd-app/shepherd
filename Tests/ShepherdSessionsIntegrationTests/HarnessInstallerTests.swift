import CryptoKit
import Foundation
import ShepherdCore
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

struct HarnessInstallerTests {
    private let scratch = ScratchDirectories()

    @Test func installUpdateRecoverAndRemoveOnlyRuntimeFiles() async throws {
        let support = try scratch.make()
        let root = support.appendingPathComponent("harnesses")
        let account = support.appendingPathComponent("account.json")
        try Data("keep".utf8).write(to: account)
        let store = HarnessRuntimeStore(root: root)
        let key = Curve25519.Signing.PrivateKey()
        let fixtures = Locked<[String: Data]>([:])
        let server = try LoopbackServer { fd in
            guard let head = LoopbackServer.readHead(fd)?.head,
                  let path = head.split(separator: " ").dropFirst().first,
                  let data = fixtures.withValue({ $0[String(path)] }) else { return }
            let header = "HTTP/1.1 200 OK\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
            LoopbackServer.writeAll(fd, Data(header.utf8) + data)
        }
        defer { server.stop() }
        let catalog = try #require(URL(string: "http://127.0.0.1:\(server.port)/test/catalog.json"))
        let installer = HarnessInstaller(root: root, catalog: catalog, key: key.publicKey.rawRepresentation)
        func publish(_ version: String, id: String = "kestrel", malformed: Bool = false) async throws -> HarnessRelease {
            let name = id == "pi" ? "node" : id
            var entries = [TestZip.Entry("Helpers/\(name)", Data(version.utf8), mode: malformed ? 0o100644 : 0o100755)]
            if id == "pi" { entries.append(.file("Resources/pi-engine/dist/cli.js", "// cli")) }
            let archive = TestZip.make(entries)
            let hash = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
            let payload = try JSONSerialization.data(withJSONObject: ["format": 1, "releases": [[
                "id": id, "version": version, "archive": "runtime.zip", "api": 1, "bytes": archive.count,
                "sha256": hash, "notes": "Test release"
            ]]])
            let envelope = try JSONEncoder().encode(["payload": payload, "signature": key.signature(for: payload)])
            fixtures.withValue { $0 = ["/test/catalog.json": envelope, "/test/runtime.zip": archive] }
            let releases = try await installer.check()
            return try #require(releases.first)
        }

        let pi = try await publish("1.0.0", id: "pi")
        try await installer.install(pi)
        // Not even a correctly signed loopback catalog may select a Muse binary.
        await #expect(throws: HarnessFailure.manifest) { _ = try await publish("1.5.1", id: "muse") }
        #expect(store.active("muse") == nil)
        let first = try await publish("1.0.0")
        try await installer.install(first)
        let second = try await publish("2.0.0")
        await #expect(throws: HarnessFailure.changed) { try await installer.install(first) }
        try await installer.install(second)
        #expect(store.active("kestrel")?.lastPathComponent == "2.0.0")
        #expect(store.previous("kestrel")?.lastPathComponent == "1.0.0")
        try await installer.rollback("kestrel")
        #expect(store.active("kestrel")?.lastPathComponent == "1.0.0")
        try await installer.install(second)
        let bad = try await publish("3.0.0", malformed: true)
        await #expect(throws: HarnessFailure.layout) { try await installer.install(bad) }
        fixtures.withValue { $0["/test/runtime.zip"] = Data(repeating: 0, count: bad.bytes) }
        await #expect(throws: HarnessFailure.digest) { try await installer.install(bad) }
        #expect(store.active("kestrel")?.lastPathComponent == "2.0.0")
        #expect(store.previous("kestrel")?.lastPathComponent == "1.0.0")
        try await installer.uninstall("kestrel")
        #expect(store.active("kestrel") == nil)
        #expect(store.previous("kestrel") == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("kestrel/versions").path))
        #expect(store.active("pi")?.lastPathComponent == "1.0.0")
        #expect(try Data(contentsOf: account) == Data("keep".utf8))
    }

    /// Google's own layout from a loopback server, with scripts for programs.
    @Test func antigravityInstallsUpdatesRollsBackAndIsRemoved() async throws {
        let support = try scratch.make(), root = support.appendingPathComponent("harnesses")
        let store = HarnessRuntimeStore(root: root)
        let threads = support.appendingPathComponent("antigravity/sessions")
        try FileManager.default.createDirectory(at: threads, withIntermediateDirectories: true)
        let google = try AntigravityReleaseServer()
        defer { google.stop() }
        let installer = HarnessInstaller(root: root, catalog: root, key: Data(), antigravity: .init(base: google.base, verify: { program in
            guard try Data(contentsOf: program).starts(with: Data("#!".utf8)) else { throw HarnessUnsigned() }
        }))
        func publish(_ version: String, entries: [TestTar.Entry]? = nil, sha512: String? = nil) async throws -> AntigravityRelease {
            google.publish(version, entries: entries, sha512: sha512)
            return try await installer.antigravityRelease()
        }
        func program(_ tree: URL?) throws -> URL { try #require(tree).appendingPathComponent("agy") }
        let discovery = AntigravityDiscovery(runtimes: store, loginPath: { "/usr/bin:/bin" }, verify: { _ in })
        #expect(discovery.refresh() == .missing)

        try await installer.installAntigravity(try await publish("1.6.2"))
        #expect(google.requests == ["/cli/latest", "/cli/1.6.2/manifest.json", "/cli/1.6.2-577/darwin-arm/cli_mac_arm64.tar.gz"])
        let first = try program(store.active("antigravity"))
        #expect(discovery.snapshot == nil, "installed, not looked at yet")
        #expect(discovery.refresh() == .ready(version: "1.6.2", binary: first))

        try await installer.installAntigravity(try await publish("1.6.3"))
        let second = try program(store.active("antigravity"))
        #expect(second != first && FileManager.default.isExecutableFile(atPath: first.path), "a running thread keeps the version it started on")
        #expect(discovery.snapshot == .ready(version: "1.6.2", binary: first), "an update never makes it unavailable")
        #expect(discovery.refresh() == .ready(version: "1.6.3", binary: second))

        try await installer.rollback("antigravity")
        #expect(discovery.refresh() == .ready(version: "1.6.2", binary: first))
        #expect(store.previous("antigravity")?.lastPathComponent == "1.6.3")

        let altered = try await publish("1.6.4", sha512: String(repeating: "0", count: 128))
        await #expect(throws: AntigravityDistribution.Failure.verification) { try await installer.installAntigravity(altered) }
        let unsigned = try await publish("1.6.4", entries: [.init("antigravity", Data("not signed".utf8))])
        await #expect(throws: AntigravityDistribution.Failure.verification) { try await installer.installAntigravity(unsigned) }
        let unsafe = try await publish("1.6.4", entries: [.init("../antigravity", Data("#!/bin/sh\n".utf8))])
        await #expect(throws: HarnessFailure.archive) { try await installer.installAntigravity(unsafe) }
        let moved = try await publish("1.6.4")
        google.redirectArchives()
        await #expect(throws: HarnessFailure.download) { try await installer.installAntigravity(moved) }
        #expect(!google.requests.contains("/moved"))
        #expect(store.active("antigravity")?.lastPathComponent == "1.6.2")
        let left = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("antigravity").path)
        #expect(Set(left) == ["current.json", "versions"], "a failed install leaves nothing behind")

        // A later Shepherd can need more than the version kept to roll back to.
        let old = root.appendingPathComponent("antigravity/versions/1.6.0")
        try FileManager.default.copyItem(at: first.deletingLastPathComponent(), to: old)
        let pointer = root.appendingPathComponent("antigravity/current.json")
        try Data(#"{"active":"1.6.2","previous":"1.6.0"}"#.utf8).write(to: pointer)
        await #expect(throws: AntigravityDistribution.Failure.tooOld(version: "1.6.0")) { try await installer.rollback("antigravity") }

        try await installer.uninstall("antigravity")
        #expect(store.active("antigravity") == nil && discovery.snapshot == .missing)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("antigravity/versions").path))
        #expect(FileManager.default.fileExists(atPath: threads.path), "its threads stay")
    }

    /// OpenAI's npm package from a loopback server, with scripts for programs.
    @Test func codexInstallsUpdatesRollsBackAndIsRemoved() async throws {
        let support = try scratch.make(), root = support.appendingPathComponent("harnesses")
        let store = HarnessRuntimeStore(root: root), files = FileManager.default
        let threads = support.appendingPathComponent("codex/sessions")
        try files.createDirectory(at: threads, withIntermediateDirectories: true)
        let npm = try CodexReleaseServer()
        defer { npm.stop() }
        let installer = HarnessInstaller(root: root, catalog: root, key: Data(), codex: .init(base: npm.base, verify: { program in
            guard try Data(contentsOf: program).starts(with: Data("#!".utf8)) else { throw HarnessUnsigned() }
        }))
        func program(_ tree: URL?) throws -> URL { try #require(tree).appendingPathComponent("bin/codex") }
        let discovery = CodexDiscovery(runtimes: store, loginPath: { "/usr/bin:/bin" }, verify: { _ in })
        #expect(discovery.refresh() == .missing)

        npm.publish("0.154.0")
        try await installer.installCodex(try await installer.codexRelease())
        #expect(npm.requests == ["/@openai/codex/latest", "/@openai/codex/0.154.0-darwin-arm64", "/@openai/codex/-/codex-0.154.0-darwin-arm64.tgz"])
        let tree = try #require(store.active("codex")), first = try program(tree)
        #expect(Set(try files.subpathsOfDirectory(atPath: tree.path)) == ["bin", "bin/codex", "codex-path", "codex-path/rg", "codex-package.json"],
                "OpenAI's own layout, and nothing else from the package")
        #expect(files.isExecutableFile(atPath: tree.appendingPathComponent("codex-path/rg").path))
        #expect(!files.isExecutableFile(atPath: tree.appendingPathComponent("codex-package.json").path))
        #expect(discovery.snapshot == nil, "installed, not looked at yet")
        #expect(discovery.refresh() == .ready(version: "0.154.0", binary: first))

        npm.publish("0.155.0")
        try await installer.installCodex(try await installer.codexRelease())
        let second = try program(store.active("codex"))
        #expect(second != first && files.isExecutableFile(atPath: first.path), "a running thread keeps the version it started on")
        #expect(discovery.snapshot == .ready(version: "0.154.0", binary: first), "an update never makes it unavailable")
        #expect(discovery.refresh() == .ready(version: "0.155.0", binary: second))
        try await installer.rollback("codex")
        #expect(discovery.refresh() == .ready(version: "0.154.0", binary: first))
        #expect(store.previous("codex")?.lastPathComponent == "0.155.0")

        func refused<Failure: Error & Equatable>(_ failure: Failure, _ why: Comment) async throws {
            let release = try await installer.codexRelease()
            await #expect(throws: failure, why) { try await installer.installCodex(release) }
        }
        npm.publish("0.156.0", sha512: Data(count: 64))
        try await refused(CodexDistribution.Failure.verification, "another checksum")
        npm.publish("0.156.0", entries: [.init(CodexReleaseServer.folder + "bin/codex", Data("not signed".utf8))])
        try await refused(CodexDistribution.Failure.verification, "unsigned")
        npm.publish("0.156.0", unpackedSize: 1_000)
        try await refused(HarnessFailure.archive, "another size")
        npm.publish("0.156.0", entries: CodexReleaseServer.package("0.156.0") + [.init("package/../../x", Data("x".utf8))])
        try await refused(HarnessFailure.archive, "a name that climbs out")
        npm.publish("0.156.0")
        npm.redirectArchives()
        try await refused(HarnessFailure.download, "a redirect")
        #expect(!npm.requests.contains("/moved"))
        #expect(store.active("codex")?.lastPathComponent == "0.154.0")
        let left = try files.contentsOfDirectory(atPath: root.appendingPathComponent("codex").path)
        #expect(Set(left) == ["current.json", "versions"], "a failed install leaves nothing behind")

        // A later Shepherd can need more than the version kept to roll back to.
        try files.copyItem(at: tree, to: root.appendingPathComponent("codex/versions/0.153.0"))
        try Data(#"{"active":"0.154.0","previous":"0.153.0"}"#.utf8).write(to: root.appendingPathComponent("codex/current.json"))
        await #expect(throws: CodexDistribution.Failure.tooOld(version: "0.153.0")) { try await installer.rollback("codex") }

        try await installer.uninstall("codex")
        #expect(store.active("codex") == nil && discovery.snapshot == .missing)
        #expect(!files.fileExists(atPath: root.appendingPathComponent("codex/versions").path))
        #expect(files.fileExists(atPath: threads.path), "its threads and sign-in stay")
    }

    /// Quitting Shepherd during a download leaves its staging folder, which can hold hundreds of megabytes.
    @Test func installAndUninstallRemoveWhatAnInterruptedInstallLeft() async throws {
        let root = try scratch.make().appendingPathComponent("harnesses"), files = FileManager.default
        let npm = try CodexReleaseServer()
        defer { npm.stop() }
        let installer = HarnessInstaller(root: root, catalog: root, key: Data(), codex: .init(base: npm.base, verify: { _ in }))
        let codex = root.appendingPathComponent("codex"), other = root.appendingPathComponent("claude/.install-x")
        func interrupt() throws {
            let tree = codex.appendingPathComponent(".install-x/runtime/bin")
            try files.createDirectory(at: tree, withIntermediateDirectories: true)
            try Data("partial".utf8).write(to: codex.appendingPathComponent(".install-x/release.tar.gz"))
            try Data("partial".utf8).write(to: tree.appendingPathComponent("codex"))
        }
        try files.createDirectory(at: other, withIntermediateDirectories: true)

        try interrupt()
        npm.publish("0.154.0")
        try await installer.installCodex(try await installer.codexRelease())
        #expect(Set(try files.contentsOfDirectory(atPath: codex.path)) == ["current.json", "versions"])

        try interrupt()
        try await installer.uninstall("codex")
        #expect(try files.contentsOfDirectory(atPath: codex.path).isEmpty)
        #expect(files.fileExists(atPath: other.path), "another harness's install has its own lock")
    }

    @Test func museCatalogWaitsForInitializationBeforeListingModels() async throws {
        let home = try makeScratchDirectory("muse-catalog")
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = home.appendingPathComponent("muse")
        let script = #"""
        #!/bin/sh
        set -eu
        test "$1" = serve
        test -z "${META_API_KEY:-}"
        IFS= read -r hello
        case "$hello" in *'"method":"initialize"'*) ;; *) exit 1 ;; esac
        echo '{"jsonrpc":"2.0","id":1,"result":{"schema":{"version":1}}}'
        IFS= read -r ready
        case "$ready" in *'"method":"initialized"'*) ;; *) exit 2 ;; esac
        IFS= read -r account
        case "$account" in *'"method":"account/read"'*) ;; *) exit 3 ;; esac
        echo '{"jsonrpc":"2.0","id":2,"result":{"state":"accountLogin"}}'
        IFS= read -r query
        case "$query" in *'"method":"model/list"'*) ;; *) exit 4 ;; esac
        echo '{"jsonrpc":"2.0","id":3,"result":{"models":[{"modelId":"fixture","isDefault":true}]}}'
        """#
        try Data(script.utf8).write(to: fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let env = MuseHarness.environment(home: home, inherited: ["HOME": home.path, "META_API_KEY": "not-selected"])
        let list = try MuseHarness.catalog(binary: fixture, home: home, environment: env)
        #expect(list.models == ["meta/fixture"])

        let root = home.appendingPathComponent("harnesses")
        #if SHEPHERD_MANAGED_ENGINES
        let engine = PiEngine.managed(root: root)
        #else
        let engine = PiSetup.app.engine
        #endif
        let pi = PiSetup(engine: engine, home: home.appendingPathComponent("pi"), userHome: home.path)
        let host = try ScratchServer(dir: home, pi: pi)
        defer { host.stop() }
        let server = host.server
        #if SHEPHERD_MANAGED_ENGINES
        #expect(server.offeredModels().enabledHarnesses == [])
        #else
        #expect(server.enabledHarnesses == [.pi])
        #expect(server.offeredModels().models == ScratchServer.standInModels.models)
        server.setHarnesses(["muse": true])
        #expect(server.enabledHarnesses == [.pi])
        server.setHarnesses([:])
        #endif
        let installation = root.appendingPathComponent("muse")
        let helpers = installation.appendingPathComponent("versions/1.0.0-R100.1/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        // The harness owns a separate state directory alongside the installations.
        try FileManager.default.moveItem(at: fixture, to: helpers.appendingPathComponent("muse"))
        try Data(#"{"active":"1.0.0-R100.1"}"#.utf8).write(to: installation.appendingPathComponent("current.json"))
        server.harnessInstallationChanged()
        let offer = server.offeredModels()
        #if SHEPHERD_MANAGED_ENGINES
        #expect(offer.enabledHarnesses == ["muse"])
        #expect(offer.forNewThreads.defaultModel == "muse:meta/fixture")
        #else
        #expect(offer.enabledHarnesses == ["pi", "muse"])
        #expect(offer.forNewThreads.defaultModel == ScratchServer.standInModels.defaultModel)
        #expect(offer.forNewThreads.models == ScratchServer.standInModels.models + ["muse:meta/fixture"])
        #endif
        #expect(try await server.spawnModel("muse:").get() == "muse:meta/fixture")
        server.setHarnesses(["muse": false])
        #if SHEPHERD_MANAGED_ENGINES
        #expect(server.offeredModels().enabledHarnesses == [])
        #else
        #expect(server.enabledHarnesses == [.pi])
        #endif
        await #expect(throws: AgentStartFailure.self) { try await server.spawnModel("muse:meta/fixture").get() }
    }

    @Test func acceptsDittoProducedRuntime() throws {
        let folder = try scratch.make()
        let source = folder.appendingPathComponent("source")
        let helpers = source.appendingPathComponent("Helpers")
        let zip = folder.appendingPathComponent("test.zip")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: helpers.appendingPathComponent("kestrel"))
        let result = try BoundedCommand.run(["/usr/bin/ditto", "-c", "-k", "--norsrc", source.path, zip.path],
                                            environment: [:], timeout: 10)
        try #require(result.status == 0)
        try HarnessArchive.validate(Data(contentsOf: zip))
    }

    @Test func rejectsValidSignatureFromAnotherPublisher() {
        #expect(throws: HarnessFailure.claudeSignature) {
            try ClaudeRelease.verifySigner(URL(fileURLWithPath: "/usr/bin/true"))
        }
    }

    @Test func streamsBoundedDownloadsToDiskWithoutFollowingRedirects() async throws {
        let server = try LoopbackServer { fd in
            guard let head = LoopbackServer.readHead(fd)?.head else { return }
            let status = head.contains("/redirect") ? "302 Found\r\nLocation: /binary" : "200 OK"
            LoopbackServer.writeAll(fd, Data("HTTP/1.1 \(status)\r\nConnection: close\r\n\r\n12345".utf8))
        }
        defer { server.stop() }
        let base = try #require(URL(string: "http://127.0.0.1:\(server.port)"))
        let directory = try scratch.make()
        for (name, limit) in [("binary", 5), ("redirect", 5), ("oversize", 4)] {
            let file = directory.appendingPathComponent(name)
            try Data().write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            let url = base.appendingPathComponent(name)
            if name == "binary" {
                let response = try await HarnessCatalog.fetch(url, limit: limit, output: handle)
                #expect(response.isEmpty)
                #expect(try Data(contentsOf: file) == Data("12345".utf8))
            } else {
                await #expect(throws: HarnessFailure.download) {
                    try await HarnessCatalog.fetch(url, limit: limit, output: handle)
                }
                #expect(try Data(contentsOf: file).count <= limit)
            }
        }
        #expect(server.connections.current == 3)
    }

    @Test func rejectsRedirectAndOversizeResponses() async throws {
        let server = try LoopbackServer { fd in
            guard let head = LoopbackServer.readHead(fd)?.head else { return }
            let response = head.contains("/redirect") ? "302 Found\r\nLocation: /large" : "200 OK"
            LoopbackServer.writeAll(fd, Data("HTTP/1.1 \(response)\r\nConnection: close\r\n\r\n12345".utf8))
        }
        defer { server.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)"))
        await #expect(throws: HarnessFailure.download) {
            try await HarnessCatalog.fetch(url.appendingPathComponent("redirect"), limit: 5)
        }
        #expect(server.connections.current == 1)
        for address in ["https://127.0.0.1", "http://localhost", "http://user@127.0.0.1", "http://127.0.0.1.example"] {
            let invalid = try #require(URL(string: address))
            await #expect(throws: HarnessFailure.endpoint) { try await HarnessCatalog.fetch(invalid, limit: 5) }
        }
        await #expect(throws: HarnessFailure.download) {
            try await HarnessCatalog.fetch(url.appendingPathComponent("large"), limit: 4)
        }
    }
}
