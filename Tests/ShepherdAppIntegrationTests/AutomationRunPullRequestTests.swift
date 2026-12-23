import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions

/// A finished worktree run shows the pull request its branch opened: the host records it as it finds the thread's
/// link (a turn's end, the side pane, its poll), and the app runs no `gh` of its own.
@Suite("Automation run pull requests", .mainActorExclusive)
@MainActor
struct AutomationRunPullRequestTests {
    nonisolated static let branch = "agent/nightly-check"

    /// One worktree thread an automation started, its run open, and the host's lookup stood in for.
    @MainActor final class Setup {
        let app: AppHarness
        let vm: ShepherdViewModel
        let automation: Automation
        let id: AgentID
        var found: ThreadPullRequest?
        /// gh's answer for a pull request away from github.com, in place of `found`.
        var enterprise: String?

        init() async throws {
            app = try AppHarness()
            let space = Fixture.space("acme-web", path: app.dir.appendingPathComponent("acme-web").path)
            // Off, so the host starts no second run of it as it comes up.
            let automation = Automation(name: "nightly check", prompt: "Check.", cwd: space.path, enabled: false)
            var agent = Fixture.agent("nightly check", in: space)
            agent.agent.worktreeBranch = AutomationRunPullRequestTests.branch
            agent.agent.automationOrigin = AutomationOrigin(automationID: automation.id)
            var state = Fixture.state(spaces: [space], agents: [agent])
            state.automations = [automation]
            self.automation = automation
            id = agent.agent.id
            vm = try await app.start(with: state)
            app.host?.pullRequestLookup = { [unowned self] _ in
                if let enterprise { return try ThreadPullRequest.answer(status: 0, output: Data(enterprise.utf8), errors: Data()) }
                return found
            }
        }

        nonisolated static func link(head: String) -> ThreadPullRequest {
            ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/web", number: 12), state: .open, headRefName: head)
        }

        func refresh() async { _ = await app.server.pullRequestLinks?.refresh(id) }

        /// The run log, read behind what `refresh` queued for it.
        func urls() async -> [String?] { await app.server.automationRuns(automation.id).map(\.pullRequestURL) }

        func report(_ status: AgentStatus) async throws {
            let reporter = try ExtensionClient(path: app.scratch.socketPath)
            try reporter.send(.setAgentStatus(agentID: id, status: status))
            let server = app.server, id = id
            try await eventuallyOnMain("the host to see the agent \(status)") { server.state.agents.first { $0.id == id }?.status == status }
            withExtendedLifetime(reporter) {}
        }

        func stop() { app.stop() }
    }

    private static let url = "https://github.com/acme/web/pull/12"

    @Test func theLinkFoundAtATurnsEndIsRecordedOnTheSettledRunOnce() async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        setup.found = Setup.link(head: Self.branch)

        try await setup.report(.working)
        try await setup.report(.done)

        let vm = setup.vm, id = setup.automation.id
        try await eventuallyOnMain("the run's pull request to reach the app") {
            vm.localAutomationRuns[id]?.map(\.pullRequestURL) == [Self.url]
        }
        let recorded = await setup.app.server.automationRuns(id)
        await setup.refresh()
        #expect(await setup.app.server.automationRuns(id) == recorded)
    }

    @Test func nothingIsRecordedWithoutASettledRunAndALinkOfItsOwnBranch() async throws {
        let setup = try await Setup()
        defer { setup.stop() }

        setup.found = Setup.link(head: Self.branch)
        await setup.refresh()
        #expect(await setup.urls() == [nil], "the run has not settled")

        setup.found = nil
        try await setup.report(.working)
        try await setup.report(.done)
        await setup.refresh()
        #expect(await setup.urls() == [nil], "no pull request")

        setup.found = Setup.link(head: "agent/something-else")
        await setup.refresh()
        #expect(await setup.urls() == [nil], "another branch's")

        setup.found = Setup.link(head: Self.branch)
        await setup.refresh()
        #expect(await setup.urls() == [Self.url])
    }

    @Test func anEnterprisePullRequestOnTheRepositorysOwnHostIsRecorded() async throws {
        let setup = try await Setup()
        defer { setup.stop() }
        let repo = setup.app.dir.appendingPathComponent("acme-web")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        _ = try git(["init"], in: repo)
        _ = try git(["remote", "add", "origin", "git@ghe.acme.test:acme/web.git"], in: repo)
        let url = "https://ghe.acme.test/acme/web/pull/12"
        func answer(head: String) -> String { #"{"url":"\#(url)","state":"OPEN","headRefName":"\#(head)"}"# }

        setup.enterprise = answer(head: "agent/something-else")
        try await setup.report(.working)
        try await setup.report(.done)
        await setup.refresh()
        #expect(await setup.urls() == [nil], "another branch's")

        // Neither a remote of this checkout nor a host gh is signed in to (the stand-in gh refuses).
        setup.enterprise = #"{"url":"https://elsewhere.test/acme/web/pull/12","state":"OPEN","headRefName":"\#(Self.branch)"}"#
        await setup.refresh()
        #expect(await setup.urls() == [nil], "a host nobody knows")

        setup.enterprise = answer(head: Self.branch)
        await setup.refresh()
        #expect(await setup.urls() == [url])
        #expect(setup.app.server.pullRequestLinks?.links[setup.id] == nil, "no badge for a link github.com can't open")
    }
}
