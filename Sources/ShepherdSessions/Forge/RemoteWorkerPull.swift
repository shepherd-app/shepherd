import Foundation
import ShepherdCore
import ShepherdProtocol

/// No checkout on this Mac. Discover only the newest PR for this branch, then
/// follow that number even if the branch is reused. GitHub, not the worker,
/// supplies both repository identities, PR state and commit-scoped checks.
struct RemoteWorkerPull: Sendable {
    let repo: String
    let branch: String
    let head: String
    let created: Date
    let pin: Int?

    init?(_ item: OrchestratorWork) {
        guard item.kind == .change, item.state == .inReview, !item.needsOutcomeValidation, let remote = item.placement?.remote,
              remote.repoKey.hasPrefix("github.com/"), let branch = remote.branch, !branch.isEmpty,
              !branch.utf8.contains(0), let head = remote.head, [40, 64].contains(head.count),
              head.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        repo = String(remote.repoKey.dropFirst("github.com/".count))
        guard ForgeItemRef.isValidRepo(repo) else { return nil }
        self.branch = branch
        self.head = head
        created = item.createdAt
        pin = item.pullRequest?.number
    }

    var command: ForgeCommand {
        let fields = """
        number createdAt state isDraft headRefName headRefOid mergeable headRepository { nameWithOwner }
        commits(last:1) { nodes { commit { oid statusCheckRollup {
          state contexts(first:100) { totalCount nodes { __typename
            ... on CheckRun { name status conclusion }
            ... on StatusContext { context state }
          } }
        } } } }
        """
        let selection = pin.map { "pullRequest(number:\($0)) { \(fields) }" } ??
            "pullRequests(first:1, headRefName:$branch, orderBy:{field:CREATED_AT,direction:DESC}) { nodes { \(fields) } }"
        let variables = pin == nil ? ", $branch:String!" : ""
        let query = """
        query($owner:String!, $name:String!\(variables)) {
          repository(owner:$owner, name:$name) { nameWithOwner \(selection) }
        }
        """
        var args = ["gh", "api", "graphql", "--hostname", "github.com", "-f", "query=\(query)",
                    "-f", "owner=\(repo.prefix(while: { $0 != "/" }))", "-f", "name=\(ForgeItemRef.name(of: repo))"]
        if pin == nil { args += ["-f", "branch=\(branch)"] }
        return ForgeCommand(args)
    }

    private struct Answer: Decodable {
        struct Error: Decodable {}
        var errors: [Error]?
        struct Data: Decodable { var repository: Repository }
        var data: Data
        struct Repository: Decodable {
            var nameWithOwner: String
            var pullRequest: Pull?
            struct List: Decodable { var nodes: [Pull] }
            var pullRequests: List?
        }
        struct Pull: Decodable {
            var number: Int
            var createdAt, state, headRefName, headRefOid: String
            var isDraft: Bool
            var mergeable: String?
            struct Head: Decodable { var nameWithOwner: String }
            var headRepository: Head
            struct Commits: Decodable {
                struct Node: Decodable { var commit: Commit }
                var nodes: [Node]
            }
            var commits: Commits
        }
        struct Commit: Decodable {
            var oid: String
            var statusCheckRollup: Rollup?
        }
        struct Rollup: Decodable {
            var state: String
            struct Contexts: Decodable { var totalCount: Int; var nodes: [ForgeParse.Check] }
            var contexts: Contexts

            var checks: OrchestratorPullRequest.Checks? {
                switch state {
                case "ERROR", "FAILURE": return .failed
                case "EXPECTED", "PENDING": return .pending
                case "SUCCESS":
                    let checks = contexts.nodes.compactMap(ForgeParse.check)
                    guard checks.count == contexts.totalCount, checks.count == contexts.nodes.count else { return nil }
                    if checks.isEmpty { return .absent }
                    if checks.allSatisfy({ $0.state == .skipped }) { return .skipped }
                    return ForgeParse.rollup(checks) == .passed ? .passed : nil
                default: return nil
                }
            }
        }
    }

    func read(_ output: ForgeOutput) -> OrchestratorPullRequest? {
        guard output.status == 0, let answer = try? JSONDecoder().decode(Answer.self, from: output.output),
              answer.errors?.isEmpty != false else { return nil }
        let repository = answer.data.repository
        guard repository.nameWithOwner.lowercased() == repo,
              let pull = pin == nil ? repository.pullRequests?.nodes.first : repository.pullRequest,
              pull.number > 0, pin == nil || pin == pull.number,
              let date = ForgeParse.date(pull.createdAt), date >= created,
              pull.headRepository.nameWithOwner.lowercased() == repo,
              pull.headRefName.utf8.elementsEqual(branch.utf8), pull.headRefOid == head,
              ["OPEN", "MERGED", "CLOSED"].contains(pull.state) else { return nil }
        let ref = ForgeItemRef(kind: .pullRequest, repo: repo, number: pull.number)
        let commit = pull.commits.nodes.last?.commit
        let checks = commit?.oid == head ? commit?.statusCheckRollup?.checks : nil
        let mergeable: OrchestratorPullRequest.Mergeability? = switch pull.mergeable?.uppercased() {
        case "MERGEABLE": .mergeable
        case "CONFLICTING": .conflicting
        case "UNKNOWN": .unknown
        default: nil
        }
        return OrchestratorPullRequest(number: pull.number, url: ref.url, merged: pull.state == "MERGED",
                                       head: head, checks: checks, availability: pull.state == "OPEN" ? (pull.isDraft ? .draft : .open) : .closed,
                                       mergeable: mergeable)
    }
}
