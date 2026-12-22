import CryptoKit
import Foundation

/// Read only the app's trusted pin and release lock. Never use a network manifest
/// or a matching version string as evidence of an archive's origin.
struct PiUpstreamInputs: Sendable {
    enum Failure: LocalizedError, Equatable {
        case invalidPin, incompatibleResources, digest

        var errorDescription: String? {
            switch self {
            case .invalidPin: "The built-in Pi download information is invalid."
            case .incompatibleResources: "The Pi package and its dependency lock do not match."
            case .digest: "The Pi download does not match the built-in checksums."
            }
        }
    }

    struct Archive: Sendable {
        let url: URL
        let name, version: String
        private let digest: String

        fileprivate init(node: Pin.Node) throws {
            let base = "https://nodejs.org/dist/v\(node.version)/"
            let file = "node-v\(node.version)-darwin-arm64.tar.xz"
            guard let version = HarnessRelease.versionNumbers(node.version), version[0].isMultiple(of: 2),
                  !version.lexicographicallyPrecedes([22, 19, 0]), node.dist == base,
                  node.archives.count == 1, let arm = node.archives["arm64"], arm.file == file,
                  arm.sha256.wholeMatch(of: #/[0-9a-f]{64}/#) != nil, let url = URL(string: base + file)
            else { throw Failure.invalidPin }
            self.url = url
            name = "node"
            self.version = node.version
            digest = arm.sha256
        }

        fileprivate init(package: Pin.Package, name: String) throws {
            let base = name.split(separator: "/").last ?? ""
            let expected = "https://registry.npmjs.org/\(name)/-/\(base)-\(package.version).tgz"
            guard HarnessRelease.versionNumbers(package.version) != nil, package.tarball == expected,
                  let url = URL(string: expected), package.integrity.hasPrefix("sha512-"),
                  let bytes = Data(base64Encoded: String(package.integrity.dropFirst(7))), bytes.count == 64,
                  package.integrity == "sha512-" + bytes.base64EncodedString() else { throw Failure.invalidPin }
            self.url = url
            self.name = name
            version = package.version
            digest = package.integrity
        }

        /// Check both freshly downloaded bytes and cache hits before handing them to an extractor.
        func verify(_ data: Data) throws {
            let actual = digest.hasPrefix("sha512-")
                ? "sha512-" + Data(SHA512.hash(data: data)).base64EncodedString()
                : PiUpstreamInputs.sha256(data)
            guard actual == digest else { throw Failure.digest }
        }
    }

    var version: String { pi.version }
    var nodeVersion: String { node.version }
    let sdkSha256, computerUseVersion: String
    let licenses: [String: String]
    let node, pi: Archive
    /// Keys are SDK installation locations, not unique package names. Nested versions matter.
    let modules: [String: Archive]

    init(builtInPin data: Data, lock: Data) throws {
        let decoder = JSONDecoder()
        let pin = try decoder.decode(Pin.self, from: data)
        let name = "@earendil-works/pi-coding-agent"
        guard pin.pi.name == name, pin.lock.file == "pi-engine-lock/package-lock.json",
              !pin.modules.isEmpty, pin.sdkSha256.wholeMatch(of: #/[0-9a-f]{64}/#) != nil,
              HarnessRelease.versionNumbers(pin.computerUse.version) != nil else { throw Failure.invalidPin }
        guard pin.lock.sha256 == Self.sha256(lock) else { throw Failure.incompatibleResources }
        var packages = try decoder.decode(Lock.self, from: lock).packages
        packages.removeValue(forKey: "")
        guard packages.removeValue(forKey: "node_modules/" + name)?.matches(pin.pi) == true,
              !packages.keys.contains(where: { $0.hasPrefix("node_modules/\(name)/") })
        else { throw Failure.incompatibleResources }
        // Never silently drop a package. If a future lock changes the set of
        // platform dependencies, require an explicit compatibility review instead.
        guard packages.count == pin.modules.count else { throw Failure.incompatibleResources }
        var modules = [String: Archive]()
        for (location, package) in pin.modules {
            let parts = location.components(separatedBy: "/node_modules/")
            guard let module = parts.last, module != "esbuild", !module.hasPrefix("@esbuild/"),
                  parts.allSatisfy({ $0.wholeMatch(of: #/(?:@[a-z0-9._-]+\/)?[a-z0-9._-]+/#) != nil }),
                  !location.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
            else { throw Failure.invalidPin }
            guard packages["node_modules/" + location]?.matches(package) == true else { throw Failure.incompatibleResources }
            modules[location] = try Archive(package: package, name: module)
        }
        self.modules = modules
        licenses = packages.mapValues { $0.license ?? "UNKNOWN" }
        sdkSha256 = pin.sdkSha256
        computerUseVersion = pin.computerUse.version
        node = try Archive(node: pin.node)
        pi = try Archive(package: pin.pi, name: name)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    fileprivate struct Pin: Decodable {
        struct Resource: Decodable { let file, sha256: String }
        struct Node: Decodable {
            let version, dist: String
            let archives: [String: Resource]
        }
        struct Package: Decodable {
            let name: String?
            let version, tarball, integrity: String
        }
        struct Driver: Decodable { let version: String }
        let computerUse: Driver
        let sdkSha256: String
        let node: Node
        let pi: Package
        let modules: [String: Package]
        let lock: Resource
    }
    private struct Lock: Decodable {
        struct Entry: Decodable {
            let version, integrity, resolved, license: String?
            let dev, optional: Bool?

            func matches(_ package: Pin.Package) -> Bool {
                dev != true && optional != true && version == package.version && resolved == package.tarball
                    && (integrity == nil || integrity == package.integrity)
            }
        }
        let packages: [String: Entry]
    }
}
