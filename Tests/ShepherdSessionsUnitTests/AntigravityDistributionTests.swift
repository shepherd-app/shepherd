import CryptoKit
import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

@Suite("Antigravity releases")
struct AntigravityDistributionTests {
    private let scratch = ScratchDirectories()
    private static let base = "https://storage.googleapis.com/antigravity-public/antigravity-cli/"
    private static let digest = String(repeating: "ab", count: 64)

    private func manifest(_ version: String, url: String, sha512: String = digest, platform: String = "darwin-arm") -> Data {
        Data(#"{"version":"\#(version)","platforms":{"\#(platform)":{"url":"\#(url)","sha512":"\#(sha512)"}}}"#.utf8)
    }

    private func archive(_ folder: String) -> String { Self.base + folder + "/darwin-arm/cli_mac_arm64.tar.gz" }

    private func digest(_ data: Data) -> String { SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    /// Google names a release with or without its build number, in the pointer and in the manifest.
    @Test func aReleaseComesFromGooglesManifestUnderItsPlainVersion() throws {
        let url = archive("1.6.3-6235377506320384")
        for (pointer, version) in [("1.6.3", "1.6.3"), ("1.6.3-6235377506320384", "1.6.3-6235377506320384"), ("1.6.3-6235377506320384", "1.6.3")] {
            let release = try AntigravityDistribution.google.release(pointer: pointer, manifest: manifest(version, url: url))
            #expect(release == AntigravityRelease(version: "1.6.3", archive: try #require(URL(string: url)), sha512: Self.digest))
        }
        #expect(try AntigravityDistribution.google.release(pointer: "1.6.3", manifest: manifest("1.6.3", url: archive("1.6.3"))).version == "1.6.3")
    }

    @Test func aReleaseThatIsNotGooglesOrNotWholeIsRefused() throws {
        func refused(_ data: Data, _ why: Comment, pointer: String = "1.6.3") {
            #expect(throws: AntigravityDistribution.Failure.release, why) { try AntigravityDistribution.google.release(pointer: pointer, manifest: data) }
        }
        let url = archive("1.6.3-62")
        for pointer in ["", "1.6", "1.06.3", "1.6.3-", "1.6.3-rc1", "../1.6.3", "1.6.3/..", "1.6.3-62\n"] {
            refused(manifest(pointer, url: url), "pointer \(pointer)", pointer: pointer)
        }
        refused(manifest("1.6.2", url: url), "another version's manifest")
        refused(manifest("1.6.3", url: url, sha512: String(repeating: "a", count: 64)), "a SHA-256")
        refused(manifest("1.6.3", url: url, sha512: String(repeating: "Z", count: 128)), "not a digest")
        refused(manifest("1.6.3", url: url, platform: "darwin-x64"), "no Apple silicon build")
        refused(Data("<html>".utf8), "not a manifest")
        let path = "antigravity-public/antigravity-cli/1.6.3-62/darwin-arm/cli_mac_arm64.tar.gz"
        for address in ["https://storage.googleapis.com.example/\(path)", "https://example.com/\(path)", "http://storage.googleapis.com/\(path)",
                        "https://user@storage.googleapis.com/\(path)", "https://storage.googleapis.com:8443/\(path)", url + "?x=1", url + "#x",
                        archive("1.6.2-62"), archive("1.6.3-62/../../other"), archive("1.6.3-62%2F.."), archive(""),
                        Self.base + "/darwin-arm/cli_mac_arm64.tar.gz", Self.base + "1.6.3-62/darwin-x64/cli_mac_x64.tar.gz"] {
            refused(manifest("1.6.3", url: address), "\(address)")
        }
        #expect(throws: AntigravityDistribution.Failure.tooOld(version: "1.6.0")) {
            try AntigravityDistribution.google.release(pointer: "1.6.0", manifest: manifest("1.6.0", url: archive("1.6.0-1")))
        }
    }

    @Test func onlyAProgramThatMatchesItsChecksumAndIsSignedIsKept() throws {
        let folder = try scratch.make(), file = folder.appendingPathComponent("release.tar.gz")
        let data = TestTar.make([.init("antigravity", Data("program".utf8))])
        try data.write(to: file)
        func release(_ sha512: String) throws -> AntigravityRelease {
            AntigravityRelease(version: "1.6.3", archive: try #require(URL(string: archive("1.6.3-62"))), sha512: sha512)
        }
        let trusting = AntigravityDistribution(base: AntigravityDistribution.google.base, verify: { _ in })
        #expect(throws: AntigravityDistribution.Failure.verification) {
            try trusting.unpack(file, release: release(Self.digest), into: folder.appendingPathComponent("altered"))
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("altered").path), "nothing is unpacked before the checksum")
        #expect(throws: AntigravityDistribution.Failure.verification) {
            try AntigravityDistribution.google.unpack(file, release: release(digest(data)), into: folder.appendingPathComponent("unsigned"))
        }
        let tree = folder.appendingPathComponent("good")
        try trusting.unpack(file, release: release(digest(data)), into: tree)
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree.path) == ["agy"])
        let program = tree.appendingPathComponent("agy")
        #expect(try Data(contentsOf: program) == Data("program".utf8) && FileManager.default.isExecutableFile(atPath: program.path))
    }

    @Test func anArchiveOfAnythingButTheOneProgramIsRefused() throws {
        let folder = try scratch.make(), program = Data(repeating: 42, count: 700), good = TestTar.Entry("antigravity", program)
        func extract(_ data: Data, limit: Int = 1 << 20) throws -> Data {
            let file = folder.appendingPathComponent(UUID().uuidString)
            try HarnessTarball.extract("antigravity", from: data, to: file, limit: limit)
            return try Data(contentsOf: file)
        }
        #expect(try extract(TestTar.make([good])) == program)
        #expect(try extract(TestTar.make([good]), limit: 700) == program)

        let entries: [(String, [TestTar.Entry])] = [
            ("absolute", [.init("/antigravity", program)]), ("climbing", [.init("../antigravity", program)]),
            ("prefixed", [.init("antigravity", program, prefix: "/tmp")]), ("another name", [.init("agy", program)]),
            ("symbolic link", [.init("antigravity", type: "2", link: "/bin/sh")]), ("hard link", [.init("antigravity", type: "1", link: "x")]),
            ("folder", [.init("antigravity", type: "5")]), ("a link beside it", [good, .init("x", type: "2", link: "/")]),
            ("two programs", [good, good]), ("empty", [.init("antigravity")]), ("nothing", []),
            ("a size it doesn't hold", [.init("antigravity", program, claimedSize: 5000)]),
            ("more than its size", [.init("antigravity", program, claimedSize: 100)]),
        ]
        for (why, list) in entries {
            #expect(throws: HarnessFailure.archive, "\(why)") { try extract(TestTar.make(list)) }
        }
        let whole = TestTar.make([good])
        var flipped = whole
        flipped[0] = 0
        for (why, data) in [("over the limit", nil), ("cut short", Data(whole.dropLast(9))),
                            ("not gzip", flipped), ("empty file", Data()), ("a flood of nothing", TestTar.gzip(Data(count: 4 << 20)))] as [(String, Data?)] {
            #expect(throws: HarnessFailure.archive, "\(why)") { try extract(data ?? whole, limit: data == nil ? 699 : 1 << 20) }
        }
    }
}
