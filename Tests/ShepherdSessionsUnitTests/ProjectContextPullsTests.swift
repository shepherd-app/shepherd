import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
@testable import ShepherdSessions

/// project_pr_status on recorded gh JSON: GitHub's state, merge commit and checks reach the coordinator as observed, and the
/// only command is a read-only `gh pr view`. No process runs.
@Suite("Project context pull requests")
struct ProjectContextPullsTests {
    static let space = SpaceID(rawValue: "s1")
    static let ref = ForgeItemRef(kind: .pullRequest, repo: ForgeFixtures.repo, number: 31)
    static let merged = ForgeFixtures.pullView31.replacingOccurrences(of: #""state":"OPEN""#, with: #""state":"MERGED""#)
        .replacingOccurrences(of: #""mergeCommit":null"#, with: #""mergeCommit":{"oid":"9f1c2e7d"}"#)

    static func status(_ view: String) async throws -> (ProjectPullRequestStatus, [[String]]) {
        let seen = Locked<[[String]]>([])
        let service = ForgeService(pinsURL: try makeScratchDirectory("forge").appendingPathComponent("forge-pins.json"), runner: { command in
            seen.withValue { $0.append(command.arguments) }
            return ForgeOutput(output: Data(view.utf8))
        })
        let detail = try await service.projectPullRequest(ref).get()
        return (ProjectContextPulls.status(detail, spaceID: space), seen.current)
    }

    @Test func aMergedPullRequestReportsItsMergeCommitAndEveryCheck() async throws {
        let (status, commands) = try await Self.status(Self.merged)
        #expect(commands.count == 1 && commands[0].prefix(4) == ["gh", "pr", "view", "31"] && commands[0].contains("--repo=\(ForgeFixtures.repo)"))
        #expect(status.state == .merged && status.merged && status.mergeCommit == "9f1c2e7d")
        #expect(status.repo == ForgeFixtures.repo && status.number == 31 && status.spaceID == Self.space)
        #expect(status.headRef == "agent/refund-events" && status.baseRef == "main")
        #expect(status.checks == .failing)
        #expect(status.checkRuns.map(\.name) == ["build", "lint", "test (amd64)", "test (arm64)"])
        #expect(status.checkRuns.map(\.state) == [.passed, .passed, .passed, .failing])
    }

    @Test func anOpenPullRequestIsNotMergedAndHasNoMergeCommit() async throws {
        let (status, _) = try await Self.status(ForgeFixtures.pullView31)
        #expect(status.state == .open && !status.merged && status.mergeCommit == nil)
        #expect(status.reviewDecision == .changesRequested && status.mergeable == .mergeable)
        let draft = try await Self.status(ForgeFixtures.pullView31.replacingOccurrences(of: #""isDraft":false"#, with: #""isDraft":true"#)).0
        #expect(draft.state == .draft && !draft.merged)
    }
}
