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
        #expect(link?.checks == nil, "missing rollup is not confirmed absence")
    }

    @Test func checksAreEvidenceNotApproval() throws {
        for (rows, expected) in [(#"[]"#, "absent"), (#"[{"conclusion":"SKIPPED"}]"#, "skipped"),
                                 (#"[{"state":"PENDING"}]"#, "pending"), (#"[{"conclusion":"SUCCESS"}]"#, "passed"),
                                 (#"[{"state":"SUCCESS"},{"conclusion":"FAILURE"}]"#, "failed")] {
            let json = #"{"url":"https://github.com/acme/shop/pull/9","state":"OPEN","headRefOid":"abc","statusCheckRollup":\#(rows)}"#
            let link = try #require(ThreadPullRequest(json: json))
            #expect(link.orchestratorPull.checks?.rawValue == expected)
            #expect(link.orchestratorPull.head == "abc")
            #expect(try JSONDecoder().decode(ThreadPullRequest.self, from: JSONEncoder().encode(link)) == link)
        }
    }

    @Test func mergeableStateIsParsedAndPreservedAcrossRoundTrip() throws {
        for (raw, expected) in [("MERGEABLE", "mergeable"), ("CONFLICTING", "conflicting"), ("UNKNOWN", "unknown")] {
            let json = #"{"url":"https://github.com/acme/shop/pull/9","state":"OPEN","headRefOid":"abc","mergeable":"\#(raw)"}"#
            let link = try #require(ThreadPullRequest(json: json))
            #expect(link.mergeable?.rawValue == expected)
            #expect(link.orchestratorPull.mergeable?.rawValue == expected)
            #expect(try JSONDecoder().decode(ThreadPullRequest.self, from: JSONEncoder().encode(link)) == link)
        }
        let absent = try #require(ThreadPullRequest(json: #"{"url":"https://github.com/acme/shop/pull/9","state":"OPEN"}"#))
        #expect(absent.mergeable == nil)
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

    @Test func anEnterprisePullRequestIsNoLinkButKeepsItsAddress() {
        let json = #"{"url":"https://ghe.acme.test/acme/web/pull/12","state":"OPEN","headRefName":"agent/check"}"#
        #expect {
            try ThreadPullRequest.answer(status: 0, output: Data(json.utf8), errors: Data())
        } throws: { error in
            let found = (error as? PullRequestLookupFailure)?.elsewhere
            return found?.host == "ghe.acme.test" && found?.headRefName == "agent/check"
                && found?.url == "https://ghe.acme.test/acme/web/pull/12"
        }
    }

    @Test(arguments: [
        "https://github.com/acme/web/pull/12", "http://ghe.acme.test/acme/web/pull/12",
        "https://ghe.acme.test/acme/web/issues/12", "https://ghe.acme.test/acme/web/pull/12/files",
        "https://ghe.acme.test/acme/web", "https://user@ghe.acme.test/acme/web/pull/12",
        "https://ghe.acme.test/acme/web/pull/12?tab=1",
    ])
    func onlyAPullRequestsAddressElsewhereCounts(_ url: String) {
        #expect(ForeignPullRequest(json: Data(#"{"url":"\#(url)","headRefName":"agent/check"}"#.utf8)) == nil)
    }

    @Test func remoteHostsAreReadFromEverySpelling() {
        let listing = """
        origin\tgit@GHE.acme.test:acme/web.git (fetch)
        fork\thttps://github.com/someone/web.git (push)
        backup\t/tmp/acme-web (fetch)
        """
        #expect(ForeignPullRequest.remoteHosts(listing) == ["ghe.acme.test", "github.com"])
    }
}
