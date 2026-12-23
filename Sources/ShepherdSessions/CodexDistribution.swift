import CryptoKit
import Foundation

/// One release of OpenAI's own npm package, for Apple silicon.
public struct CodexRelease: Sendable, Equatable {
    public let version: String
    let archive: URL
    let sha512: Data
    /// What npm says the package unpacks to. It gives no size for the download.
    let bytes: Int
    let files: Int
}

/// OpenAI's `@openai/codex` on npm's registry, never the private catalog. Only the package's files are used: npm, node and
/// install scripts are never run.
struct CodexDistribution: Sendable {
    static let openAI = CodexDistribution(base: URL(string: "https://registry.npmjs.org/@openai/codex/")!,
                                          verify: { try CodexInstallation.verify($0) })
    static let archiveLimit = 512 << 20
    /// Where the package keeps the program and the helpers it looks for beside itself.
    static let folder = "package/vendor/aarch64-apple-darwin/"

    /// Ends in a slash. Every request stays under it.
    let base: URL
    let verify: @Sendable (URL) throws -> Void

    enum Failure: LocalizedError, Equatable {
        case release, verification
        case tooOld(version: String)

        var errorDescription: String? {
            switch self {
            case .release: "Couldn’t find a compatible Codex release from OpenAI."
            case .verification: "Couldn’t verify OpenAI’s Codex download. Your current installation hasn’t changed."
            case .tooOld(let version): "Codex \(version) is too old. Shepherd needs \(CodexInstallation.minimumVersion) or later."
            }
        }
    }

    func latest() async throws -> CodexRelease {
        let version = try Self.version(latest: await HarnessDownload.fetch(base.appendingPathComponent("latest"), limit: 1 << 20, output: nil))
        let build = base.appendingPathComponent(Self.build(version))
        return try release(version, build: await HarnessDownload.fetch(build, limit: 1 << 20, output: nil))
    }

    /// The name npm gives a version's Apple silicon build.
    private static func build(_ version: String) -> String { version + "-darwin-arm64" }

    /// Checked before it becomes part of an address.
    static func version(latest: Data) throws -> String {
        struct Latest: Decodable { let name, version: String }
        guard let latest = try? JSONDecoder().decode(Latest.self, from: latest), latest.name == "@openai/codex",
              HarnessRelease.versionNumbers(latest.version) != nil else { throw Failure.release }
        guard CodexInstallation.isSupported(latest.version) else { throw Failure.tooOld(version: latest.version) }
        return latest.version
    }

    func release(_ version: String, build: Data) throws -> CodexRelease {
        struct Build: Decodable {
            struct Dist: Decodable { let tarball, integrity: String; let unpackedSize, fileCount: Int }
            let name, version: String
            let dist: Dist
        }
        // The address is compared as text, so nothing in it can name another host, a login or a query.
        let tarball = "\(base.absoluteString)-/codex-\(Self.build(version)).tgz", algorithm = "sha512-"
        guard let build = try? JSONDecoder().decode(Build.self, from: build), build.name == "@openai/codex",
              build.version == Self.build(version), build.dist.tarball == tarball, let archive = URL(string: tarball),
              build.dist.integrity.hasPrefix(algorithm),
              let sha512 = Data(base64Encoded: String(build.dist.integrity.dropFirst(algorithm.count))), sha512.count == SHA512.byteCount,
              (1...HarnessTarball.expandedLimit).contains(build.dist.unpackedSize),
              (1...HarnessTarball.fileLimit).contains(build.dist.fileCount) else { throw Failure.release }
        return CodexRelease(version: version, archive: archive, sha512: sha512, bytes: build.dist.unpackedSize, files: build.dist.fileCount)
    }

    func download(_ release: CodexRelease, to file: URL) async throws {
        try await HarnessDownload.fetch(release.archive, limit: Self.archiveLimit, to: file)
    }

    /// Puts the checked program and its helpers in `tree`, laid out as OpenAI ships them.
    func unpack(_ archive: URL, release: CodexRelease, into tree: URL) throws {
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard Data(SHA512.hash(data: data)) == release.sha512 else { throw Failure.verification }
        try HarnessTarball.unpack(Self.folder, from: data, into: tree, bytes: release.bytes, files: release.files)
        do { try verify(tree.appendingPathComponent(CodexInstallation.program, isDirectory: false)) } catch { throw Failure.verification }
    }
}
