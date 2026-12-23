import CryptoKit
import Foundation
import ShepherdTestKit

/// A maker's release files on loopback.
private final class ReleaseServer: Sendable {
    let fixtures = Locked<[String: Data]>([:])
    let paths = Locked<[String]>([])
    /// The archive that answers with a redirect to `/moved`; nil while none does.
    let moved = Locked<String?>(nil)
    let server: LoopbackServer

    init() throws {
        server = try LoopbackServer { [fixtures, paths, moved] fd in
            guard let head = LoopbackServer.readHead(fd)?.head,
                  let path = head.split(separator: " ").dropFirst().first.map(String.init) else { return }
            paths.withValue { $0.append(path) }
            guard let data = fixtures.withValue({ $0[path] }) else { return }
            let status = moved.current.map(path.hasSuffix) == true ? "302 Found\r\nLocation: /moved" : "200 OK"
            LoopbackServer.writeAll(fd, Data("HTTP/1.1 \(status)\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n".utf8) + data)
        }
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(server.port)\(path)")! }
}

/// Google's release bucket for Antigravity on loopback: `cli/latest`, a version's manifest and its archive, with a script
/// that prints the version as the program. It is unsigned, so a test gives the installer a verifier that accepts it.
public final class AntigravityReleaseServer: Sendable {
    private let server: ReleaseServer
    public let base: URL

    public init() throws {
        server = try ReleaseServer()
        base = server.url("/cli/")
    }

    public func stop() { server.server.stop() }

    /// The paths asked for, in order.
    public var requests: [String] { server.paths.current }

    /// Archives answer with a redirect to `/moved` from now on.
    public func redirectArchives() { server.moved.withValue { $0 = "cli_mac_arm64.tar.gz" } }

    /// Makes `version` the latest. `entries` and `sha512` replace what its archive holds and the checksum published for it.
    public func publish(_ version: String, entries: [TestTar.Entry]? = nil, sha512: String? = nil) {
        let archive = TestTar.make(entries ?? [.init("antigravity", Data("#!/bin/sh\necho \(version)\n".utf8))])
        let path = "\(version)-577/darwin-arm/cli_mac_arm64.tar.gz"
        let digest = SHA512.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let manifest = #"{"version":"\#(version)","platforms":{"darwin-arm":{"url":"\#(base.absoluteString)\#(path)","sha512":"\#(sha512 ?? digest)"}}}"#
        server.fixtures.withValue {
            $0 = ["/cli/latest": Data("\(version)\n".utf8), "/cli/\(version)/manifest.json": Data(manifest.utf8),
                  "/cli/\(path)": archive, "/moved": archive]
        }
    }
}

/// `@openai/codex` on npm's registry, on loopback: its latest version, that version's Apple silicon build, and the package,
/// laid out as OpenAI's with scripts for programs.
public final class CodexReleaseServer: Sendable {
    private let server: ReleaseServer
    public let base: URL
    public static let folder = "package/vendor/aarch64-apple-darwin/"

    public init() throws {
        server = try ReleaseServer()
        base = server.url("/@openai/codex/")
    }

    public func stop() { server.server.stop() }

    /// The paths asked for, in order.
    public var requests: [String] { server.paths.current }

    /// Archives answer with a redirect to `/moved` from now on.
    public func redirectArchives() { server.moved.withValue { $0 = ".tgz" } }

    public static func package(_ version: String) -> [TestTar.Entry] {
        [.init(folder + "bin/codex", Data("#!/bin/sh\necho 'codex-cli \(version)'\n".utf8)),
         .init(folder + "codex-path/rg", Data("#!/bin/sh\n".utf8)),
         .init(folder + "codex-package.json", Data("{}".utf8), mode: "0000644"),
         .init("package/package.json", Data(#"{"scripts":{"postinstall":"exit 1"}}"#.utf8), mode: "0000644")]
    }

    /// Makes `version` the latest. The rest replaces what its package holds and what npm says of it.
    public func publish(_ version: String, entries: [TestTar.Entry]? = nil, sha512: Data? = nil, unpackedSize: Int? = nil, fileCount: Int? = nil) {
        let entries = entries ?? Self.package(version), archive = TestTar.make(entries), build = "\(version)-darwin-arm64"
        let integrity = (sha512 ?? Data(SHA512.hash(data: archive))).base64EncodedString()
        let dist = """
        {"tarball":"\(base.absoluteString)-/codex-\(build).tgz","integrity":"sha512-\(integrity)",\
        "unpackedSize":\(unpackedSize ?? entries.reduce(0) { $0 + $1.data.count }),"fileCount":\(fileCount ?? entries.count)}
        """
        server.fixtures.withValue {
            $0 = ["/@openai/codex/latest": Data(#"{"name":"@openai/codex","version":"\#(version)"}"#.utf8),
                  "/@openai/codex/\(build)": Data(#"{"name":"@openai/codex","version":"\#(build)","dist":\#(dist)}"#.utf8),
                  "/@openai/codex/-/codex-\(build).tgz": archive, "/moved": archive]
        }
    }
}
