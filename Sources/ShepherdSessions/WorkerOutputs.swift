import CryptoKit
import Foundation

/// An ignored directory is never sufficient proof. Recognize a small set of
/// reproducible outputs beside tracked inputs, and bind every byte to preflight.
/// Unknown descendants (including dependency checkouts) block the entire close.
struct WorkerOutputs: Equatable, Sendable {
    let directories: [String]
    private let digest: Data

    init(path: String, ignored: String, tracked: Set<String>, lifetime: ClosedRange<Date>, buildRoot: String? = nil) throws {
        let refused = GitWorktree.Failure(message: "Checkout changed or contains ignored files.", contentBlocked: true)
        let root = URL(fileURLWithPath: path)
        let fm = FileManager.default
        var hash = SHA256()
        var buildFinished: Date?
        func inspect(_ name: String, directory: Bool, link: Bool = false) throws {
            let url = root.appendingPathComponent(name)
            let attrs = try fm.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == (directory ? .typeDirectory : link ? .typeSymbolicLink : .typeRegular),
                  let created = attrs[.creationDate] as? Date, lifetime.contains(created),
                  let modified = attrs[.modificationDate] as? Date, modified <= lifetime.upperBound,
                  modified <= (buildFinished ?? lifetime.upperBound),
                  let inode = attrs[.systemFileNumber] as? NSNumber,
                  directory || (attrs[.referenceCount] as? NSNumber)?.intValue == 1 else { throw refused }
            if link { buildFinished = modified }
            hash.update(data: Data("\(name)\0\(inode)\0\(modified.timeIntervalSince1970)\0".utf8))
        }
        func contents(_ name: String) throws -> Data {
            try inspect(name, directory: false)
            let url = root.appendingPathComponent(name)
            guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max <= (buildFinished == nil ? 8 : 32) * 1024 * 1024 else { throw refused }
            let data = try Data(contentsOf: url)
            hash.update(data: Data(SHA256.hash(data: data)))
            return data
        }
        // With *.pyc instead of __pycache__/ Git lists both the directory
        // and the individual ignored files. Only consume those entries when
        // the complete on-disk inventory matches.
        let entries = ignored.split(separator: "\0")
        var individual = Set(entries.filter { !$0.hasSuffix("/") }.map(String.init))
        directories = try entries.filter { $0.hasSuffix("/") }.map { entry in
            guard !entry.hasPrefix("/"), !entry.contains("\u{fffd}") else { throw refused }
            return String(entry.dropLast())
        }.sorted()
        for directory in directories {
            let components = directory.split(separator: "/", omittingEmptySubsequences: false)
            guard let leaf = components.last,
                  !components.contains(where: { $0.isEmpty || $0 == ".." || $0 == "." }),
                  !tracked.contains(where: { $0 == directory || $0.hasPrefix(directory + "/") }) else { throw refused }
            let prefix = String(directory.dropLast(leaf.count))
            let url = root.appendingPathComponent(directory)
            guard root.resolvingSymlinksInPath().appendingPathComponent(directory).path == url.resolvingSymlinksInPath().path else { throw refused }
            try inspect(directory, directory: true)
            let names = try fm.contentsOfDirectory(atPath: url.path).sorted()
            guard !names.isEmpty else { throw refused }
            if leaf == "__pycache__" {
                let children = Set(names.map { directory + "/" + $0 })
                if !individual.isDisjoint(with: children) {
                    guard children.isSubset(of: individual) else { throw refused }
                    individual.subtract(children)
                }
                for name in names {
                    let parts = name.split(separator: ".", omittingEmptySubsequences: false)
                    guard (parts.count == 3 || (parts.count == 4 && ["opt-1", "opt-2"].contains(parts[2]))),
                          !parts[0].isEmpty, parts[1].wholeMatch(of: #/cpython-3[0-9]{1,2}t?/#) != nil,
                          parts.last == "pyc" else { throw refused }
                    let source = prefix + parts[0] + ".py"
                    guard tracked.contains(source) else { throw refused }
                    let attrs = try fm.attributesOfItem(atPath: root.appendingPathComponent(source).path)
                    let bytes = try contents(directory + "/" + name)
                    guard attrs[.type] as? FileAttributeType == .typeRegular,
                          let stamp = attrs[.modificationDate] as? Date, let size = attrs[.size] as? NSNumber,
                          bytes.count > 16, bytes[2...7].elementsEqual([13, 10, 0, 0, 0, 0]),
                          bytes[16] & 0x7f == 0x63,
                          bytes.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) }) == UInt32(exactly: stamp.timeIntervalSince1970.rounded(.down)),
                          bytes.withUnsafeBytes({ $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) }) == size.uint32Value else { throw refused }
                }
                continue
            }
            let package = root.appendingPathComponent(prefix)
            guard tracked.contains(prefix + "Package.swift"),
                  try fm.attributesOfItem(atPath: package.appendingPathComponent("Package.swift").path)[.type] as? FileAttributeType == .typeRegular
            else { throw refused }
            switch leaf {
            case ".build":
                let tag = "Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by (Swift Package Manager)."
                let fullTag = tag + "\n# For information about cache directory tags, see:\n#.   http://www.brynosaurus.com/cachedir/"
                guard [Data(tag.utf8), Data(fullTag.utf8)].contains(try contents(directory + "/CACHEDIR.TAG")),
                      let state = try JSONSerialization.jsonObject(with: contents(directory + "/workspace-state.json")) as? [String: Any],
                      state.count == 2, state["version"] is Int, let object = state["object"] as? [String: Any],
                      object["dependencies"] != nil, object["artifacts"] != nil,
                      object.allSatisfy({ ["dependencies", "artifacts", "prebuilts"].contains($0.key) && ($0.value as? [Any])?.isEmpty == true })
                else { throw refused }
                let metadata = ["CACHEDIR.TAG", "workspace-state.json"]
                if names == metadata { continue }
                let empty = ["artifacts", "checkouts", "repositories"]
                let layout = metadata + empty
                guard names == layout.sorted() ||
                        names == (layout + [".buildSystem_debug", "debug", "manifest.pif", "out"]).sorted() else { throw refused }
                for name in empty {
                    try inspect(directory + "/" + name, directory: true)
                    guard try fm.contentsOfDirectory(atPath: url.appendingPathComponent(name).path).isEmpty else { throw refused }
                }
                if names == layout.sorted() { continue }
                // SwiftBuild publishes this relative link last. Never traverse it, or
                // accept edits to the products or build records made after publication.
                guard try contents(directory + "/.buildSystem_debug") == Data("swiftbuild".utf8) else { throw refused }
                try inspect(directory + "/debug", directory: false, link: true)
                defer { buildFinished = nil }
                guard try fm.destinationOfSymbolicLink(atPath: url.appendingPathComponent("debug").path) == "out/Products/Debug",
                      let pif = try JSONSerialization.jsonObject(with: contents(directory + "/manifest.pif")) as? [[String: Any]],
                      let workspace = pif.first?["contents"] as? [String: Any] else { throw refused }
                // Build records keep the original path across the exclusive move
                // to Trash staging. Use it only for matching, never for file I/O.
                let recordedPackage = (buildRoot ?? PiHome.canonical(path)) + "/" + prefix
                guard workspace["path"] as? String == String(recordedPackage.dropLast()) else { throw refused }
                try Self.verifyBuild(url: url, package: recordedPackage, tracked: tracked, prefix: prefix, inspect: { name in
                    try inspect(directory + "/" + name, directory: true)
                }, read: { try contents(directory + "/" + $0) })
            case ".swiftpm":
                var parent = directory
                for component in ["xcode", "package.xcworkspace", "contents.xcworkspacedata"] {
                    guard try fm.contentsOfDirectory(atPath: root.appendingPathComponent(parent).path) == [component] else { throw refused }
                    parent += "/" + component
                    if component != "contents.xcworkspacedata" { try inspect(parent, directory: true) }
                }
                let xml = String(decoding: try contents(parent), as: UTF8.self).filter { !$0.isWhitespace }
                guard xml == #"<?xmlversion="1.0"encoding="UTF-8"?><Workspaceversion="1.0"><FileReflocation="self:"></FileRef></Workspace>"# else { throw refused }
            default: throw refused
            }
        }
        guard individual.isEmpty else { throw refused }
        digest = Data(hash.finalize())
    }
}

