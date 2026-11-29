import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The sidebar as a real person has it (the Mobile sidebar alignment lane): two paired Macs, one with a long name ("Baily's MacBook
// Pro"), thirty recents of every title length, a thread with a goal, seven Designs, a Project and three Automations (one running).
// The default fixtures have short-named hosts, which hides what a long host name does to a row.
extension FixtureCatalog {
    static var sidebarReal: [FixtureScreen] {
        [FixtureScreen(name: "sidebar-real", hosts: SidebarRealFixtures.hosts(), routes: [.thread(FixtureData.ref(FixtureData.preview))],
                       prepare: { app in
            await DesignsFixtures.listed(app)
            await HomeFeed.of(app.hosts).refresh()
        }),
         // The same data on the overview, nothing chosen: the sidebar beside it, or the iPhone's Home.
         FixtureScreen(name: "sidebar-real-home", hosts: SidebarRealFixtures.hosts(), prepare: { app in
            await DesignsFixtures.listed(app)
            await HomeFeed.of(app.hosts).refresh()
        })]
    }
}

enum SidebarRealFixtures {
    static let titles = [
        "Update Shepherd's sidebar to match the board", "Fix the flaky terminal replay test", "Plan the Q3 release checklist",
        "Why does the build fail on CI only", "Refactor the settings store", "Investigate memory growth in the host",
        "Add refund events to the analytics export", "Review the pull request for checkout retries", "Write the migration guide",
        "Tidy the changelog", "Explain how the fleet picks a Mac", "Rename the Designs tab", "Check accessibility of the composer",
        "Debug the sidebar scroll jump", "Port the icon set to SF Symbols", "Draft release notes", "Profile the thread list",
        "Cleanup merged branches", "Audit the pairing flow", "Trim the app bundle size", "Sketch the onboarding empty state",
        "Look into the push notification delay", "Fix typo in the README", "Compare the two layout options",
        "Prototype the Duo book pose", "Triage the open issues", "Rebase the worktree on nightly", "Summarize yesterday's threads",
        "Reproduce the keyboard inset bug", "Wire up the Projects screen",
    ]

    /// The two Macs: the long-named one with everything above, and the default fixtures' second Mac (no offline third).
    @MainActor static func hosts() -> [FixtureHostData] {
        var buildBox = FixtureData.hosts()[1]
        // Fix terminal output buffer is working there too: Working lists three, as the board does.
        if let index = buildBox.state.agents.firstIndex(where: { $0.id == FixtureData.buffer }) { buildBox.state.agents[index].status = .working }
        return [host(), buildBox]
    }

    @MainActor static func host() -> FixtureHostData {
        var host = DesignsFixtures.hosts(updating: false)[0]
        host.name = "Baily's MacBook Pro"
        let now = Date().timeIntervalSince1970 * 1000
        for (index, title) in titles.enumerated() {
            var agent = FixtureData.agent(AgentID(rawValue: "recent-\(index)"), title, .idle)
            agent.lastActiveAt = now - Double(index + 1) * 3_600_000
            host.state.agents.append(agent)
        }
        for (offset, agent) in host.state.agents.enumerated() where !agent.id.rawValue.hasPrefix("recent-") {
            host.state.agents[offset].lastActiveAt = now - Double(offset + 1) * 60_000
        }
        // Investigate SwiftUI live preview works, and Triage new Sentry issues asks: Working lists three and Needs you two.
        if let index = host.state.agents.firstIndex(where: { $0.id == FixtureData.preview }) { host.state.agents[index].status = .working }
        var asking = FixtureData.agent(AgentID(rawValue: "agent-sentry"), "Triage new Sentry issues", .blocked)
        asking.waitingOn = "Which Sentry project should I triage?"
        asking.waitingReason = "asks you"
        host.state.agents.append(asking)
        if let index = host.state.agents.firstIndex(where: { $0.id == FixtureData.dock }) {
            host.state.agents[index].waitingOn = "Where should review dock?"
            host.state.agents[index].waitingReason = "asks you"
        }
        // A thread working toward a goal.
        if let goal = host.state.agents.firstIndex(where: { $0.id == FixtureData.extensions }) { host.state.agents[goal].goalState = "active" }
        // Three designs more than the board's four: Designs lists seven.
        for index in 0..<3 {
            host.state.designs.append(Design(id: DesignID(rawValue: "extra-design-\(index)"), name: "Design exploration \(index + 1)",
                                             createdAt: now - 86_400_000, lastActiveAt: now - Double(index + 3) * 86_400_000, boardCount: 2))
        }
        // Three automations: Merge PR #24 is running now (a watcher run, a manual automation); the others fire on a schedule.
        let hidden = HomeFixtureData.hiddenSpace
        host.state.spaces.append(hidden)
        host.state.automations = []
        let running = AgentID(rawValue: "auto-run-0")
        host.state.agents.append(FixtureData.agent(running, "Merge PR #24 after CI", .working, space: hidden))
        host.state.automations.append(Automation(id: AutomationID(rawValue: "auto-0"), name: "Merge PR #24 after CI", prompt: "Merge PR #24 after CI",
                                                 cwd: "/Users/dev/acme-web", agentID: running))
        host.threads[running] = HomeFixtureData.command("swift test", startedAgo: 60_000, at: now)
        for (index, name) in ["Nightly dependency bump", "Triage new Sentry issues"].enumerated() {
            host.state.automations.append(Automation(
                id: AutomationID(rawValue: "auto-\(index + 1)"), name: name, prompt: name, cwd: "/Users/dev/acme-web",
                trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=\(8 + index);BYMINUTE=0"))))
        }
        // Issues & PRs: two pull requests wait on you.
        host.forge = { request in
            if case .sidebar = request { return .sidebar(ForgeSidebar(pins: [], needsYou: 2)) }
            return IssuesPRsFixture.answer(request, state: .open, empty: false)
        }
        let project = Project(id: ProjectID(rawValue: "sidebar-real-project"), name: "Native iOS client",
                              goal: "Ship one native client on every display.", revision: 1)
        host.state.projects = [project]
        host.projectReply = { request in
            if case .logicalProjects(let id, .list) = request { return .logicalProjects(id: id, result: .projects([project])) }
            return nil
        }
        let reply = host.reply
        let capabilities = host.defaultCapabilities + [RemoteProtocol.logicalProjectsCapability]
        host.reply = { request in
            if case .hello(let id, let token, _, _, _) = request, token == FixtureHostData.token {
                return .helloOk(id: id, protocolVersion: RemoteProtocol.version, capabilities: capabilities)
            }
            return reply?(request)
        }
        return host
    }
}
