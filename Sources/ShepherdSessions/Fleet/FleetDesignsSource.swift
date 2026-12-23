import Darwin
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Designs and design systems, held whole by every Mac of the fleet (`fleet.designs.v2`), so an agent on any of them
/// reads and changes the same ones with the Mac that made them asleep. Each is units of the fleet's sync like a skill:
///
/// - `design:<id>`: the design's record (name, system, when it was made, where it was imported from), inline. Its
///   deletion deletes the design.
/// - `designFile:<id>/<path>`: a file of the design, by content: what is under `project/` (boards, canvas.json, the
///   installed systems in `ds/`, support files) and `assets/`, and `thread-notes.json` and `comments.json`.
/// - `designSystem:<namespace>/<path>`: a file of a design system under `design-systems/<namespace>/`.
///
/// Each unit's newest write wins (the fleet's clock), and the value it replaced is kept in the fleet's history; a board
/// another Mac replaced is also kept as that board's next version here. A `comments.json` that arrives is merged with the
/// one here rather than replacing it. Each Mac keeps its own revision counter, board
/// versions, pins (by its own revisions), checkpoints and exports, and its own design agent and Recents. A system build
/// (`Design.buildsSystem`) works on one Mac's project and stays there; the system it writes is shared.
///
/// Files from another Mac go through the stores' own queues, in order (`DesignStore.applyFleetFiles`), so they never
/// land half way through a board write: the writes are asynchronous. Server queue, like every source.
final class FleetDesignsSource: FleetUnitSource {
    struct Host {
        /// The workspace's designs.
        var designs: () -> [Design]
        /// A design deleted here whose Undo is still open: the fleet leaves it alone until it closes.
        var deleting: (DesignID) -> Bool
        /// Changes the designs through the server's own state mutation.
        var mutate: (@escaping (inout [Design]) -> Void) throws -> Void
        /// Deletes a design here for good, as Delete does (it returns before that is done).
        var delete: (DesignID) -> Void
        /// Hands files to the design store, then to the system store, in the order given.
        var designFiles: (DesignID, [String: Data?]) -> Void
        var systemFiles: (String, [String: Data?]) -> Void
        /// Runs `body` on the server queue once the current step (a materializer pass) is done.
        var later: (@escaping () -> Void) -> Void
    }

    static let designKind = "design"
    static let fileKind = "designFile"
    static let systemKind = "designSystem"

    /// What a design's record carries to the other Macs.
    struct Meta: Codable, Equatable {
        var name: String
        var system: String?
        var createdAt: Double
        var importedFrom: DesignImportOrigin?

        init(_ design: Design) {
            name = design.name
            system = design.systemNamespace
            createdAt = design.createdAt
            importedFrom = design.importedFrom
        }

        /// A design and what of it syncs, to tell whether a change to the workspace changed any.
        static func keyed(_ design: Design) -> [String: Meta] { [design.id.rawValue: Meta(design)] }

