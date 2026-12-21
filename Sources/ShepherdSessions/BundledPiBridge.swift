import CryptoKit
import Darwin
import Foundation
import Security
import ShepherdProtocol
import ShepherdRemote

/// One bundled Nightly can leave its runtime for a later, unbundled Nightly. Never import
/// from another app, the launcher in the Pi home, a user-supplied directory or PATH.
public enum BundledPiBridge {
    /// Both app bootstrap and the updater can get here first. Only the bundled Nightly
    /// shares the initial attempt. An explicit update check can retry a failure. Do not start it from the host or a helper.
    @discardableResult
    @MainActor public static func start(retry: Bool = false) -> Task<Bool, Never>? {
        if !retry, let attempt { return attempt }
        #if SHEPHERD_MANAGED_ENGINES || DEBUG
        return nil
        #else
        guard ShepherdEdition.current == .nightly,
              ProcessInfo.processInfo.environment[ShepherdPaths.supportDirectoryEnvKey] == nil else { return nil }
        let task = Task.detached(priority: .utility) {
            do {
                try seed(support: ShepherdPaths.supportDirectory(), contents: Bundle.main.bundleURL.appendingPathComponent("Contents"),
                         verifyApp: verifyRunningNightly, verifyNode: verifyNode)
                return true
            } catch {
                // The app still runs its bundled engine. Retry on the next launch; no user paths in the log.
                ShepherdLog.warning("Could not preserve bundled Pi for the next Nightly. The bundled engine is unchanged.")
                return false
            }
        }
        attempt = task
        return task
        #endif
    }

    @MainActor private static var attempt: Task<Bool, Never>?

