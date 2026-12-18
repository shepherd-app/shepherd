import CryptoKit
import Foundation
import ShepherdCore

/// An additive, owner-managed checkout. Only the plan is committed on admission. Preparing and
/// inspecting Git runs off both serial queues; the worker never receives the Git admin grants.
struct OrchestratorIsolation: Codable, Sendable {
    let source: String
    private let sourceKeys: [String]
    var worktree: OrchestratorAssignment.Worktree
    private(set) var keys: [String]?
    /// Capped, team-local comparison of reports. No filenames go into the owner store or lead prompt.
    private var reportedPaths: Set<Data>?

    struct Review: Sendable {
        let summary: String
        var paths: Set<Data>?
    }

    init(source: String, assignment: AssignmentID, directory: URL) throws {
        self.source = source
        sourceKeys = OrchestratorOwner.writerKeys(source)
        let repo = PiHome.canonical(source)
        let root = PiHome.canonical(directory.path)
        guard source.hasPrefix("/"), !source.utf8.contains(0), sourceKeys.count == 2,
              !PiHome.isInside(root, repo), !PiHome.isInside(repo, root), GitWorktree.isRepo(repo) else {
            throw OrchestrationError("Isolation requires a Git checkout at the Space root outside private team storage.")
        }
        let branch = "orchestrator-" + assignment.rawValue
        let path = GitWorktree.destination(repo: repo, branch: branch, under: URL(fileURLWithPath: root))
        worktree = .init(path: path, branch: branch)
    }

    private static let changed = OrchestrationError("Isolated checkout, branch or original Space changed. Inspect the retained worktree; no edits were integrated or discarded.")

    /// Never adopt an existing directory on first use, or recreate a missing checkout on retry.
    func prepare() throws -> Self {
        var result = self
        let repo = PiHome.canonical(source)
        let path = worktree.path
        guard OrchestratorOwner.writerKeys(source) == sourceKeys, PiHome.canonical(path) == path,
              try git(repo, ["rev-parse", "--show-toplevel"]) == repo + "\n" else { throw Self.changed }
        let common = try git(repo, ["rev-parse", "--path-format=absolute", "--git-common-dir"]).dropLast()
        let admin = String(common)
        guard admin.hasSuffix("/.git"), PiHome.canonical(admin) == admin else { throw Self.changed }
        let listing = ["worktree", "list", "--porcelain", "-z"]
        guard try git(repo, listing).components(separatedBy: "\0").contains("worktree " + repo) else { throw Self.changed }
        if let keys {
            guard OrchestratorOwner.writerKeys(path) == keys else { throw Self.changed }
        } else {
            let base = String(try git(repo, ["rev-parse", "--verify", "HEAD^{commit}"]).dropLast())
            guard [40, 64].contains(base.count), base.allSatisfy(\.isHexDigit) else { throw Self.changed }
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let arguments = try GitWorktree.addArguments(destination: path, branch: worktree.branch, from: base, checkout: true)
            guard PiHome.canonical(path) == path, OrchestratorOwner.writerKeys(source) == sourceKeys else { throw Self.changed }
            _ = try git(repo, arguments, createIn: admin)
            result.worktree.base = base
            result.keys = OrchestratorOwner.writerKeys(path)
        }
        guard PiHome.canonical(path) == path, result.keys?.count == 2,
              try git(repo, listing).components(separatedBy: "\0").contains("worktree " + path),
              try git(path, ["rev-parse", "--show-toplevel"]) == path + "\n",
              try git(path, ["rev-parse", "--path-format=absolute", "--git-common-dir"]) == admin + "\n",
              try git(path, ["symbolic-ref", "HEAD"]) == "refs/heads/" + worktree.branch + "\n",
              let base = result.worktree.base,
              try git(path, ["rev-parse", "HEAD"]) == base + "\n" else { throw Self.changed }
        result.worktree.review = nil
        result.reportedPaths = nil
        return result
    }

