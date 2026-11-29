import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// The sidebar as a real person has it (the Mobile sidebar alignment lane): one paired Mac with a long name, thirty recents of
// every title length, and Designs, Projects and Automations to list. The default fixtures have three short-named hosts, which
// hides what a long host name does to a row.
extension FixtureCatalog {
    static var sidebarReal: [FixtureScreen] {
        [FixtureScreen(name: "sidebar-real", hosts: [SidebarRealFixtures.host()], routes: [.thread(FixtureData.ref(FixtureData.preview))],
                       prepare: { app in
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
        // Three designs more than the board's four: Designs lists seven.
        for index in 0..<3 {
            host.state.designs.append(Design(id: DesignID(rawValue: "extra-design-\(index)"), name: "Design exploration \(index + 1)",
                                             createdAt: now - 86_400_000, lastActiveAt: now - Double(index + 3) * 86_400_000, boardCount: 2))
        }
        // Three live automations.
        let hidden = HomeFixtureData.hiddenSpace
        host.state.spaces.append(hidden)
        host.state.automations = []
        for (index, name) in ["Merge PR #24 after CI", "Nightly dependency bump", "Triage new Sentry issues"].enumerated() {
            let id = AgentID(rawValue: "auto-run-\(index)")
            host.state.agents.append(FixtureData.agent(id, name, .working, space: hidden))
            host.state.automations.append(Automation(id: AutomationID(rawValue: "auto-\(index)"), name: name, prompt: name,
                                                     cwd: "/Users/dev/acme-web", agentID: id))
            host.threads[id] = HomeFixtureData.command("swift test", startedAgo: 60_000 * Double(index + 1), at: now)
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