    /// Only the running Developer ID Nightly may supply the resource seal. Checking the app
    /// identifier alone would accept a re-signed or ad-hoc copy. No network or subprocess.
    private static func verifyRunningNightly() throws {
        var running: SecCode?
        var code: SecStaticCode?
        let requirement = try developerID(ShepherdEdition.nightlyBundleIdentifier)
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, .noNetworkAccess, requirement) == errSecSuccess,
              SecCodeCopyStaticCode(running, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, [.noNetworkAccess, .init(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode)],
                                         requirement) == errSecSuccess else { throw HarnessFailure.signature }
    }

    private static func developerID(_ identifier: String) throws -> SecRequirement {
        let rule = "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"4J6D7M7D79\" "
            + "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement else {
            throw HarnessFailure.signature
        }
        return requirement
    }

    private static func verifyNode(_ file: URL, _ cdhash: Data) throws {
        var code: SecStaticCode?
        var info: CFDictionary?
        let requirement = try developerID("node")
        guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, .noNetworkAccess, requirement) == errSecSuccess,
              SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              (info as NSDictionary?)?[kSecCodeInfoUnique] as? Data == cdhash else { throw HarnessFailure.signature }
    }

    /// The installer creates and locks harnesses/pi before any mutation and *keeps* that
    /// directory on uninstall. Publish the whole initial installation exclusively, never
    /// even filling an empty directory (an uninstall), or repairing a broken pointer.
    @discardableResult
    static func seed(support: URL, contents: URL, verifyApp: () throws -> Void,
                     verifyNode: (URL, Data) throws -> Void) throws -> Bool {
        let root = support.appendingPathComponent("harnesses", isDirectory: true)
        let destination = root.appendingPathComponent("pi", isDirectory: true)
        let parent = open(support.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard parent >= 0 else { throw HarnessFailure.layout }
        defer { close(parent) }
        var info = stat()
        if fstatat(parent, "harnesses", &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { throw HarnessFailure.layout }
            if lstat(destination.path, &info) == 0 { return false }
            guard errno == ENOENT else { throw HarnessFailure.layout }
        } else if errno != ENOENT { throw HarnessFailure.layout }

        let seal = contents.appendingPathComponent("_CodeSignature/CodeResources")
        let data = try read(seal)
        try verifyApp()
        guard try read(seal) == data else { throw HarnessFailure.changed }
        let manifest = try PropertyListDecoder().decode(Seal.self, from: data)
        let pin = try stockPin(contents: contents, manifest: manifest)
        guard let hash = manifest.files2[BundledPiEngine.nodePath]?.cdhash else { throw HarnessFailure.signature }

        guard mkdirat(parent, "harnesses", 0o700) == 0 || errno == EEXIST else { throw HarnessFailure.layout }
        let dir = openat(parent, "harnesses", O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw HarnessFailure.layout }
        defer { close(dir) }
        let name = ".bundled-pi-\(UUID())"
        guard mkdirat(dir, name, 0o700) == 0 else { throw HarnessFailure.layout }
        let staging = root.appendingPathComponent(name, isDirectory: true)
        let files = FileManager.default
        defer { try? files.removeItem(at: staging) }
        let tree = staging.appendingPathComponent("runtime", isDirectory: true)
        try files.createDirectory(at: tree.appendingPathComponent("Helpers"), withIntermediateDirectories: true)
        let node = tree.appendingPathComponent(BundledPiEngine.nodePath)
        try copyNode(from: contents.appendingPathComponent(BundledPiEngine.nodePath), to: node)
        try verifyNode(node, hash)

        // Copy only the files the app sealed, checking the exact bytes we write. No
        // discovery of unsealed scripts, symlinks or unrelated Helpers (computer use).
        for path in manifest.files2.keys where path.hasPrefix(BundledPiEngine.packagePath + "/") {
            let bytes = try sealedFile(path, contents: contents, manifest: manifest)
            let copy = tree.appendingPathComponent(path)
            try files.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: copy, options: .withoutOverwriting)
        }
        guard let engine = BundledPiEngine(contents: tree), engine.version == pin.version,
              let package = try JSONSerialization.jsonObject(with: read(engine.packageDirectory.appendingPathComponent("package.json"))) as? [String: Any],
              package["name"] as? String == pin.name, package["piConfig"] as? [String: String] == ["configDir": ".pi"],
              [BundledPiEngine.entryPath, "dist/index.js", "dist/bundle/cli.js", BundledPiEngine.libraryPath].allSatisfy({
                  files.fileExists(atPath: engine.packageDirectory.appendingPathComponent($0).path)
              }) else {
            throw HarnessFailure.layout
        }
        let versions = staging.appendingPathComponent("versions", isDirectory: true)
        try files.createDirectory(at: versions, withIntermediateDirectories: false)
        try files.moveItem(at: tree, to: versions.appendingPathComponent(engine.version))
        try JSONEncoder().encode(["active": engine.version]).write(to: staging.appendingPathComponent("current.json"), options: .withoutOverwriting)
        if renameatx_np(dir, name, dir, "pi", UInt32(RENAME_EXCL)) == 0 { return true }
        if errno == EEXIST { return false }
        throw HarnessFailure.layout
    }

    private static func sealedFile(_ path: String, contents: URL, manifest: Seal) throws -> Data {
        guard path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let digest = manifest.files2[path]?.hash2 else { throw HarnessFailure.layout }
        let bytes = try read(contents.appendingPathComponent(path))
        guard Data(SHA256.hash(data: bytes)) == digest else { throw HarnessFailure.digest }
        return bytes
    }

    // A valid Nightly signature alone is NOT evidence of stock Pi: older Nightlies
    // carried a patched engine with the same npm version. Require the signed stock pin
    // and compare the complete set of package paths and hashes before copying any bytes.
    private static func stockPin(contents: URL, manifest: Seal) throws -> (name: String, version: String) {
        let bytes = try sealedFile("Resources/pi-stock.json", contents: contents, manifest: manifest)
        guard let pin = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              pin["patch"] == nil, pin["bundler"] == nil,
              let pi = pin["pi"] as? [String: Any], let name = pi["name"] as? String, name == "@earendil-works/pi-coding-agent",
              let version = pi["version"] as? String, HarnessRelease.versionNumbers(version) != nil,
              let expected = pin["sdkSha256"] as? String else { throw HarnessFailure.manifest }
        let prefix = BundledPiEngine.packagePath + "/"
        var hashes = [String: Data]()
        for (path, entry) in manifest.files2 where path.hasPrefix(prefix) {
            guard let digest = entry.hash2 else { throw HarnessFailure.layout }
            hashes[String(path.dropFirst(prefix.count))] = digest
        }
        guard try sdkDigest(hashes) == expected else { throw HarnessFailure.digest }
        return (name, version)
    }

    /// scripts/pi_engine.py:sdk_digest hashes a compact, sorted JSON dictionary. The
    /// stock tree uses only printable ASCII paths with no JSON escapes. Reject other
    /// paths rather than letting a locale or platform change the ordering or encoding.
    static func sdkDigest(_ hashes: [String: Data]) throws -> String {
        let digits = Array("0123456789abcdef".utf8)
        func hex(_ data: Data) -> String {
            String(decoding: data.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
        }
        let entries = try hashes.keys.sorted().compactMap { path -> String? in
            guard path != "NODE-LICENSE" else { return nil }
            guard path.utf8.allSatisfy({ (32...126).contains($0) && $0 != 34 && $0 != 92 }),
                  let digest = hashes[path], digest.count == 32 else { throw HarnessFailure.layout }
            return "\"\(path)\":\"\(hex(digest))\""
        }
        return hex(Data(SHA256.hash(data: Data(("{" + entries.joined(separator: ",") + "}").utf8))))
    }

    private struct Seal: Decodable {
        struct Entry: Decodable { let hash2, cdhash: Data? }
        let files2: [String: Entry]
    }

    private static func openRegularFile(_ file: URL) throws -> FileHandle {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw HarnessFailure.layout }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw HarnessFailure.layout }
        return handle
    }

    private static func read(_ file: URL) throws -> Data {
        let handle = try openRegularFile(file)
        defer { try? handle.close() }
        return try handle.readToEnd() ?? Data()
    }

    private static func copyNode(from source: URL, to target: URL) throws {
        let input = try openRegularFile(source)
        defer { try? input.close() }
        let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o700)
        guard output >= 0 else { throw HarnessFailure.layout }
        defer { close(output) }
        guard fcopyfile(input.fileDescriptor, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            throw HarnessFailure.layout
        }
    }
}
