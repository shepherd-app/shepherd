import CryptoKit
import Darwin
import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

struct HarnessCatalogTests {
    private let scratch = ScratchDirectories()
    private let key = Curve25519.Signing.PrivateKey()

    private func entry(_ version: String, api: Int = 1, archive: String = "pi.zip", bytes: Int = 42) -> [String: Any] {
        ["id": "pi", "version": version, "api": api, "bytes": bytes, "archive": archive,
         "sha256": String(repeating: "b", count: 64), "notes": "Test release"]
    }

    private func signed(_ releases: [[String: Any]]) throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: ["format": 1, "releases": releases])
        return try JSONEncoder().encode(["payload": payload, "signature": key.signature(for: payload)])
    }

    @Test func latestCompatibleIsNumericAndAuthenticated() throws {
        let data = try signed([entry("1.10.0"), entry("2.0.0", api: 2), entry("1.9.0")])
        let entries = try HarnessCatalog.verify(data, key: key.publicKey.rawRepresentation)
        #expect(entries.map(\.version) == ["1.10.0"])
        #expect(throws: HarnessFailure.signature) {
            try HarnessCatalog.verify(data, key: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        }
    }

    @Test func rejectsAmbiguousOrUnsafeSignedReleases() throws {
        for releases in [[entry("1.0.0"), entry("1.0.0")], [entry("../evil")], [entry("1.00.0")],
                         [entry("1.0.0", archive: "../bad.zip")], [entry("1.0.0", archive: "x%2Fy.zip")],
                         [entry("1.0.0", bytes: (256 << 20) + 1)]] {
            let data = try signed(releases)
            #expect(throws: HarnessFailure.manifest) { try HarnessCatalog.verify(data, key: key.publicKey.rawRepresentation) }
        }
    }

    @Test func refusesUnsafeZipMembersBeforeExtraction() throws {
        let safe = TestZip.make([.file("Helpers/node", "fixture")])
        try HarnessArchive.validate(safe)
        var mismatched = safe
        mismatched[30] = 47 // Local name is absolute, central name still looks safe.
        let unsafe: [TestZip.Entry] = [.file("Helpers/../escape", ""), .file("/Helpers/node", ""),
                                       .link("Helpers/node", to: "elsewhere", system: 0),
                                       .init("Helpers/huge", claimedSize: (1 << 30) + 1)]
        for zip in unsafe.map({ TestZip.make([$0]) }) + [mismatched, Data(safe.dropLast())] {
            #expect(throws: HarnessFailure.archive) { try HarnessArchive.validate(zip) }
        }
    }

    @Test func boundsActualStoredAndDeflatedSizes() throws {
        for deflated in [false, true] {
            var entry = TestZip.Entry("Helpers/node", Data(repeating: 42, count: 128 << 10))
            entry.deflated = deflated
            try HarnessArchive.validate(TestZip.make([entry]))
            entry.claimedSize = 1
            #expect(throws: HarnessFailure.archive) { try HarnessArchive.validate(TestZip.make([entry])) }
        }
    }

    @Test func refusesSymlinkedStorageOrConcurrentWriter() async throws {
        let root = try scratch.make()
        let outside = try scratch.make()
        let directory = root.appendingPathComponent("pi")
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        let installer = HarnessInstaller(root: root, catalog: root, key: Data())
        let lock = open(directory.path, O_RDONLY | O_DIRECTORY)
        try #require(lock >= 0)
        defer { close(lock) }
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)
        await #expect(throws: HarnessFailure.busy) { try await installer.uninstall("pi") }
        try #require(flock(lock, LOCK_UN) == 0)
        try files.createSymbolicLink(at: directory.appendingPathComponent("versions"), withDestinationURL: outside)
        await #expect(throws: HarnessFailure.layout) { try await installer.uninstall("pi") }
        await #expect(throws: HarnessFailure.layout) { try await installer.uninstall("..") }
        #expect(files.fileExists(atPath: outside.path))
    }
}
