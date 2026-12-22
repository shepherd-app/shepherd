import Darwin
import Foundation

extension PiUpstreamInputs {
    /// The caller owns a private, empty staging directory and removes it on failure.
    /// Only activate after this returns. No npm process, install hook or JS is run.
    func stage(into tree: URL, fetch: @escaping @Sendable (URL, Int) async throws -> Data) async throws {
        let files = FileManager.default
        guard tree.isFileURL, try tree.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              try files.contentsOfDirectory(atPath: tree.path).isEmpty else { throw HarnessFailure.layout }
        let helpers = tree.appendingPathComponent("Helpers", isDirectory: true)
        let resources = tree.appendingPathComponent("Resources", isDirectory: true)
        let engine = resources.appendingPathComponent("pi-engine", isDirectory: true)
        for directory in [helpers, resources, engine] {
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try await stageNode(helpers: helpers, engine: engine, fetch: fetch)
        var sdk = SDK(root: engine)
        var notices = PiUpstreamNotices()
        let packages = [("", pi)] + modules.map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 }
        // Bound both the number of simultaneous requests and retained archive bytes.
        // Install in lock-path order so the AWS core license precedes its dependents.
        for start in stride(from: 0, to: packages.count, by: 6) {
            let batch = packages[start..<min(start + 6, packages.count)]
            let verified = try await withThrowingTaskGroup(of: (String, Data).self) { group in
                for (location, archive) in batch {
                    group.addTask { [fetch] in
                        try Task.checkCancellation()
                        let data = try await fetch(archive.url, 32 << 20)
                        try archive.verify(data)
                        return (location, data)
                    }
                }
                var result = [String: Data]()
                for try await (location, data) in group { result[location] = data }
                return result
            }
            for (location, archive) in batch {
                guard let data = verified[location] else { throw HarnessFailure.download }
                let members = try PiUpstreamArchive.package(data)
                guard let json = members["package.json"],
                      let manifest = try JSONSerialization.jsonObject(with: json) as? [String: Any],
                      manifest["name"] as? String == archive.name, manifest["version"] as? String == archive.version
                else { throw HarnessFailure.layout }
                if location.isEmpty {
                    guard let engines = manifest["engines"] as? [String: String], let requirement = engines["node"],
                          requirement.hasPrefix(">="), let minimum = HarnessRelease.versionNumbers(String(requirement.dropFirst(2))),
                          let actual = HarnessRelease.versionNumbers(nodeVersion), !actual.lexicographicallyPrecedes(minimum),
                          manifest["piConfig"] as? [String: String] == ["configDir": ".pi"],
                          ["dist/cli.js", "dist/index.js", "dist/bundle/cli.js"].allSatisfy({ members[$0] != nil })
                    else { throw HarnessFailure.layout }
                    try sdk.write("LICENSE", data: PiUpstreamNotices.mitLicense(manifest))
                } else {
                    try notices.add(location: location, manifest: manifest, members: members)
                }
                for (path, bytes) in members where Self.keep(path, in: archive.name, main: location.isEmpty) {
                    let relative = location.isEmpty ? path : "node_modules/\(location)/\(path)"
                    try sdk.write(relative, data: bytes)
                }
            }
        }
        try sdk.write("THIRD-PARTY-NOTICES", data: notices.render(for: self))
        guard sdk.digest == sdkSha256 else { throw Failure.digest }
    }

    private func stageNode(helpers: URL, engine: URL, fetch: @Sendable (URL, Int) async throws -> Data) async throws {
        let data = try await fetch(node.url, 64 << 20)
        try node.verify(data)
        let (binary, license) = try PiUpstreamArchive.node(data, version: nodeVersion)
        let executable = helpers.appendingPathComponent("node", isDirectory: false)
        try binary.write(to: executable, options: .withoutOverwriting)
        guard chmod(executable.path, 0o755) == 0 else { throw HarnessFailure.layout }
        try license.write(to: engine.appendingPathComponent("NODE-LICENSE"), options: .withoutOverwriting)
    }

    /// Match scripts/pi_engine.py's stock SDK selection, including nested npm versions.
    /// Do not trim the package exports, change piConfig or ship TUI native prebuilds.
    private static func keep(_ path: String, in name: String, main: Bool) -> Bool {
        if main {
            return ["package.json", "README.md", "CHANGELOG.md"].contains(path)
                || ["docs/", "examples/", "schemas/", "dist/"].contains(where: { path.hasPrefix($0) })
        }
        switch name {
        case "quickjs-wasi": return path == "package.json" || path == "quickjs.wasm" || path.hasPrefix("dist/")
        case "@earendil-works/pi-tui":
            return path == "package.json" || path.hasPrefix("dist/")
                || (!path.contains("/") && (path.hasPrefix("LICENSE") || path.hasPrefix("LICENCE")))
        default: return true
        }
    }

    private struct SDK {
        let root: URL
        var directories = Set<String>()
        var hashes = [String: String]()
        var remaining = 512 << 20

        mutating func write(_ path: String, data: Data) throws {
            try Task.checkCancellation()
            guard hashes.count < 50_000, data.count <= remaining, hashes[path] == nil else { throw HarnessFailure.archive }
            remaining -= data.count
            let url = root.appendingPathComponent(path, isDirectory: false)
            let directory = url.deletingLastPathComponent()
            if directories.insert(directory.path).inserted {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            try data.write(to: url, options: .withoutOverwriting)
            hashes[path] = PiUpstreamInputs.sha256(data)
        }

        // JSONSerialization.sortedKeys uses locale/numeric ordering, not the Python
        // pin's byte ordering. All accepted paths are printable ASCII, hashes are hex.
        var digest: String {
            let items = hashes.keys.sorted().map { path in
                let escaped = path.replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(escaped)\":\"\(hashes[path]!)\""
            }
            return PiUpstreamInputs.sha256(Data(("{" + items.joined(separator: ",") + "}").utf8))
        }
    }
}
