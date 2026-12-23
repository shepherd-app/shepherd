import CryptoKit
import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

@Suite("Codex releases")
struct CodexDistributionTests {
    private let scratch = ScratchDirectories()
    private static let base = "https://registry.npmjs.org/@openai/codex/"
    private static let digest = Data(repeating: 0xab, count: 64)
    private static let folder = "package/vendor/aarch64-apple-darwin/"

    private func latest(_ version: String, name: String = "@openai/codex") -> Data { Data(#"{"name":"\#(name)","version":"\#(version)"}"#.utf8) }

    private func build(_ version: String = "0.180.0-darwin-arm64", name: String = "@openai/codex", tarball: String? = nil,
                       integrity: String = "sha512-" + digest.base64EncodedString(), size: String = "388522030", files: String = "43") -> Data {
        let tarball = tarball ?? Self.base + "-/codex-\(version).tgz"
        return Data(#"{"name":"\#(name)","version":"\#(version)","dist":{"tarball":"\#(tarball)","integrity":"\#(integrity)","unpackedSize":\#(size),"fileCount":\#(files)}}"#.utf8)
    }

    @Test func aReleaseIsOpenAIsOwnPackageOnNpm() throws {
        let version = try CodexDistribution.version(latest: latest("0.180.0"))
        #expect(try CodexDistribution.openAI.release(version, build: build())
                == CodexRelease(version: "0.180.0", archive: try #require(URL(string: Self.base + "-/codex-0.180.0-darwin-arm64.tgz")),
                                sha512: Self.digest, bytes: 388_522_030, files: 43))
    }

    @Test func aReleaseThatIsNotOpenAIsOrNotWholeIsRefused() {
        for version in ["", "0.180", "0.180.0-alpha.1", "0.180.0-darwin-arm64", "../0.180.0", "0.180.0/..", "0.0180.0"] {
            #expect(throws: CodexDistribution.Failure.release, "\(version)") { try CodexDistribution.version(latest: latest(version)) }
        }
        #expect(throws: CodexDistribution.Failure.release) { try CodexDistribution.version(latest: latest("0.180.0", name: "@openai/other")) }
        #expect(throws: CodexDistribution.Failure.tooOld(version: "0.153.9")) { try CodexDistribution.version(latest: latest("0.153.9")) }

        func refused(_ data: Data, _ why: Comment) {
            #expect(throws: CodexDistribution.Failure.release, why) { try CodexDistribution.openAI.release("0.180.0", build: data) }
        }
        refused(build("0.179.0-darwin-arm64"), "another version's build")
        refused(build("0.180.0-darwin-x64"), "an Intel build")
        refused(build(name: "codex"), "another package")
        refused(build(integrity: "sha256-" + Data(count: 32).base64EncodedString()), "a SHA-256")
        refused(build(integrity: "sha512-" + Data(count: 32).base64EncodedString()), "too short a digest")
        refused(build(integrity: "sha512-?"), "not a digest")
        for size in ["0", "-1", "1073741825"] { refused(build(size: size), "\(size) bytes") }
        for files in ["0", "5001"] { refused(build(files: files), "\(files) files") }
        refused(Data("<html>".utf8), "not a manifest")
        let path = "@openai/codex/-/codex-0.180.0-darwin-arm64.tgz"
        for address in ["https://registry.npmjs.org.example/\(path)", "https://example.com/\(path)", "http://registry.npmjs.org/\(path)",
                        "https://user@registry.npmjs.org/\(path)", "https://registry.npmjs.org:8443/\(path)",
                        "https://registry.npmjs.org/\(path)?x=1", Self.base + "-/../../codex-0.180.0-darwin-arm64.tgz",
                        Self.base + "-/codex-0.179.0-darwin-arm64.tgz"] {
            refused(build(tarball: address), "\(address)")
        }
    }

    @Test func onlyAPackageThatMatchesItsChecksumAndIsSignedIsKept() throws {
        let folder = try scratch.make(), file = folder.appendingPathComponent("release.tar.gz")
        let data = TestTar.make([.init(Self.folder + "bin/codex", Data("program".utf8))])
        try data.write(to: file)
        func release(_ sha512: Data) throws -> CodexRelease {
            CodexRelease(version: "0.180.0", archive: try #require(URL(string: Self.base)), sha512: sha512, bytes: 7, files: 1)
        }
        let whole = Data(SHA512.hash(data: data)), trusting = CodexDistribution(base: CodexDistribution.openAI.base, verify: { _ in })
        #expect(throws: CodexDistribution.Failure.verification) {
            try trusting.unpack(file, release: release(Self.digest), into: folder.appendingPathComponent("altered"))
        }
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("altered").path), "nothing is unpacked before the checksum")
        #expect(throws: CodexDistribution.Failure.verification) {
            try CodexDistribution.openAI.unpack(file, release: release(whole), into: folder.appendingPathComponent("unsigned"))
        }
        let tree = folder.appendingPathComponent("good")
        try trusting.unpack(file, release: release(whole), into: tree)
        #expect(try Data(contentsOf: tree.appendingPathComponent("bin/codex")) == Data("program".utf8))
    }

    @Test func aTreeKeepsItsFilesAndRefusesAnythingThatCouldLeaveIt() throws {
        let folder = try scratch.make(), files = FileManager.default, program = Data(repeating: 42, count: 700)
        let codex = TestTar.Entry(Self.folder + "bin/codex", program)
        func unpack(_ entries: [TestTar.Entry], bytes: Int? = nil, count: Int? = nil) throws -> URL {
            let tree = folder.appendingPathComponent(UUID().uuidString)
            try HarnessTarball.unpack(Self.folder, from: TestTar.make(entries), into: tree,
                                      bytes: bytes ?? entries.reduce(0) { $0 + $1.data.count }, files: count ?? entries.count)
            return tree
        }
        let tree = try unpack([codex, .init("resources/empty", prefix: "package/vendor/aarch64-apple-darwin", mode: "0000644"),
                               .init("package/README.md", Data("read".utf8)), .init("package/vendor/other/bin/codex", program)])
        #expect(Set(try files.subpathsOfDirectory(atPath: tree.path)) == ["bin", "bin/codex", "resources", "resources/empty"])
        #expect(try Data(contentsOf: tree.appendingPathComponent("bin/codex")) == program)
        #expect(!files.isExecutableFile(atPath: tree.appendingPathComponent("resources/empty").path))

        let refused: [(String, [TestTar.Entry])] = [
            ("absolute", [codex, .init("/tmp/x", program)]), ("an absolute prefix", [codex, .init("x", program, prefix: "/tmp")]),
            ("climbing", [codex, .init(Self.folder + "../../../../x", program)]), ("climbing outside its folder", [codex, .init("package/../x", program)]),
            ("a folder's name", [codex, .init(Self.folder + "bin/", program)]), ("here", [codex, .init(Self.folder + "./x", program)]),
            ("an empty part", [codex, .init(Self.folder + "bin//x", program)]), ("a backslash", [codex, .init(Self.folder + "a\\b", program)]),
            ("a line break", [codex, .init(Self.folder + "a\nb", program)]),
            ("symbolic link", [codex, .init(Self.folder + "x", type: "2", link: "/bin")]), ("hard link", [codex, .init(Self.folder + "x", type: "1", link: "/bin/sh")]),
            ("a link outside its folder", [codex, .init("package/x", type: "2", link: "/bin")]),
            ("folder", [codex, .init(Self.folder + "x", type: "5")]), ("a longer name to come", [codex, .init("x", program, type: "x")]),
            ("one name twice", [codex, codex]), ("one name in another case", [codex, .init(Self.folder + "bin/CODEX", program)]),
            ("a file that is a folder too", [codex, .init(Self.folder + "bin/codex/x", program)]),
            ("nothing", []),
        ]
        for (why, entries) in refused {
            #expect(throws: HarnessFailure.archive, "\(why)") { try unpack(entries) }
        }
        for (bytes, count) in [(699, 1), (701, 1), (700, 2), (0, 1), (HarnessTarball.expandedLimit + 1, 1)] {
            #expect(throws: HarnessFailure.archive, "\(bytes) bytes in \(count)") { try unpack([codex], bytes: bytes, count: count) }
        }
        #expect(throws: HarnessFailure.archive, "more files than npm says") { try unpack([codex, .init("package/x", program)], count: 1) }
        #expect(!files.fileExists(atPath: folder.appendingPathComponent("x").path))
    }
}
