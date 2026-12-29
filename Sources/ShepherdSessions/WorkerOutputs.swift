import CryptoKit
import Foundation

/// An ignored directory is never sufficient proof. Recognize a small set of
/// reproducible outputs beside tracked inputs, and bind every byte to preflight.
/// Unknown descendants (including dependency checkouts) block the entire close.
struct WorkerOutputs: Equatable, Sendable {
    let directories: [String]
    private let digest: Data

    init(path: String, ignored: String, tracked: Set<String>, lifetime: ClosedRange<Date>) throws {
        let refused = GitWorktree.Failure(message: "Checkout changed or contains ignored files.")
        let root = URL(fileURLWithPath: path)
        let fm = FileManager.default
        var hash = SHA256()
        func inspect(_ name: String, directory: Bool) throws {
            let url = root.appendingPathComponent(name)
            let attrs = try fm.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == (directory ? .typeDirectory : .typeRegular),
                  let created = attrs[.creationDate] as? Date, lifetime.contains(created),
                  let modified = attrs[.modificationDate] as? Date, modified <= lifetime.upperBound,
                  let inode = attrs[.systemFileNumber] as? NSNumber,
                  directory || (attrs[.referenceCount] as? NSNumber)?.intValue == 1 else { throw refused }
            hash.update(data: Data("\(name)\0\(inode)\0\(modified.timeIntervalSince1970)\0".utf8))
        }
        func contents(_ name: String) throws -> Data {
            try inspect(name, directory: false)
            let url = root.appendingPathComponent(name)
            guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max <= 8 * 1024 * 1024 else { throw refused }
            let data = try Data(contentsOf: url)
            hash.update(data: Data(SHA256.hash(data: data)))
            return data
        }
        directories = try ignored.split(separator: "\0").map { entry in
            guard entry.hasSuffix("/"), !entry.hasPrefix("/"), !entry.contains("\u{fffd}") else { throw refused }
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
                for name in names {
                    let parts = name.split(separator: ".")
                    guard parts.count == 3, parts[1].hasPrefix("cpython-"), parts[2] == "pyc" else { throw refused }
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
            guard tracked.contains(prefix + "Package.swift") else { throw refused }
            switch leaf {
            case ".build":
                guard names == ["CACHEDIR.TAG", "workspace-state.json"],
                      try contents(directory + "/CACHEDIR.TAG").starts(with: Data("Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by (Swift Package Manager).".utf8)),
                      let state = try? JSONSerialization.jsonObject(with: contents(directory + "/workspace-state.json")) as? [String: Any],
                      state["version"] is Int, let object = state["object"] as? [String: Any],
                      object["dependencies"] is [Any], object["artifacts"] is [Any] else { throw refused }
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
        digest = Data(hash.finalize())
    }
}
