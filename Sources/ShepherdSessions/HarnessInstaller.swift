import Darwin
import Foundation

/// Readers never wait for a download, extractor or writer lock. One small atomic file names
/// both versions. Keep older trees on update: a running engine may still need its resources.
public struct HarnessRuntimeStore: Sendable {
    let root: URL
    public init(root: URL) { self.root = root }

    public func active(_ id: String) -> URL? { lookup(id, previous: false) }
    public func previous(_ id: String) -> URL? { lookup(id, previous: true) }

    private func lookup(_ id: String, previous: Bool) -> URL? {
        guard Self.supports(id), root.isFileURL, root.isHarnessDirectory else { return nil }
        let location = HarnessLocation(root: root, id: id)
        guard location.directory.isHarnessDirectory, let state = try? location.read(),
              let version = previous ? state.previous : state.active else { return nil }
        return location.runtime(version)
    }

    private static func supports(_ id: String) -> Bool { HarnessLocation.programs[id] != nil || HarnessRelease.supports(id) }

    /// flock on the stable per-ID directory also excludes another installer instance/process
    /// and reentrant calls while the actor is suspended. No blocking waits, even on contention.
    fileprivate func lock(_ id: String) throws -> HarnessLocation {
        guard root.isFileURL, Self.supports(id) else { throw HarnessFailure.layout }
        let location = HarnessLocation(root: root, id: id)
        try root.ensureHarnessDirectory()
        try location.directory.ensureHarnessDirectory()
        let fd = open(location.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw HarnessFailure.layout }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw HarnessFailure.busy
        }
        location.lockFD = fd
        return location
    }
}

private extension URL {
    var harnessStat: stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }
    var isHarnessDirectory: Bool { harnessStat.map { $0.st_mode & S_IFMT == S_IFDIR } == true }
    var isHarnessFile: Bool { harnessStat.map { $0.st_mode & S_IFMT == S_IFREG && $0.st_size > 0 } == true }

    func ensureHarnessDirectory() throws {
        try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard isHarnessDirectory else { throw HarnessFailure.layout }
    }
}

private final class HarnessLocation {
    struct State: Codable {
        let active: String
        let previous: String?
    }

    /// A maker's program, in its version's tree.
    static let programs = ["claude": "claude", "antigravity": AntigravityInstallation.program, "codex": CodexInstallation.program]

    static let stagingPrefix = ".install-"

    let id: String
    let directory, versions, pointer: URL
    var lockFD: Int32 = -1

    init(root: URL, id: String) {
        self.id = id
        directory = root.appendingPathComponent(id, isDirectory: true)
        versions = directory.appendingPathComponent("versions", isDirectory: true)
        pointer = directory.appendingPathComponent("current.json", isDirectory: false)
    }

    func unlock() {
        // An async frame or a concurrent fork can keep the descriptor alive past return.
        // End the lock at the operation boundary rather than waiting for the last close.
        flock(lockFD, LOCK_UN)
        close(lockFD)
        lockFD = -1
    }

    func read() throws -> State? {
        guard let info = pointer.harnessStat else { return nil }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= 512 else { throw HarnessFailure.layout }
        let state = try JSONDecoder().decode(State.self, from: Data(contentsOf: pointer))
        func valid(_ value: String) -> Bool {
            id == "muse" ? MuseDistribution.validVersion(value) : HarnessRelease.versionNumbers(value) != nil
        }
        guard valid(state.active), state.previous.map(valid) ?? true else { throw HarnessFailure.layout }
        return state
    }

    func write(_ state: State) throws {
        try JSONEncoder().encode(state).write(to: pointer, options: .atomic)
    }

    func runtime(_ version: String) -> URL? {
        let tree = versions.appendingPathComponent(version, isDirectory: true)
        return versions.isHarnessDirectory && valid(tree) ? tree : nil
    }

