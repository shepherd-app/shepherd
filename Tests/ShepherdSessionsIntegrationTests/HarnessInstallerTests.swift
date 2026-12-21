import CryptoKit
import Foundation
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
            let name = id == "pi" ? "node" : "kestrel"
            var entries = [TestZip.Entry("Helpers/\(name)", Data(version.utf8), mode: malformed ? 0o100644 : 0o100755)]
            if id == "pi" { entries.append(.file("Resources/pi-engine/dist/bundle/cli.js", "// cli")) }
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
