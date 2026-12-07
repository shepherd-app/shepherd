import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A Project coordinator's read-only context (`ExtensionMessage.projectContext`): its linked owner-local Spaces' committed files
/// (`ProjectContextFiles`) and GitHub pull requests, and its published artifacts. Served only to the Project's own coordinator.
/// The scope is captured on the server queue, git and gh run off it, and the scope is checked again before an answer leaves, so
/// a Space unlinked or a coordinator replaced meanwhile gets nothing. GitHub is read through the user's gh as Issues & PRs reads
/// it (`ForgeService`): an argument vector, never a shell line, run from "/" without prompting; only `gh pr list|view` run here.
/// Spaces on other Macs are refused for now.
extension SessionServer {
    struct ProjectContextScope: Sendable {
        var spaces: [Space]
        var remoteSpaceIDs: Set<SpaceID>
        var artifacts: [ProjectArtifactReceipt]
        var stateURL: URL
    }

    func projectContextScope(_ projectID: ProjectID, agentID: AgentID) throws -> ProjectContextScope {
        let project = try runtimeProject(projectID)
        guard project.coordinatorAgentID == agentID else {
            throw LogicalProjectsError("project_forbidden", "Only this Project's coordinator reads its files and pull requests.")
        }
        let local = Set(project.linkedSpaces.filter { $0.destination == .local }.map(\.spaceID))
        return .init(spaces: store.state.spaces.filter { local.contains($0.id) },
                     remoteSpaceIDs: Set(project.linkedSpaces.filter { $0.destination != .local }.map(\.spaceID)),
                     artifacts: project.artifacts, stateURL: store.url)
    }

    func projectContext(agentID: AgentID, projectID: ProjectID, request: ProjectContextRequest) async throws -> ProjectContextResult {
        let scope = try await enqueue { try self.projectContextScope(projectID, agentID: agentID) }
        func space(_ id: SpaceID) throws -> Space {
            if let space = scope.spaces.first(where: { $0.id == id }) { return space }
            if scope.remoteSpaceIDs.contains(id) {
                throw LogicalProjectsError("remote_space", "Files and pull requests of Spaces on other Macs are not readable yet; ask a worker there.")
            }
            throw LogicalProjectsError("project_scope", "That Space is not linked to this Project.")
        }
        let changes = changes, forge = forge
        var result: ProjectContextResult
        switch request {
        case .listFiles(let spaceID?, let path, let recursive, let offset, let sha256):
            let space = try space(spaceID)
            result = .init(listing: try await Task.detached {
                try ProjectContextFiles.list(Self.baseTree(space, changes: changes), spaceID: spaceID, path: path,
                                             recursive: recursive == true, offset: offset ?? 0, sha256: sha256)
            }.value)
        case .listFiles(nil, let path, _, let offset, let sha256):
            guard (path ?? "").isEmpty else { throw LogicalProjectsError("invalid_request", "Artifacts have no folders; omit path.") }
            result = .init(listing: try ProjectContextFiles.listArtifacts(scope.artifacts, offset: offset ?? 0, sha256: sha256))
        case .readFile(let spaceID?, let path, nil, let offset, let sha256):
            let space = try space(spaceID)
            result = .init(file: try await Task.detached {
                try ProjectContextFiles.read(Self.baseTree(space, changes: changes), spaceID: spaceID, path: path, offset: offset ?? 0, sha256: sha256)
            }.value)
        case .readFile(nil, nil, let artifactID?, let offset, let sha256):
            guard let artifact = scope.artifacts.first(where: { $0.id == artifactID }) else {
                throw LogicalProjectsError("not_found", "No such artifact in this Project.")
            }
            result = .init(file: try await Task.detached {
                try ProjectContextFiles.readArtifact(artifact, projectID: projectID, stateURL: scope.stateURL, offset: offset ?? 0, sha256: sha256)
            }.value)
        case .readFile:
            throw LogicalProjectsError("invalid_request", "Pass spaceID with path, or artifactID alone.")
        case .listPullRequests(let spaceID):
            var rows: [ProjectPullRequests] = []
            for space in try spaceID.map({ [try space($0)] }) ?? scope.spaces {
                guard let repo = await forge.repo(ofDirectory: space.path) else {
                    rows.append(.init(spaceID: space.id, repo: nil, error: "Not a checkout whose origin is on GitHub."))
                    continue
                }
                switch await forge.projectPullRequests(repo: repo.nameWithOwner) {
                case .success(let pulls):
                    rows.append(.init(spaceID: space.id, repo: repo.nameWithOwner, open: pulls.open.map(ProjectContextPulls.row),
                                      merged: pulls.merged.map(ProjectContextPulls.row)))
                case .failure(let error): rows.append(.init(spaceID: space.id, repo: repo.nameWithOwner, error: error.message))
                }
            }
            result = .init(pullRequests: rows)
        case .pullRequest(let spaceID, let number):
            let space = try space(spaceID)
            guard number > 0 else { throw LogicalProjectsError("invalid_request", "Pass a pull request number.") }
            guard let repo = await forge.repo(ofDirectory: space.path) else {
                throw LogicalProjectsError("no_repository", "That Space is not a checkout whose origin is on GitHub.")
            }
            switch await forge.projectPullRequest(ForgeItemRef(kind: .pullRequest, repo: repo.nameWithOwner, number: number)) {
            case .success(let detail): result = .init(pullRequest: ProjectContextPulls.status(detail, spaceID: spaceID))
            case .failure(let error): throw LogicalProjectsError(error.code.rawValue, error.message)
            }
        }
        let answer = result
        return try await enqueue {
            let fresh = try self.projectContextScope(projectID, agentID: agentID)
            let linked = { (id: SpaceID) in fresh.spaces.contains { $0.id == id && $0.path == scope.spaces.first { $0.id == id }?.path } }
            if let id = answer.listing?.spaceID ?? answer.file?.spaceID ?? answer.pullRequest?.spaceID, !linked(id) {
                throw LogicalProjectsError("project_scope", "That Space was unlinked or moved while it was read.")
            }
            if let id = answer.file?.artifactID, !fresh.artifacts.contains(where: { $0.id == id && $0.state == .ready }) {
                throw LogicalProjectsError("not_found", "That artifact was removed while it was read.")
            }
            var checked = answer
            checked.pullRequests = answer.pullRequests?.filter { linked($0.spaceID) }
            return checked
        }
    }

