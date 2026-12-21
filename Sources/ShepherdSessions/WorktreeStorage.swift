import CryptoKit
import Foundation
import ShepherdCore
import ShepherdProtocol

extension SessionServer {
    @MainActor public func reviewStorage(confirmation: UUID?) async throws -> [WorktreeStorageRow] {
        guard let confirmation else { return try await worktreeStorage.review(confirmation: nil) { self.state } }
        guard let queries = storageQueries, let path = await worktreeStorage.path(for: confirmation) else {
            throw RemoteCreateAgentError("Rescan before cleaning up.")
        }
        try queries.verifyCheckoutAvailable(path)
        try queries.verifyCheckoutUnused(path, except: AgentID())
        queries.busy.insert(path)
        defer { queries.busy.remove(path) }
        return try await worktreeStorage.review(confirmation: confirmation) { self.state }
    }
}

/// Serializes inspections and confirmations away from the server and UI queues.
actor WorktreeStorage {
    private typealias Row = WorktreeStorageRow
    private struct Target: Equatable {
        let repo: String
        let path: String
        let output: String?
        let fingerprint: Data
    }
    private var tickets: [UUID: Target] = [:]
    private let unavailable = RemoteCreateAgentError("Couldn’t verify this checkout. Rescan before cleaning up.")

    private let trash: @Sendable (URL) throws -> Void

    init(trash: @escaping @Sendable (URL) throws -> Void = {
        try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
    }) {
        self.trash = trash
    }

    fileprivate func path(for ticket: UUID) -> String? { tickets[ticket]?.path }

    func review(confirmation: UUID?, state: @Sendable () -> ShepherdState) throws -> [WorktreeStorageRow] {
        if let confirmation {
            guard let target = tickets.removeValue(forKey: confirmation) else { throw unavailable }
            tickets.removeAll()
            _ = try scan(state(), only: target.path)
            guard tickets.values.contains(target) else {
                throw RemoteCreateAgentError("The checkout changed. Rescan before cleaning up.")
            }
            guard !inUse(target.path, state()), let paths = openPaths(), !contains(paths, under: target.path) else {
                throw RemoteCreateAgentError("The checkout may be in use. Rescan before cleaning up.")
            }
            tickets.removeAll()
            if let output = target.output {
                // Never recursively unlink a build tree. Keep even unexpected contents recoverable.
                let url = URL(fileURLWithPath: target.path).appendingPathComponent(output)
                guard PiHome.canonical(url.path) == url.path else { throw RemoteCreateAgentError("The output location changed.") }
                try trash(url)
            } else {
                // Unlike Delete Worktree Agent this never forces removal or deletes a ref.
                _ = try git(target.repo, ["worktree", "remove", "--", target.path])
            }
        }
        tickets.removeAll()
        return try scan(state(), only: nil)
    }

    private func git(_ path: String, _ args: [String]) throws -> String {
        let result = try BoundedCommand.run(["/usr/bin/git", "--no-optional-locks", "-c", "core.fsmonitor=false",
                                             "-c", "core.untrackedCache=false", "-C", path] + args, timeout: 30)
        guard result.status == 0, result.errors.isEmpty, let text = String(data: result.output, encoding: .utf8) else { throw unavailable }
        return text
    }

    private func contains(_ paths: [String], under root: String) -> Bool {
        paths.contains { $0 == root || $0.hasPrefix(root + "/") }
    }

    private func inUse(_ path: String, _ state: ShepherdState) -> Bool {
        if state.tabs.contains(where: { tab in
            contains(tab.layout.leaves.map { PiHome.canonical($0.cwd) }, under: path)
        }) { return true }
        if contains(state.spaces.map { PiHome.canonical($0.path) }, under: path) { return true }
        return state.agents.contains { agent in
            if let checkout = agent.worktreePath { return contains([PiHome.canonical(checkout)], under: path) }
            guard let branch = agent.worktreeOriginalBranch ?? agent.worktreeBranch,
                  let space = state.spaces.first(where: { $0.id == agent.spaceID }) else { return false }
            return PiHome.canonical(GitWorktree.existingDestination(repo: space.path, branch: branch)) == path
        }
    }

    /// Includes working directories and open files, not just Shepherd child processes.
    private func openPaths() -> [String]? {
        guard let result = try? BoundedCommand.run(["/usr/sbin/lsof", "-nP", "-F0n", "-u", String(getuid())], timeout: 15),
              result.status == 0, result.errors.isEmpty else { return nil }
        return result.output.split(separator: 0).compactMap { field in
            guard field.first == 110 else { return nil }
            return String(decoding: field.dropFirst(), as: UTF8.self)
        }
    }

    private func scan(_ state: ShepherdState, only: String?) throws -> [Row] {
        let paths = openPaths()
        var seen = Set<String>(), rows: [Row] = []
        for space in state.spaces {
            guard let repo = try? GitWorktree.primaryCheckout(at: space.path), seen.insert(repo).inserted else { continue }
            let listing = try git(repo, ["worktree", "list", "--porcelain", "-z"])
            for record in listing.components(separatedBy: "\0\0").dropFirst() where !record.isEmpty {
                let fields = record.components(separatedBy: "\0")
                guard let first = fields.first, first.hasPrefix("worktree ") else { continue }
                let path = String(first.dropFirst("worktree ".count))
                guard only == nil || only == path else { continue }
                let branch = fields.first { $0.hasPrefix("branch refs/heads/") }.map { String($0.dropFirst("branch refs/heads/".count)) }
                let agent = state.agents.first { $0.worktreePath.map(PiHome.canonical) == path }
                let managed = path.hasPrefix(ShepherdPaths.supportDirectory().appendingPathComponent("worktrees").path + "/")
                let owner = agent.map { "Thread · " + $0.name } ?? (managed ? "Shepherd folder · No thread" : "External · Creator unknown")
                var actions: [Row.Action] = [], bytes: Int64?
                let status: String
                do {
                    guard path.hasPrefix("/"), PiHome.canonical(path) == path, path != repo,
                          try GitWorktree.primaryCheckout(at: path) == repo else { throw unavailable }
                    let inventory = try measure(path)
                    bytes = inventory.total
                    let changes = try git(path, ["status", "--porcelain=v1", "--ignored=matching", "--untracked-files=all", "--ignore-submodules=none", "-z"])
                    let dirty = changes.split(separator: "\0").filter { !$0.hasPrefix("!! ") }.count
                    let admin = try git(path, ["rev-parse", "--absolute-git-dir"]).trimmingCharacters(in: .newlines)
                    let metadata = try FileManager.default.contentsOfDirectory(atPath: admin)
                    let operation = metadata.contains { name in
                        name.hasSuffix(".lock") || ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD",
                                                    "rebase-apply", "rebase-merge", "sequencer", "BISECT_START"].contains(name)
                    }
                    let active = operation || inUse(path, state) || contains(paths ?? [], under: path) || contains(paths ?? [], under: admin)
                    let locked = fields.contains { $0.hasPrefix("locked") || $0.hasPrefix("prunable") }
                    let activity = active ? "In use" : paths == nil ? "Activity unknown" : locked ? "Locked" : "No activity detected"
                    let base = try git(repo, ["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
                    let preserved = branch != nil && (try? git(path, ["merge-base", "--is-ancestor", "HEAD", base])) != nil
                    var warnings: [String] = []
                    if dirty > 0 { warnings.append("\(dirty) changed or untracked entries") }
                    if !preserved { warnings.append("Detached or commits outside primary checkout") }
                    if changes.split(separator: "\0").contains(where: { $0.hasPrefix("!! ") }) { warnings.append("Ignored files present") }
                    status = activity + " · " + (warnings.isEmpty ? "Clean, commits in primary checkout" : warnings.joined(separator: " · "))
                    let fingerprint = Data(SHA256.hash(data: inventory.digest + Data((record + changes + base).utf8)))
                    if !active, !locked, paths != nil, let branch {
                        try GitWorktree.verifyIdentity(worktree: path, repo: repo, branch: branch)
                        func offer(_ output: String?, _ size: Int64) {
                            let id = UUID()
                            tickets[id] = Target(repo: repo, path: path, output: output, fingerprint: fingerprint)
                            actions.append(.init(id: id, output: output, bytes: size))
                        }
                        for (output, size) in inventory.outputs.sorted(by: { $0.key < $1.key }) {
                            guard (try? git(path, ["check-ignore", "-q", "--", output])) != nil,
                                  try git(path, ["ls-files", "-z", "--", output]).isEmpty else { continue }
                            offer(output, size)
                        }
                        if preserved, changes.isEmpty, try git(path, ["ls-files", "-v", "-z"]).split(separator: "\0").allSatisfy({ $0.hasPrefix("H ") }),
                           try git(path, ["ls-files", "--others", "-z"]).isEmpty {
                            offer(nil, inventory.total)
                        }
                    }
                } catch {
                    rows.append(Row(repository: space.name, path: path, branch: branch ?? "Detached HEAD", ownership: owner,
                                    status: "Couldn’t verify checkout", bytes: bytes, actions: []))
                    continue
                }
                rows.append(Row(repository: space.name, path: path, branch: branch ?? "Detached HEAD", ownership: owner,
                                status: status, bytes: bytes, actions: actions))
            }
        }
        return rows.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
    }

    private struct Inventory {
        var total: Int64 = 0
        var outputs: [String: Int64] = [:]
        var digest = Data()
    }

    private func measure(_ path: String) throws -> Inventory {
        var inventory = Inventory(), hash = SHA256()
        let root = URL(fileURLWithPath: path, isDirectory: true)
        var failed = false
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, errorHandler: { _, _ in failed = true; return false }) else { throw unavailable }
        // Limit cleanup to compiler caches. SwiftPM checkouts, logs, archives and test bundles stay.
        let markers = [".build": "workspace-state.json", "DerivedData": "info.plist"]
        var markersFound = Set<String>(), unsafe = Set<String>()
        let cacheExtensions: Set<String> = ["pcm", "pch", "swiftmodule", "swiftdoc", "swiftsourceinfo", "timestamp", "lock", "tmp", "hash", "idx", "o", "d", "dia", "swiftdeps"]
        for case let url as URL in files {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw unavailable }
            let name = String(url.path.dropFirst(path.count + 1))
            let size = Int64(info.st_blocks) * 512
            inventory.total += size
            hash.update(data: Data("\(name)\0\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)\0".utf8))
            let parts = name.components(separatedBy: "/")
            guard let top = parts.first, let marker = markers[top] else { continue }
            let kind = info.st_mode & S_IFMT
            if name == top + "/" + marker, kind == S_IFREG { markersFound.insert(top) }
            let cache: String
            if top == "DerivedData", parts.dropFirst().first == "ModuleCache.noindex" {
                cache = "DerivedData/ModuleCache.noindex"
            } else if top == ".build", parts.count >= 4, parts[1].contains("-apple-"),
                      ["debug", "release"].contains(parts[2]), parts[3] == "ModuleCache" {
                cache = parts.prefix(4).joined(separator: "/")
            } else { continue }
            if kind != S_IFDIR && (kind != S_IFREG || !cacheExtensions.contains(url.pathExtension.lowercased())) {
                unsafe.insert(cache)
            }
            if kind == S_IFREG { inventory.outputs[cache, default: 0] += size }
        }
        guard !failed else { throw unavailable }
        inventory.outputs = inventory.outputs.filter { markersFound.contains(String($0.key.prefix { $0 != "/" })) && !unsafe.contains($0.key) }
        inventory.digest = Data(hash.finalize())
        return inventory
    }
}
