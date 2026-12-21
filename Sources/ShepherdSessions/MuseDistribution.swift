import CryptoKit
import Foundation
import Security

/// Meta's muse-stable launcher protocol. Never execute the install script or consult PATH.
enum MuseDistribution {
    struct Channel: Decodable {
        let version: String
        let manifest_url: URL
    }
    struct Manifest: Decodable {
        struct Artifact: Decodable {
            let url: URL
            let checksum: String
            let size: Int
        }
        let version: String
        let checksum_algorithm: String
        let artifacts: [String: Artifact]
    }
    enum Failure: LocalizedError {
        case release, verification
        var errorDescription: String? {
            switch self {
            case .release: "Couldn’t find a compatible Muse Code release from Meta."
            case .verification: "Couldn’t verify Meta’s Muse Code download. Your current installation hasn’t changed."
            }
        }
    }

    static func validVersion(_ version: String) -> Bool {
        version.wholeMatch(of: #/1\.[0-9]{1,8}\.[0-9]{1,8}-R[0-9]{1,10}\.[0-9]{1,8}/#) != nil
    }

    static func validDownload(_ url: URL) -> Bool {
        url.scheme == "https" && url.host(percentEncoded: true) == "lookaside.facebook.com" &&
            url.user == nil && url.password == nil && url.port == nil && url.fragment == nil &&
            url.path(percentEncoded: true) == "/lookaside/muse/download/"
    }

    static func resolve(fetch: (URL, Int) async throws -> Data) async throws -> (HarnessRelease, URL) {
        let decoder = JSONDecoder()
        let info = try await fetch(URL(string: "https://api.meta.ai/muse-code/channels/muse-stable")!, 1 << 20)
        guard let channel = try? decoder.decode(Channel.self, from: info), validVersion(channel.version),
              validDownload(channel.manifest_url) else { throw Failure.release }
        let data = try await fetch(channel.manifest_url, 1 << 20)
        // Only the Apple Silicon CLI identity has been verified. Don't install another platform's binary.
        guard let m = try? decoder.decode(Manifest.self, from: data), m.version == channel.version,
              m.checksum_algorithm == "sha256", let artifact = m.artifacts["aarch64_macos"],
              validDownload(artifact.url), (1...(768 << 20)).contains(artifact.size),
              artifact.checksum.wholeMatch(of: #/[a-f0-9]{64}/#) != nil else { throw Failure.release }
        let release = HarnessRelease(id: "muse", version: m.version, notes: "Muse Code \(m.version) from Meta",
                                     bytes: artifact.size, api: 1, archive: "muse", sha256: artifact.checksum)
        return (release, artifact.url)
    }

    static func stage(_ data: Data, release: HarnessRelease, into tree: URL) throws {
        guard data.count == release.bytes,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == release.sha256 else { throw Failure.verification }
        let helpers = tree.appendingPathComponent("Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: false)
        let binary = helpers.appendingPathComponent("muse")
        try data.write(to: binary, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try verify(binary)
    }

    static func verify(_ binary: URL) throws {
        var code: SecStaticCode?, requirement: SecRequirement?
        let expression = #"anchor apple generic and identifier "muse-arm64" and certificate leaf[subject.OU] = "V9WTTPBFK9" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
        guard SecStaticCodeCreateWithPath(binary as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate), requirement) == errSecSuccess
        else { throw Failure.verification }
    }
}
