import CryptoKit
import Foundation
import ShepherdTestKit

/// Google's release bucket for Antigravity on loopback: `cli/latest`, a version's manifest and its archive, with a script
/// that prints the version as the program. It is unsigned, so a test gives the installer a verifier that accepts it.
public final class AntigravityReleaseServer: Sendable {
    private let fixtures = Locked<[String: Data]>([:])
    private let paths = Locked<[String]>([])
    private let moves = Locked(false)
    private let server: LoopbackServer
    public let base: URL

    public init() throws {
        server = try LoopbackServer { [fixtures, paths, moves] fd in
            guard let head = LoopbackServer.readHead(fd)?.head,
                  let path = head.split(separator: " ").dropFirst().first.map(String.init) else { return }
            paths.withValue { $0.append(path) }
            guard let data = fixtures.withValue({ $0[path] }) else { return }
            let status = moves.current && path.hasSuffix("cli_mac_arm64.tar.gz") ? "302 Found\r\nLocation: /moved.tar.gz" : "200 OK"
            LoopbackServer.writeAll(fd, Data("HTTP/1.1 \(status)\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n".utf8) + data)
        }
        base = URL(string: "http://127.0.0.1:\(server.port)/cli/")!
    }

    public func stop() { server.stop() }

    /// The paths asked for, in order.
    public var requests: [String] { paths.current }

    /// Archives answer with a redirect to `/moved.tar.gz` from now on.
    public func redirectArchives() { moves.withValue { $0 = true } }

    /// Makes `version` the latest. `entries` and `sha512` replace what its archive holds and the checksum published for it.
    public func publish(_ version: String, entries: [TestTar.Entry]? = nil, sha512: String? = nil) {
        let archive = TestTar.make(entries ?? [.init("antigravity", Data("#!/bin/sh\necho \(version)\n".utf8))])
        let path = "\(version)-577/darwin-arm/cli_mac_arm64.tar.gz"
        let digest = SHA512.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let manifest = #"{"version":"\#(version)","platforms":{"darwin-arm":{"url":"\#(base.absoluteString)\#(path)","sha512":"\#(sha512 ?? digest)"}}}"#
        fixtures.withValue {
            $0 = ["/cli/latest": Data("\(version)\n".utf8), "/cli/\(version)/manifest.json": Data(manifest.utf8),
                  "/cli/\(path)": archive, "/moved.tar.gz": archive]
        }
    }
}