    func valid(_ tree: URL) -> Bool {
        if let program = Self.programs[id] {
            let binary = tree.appendingPathComponent(program, isDirectory: false)
            return tree.isHarnessDirectory && binary.deletingLastPathComponent().isHarnessDirectory && binary.isHarnessFile
                && FileManager.default.isExecutableFile(atPath: binary.path)
        }
        let helpers = tree.appendingPathComponent("Helpers", isDirectory: true)
        let executable = helpers.appendingPathComponent(id == "pi" ? "node" : id, isDirectory: false)
        guard tree.isHarnessDirectory, helpers.isHarnessDirectory, executable.isHarnessFile,
              FileManager.default.isExecutableFile(atPath: executable.path) else { return false }
        if id == "kestrel" || id == "muse" { return true }
        var folder = tree
        for part in ["Resources", "pi-engine", "dist"] {
            folder.appendPathComponent(part, isDirectory: true)
            guard folder.isHarnessDirectory else { return false }
        }
        return folder.appendingPathComponent("cli.js", isDirectory: false).isHarnessFile
    }

    /// What an install left when Shepherd quit or crashed during it. Only the lock's holder may
    /// call this: a live install keeps its staging folder here.
    func removeStaging() throws {
        let files = FileManager.default
        for name in try files.contentsOfDirectory(atPath: directory.path) where name.hasPrefix(Self.stagingPrefix) {
            try files.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    func activate(_ tree: URL, version: String) throws {
        guard valid(tree) else { throw HarnessFailure.layout }
        let state = try read()
        try versions.ensureHarnessDirectory()
        let destination = versions.appendingPathComponent(version, isDirectory: true)
        if destination.harnessStat != nil {
            // A rollback followed by Update can reinstall an existing version. Swap in the
            // newly verified tree instead of trusting or editing the old contents in place.
            guard destination.isHarnessDirectory, renamex_np(tree.path, destination.path, UInt32(RENAME_SWAP)) == 0
            else { throw HarnessFailure.layout }
        } else {
            try FileManager.default.moveItem(at: tree, to: destination)
        }
        if state?.active != version { try write(State(active: version, previous: state?.active)) }
    }
}

public actor HarnessInstaller {
    private let store: HarnessRuntimeStore
    private let catalog: URL
    private let key: Data
    private let antigravity: AntigravityDistribution
    private let codex: CodexDistribution

    public init(root: URL, catalog: URL, key: Data) {
        self.init(root: root, catalog: catalog, key: key, antigravity: .google)
    }

    /// A test names a loopback release server and accepts its unsigned stub.
    init(root: URL, catalog: URL, key: Data, antigravity: AntigravityDistribution = .google, codex: CodexDistribution = .openAI) {
        self.antigravity = antigravity
        self.codex = codex
        store = HarnessRuntimeStore(root: root)
        self.catalog = catalog
        self.key = key
    }

    public func check() async throws -> [HarnessRelease] {
        let data = try await HarnessCatalog.fetch(catalog, limit: 1 << 20)
        return try HarnessCatalog.verify(data, key: key)
    }

    public func museRelease() async throws -> HarnessRelease {
        try await MuseDistribution.resolve(fetch: HarnessCatalog.fetchMuse).0
    }

    public func install(_ release: HarnessRelease) async throws {
        let location = try store.lock(release.id)
        defer { location.unlock() }
        if release.id == "muse" {
            let (current, url) = try await MuseDistribution.resolve(fetch: HarnessCatalog.fetchMuse)
            guard current == release else { throw HarnessFailure.changed }
            let data = try await HarnessCatalog.fetchMuse(url, limit: release.bytes)
            try Task.checkCancellation()
            let tree = try makeStaging(in: location)
            defer { try? FileManager.default.removeItem(at: tree) }
            try MuseDistribution.stage(data, release: release, into: tree)
            try Task.checkCancellation()
            try location.activate(tree, version: release.version)
            return
        }
        guard try await check().contains(release) else { throw HarnessFailure.changed }
        let url = catalog.deletingLastPathComponent().appendingPathComponent(release.archive, isDirectory: false)
        let archive = try await HarnessCatalog.fetch(url, limit: release.bytes)
        try Task.checkCancellation()
        let staging = try makeStaging(in: location)
        defer { try? FileManager.default.removeItem(at: staging) }
        let tree = try HarnessArchive.unpack(archive, release: release, into: staging)
        try Task.checkCancellation()
        try location.activate(tree, version: release.version)
    }

    /// Explicit user action only. No shell installer, PATH writes, or private catalog access.
    public func installClaude(_ release: ClaudeRelease) async throws {
        let location = try store.lock("claude")
        defer { location.unlock() }
        let staging = try makeStaging(in: location)
        defer { try? FileManager.default.removeItem(at: staging) }
        let executable = staging.appendingPathComponent("claude", isDirectory: false)
        try await release.download(to: executable)
        try Task.checkCancellation()
        try release.verify(executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try Task.checkCancellation()
        try location.activate(staging, version: release.version)
    }

    public func antigravityRelease() async throws -> AntigravityRelease { try await antigravity.latest() }

    /// Explicit user action only, as `installClaude`.
    public func installAntigravity(_ release: AntigravityRelease) async throws {
        try await install("antigravity", version: release.version,
                          download: { [antigravity] in try await antigravity.download(release, to: $0) },
                          unpack: { [antigravity] in try antigravity.unpack($0, release: release, into: $1) })
    }

    public func codexRelease() async throws -> CodexRelease { try await codex.latest() }

    /// Explicit user action only, as `installClaude`.
    public func installCodex(_ release: CodexRelease) async throws {
        try await install("codex", version: release.version,
                          download: { [codex] in try await codex.download(release, to: $0) },
                          unpack: { [codex] in try codex.unpack($0, release: release, into: $1) })
    }

    /// A maker's archive: downloaded, then checked and unpacked into the version's own tree.
    private func install(_ id: String, version: String, download: @Sendable (URL) async throws -> Void,
                         unpack: (URL, URL) throws -> Void) async throws {
        let location = try store.lock(id)
        defer { location.unlock() }
        let staging = try makeStaging(in: location)
        defer { try? FileManager.default.removeItem(at: staging) }
        let archive = staging.appendingPathComponent("release.tar.gz", isDirectory: false)
        try await download(archive)
        try Task.checkCancellation()
        let tree = staging.appendingPathComponent("runtime", isDirectory: true)
        try unpack(archive, tree)
        try Task.checkCancellation()
        try location.activate(tree, version: version)
    }

    private func makeStaging(in location: HarnessLocation) throws -> URL {
        try? location.removeStaging()
        let staging = location.directory.appendingPathComponent("\(HarnessLocation.stagingPrefix)\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return staging
    }

    public func rollback(_ id: String) throws {
        let location = try store.lock(id)
        defer { location.unlock() }
        guard let state = try location.read(), let previous = state.previous, location.runtime(previous) != nil else {
            throw HarnessFailure.rollbackUnavailable
        }
        if id == "claude", let runtime = location.runtime(previous) {
            try ClaudeRelease.verifySigner(runtime.appendingPathComponent("claude"))
        } else if id == "muse" {
            try MuseDistribution.verify(location.versions.appendingPathComponent("\(previous)/Helpers/muse"))
        } else if id == "antigravity" {
            guard AntigravityInstallation.isSupported(previous) else { throw AntigravityDistribution.Failure.tooOld(version: previous) }
            try antigravity.verify(location.versions.appendingPathComponent("\(previous)/\(AntigravityInstallation.program)"))
        } else if id == "codex" {
            guard CodexInstallation.isSupported(previous) else { throw CodexDistribution.Failure.tooOld(version: previous) }
            do { try codex.verify(location.versions.appendingPathComponent("\(previous)/\(CodexInstallation.program)")) }
            catch { throw CodexDistribution.Failure.verification }
        }
        try location.write(.init(active: previous, previous: state.active))
    }

    public func uninstall(_ id: String) throws {
        let location = try store.lock(id)
        defer { location.unlock() }
        defer { withExtendedLifetime(location) {} }
        let files = FileManager.default
        if location.versions.harnessStat != nil, !location.versions.isHarnessDirectory { throw HarnessFailure.layout }
        if let pointer = location.pointer.harnessStat {
            guard pointer.st_mode & S_IFMT == S_IFREG else { throw HarnessFailure.layout }
            try files.removeItem(at: location.pointer)
        }
        if location.versions.isHarnessDirectory { try files.removeItem(at: location.versions) }
        try location.removeStaging()
    }
}
