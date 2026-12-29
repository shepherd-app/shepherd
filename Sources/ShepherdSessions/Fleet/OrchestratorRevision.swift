import Foundation
import ShepherdCore
import ShepherdProtocol

extension OrchestratorRepository {
    static func verified(_ space: Space) -> Self? {
        let path = (space.path as NSString).expandingTildeInPath
        guard !space.hidden, !space.holdsThreads, let key = space.repoKey,
              FleetRepoKeys.key(folder: path) == key else { return nil }
        return Self(key: key, path: path)
    }
}

/// Resolve board references before placement. A missing dependency is not an
/// independent task, and a receiver branch is not a ref in the lead's repo.
struct OrchestratorRevision: Equatable, Sendable {
    let source: Int
    let branch: String
    let repository: OrchestratorRepository?
    let review: OrchestratorPullRequest?
    var remote: OrchestratorRemote? = nil

    static func required(for item: OrchestratorWork, in lead: OrchestratorLead, deferUnfinished: Bool = false) throws -> Self? {
        var sources = Set(item.after)
        if let review = item.reviews { sources.insert(review) }
        var revision: Self?
        for id in sources.sorted() {
            guard let work = lead[id] else { throw OrchestratorRefusal("Missing prerequisite W\(id).") }
            if work.needsOutcomeValidation {
                if deferUnfinished { continue }
                throw OrchestratorRefusal("W\(id) is verifying its stored Fleet result. Wait for it before depending on it.")
            }
            if item.reviews != id {
                if work.state == .merged || work.state == .done { continue }
                if deferUnfinished, work.state == .waiting || work.state == .working { continue }
            }
            guard work.state == .inReview, work.spaceID == item.spaceID, let branch = work.placement?.remote?.branch ?? work.branch, ChangesService.isSafeName(branch) else {
                throw OrchestratorRefusal("W\(id) needs a settled branch in this project.")
            }
            guard revision == nil else {
                throw OrchestratorRefusal("Multiple unmerged starting branches. Choose one prerequisite.")
            }
            let review: OrchestratorPullRequest?
            if item.reviews == id {
                let pinned = work.placement?.remote == nil ? item.reviewingPullRequest : (item.reviewingPullRequest ?? item.remoteReview)
                let current = work.placement?.remote == nil ? work.pullRequest : item.remoteReview
                guard let head = item.reviewingHead, GitWorktree.isCommitOID(head),
                      let pinned, !pinned.merged, pinned.number > 0, !pinned.url.isEmpty, pinned.head == head,
                      let current, FleetDispatch.reviewIdentityHolds(current: current, pinned: pinned),
                      work.placement?.remote == nil || work.placement?.remote?.head == head else {
                    throw OrchestratorRefusal("W\(id) needs a current, verified pull request head.")
                }
                review = pinned
            } else {
                review = nil
            }
            revision = Self(source: id, branch: branch, repository: work.repository, review: review, remote: work.placement?.remote)
        }
        return revision
    }

    @MainActor
    func verifyReviewOpen(in space: Space?, links: PullRequestLinks?) async -> Bool {
        guard let space, let repository, let review, let head = review.head,
              let ref = ForgeItemRef(link: review.url), ref.kind == .pullRequest,
              ref.number == review.number, ref.url == review.url,
              "github.com/" + ref.repo.lowercased() == repository.key,
              await Task.detached(operation: { OrchestratorRepository.verified(space) }).value == repository,
              let fresh = await links?.reviewLookup(ref, cwd: repository.path),
              fresh.isOpen, fresh.ref == ref, fresh.headRefName == branch, fresh.headRefOid == head else {
            return false
        }
        return true
    }

    @MainActor
    func verifyReview(in space: Space?, links: PullRequestLinks?) async throws -> FleetDispatchGit.Pin? {
        guard await verifyReviewOpen(in: space, links: links), let repository else {
            throw OrchestratorRefusal("Cannot confirm W\(source)'s open pull request, branch and head. Refresh before reviewing.")
        }
        // The original Mac owns the Git object. Never resolve its ref or
        // synthesize an export pin in the lead's checkout.
        if remote != nil { return nil }
        return try await Task.detached { try pin(in: repository.path, repoKey: repository.key) }.value
    }

    /// Off queue. Resolve only an exact local head, never a tag, revision
    /// expression or remote-tracking fallback. Keep the ref for bundle creation;
    /// Fleet also checks the resulting bundle tip against this immutable SHA.
    func pin(in path: String, repoKey: String) throws -> FleetDispatchGit.Pin {
        let ref = "refs/heads/" + branch
        guard remote == nil, repository == OrchestratorRepository(key: repoKey, path: path),
              FleetRepoKeys.key(folder: path) == repoKey,
              FleetDispatchGit.run(["check-ref-format", ref], in: path)?.status == 0 else {
            throw OrchestratorRefusal("W\(source)'s original repository or branch cannot be verified.")
        }
        if let review {
            // Never bundle the worker's newer local tip for a review. The
            // receiver must already have or fetch the published GitHub object.
            guard let head = review.head, GitWorktree.isCommitOID(head),
                  case .success(let pin) = FleetDispatchGit.pin(cwd: path, rev: head),
                  pin.subdir == nil, pin.sha == head else {
                throw OrchestratorRefusal("W\(source)'s pull request commit is unavailable.")
            }
            return pin
        }
        guard let head = FleetDispatchGit.run(["show-ref", "--verify", "--hash", ref], in: path),
              head.status == 0, FleetDispatchGit.isCommit(head.output),
              case .success(let pin) = FleetDispatchGit.pin(cwd: path, rev: ref),
              pin.subdir == nil, pin.sha == head.output else {
            throw OrchestratorRefusal("Cannot verify W\(source)'s committed branch head in this repository.")
        }
        return pin
    }
}