    /// The Space as committed at its base: its own worktree base, else the remote's default branch, main or master, else HEAD.
    static func baseTree(_ space: Space, changes: ChangesService) throws -> ProjectContextFiles.Tree {
        guard let repository = try? changes.repository(space.path) else {
            throw LogicalProjectsError("not_a_repository", "This Space is not a git checkout; its files are read from git at its base ref.")
        }
        return try ProjectContextFiles.tree(directory: space.path, ref: changes.defaultBase(repository, agentBase: space.worktreeBase) ?? "HEAD")
    }
}

/// gh's pull requests as the coordinator sees them. Titles are untrusted text, redacted like any Project data.
enum ProjectContextPulls {
    static func row(_ pull: PullRequestSummary) -> ProjectPullRequestRow {
        .init(number: pull.ref.number, title: NativeRedaction.projectData(pull.title), state: pull.state, author: pull.author,
              headRef: pull.headRef, baseRef: pull.baseRef, updatedAt: ISO8601DateFormatter().string(from: pull.updatedAt),
              checks: pull.checks, reviewDecision: pull.reviewDecision)
    }

    static func status(_ detail: PullRequestDetail, spaceID: SpaceID) -> ProjectPullRequestStatus {
        let pull = detail.summary
        return .init(spaceID: spaceID, repo: pull.ref.repo, number: pull.ref.number, title: NativeRedaction.projectData(pull.title),
                     state: pull.state, merged: pull.state == .merged, mergeCommit: pull.state == .merged ? detail.mergeCommit : nil,
                     headRef: pull.headRef, baseRef: pull.baseRef, reviewDecision: pull.reviewDecision, mergeable: detail.mergeable,
                     behindBase: detail.behindBase, checks: pull.checks,
                     checkRuns: detail.checks.map { .init(name: $0.name, workflow: $0.workflow, state: $0.state) })
    }
}