        var json: Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return (try? encoder.encode(self)) ?? Data()
        }
    }

    private let host: Host
    private let designsDirectory: URL
    private let systemsDirectory: URL
    private let hasher = FleetFileHasher()
    private var fleetValue: (String) -> Data? = { _ in nil }
    private var fleetWinners: (String) -> [String: String] = { _ in [:] }
    private var oversized: Set<String> = []
    private var withheld = FleetWithheld()
    /// Files from the fleet not handed to their store yet: the pass's, handed over together once it ends.
    private var designBatches: [DesignID: [String: Data?]] = [:]
    private var systemBatches: [String: [String: Data?]] = [:]
    private var handOverAsked = false
    let units: [String] = []

    init(host: Host, designs: URL, systems: URL) {
        self.host = host
        designsDirectory = designs
        systemsDirectory = systems
    }

    func owns(_ unit: String) -> Bool { [Self.designKind, Self.fileKind, Self.systemKind].contains(FleetUnit.kind(of: unit) ?? "") }
    func storesBlob(_ unit: String) -> Bool { FleetUnit.kind(of: unit) != Self.designKind }
    var writesAsynchronously: Bool { true }
    var watchedTrees: [URL] { [designsDirectory, systemsDirectory] }
    func attach(fleetValue: @escaping (String) -> Data?) { self.fleetValue = fleetValue }
    func attach(fleetWinners: @escaping (String) -> [String: String]) { self.fleetWinners = fleetWinners }
    func isSeedable(_ unit: String, _ value: Data) -> Bool { true }

    static func metaUnit(_ id: DesignID) -> String { designKind + ":" + id.rawValue }
    static func fileUnit(_ id: DesignID, _ path: String) -> String { fileKind + ":" + id.rawValue + "/" + path }
    static func systemUnit(_ namespace: String, _ path: String) -> String { systemKind + ":" + namespace + "/" + path }

    /// The files of a design that are the design, the same on every Mac.
    static let designFolders = ["project", "assets"]
    static let designFiles = ["thread-notes.json", "comments.json"]

    static func isDesignPath(_ path: String) -> Bool {
        guard FleetFileTree.isSafe(path), !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return false }
        return designFiles.contains(path) || designFolders.contains { path.hasPrefix($0 + "/") }
    }

    /// A store's own temporary files and Finder's never sync.
    private static func skipped(_ name: String) -> Bool { name.hasPrefix(".") }

    private static func split(_ unit: String) -> (kind: String, owner: String, path: String?)? {
        guard let kind = FleetUnit.kind(of: unit), let name = FleetUnit.name(of: unit) else { return nil }
        guard let slash = name.firstIndex(of: "/") else { return (kind, name, nil) }
        return (kind, String(name[..<slash]), String(name[name.index(after: slash)...]))
    }

    private func designFolder(_ id: DesignID) -> URL? {
        DesignReference.isDesignID(id.rawValue) ? designsDirectory.appendingPathComponent(id.rawValue, isDirectory: true) : nil
    }

    private func systemFolder(_ namespace: String) -> URL? {
        DesignPath.isSystemNamespace(namespace) ? systemsDirectory.appendingPathComponent(namespace, isDirectory: true) : nil
    }

    // MARK: Reading

    /// The designs whose files are units here: every one in the workspace but a system build, and one whose record
    /// the fleet holds and this Mac hasn't written yet (its files may come first).
    private func syncedDesigns() -> (records: [Design], ids: [DesignID]) {
        let records = host.designs().filter { !$0.buildsSystem }
        var ids = Set(records.map(\.id))
        let built = Set(host.designs().filter(\.buildsSystem).map(\.id))
        for (unit, winner) in fleetWinners(Self.designKind + ":") where winner != "-" {
            if let name = FleetUnit.name(of: unit), !built.contains(DesignID(rawValue: name)) { ids.insert(DesignID(rawValue: name)) }
        }
        return (records, ids.sorted { $0.rawValue < $1.rawValue })
    }

    /// A design's files that sync, by path inside its folder; nil when it is over the limits.
    private func files(of id: DesignID) -> [String: FleetFileTree.File]? {
        guard let folder = designFolder(id) else { return [:] }
        var found: [String: FleetFileTree.File] = [:]
        for sub in Self.designFolders {
            guard let files = FleetFileTree.files(under: folder.appendingPathComponent(sub).path, skipping: Self.skipped,
                                                  limits: FleetFileTree.designLimits) else { return nil }
            for file in files where !file.relative.isEmpty { found[sub + "/" + file.relative] = file }
        }
        for name in Self.designFiles {
            guard let files = FleetFileTree.files(under: folder.appendingPathComponent(name).path, limits: FleetFileTree.designLimits) else { return nil }
            if let file = files.first, file.relative.isEmpty { found[name] = file }
        }
        return found
    }

    private func systemFiles(_ namespace: String) -> [String: FleetFileTree.File]? {
        guard let folder = systemFolder(namespace) else { return [:] }
        var info = stat()
        guard lstat(folder.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return [:] }
        guard let files = FleetFileTree.files(under: folder.path, skipping: Self.skipped, limits: FleetFileTree.designLimits) else { return nil }
        return Dictionary(files.filter { !$0.relative.isEmpty }.map { ($0.relative, $0) }, uniquingKeysWith: { a, _ in a })
    }

    private func add(_ files: [String: FleetFileTree.File]?, owner: String, unit: (String) -> String, into result: inout [String: String]) {
        guard let files else {
            withheld.prefixes.append(unit(""))
            if oversized.insert(owner).inserted { ShepherdLog.info("fleet: \(owner) is too big to sync, so it stays on this Mac") }
            return
        }
        oversized.remove(owner)
        for (path, file) in files {
            let name = unit(path)
            guard FleetUnit.isValid(name) else { continue }
            guard file.size <= FleetSyncProtocol.maxBlobBytes, let hash = hasher.hash(file) else {
                withheld.units.insert(name)
                continue
            }
            result[name] = hash
        }
    }

    func withholds(_ unit: String) -> Bool { withheld.contains(unit) }

    func fingerprints() -> [String: String] {
        var result: [String: String] = [:]
        withheld = FleetWithheld()
        let (records, ids) = syncedDesigns()
        for design in records { result[Self.metaUnit(design.id)] = FleetSyncProtocol.hash(Meta(design).json) }
        for id in ids { add(files(of: id), owner: "design \(id.rawValue)", unit: { Self.fileUnit(id, $0) }, into: &result) }
        let namespaces = ((try? FileManager.default.contentsOfDirectory(atPath: systemsDirectory.path)) ?? []).filter(DesignPath.isSystemNamespace)
        for namespace in namespaces.sorted() {
            add(systemFiles(namespace), owner: "design system \(namespace)", unit: { Self.systemUnit(namespace, $0) }, into: &result)
        }
        return result
    }

    func read() -> [String: Data] {
        var values: [String: Data] = [:]
        for unit in fingerprints().keys { values[unit] = value(of: unit) }
        return values
    }

    func value(of unit: String) -> Data? {
        guard let (kind, owner, path) = Self.split(unit) else { return nil }
        switch kind {
        case Self.designKind:
            return host.designs().first { $0.id.rawValue == owner && !$0.buildsSystem }.map { Meta($0).json }
        case Self.fileKind:
            guard let path, Self.isDesignPath(path), let folder = designFolder(DesignID(rawValue: owner)) else { return nil }
            return try? Data(contentsOf: folder.appendingPathComponent(path))
        case Self.systemKind:
            guard let path, FleetFileTree.isSafe(path), let folder = systemFolder(owner) else { return nil }
            return try? Data(contentsOf: folder.appendingPathComponent(path))
        default:
            return nil
        }
    }

    // MARK: Writing

    func write(_ unit: String, _ value: Data?, origin: String) throws {
        guard let (kind, owner, path) = Self.split(unit) else { return }
        switch kind {
        case Self.designKind:
            try writeRecord(DesignID(rawValue: owner), value)
        case Self.fileKind:
            let id = DesignID(rawValue: owner)
            guard let path, Self.isDesignPath(path), designFolder(id) != nil else {
                throw FleetUnitRefused(description: "\(unit) isn't a file of a design")
            }
            if host.deleting(id) { throw FleetUnitRefused(description: "design \(owner) is being deleted here", quiet: true) }
            let meta = Self.metaUnit(id)
            if fleetValue(meta) == nil {
                // A design another Mac deleted takes its files with it; one whose record hasn't come waits for it.
                if value == nil { return }
                if fleetWinners(meta)[meta] == "-" { throw FleetUnitRefused(description: "design \(owner) was deleted", quiet: true) }
                throw FleetUnitWaiting(description: "design \(owner)'s record isn't here yet")
            }
            if host.designs().contains(where: { $0.id == id && $0.buildsSystem }) {
                throw FleetUnitRefused(description: "design \(owner) builds a system on this Mac", quiet: true)
            }
            designBatches[id, default: [:]].updateValue(value, forKey: path)
            askHandOver()
        case Self.systemKind:
            guard let path, FleetFileTree.isSafe(path), systemFolder(owner) != nil else {
                throw FleetUnitRefused(description: "\(unit) isn't a file of a design system")
            }
            systemBatches[owner, default: [:]].updateValue(value, forKey: path)
            askHandOver()
        default:
            return
        }
    }

    private func writeRecord(_ id: DesignID, _ value: Data?) throws {
        guard designFolder(id) != nil else { throw FleetUnitRefused(description: "\(id.rawValue) can't name a design") }
        if host.deleting(id) { throw FleetUnitRefused(description: "design \(id.rawValue) is being deleted here", quiet: true) }
        let local = host.designs().first { $0.id == id }
        if local?.buildsSystem == true { throw FleetUnitRefused(description: "design \(id.rawValue) builds a system on this Mac", quiet: true) }
        guard let value else {
            if local != nil { host.delete(id) }
            return
        }
        guard let meta = try? JSONDecoder().decode(Meta.self, from: value), !meta.name.isEmpty else {
            throw FleetUnitRefused(description: "design \(id.rawValue) holds a record this version doesn't know")
        }
        if let local {
            guard Meta(local) != meta else { return }
            try host.mutate { designs in
                guard let index = designs.firstIndex(where: { $0.id == id }) else { return }
                designs[index].name = meta.name
                designs[index].systemNamespace = meta.system
                designs[index].createdAt = meta.createdAt
                designs[index].importedFrom = meta.importedFrom
            }
        } else {
            try host.mutate { designs in
                guard !designs.contains(where: { $0.id == id }) else { return }
                designs.append(Design(id: id, name: meta.name, systemNamespace: meta.system, createdAt: meta.createdAt,
                                      importedFrom: meta.importedFrom))
            }
        }
    }

    /// The first file of a pass asks for the hand-over once the pass is done.
    private func askHandOver() {
        guard !handOverAsked else { return }
        handOverAsked = true
        host.later { [weak self] in self?.handOver() }
    }

    private func handOver() {
        handOverAsked = false
        let (designs, systems) = (designBatches, systemBatches)
        designBatches = [:]
        systemBatches = [:]
        for (id, files) in designs.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where !files.isEmpty { host.designFiles(id, files) }
        for (namespace, files) in systems.sorted(by: { $0.key < $1.key }) where !files.isEmpty { host.systemFiles(namespace, files) }
    }
}
