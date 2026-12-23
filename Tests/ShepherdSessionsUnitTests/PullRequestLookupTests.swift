import Foundation
import Testing
import ShepherdProtocol
@testable import ShepherdSessions

/// What `gh pr view` said, read as found, none, or unknown.
@Suite("Pull request lookup")
struct PullRequestLookupTests {
    @Test func aPullRequestIsRead() throws {
        let json = #"{"url":"https://github.com/acme/payments/pull/31","state":"OPEN"}"#
        let link = try ThreadPullRequest.answer(status: 0, output: Data(json.utf8), errors: Data())
        #expect(link?.ref.number == 31 && link?.state == .open)
    }

    @Test func onlyGhSayingSoMeansThereIsNone() throws {
        let errors = Data(#"no pull requests found for branch "agent/refund-events""#.utf8)
        #expect(try ThreadPullRequest.answer(status: 1, output: Data(), errors: errors) == nil)
    }

    @Test(arguments: [(Int32(1), "error connecting to api.github.com"), (1, "gh auth login"),
                      (1, "API rate limit exceeded"), (127, "zsh:1: command not found: gh"), (0, "")])
    func anythingElseIsUnknown(_ status: Int32, _ said: String) {
        #expect(throws: PullRequestLookupFailure.self) {
            try ThreadPullRequest.answer(status: status, output: Data(), errors: Data(said.utf8))
        }
    }
}