private extension WorkerOutputs {
    /// Only accept one complete SwiftBuild debug build. Build records are untrusted:
    /// walk the tree first, then use their paths strictly as lookup keys.
    static func verifyBuild(url: URL, package: String, tracked: Set<String>, prefix: String,
                            inspect: (String) throws -> Void, read: (String) throws -> Data) throws {
        let refused = GitWorktree.Failure(message: "Unrecognized Swift build output.", contentBlocked: true)
        let fm = FileManager.default
        let base = package + ".build/"
        var files: [String: Data] = [:]
        var modified: [String: Date] = [:]
        var remaining = 128 * 1024 * 1024
        func walk(_ path: String, depth: Int) throws {
            guard depth < 16 else { throw refused }
            try inspect(path)
            let folder = url.appendingPathComponent(path)
            let names = try fm.contentsOfDirectory(atPath: folder.path).sorted()
            if names.isEmpty {
                guard ["out/PCH", "out/Products/Debug/PackageFrameworks",
                       "out/Intermediates.noindex/EagerLinkingTBDs/Debug"].contains(path) else { throw refused }
            }
            for name in names {
                let child = path + "/" + name
                let attributes = try fm.attributesOfItem(atPath: url.appendingPathComponent(child).path)
                if attributes[.type] as? FileAttributeType == .typeDirectory {
                    try walk(child, depth: depth + 1)
                } else {
                    modified[child] = attributes[.modificationDate] as? Date
                    let bytes = try read(child)
                    remaining -= bytes.count
                    guard remaining >= 0, files.updateValue(bytes, forKey: child) == nil else { throw refused }
                }
            }
        }
        try walk("out", depth: 0)
        let db = "out/Intermediates.noindex/XCBuildData/"
        guard let committed = modified[db + "build.db"],
              let prior = files.removeValue(forKey: db + "prior-build-descriptions.txt"),
              let id = String(data: prior, encoding: .utf8)?.dropLast(), prior.last == 10,
              id.wholeMatch(of: #/[a-f0-9]{32}/#) != nil,
              files.removeValue(forKey: db + "build.db")?.starts(with: "SQLite format 3\0".utf8) == true else { throw refused }
        let record = db + id + ".xcbuilddata/"
        guard let manifest = files.removeValue(forKey: record + "manifest.json"),
              let plan = try JSONSerialization.jsonObject(with: manifest) as? [String: Any],
              let commands = plan["commands"] as? [String: [String: Any]],
              let request = files.removeValue(forKey: record + "build-request.json"),
              let build = try JSONSerialization.jsonObject(with: request) as? [String: Any],
              (build["buildCommand"] as? [String: Any])?["command"] as? String == "build",
              files.removeValue(forKey: record + "target-graph.txt")?.starts(with: "Target dependency graph ".utf8) == true,
              files.removeValue(forKey: record + "description.msgpack")?.first == 0xdc,
              files.removeValue(forKey: record + "task-store.msgpack")?.first == 0xdc else { throw refused }

        let outputs = Set(commands.values.flatMap { $0["outputs"] as? [String] ?? [] })
        var compiler = Set<String>()
        var attachments = Set<Data>()
        for (path, bytes) in files where outputs.contains(base + path) {
            if bytes.count < 1024 * 1024 { attachments.insert(bytes) }
            guard path.hasSuffix("-OutputFileMap.json") else { continue }
            let map = try JSONDecoder().decode([String: [String: String]].self, from: bytes)
            guard map.count > 1, map[""] != nil else { throw refused }
            for (source, destinations) in map {
                if !source.isEmpty {
                    guard source.hasPrefix(package), source.hasSuffix(".swift"),
                          tracked.contains(prefix + source.dropFirst(package.count)) else { throw refused }
                }
                compiler.formUnion(destinations.values)
            }
            let stem = base + path.dropLast("-OutputFileMap.json".count)
            compiler.insert(stem + "-primary.priors")
            compiler.insert(stem + "-dependencies-1.json")
        }
        guard !compiler.isEmpty, files.keys.contains(where: { $0.hasPrefix("out/Products/Debug/") && outputs.contains(base + $0) })
        else { throw refused }
        for (path, bytes) in files {
            if outputs.contains(base + path) || compiler.contains(base + path) {
                guard let written = modified[path], written <= committed,
                      product(path, bytes) else { throw refused }
            } else if path.hasPrefix(record + "attachments/") {
                guard path.dropFirst((record + "attachments/").count).wholeMatch(of: #/[0-9a-f]{32}/#) != nil,
                      attachments.contains(bytes) else { throw refused }
            } else if !cache(path, bytes) { throw refused }
        }
    }

    static func product(_ path: String, _ bytes: Data) -> Bool {
        switch (path as NSString).pathExtension {
        case "a": bytes.starts(with: "!<arch>\n".utf8)
        case "o", "": bytes.starts(with: [0xcf, 0xfa, 0xed, 0xfe])
        case "sdkstatcache": bytes.starts(with: "STAT".utf8)
        case "swiftmodule", "swiftdoc": bytes.starts(with: [0xe2, 0x9c, 0xa8])
        case "swiftsourceinfo": bytes.starts(with: [0xf0, 0x9f, 0x8f, 0x8e])
        case "swiftdeps": bytes.starts(with: "DEPS".utf8)
        case "priors": bytes.starts(with: "DDEP".utf8)
        case "dia": bytes.starts(with: "DIAG".utf8)
        case "d", "LinkFileList", "SwiftFileList": bytes.starts(with: "/".utf8)
        case "json", "swiftconstvalues": (try? JSONSerialization.jsonObject(with: bytes)) != nil
        case "xcent", "plist": bytes.starts(with: "<?xml ".utf8)
        case "der": path.hasSuffix(".xcent.der") && bytes.first == 0x70
        case "dat": path.hasSuffix("_dependency_info.dat") && bytes.first == 0
        case "modulemap": bytes.starts(with: "module ".utf8)
        case "h": path.hasSuffix("-Swift.h") && (bytes.starts(with: "#if 0".utf8) || bytes.starts(with: "// Generated".utf8))
        default: false
        }
    }

    static func cache(_ path: String, _ bytes: Data) -> Bool {
        switch path {
        case "out/ModuleCache.noindex/Session.modulevalidation":
            String(decoding: bytes, as: UTF8.self).contains("Module build session file for module cache")
        case "out/CompilationCache.noindex/generic/lock": bytes.isEmpty
        case _ where path.wholeMatch(of: #/out/CompilationCache\.noindex/generic/v1\.1/(actions|data|index)\.v1(\.shared)?/#) != nil:
            bytes.isEmpty || bytes.starts(with: [0x53, 0xba, 0x7a, 0xda])
        case _ where path.wholeMatch(of: #/out/(ModuleCache\.noindex|SDKExplicitPrecompiledModules|Intermediates\.noindex/(Swift)?ExplicitPrecompiledModules)/modules\.timestamp/#) != nil:
            bytes.isEmpty
        case _ where path.wholeMatch(of: #/out/ModuleCache\.noindex/[A-Z0-9]+/[\w]+-[A-Z0-9]+\.pcm/#) != nil:
            bytes.starts(with: "CPCH".utf8)
        case _ where path.wholeMatch(of: #/out/SDKExplicitPrecompiledModules/[\w]+-[A-Z0-9]+\.pcm/#) != nil:
            bytes.starts(with: [0xcf, 0xfa, 0xed, 0xfe])
        case _ where path.wholeMatch(of: #/out/v5/units/[^/]+-[A-Z0-9]+/#) != nil: bytes.starts(with: "IDXU".utf8)
        case _ where path.wholeMatch(of: #/out/v5/records/[A-Z0-9]{2}/[^/]+-[A-Z0-9]+/#) != nil: bytes.starts(with: "IDXR".utf8)
        default: false
        }
    }
}
