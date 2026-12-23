import CryptoKit
import Foundation

/// One release in Google's own manifest, for Apple silicon.
public struct AntigravityRelease: Sendable, Equatable {
    public let version: String
    let archive: URL
    let sha512: String
}

/// Google's release bucket for the Antigravity CLI, never the private catalog. The manifest gives a checksum but no size,
/// so the download is bounded, and the program must also carry Google's signature.
struct AntigravityDistribution: Sendable {
    static let google = AntigravityDistribution(
        base: URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/")!,
        verify: { try AntigravityInstallation.verify($0) })
    static let archiveLimit = 512 << 20

    /// Ends in a slash. Every request stays under it.
    let base: URL
    let verify: @Sendable (URL) throws -> Void

    enum Failure: LocalizedError, Equatable {
        case release, verification
        case tooOld(version: String)

        var errorDescription: String? {
            switch self {
            case .release: "Couldn’t find a compatible Antigravity release from Google."
            case .verification: "Couldn’t verify Google’s Antigravity download. Your current installation hasn’t changed."
            case .tooOld(let version):
                "Antigravity \(version) is too old. Shepherd needs \(AntigravityInstallation.minimumVersion) or later."
            }
        }
    }

    func latest() async throws -> AntigravityRelease {
        let data = try await HarnessDownload.fetch(base.appendingPathComponent("latest"), limit: 64, output: nil)
        let pointer = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // Checked before it becomes part of an address.
        guard Self.version(pointer) != nil else { throw Failure.release }
        let manifest = try await HarnessDownload.fetch(base.appendingPathComponent("\(pointer)/manifest.json"), limit: 64 << 10, output: nil)
        return try release(pointer: pointer, manifest: manifest)
    }

    /// The version in Google's name for a release, which may end in a build number: 1.6.2-5778170989903872 is 1.6.2.
    static func version(_ name: String) -> String? {
        guard let match = name.wholeMatch(of: #/([0-9.]{5,32})(?:-[0-9]{1,20})?/#),
              HarnessRelease.versionNumbers(String(match.1)) != nil else { return nil }
        return String(match.1)
    }

    func release(pointer: String, manifest: Data) throws -> AntigravityRelease {
        struct Manifest: Decodable {
            struct Platform: Decodable { let url: String; let sha512: String }
            let version: String
            let platforms: [String: Platform]
        }
        guard let version = Self.version(pointer), let decoded = try? JSONDecoder().decode(Manifest.self, from: manifest),
              decoded.version == pointer || decoded.version == version, let entry = decoded.platforms["darwin-arm"],
              entry.sha512.wholeMatch(of: #/[a-f0-9]{128}/#) != nil else { throw Failure.release }
        // Compared as text, so nothing in the address can name another host, a login or a query.
        let root = base.absoluteString, file = "/darwin-arm/cli_mac_arm64.tar.gz"
        guard entry.url.hasPrefix(root), entry.url.hasSuffix(file), entry.url.utf8.count > root.utf8.count + file.utf8.count,
              Self.version(String(entry.url.dropFirst(root.count).dropLast(file.count))) == version,
              let archive = URL(string: entry.url) else { throw Failure.release }
        guard AntigravityInstallation.isSupported(version) else { throw Failure.tooOld(version: version) }
        return AntigravityRelease(version: version, archive: archive, sha512: entry.sha512)
    }

    func download(_ release: AntigravityRelease, to file: URL) async throws {
        try Data().write(to: file, options: .withoutOverwriting)
        _ = try await HarnessDownload.fetch(release.archive, limit: Self.archiveLimit, output: FileHandle(forWritingTo: file))
    }

    /// Puts the checked program in `tree` as `agy`. The archive calls it `antigravity`.
    func unpack(_ archive: URL, release: AntigravityRelease, into tree: URL) throws {
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard SHA512.hash(data: data).map({ String(format: "%02x", $0) }).joined() == release.sha512 else { throw Failure.verification }
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let program = tree.appendingPathComponent(AntigravityInstallation.program, isDirectory: false)
        try HarnessTarball.extract("antigravity", from: data, to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        do { try verify(program) } catch { throw Failure.verification }
    }
}