    /// A point-in-time warning, not a mergeability verdict. Include new files and changes to the
    /// original's HEAD, index and working tree; never refresh either index or run repository code.
    func review() -> Review {
        let unknown = Review(summary: "Could not check conflicts. Inspect both checkouts manually.")
        guard let base = worktree.base, keys == OrchestratorOwner.writerKeys(worktree.path),
              sourceKeys == OrchestratorOwner.writerKeys(source) else { return unknown }
        func files(_ path: String) throws -> Set<String> {
            let diff = ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--name-only", "-z"]
            let tracked = try git(path, diff + [base, "--"])
            // A dirty file can match base again while the index still contains an unrelated edit.
            let staged = try git(path, diff + ["--cached", base, "--"])
            let new = try git(path, ["ls-files", "--others", "--exclude-standard", "-z"])
            return Set((tracked + staged + new).split(separator: "\0").map { $0.lowercased() })
        }
        do {
            let edited = try files(worktree.path)
            let overlap = try edited.intersection(files(source))
            let conflicts = overlap.isEmpty ? "No overlapping Space paths observed. Recheck before integrating."
                : "Possible conflicts with the Space on \(overlap.count) path(s); reconcile manually."
            var review = Review(summary: "\(edited.count) changed path(s). " + conflicts)
            if edited.count <= 256 {
                review.paths = Set(edited.map { Data(SHA256.hash(data: Data($0.utf8)).prefix(16)) })
            }
            return review
        } catch { return unknown }
    }

    mutating func record(_ review: Review?, alongside others: some Sequence<OrchestratorIsolation>) {
        reportedPaths = review?.paths
        var summary = review?.summary ?? "Check conflicts manually; the outcome was not confirmed."
        var unchecked = false
        var conflicts = 0
        for other in others where other.sourceKeys == sourceKeys && other.worktree.path != worktree.path {
            guard let reportedPaths, let prior = other.reportedPaths else { unchecked = true; continue }
            if !reportedPaths.isDisjoint(with: prior) { conflicts += 1 }
        }
        if conflicts > 0 { summary += " Possible conflicts with \(conflicts) other isolated report(s) in this team." }
        if unchecked { summary += " Some isolated work is still running or could not be compared." }
        worktree.review = summary
    }

    var guidance: String {
        let location = "Branch \(worktree.branch), worktree \(worktree.path)."
        guard let base = worktree.base else { return location + " Preparation not confirmed. Check the retained location before retrying." }
        return "\(location) Base \(base). \(worktree.review ?? "") Nothing was integrated. In that worktree review git status --short (including new files) and git diff \(base) --. Compare against the current Space and other worktrees. Only with authorization, commit selected files there and cherry-pick into a clean target, resolving conflicts manually. Keep it until integration is confirmed; then use git worktree remove without force."
    }

    /// Only Apple's Git, offline, with hooks, shell filters and index refresh disabled. Worktree
    /// creation may write only its new tree, registration, branch and reflog, not the source index.
    private func git(_ cwd: String, _ arguments: [String], createIn admin: String? = nil) throws -> String {
        var command = ["/usr/bin/sandbox-exec"]
        var profile = PeerCheckouts.profile
        if let admin {
            let name = worktree.branch
            let registration = admin + "/worktrees/" + name
            let ref = admin + "/refs/heads/" + name
            let log = admin + "/logs/refs/heads/" + name
            var info = stat()
            for file in [worktree.path, registration, ref, ref + ".lock", log] {
                guard PiHome.canonical(file) == file, lstat(file, &info) != 0, errno == ENOENT else { throw Self.changed }
            }
            command += ["-D", "TREE=" + worktree.path, "-D", "REG=" + registration, "-D", "PARENT=" + admin + "/worktrees",
                        "-D", "REF=" + ref, "-D", "LOCK=" + ref + ".lock", "-D", "LOG=" + log]
            profile += """

                (allow file-write* (subpath (param "TREE")) (subpath (param "REG"))
                    (literal (param "REF")) (literal (param "LOCK")) (literal (param "LOG")))
                (allow file-write-create (literal (param "PARENT")))
                """
        }
        command += ["-p", profile, "/usr/bin/git", "--no-optional-locks", "-C", cwd, "-c", "core.hooksPath=/dev/null",
                    "-c", "core.fsmonitor=false", "-c", "submodule.recurse=false", "-c", "core.splitIndex=false"] + arguments
        let result = try BoundedCommand.run(command, environment: PeerCheckouts.environment,
                                            timeout: admin == nil ? 5 : 120, outputLimit: 4 << 20)
        guard result.status == 0, let output = String(data: result.output, encoding: .utf8) else {
            throw OrchestrationError("Git could not verify or prepare this isolated worktree. Use a local Git Space with a committed HEAD. No shared checkout fallback.")
        }
        return output
    }
}
