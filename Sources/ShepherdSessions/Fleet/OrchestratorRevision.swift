import Foundation
import ShepherdCore

/// Resolve board references before placement. A missing dependency is not an
/// independent task, and a receiver branch is not a ref in the lead's repo.
struct OrchestratorRevision: Equatable, Sendable {
    let source: Int
    let branch: String
    var remote: OrchestratorRemote? = nil

    static func required(for item: OrchestratorWork, in lead: OrchestratorLead) throws -> Self? {
        var sources = Set(item.after)
        if let review = item.reviews { sources.insert(review) }
        var revision: Self?
        for id in sources.sorted() {
            guard let work = lead[id] else { throw OrchestratorRefusal("Missing prerequisite W\(id).") }
            if item.reviews != id, work.state == .merged || work.state == .done { continue }
            guard work.state == .inReview, work.spaceID == item.spaceID, let branch = work.placement?.remote?.branch ?? work.branch, ChangesService.isSafeName(branch) else {
                throw OrchestratorRefusal("W\(id) needs a settled branch in this project.")
            }
            guard revision == nil else {
                throw OrchestratorRefusal("Multiple unmerged starting branches. Choose one prerequisite.")
            }
            revision = Self(source: id, branch: branch, remote: work.placement?.remote)
        }
        return revision
    }

    /// Off queue. Resolve only an exact local head, never a tag, revision
    /// expression or remote-tracking fallback. Keep the ref for bundle creation;
    /// Fleet also checks the resulting bundle tip against this immutable SHA.
    func pin(in path: String, repoKey: String) throws -> FleetDispatchGit.Pin {
        let ref = "refs/heads/" + branch
        guard remote == nil, FleetRepoKeys.key(folder: path) == repoKey,
              FleetDispatchGit.run(["check-ref-format", ref], in: path)?.status == 0,
              let head = FleetDispatchGit.run(["show-ref", "--verify", "--hash", ref], in: path),
              head.status == 0, FleetDispatchGit.isCommit(head.output),
              case .success(let pin) = FleetDispatchGit.pin(cwd: path, rev: ref),
              pin.subdir == nil, pin.sha == head.output else {
            throw OrchestratorRefusal("Cannot verify W\(source)'s committed branch head in this repository.")
        }
        return pin
    }
}
