import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdSidebar

/// The sidebar on a client with no thread host of its own (the iPhone and iPad): every Mac it is paired with is a host, and the
/// pins, completions and seen generations are `FleetSidebarState`'s. The Mac's own derivation groups them.
@MainActor
struct SidebarPairedTests {
    private let studio = UUID(uuidString: "00000000-0000-4000-8000-0000000000A1")!
    private let build = UUID(uuidString: "00000000-0000-4000-8000-0000000000A2")!

    private func agent(_ name: String, _ status: AgentStatus = .idle, at: Double = 1) -> Agent {
        var agent = Agent(name: name, spaceID: SpaceID(), tabID: TabID(), paneID: PaneID(), status: status)
        agent.lastActiveAt = at
        return agent
    }

    private func lists(_ hosts: [SidebarSource.Host], state: FleetSidebarState = FleetSidebarState()) -> SidebarLists {
        SidebarDerivation.lists(SidebarPaired.source(hosts: hosts, state: state), pins: SidebarPaired.pins(state),
                                seen: SidebarPaired.seen(state))
    }

    @Test func threadContextUsesTheOwningMacAndNeverNamesReservedFolders() {
        var first = agent("First")
        first.engine = .kestrel
        var other = agent("Other")
        other.spaceID = first.spaceID
        let standalone = agent("Standalone")
        let rows = lists([
            .init(id: studio, name: "Studio", state: ShepherdState(spaces: [
                Space(id: first.spaceID, name: "Atlas", path: "/atlas"),
                Space(id: standalone.spaceID, name: "Internal", path: "/hidden", hidden: true, holdsThreads: true)
            ], agents: [first, standalone])),
            .init(id: build, name: "Build", state: ShepherdState(spaces: [
                Space(id: other.spaceID, name: "Payments", path: "/payments")
            ], agents: [other]))
        ]).recents
        #expect(rows.first { $0.title == "First" }?.context?.accessibilityValue == "Atlas, Kestrel")
        #expect(rows.first { $0.title == "Other" }?.context?.accessibilityValue == "Payments, Pi")
        #expect(rows.first { $0.title == "Standalone" }?.context?.accessibilityValue == "Pi")
    }

    @Test func iconChangesFollowTheOwnerEvenWhenTwoHostsReuseASpaceID() {
        let thread = agent("Release")
        let space = Space(id: thread.spaceID, name: "Ridge", path: "/ridge")
        var first = ShepherdState(spaces: [space], agents: [thread])
        var second = first
        first.sidebarIcons = [space.id.rawValue: Data([1])]
        second.sidebarIcons = [space.id.rawValue: Data([2])]
        func icons() -> [Data] {
            lists([.init(id: studio, name: "Studio", state: first), .init(id: build, name: "Build", state: second)])
                .recents.compactMap { $0.context?.icon }
        }
        #expect(Set(icons()) == Set([Data([1]), Data([2])]))
        first.sidebarIcons = nil
        #expect(icons() == [Data([2])])
    }

    @Test func groupsFollowTheMacsOrderAndRules() {
        var asking = agent("asks", .blocked, at: 5)
        asking.waitingOn = "Which database?"
        asking.waitingReason = "database?"
        let host = SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [
            agent("idle", at: 1), asking, agent("running", .working, at: 4), agent("finished", .done, at: 3),
        ]))
        let result = lists([host])
        #expect(result.sections.map(\.section) == [.needsYou, .designs, .automations, .projects, .orchestrators, .working, .done, .pinned, .recents])
        #expect(result.needsYou.map(\.title) == ["asks"])
        #expect(result.working.map(\.title) == ["running"])
        #expect(result.done.map(\.title) == ["finished"])
        #expect(result.recents.map(\.title) == ["idle"])
        #expect(result.needsYou.first?.accessory == .reason("database?"))
        #expect(result.working.first?.accessory == .elapsed(since: Date(timeIntervalSince1970: 0.004)),
                "with one Mac paired a working thread ends with its time, as This Mac's do, not that Mac's name")
        #expect(result.recents.first?.accessory == SHSidebarRow.Accessory.none)
        #expect(result.done.first?.accessory == .age(since: Date(timeIntervalSince1970: 0.003)))
        let headers = result.presented(selected: nil, shortcuts: false).items(collapsed: [], showsProjects: false).compactMap { item -> String? in
            if case .header(let section, let count, _) = item { "\(section.title) \(count)" } else { nil }
        }
        #expect(headers == ["Needs you 1", "Working 1", "Done 1", "Recents 1"])
    }

    @Test func aPairedMacsStoppedThreadSaysSo() {
        var stopped = agent("stopped")
        stopped.harnessStopped = true
        let row = lists([SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [stopped]))]).recents.first
        #expect(row?.leading == .dot(.failed) && row?.accessory == .text("stopped", tone: .failed))
    }

    /// The touch sidebars (iPhone, iPhone Duo, iPad) list what the Mac lists, from the same derivation: a paired Mac's Projects (with
    /// their status), automations and threads come out in the same sections and order as the same state on This Mac.
    @Test func aPairedMacsSidebarHasTheMacsSectionsWithItsProjects() {
        let watch = Automation(name: "watch CI", prompt: "watch", cwd: "/tmp/acme-web", enabled: true,
                               trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0")))
        let state = ShepherdState(agents: [agent("running", .working, at: 4), agent("idle", at: 1)], automations: [watch])
        var project = Project(name: "acme-web")
        project.tasks = [ProjectTask(operationID: UUID(), spaceID: SpaceID(), title: "Ask", prompt: "p", phase: .waiting),
                         ProjectTask(operationID: UUID(), spaceID: SpaceID(), title: "Build", prompt: "p", phase: .running)]
        let ref = LogicalProjectRef(home: .host(studio), id: project.id)
        let row = SidebarLogicalProject(ref: ref, project: project, page: ProjectPagePresentation(project), hostName: "Studio", selected: true)
        #expect(row.summary == "1 needs you" && row.needsYou && row.count == 2 && row.selected)

        func headers(_ lists: SidebarLists) -> [SidebarActivitySection] {
            lists.presented(selected: nil, shortcuts: false).items(collapsed: [], projects: [row], archivedProjectsShown: false)
                .compactMap { if case .header(let section, _, _) = $0 { section } else { nil } }
        }
        let paired = lists([SidebarSource.Host(id: studio, name: "Studio", state: state)])
        let mac = SidebarDerivation.lists(SidebarSource(local: state))
        #expect(headers(paired) == [.automations, .projects, .working, .recents])
        #expect(headers(paired) == headers(mac))
        let items = paired.presented(selected: nil, shortcuts: false).items(collapsed: [], projects: [row], archivedProjectsShown: false)
        #expect(items.contains(.project(row)), "each Project is a row of its own, not a Projects destination")
    }

    /// A paired Mac that pushes Project summaries (`logicalProjects.summaries.v1`, no full records) must not
    /// list the Project's workers or coordinator as ordinary threads — the summary's task rows and
    /// coordinator id name them (the phone bug: every Project worker in the main list).
    @Test func aPairedMacsSummarizedProjectNeverListsItsWorkersOrCoordinator() {
        let spaceID = SpaceID()
        let ordinary = agent("ordinary", at: 3)
        var worker = agent("Verify reverted withdrawals", .working, at: 2)
        worker.spaceID = spaceID
        var coordinator = agent("Sample App conversation", .blocked, at: 4)
        coordinator.spaceID = spaceID
        coordinator.waitingOn = "Which file first?"
        var project = Project(name: "Sample App")
        project.coordinatorAgentID = coordinator.id
        project.tasks = [ProjectTask(operationID: UUID(), workerAgentID: worker.id, spaceID: spaceID,
                                     title: "Verify reverted withdrawals", prompt: "p", phase: .running)]
        let full = ShepherdState(spaces: [Space(id: spaceID, name: "work", path: "/tmp/work")],
                                 agents: [ordinary, worker, coordinator], projects: [project])
        // Neither view lists the Project's threads; the summarized one is what a current host pushes.
        #expect(lists([SidebarSource.Host(id: studio, name: "Studio", state: full)]).all.map(\.title) == ["ordinary"])
        let summarized = full.withProjectSummaries
        #expect(summarized.projects.isEmpty && summarized.projectSummaries?.count == 1)
        let result = lists([SidebarSource.Host(id: studio, name: "Studio", state: summarized)])
        #expect(result.all.map(\.title) == ["ordinary"], "no worker or coordinator row through summaries")
        #expect(result.needsYou.isEmpty && result.working.isEmpty)
    }

    @Test func noRowNamesItsMacEvenWithTwoPaired() {
        let watch = Automation(name: "watch CI", prompt: "watch", cwd: "/tmp/acme-web", enabled: true,
                               trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=9;BYMINUTE=0")))
        let hosts = [
            SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [agent("running", .working, at: 4)],
                                                                            automations: [watch])),
            SidebarSource.Host(id: build, name: "build-01", state: ShepherdState(agents: [agent("idle", at: 1)],
                                                                                automations: [watch])),
        ]
        let result = lists(hosts)
        #expect(result.working.first?.accessory == .elapsed(since: Date(timeIntervalSince1970: 0.004)))
        #expect(result.recents.first?.accessory == SHSidebarRow.Accessory.none)
        let labels = (result.working + result.recents).map(\.accessibilityLabel)
        #expect(!labels.isEmpty && labels.allSatisfy { !$0.contains("Studio") && !$0.contains("build-01") })
        #expect(result.automationRows.map(\.name) == ["watch CI", "watch CI"], "automation names carry no Mac either")
    }

    @Test func markAllSeenMovesDoneToRecentsAndALaterCompletionComesBack() {
        let ref = FleetRef(host: studio, agent: AgentID(rawValue: "finished"))
        var finished = agent("finished", .done, at: 3)
        finished.id = ref.agent
        let fleet = FleetHost(id: studio, name: "Studio", address: "127.0.0.1", port: 1, phase: .connected,
                              state: ShepherdState(agents: [finished]))
        var state = FleetSidebarState()
        state.reconcile([fleet], sessions: [:])
        let host = SidebarSource.Host(id: studio, name: "Studio", state: fleet.state)
        #expect(lists([host], state: state).done.map(\.title) == ["finished"])
        state.markSeen([ref])
        let seen = lists([host], state: state)
        #expect(seen.done.isEmpty)
        #expect(seen.recents.map(\.title) == ["finished"])
    }

    @Test func pinsKeepTheirOrderAndTheirThreadLeavesItsGroup() {
        let first = agent("first", .working, at: 2), second = agent("second", at: 1)
        let host = SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [first, second]))
        var state = FleetSidebarState()
        state.pin(FleetRef(host: studio, agent: second.id))
        state.pin(FleetRef(host: studio, agent: first.id))
        let result = lists([host], state: state)
        #expect(result.pinned.map(\.title) == ["second", "first"], "oldest pin first, whatever the status")
        #expect(result.working.isEmpty && result.recents.isEmpty)
        #expect(result.pinned.allSatisfy { $0.pinned })
    }

    @Test func aThreadOnAnOfflineHostStaysInRecentsDimmed() {
        let host = SidebarSource.Host(id: build, name: "build-01", state: ShepherdState(agents: [agent("busy", .working)]), offline: true)
        let result = lists([host])
        #expect(result.working.isEmpty)
        #expect(result.recents.map(\.title) == ["busy"])
        #expect(result.recents.first?.offline == true)
    }

    @Test func aThreadAThreadStartedNestsUnderItsSenderWhileItWorks() {
        let sender = agent("sender", .working, at: 5)
        var sent = agent("sent", .working, at: 6)
        sent.startedBy = StartedBy(agentID: sender.id, agentTitle: "sender", at: 10, depth: 1)
        let host = SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [sender, sent]))
        let result = lists([host])
        #expect(result.working.map(\.title) == ["sender", "sent"])
        #expect(result.working.map(\.fleetNested) == [false, true])
        let headers = result.presented(selected: nil, shortcuts: false).items(collapsed: [], showsProjects: false)
        #expect(headers.first == .header(.working, count: 1, collapsed: false), "a nested thread is counted with its sender")
    }

    /// The row shows "Awaiting review" where its own thread is only done, so VoiceOver must say it too.
    @Test func anOrchestratorsThreadsNestUnderItAndSayHowTheirWorkStands() throws {
        var lead = agent("lead", .done, at: 5), sent = agent("sent", .done, at: 6)
        let now = Date(timeIntervalSince1970: 1)
        var record = OrchestratorLead()
        let id = try record.add(.init(title: "Fix", brief: "Do it", spaceID: SpaceID()), at: now)
        let claimed = record.claim(id, thread: sent.id, branch: "fix", at: now)
        #expect(claimed)
        record.turnEnded(sent.id, text: "Opened it", pullRequest: .init(number: 4, url: "u", merged: false), at: now)
        lead.orchestrator = record
        sent.startedBy = StartedBy(agentID: lead.id, agentTitle: "lead", at: 10, depth: 1)
        let result = lists([SidebarSource.Host(id: studio, name: "Studio", state: ShepherdState(agents: [lead, sent]))])
        #expect(result.orchestrators.map(\.title) == ["lead", "sent"])
        #expect(result.orchestrators.map { $0.subtitle?.text } == ["1 awaiting review", "Awaiting review · #4"])
        #expect(result.orchestrators.allSatisfy { $0.accessibilityLabel.contains($0.subtitle?.text ?? "nothing") })
        #expect(result.done.isEmpty && result.recents.isEmpty, "listed once")
        #expect(result.dispatchedByOrchestrators == [result.orchestrators[1].id])
    }

    @Test func anOrchestratorsWorkSaysWhatIsYoursAndNeverClaimsAReviewWithoutAPullRequest() throws {
        let now = Date(timeIntervalSince1970: 1)
        var record = OrchestratorLead()
        let threads = (0..<3).map { _ in AgentID() }
        for (index, thread) in threads.enumerated() {
            try record.add(.init(title: "W", brief: "Do it", spaceID: SpaceID()), at: now)
            let claimed = record.claim(index + 1, thread: thread, branch: "b", at: now)
            #expect(claimed)
        }
        // A question the person owes has a confirmed turn behind it; an unconfirmed startup card dies with its launch.
        _ = record.started(1, thread: threads[0], model: nil)
        record.needsPerson(threads[0], "Which address?", tellLead: false, at: now)
        record.turnEnded(threads[1], text: "Nothing to commit", pullRequest: nil, at: now)
        #expect(SidebarDerivation.summary(record, agents: []) == ["1 needs you", "1 no PR", "1 working"])
        func outcome(_ id: Int) throws -> (text: String, tone: SHSidebarRow.Subtitle.Tone)? {
            SidebarDerivation.outcome(try #require(record[id]), stage: record.reviewStage(for: id, agents: []))
        }
        #expect(try outcome(1)?.text == "Needs you")
        #expect(try outcome(1)?.tone == .attention)
        #expect(try outcome(2)?.text == "No PR")
        #expect(try outcome(3) == nil)
        _ = record.stop(at: now)
        #expect(SidebarDerivation.summary(record, agents: []) == ["Stopped", "1 needs you"], "a stop hides nothing that is yours")
    }

    @Test func reviewRequiresALiveReviewerOnThisHostAndHead() throws {
        let now = Date(timeIntervalSince1970: 1)
        var lead = agent("Lead"), a = agent("A", .done), b = agent("B", .done), reader = agent("Reader", .working)
        let origin = StartedBy(agentID: lead.id, agentTitle: lead.name, at: 10, depth: 1)
        a.startedBy = origin
        b.startedBy = origin
        reader.startedBy = origin
        var record = OrchestratorLead()
        for child in [a, b, reader] {
            let id = try record.add(.init(title: child.name, brief: "Work", spaceID: lead.spaceID,
                                          reviews: child.id == reader.id ? 1 : nil), at: now)
            _ = record.claim(id, thread: child.id, branch: child.name, at: now)
            _ = record.started(id, thread: child.id, model: nil)
            if child.id != reader.id {
                record.turnEnded(child.id, text: "Ready", pullRequest: .init(number: id, url: child.name, merged: false, head: "abc"), at: now)
            }
        }
        func paired(_ record: OrchestratorLead, offline: Bool = false) -> [SidebarListRow] {
            lead.orchestrator = record
            let state = ShepherdState(agents: [lead, a, b, reader])
            return lists([.init(id: studio, name: "Studio", state: state, offline: offline)]).all
        }
        let rows = paired(record)
        let parent = try #require(rows.first { $0.title == "Lead" })
        #expect(parent.displayedSubtitle?.text == "1 awaiting review")
        #expect(parent.help.contains("1 awaiting review, 1 reviewing, 1 working"))
        #expect(parent.accessibilityLabel.contains("1 awaiting review, 1 reviewing, 1 working"))
        #expect(rows.first { $0.title == "A" }?.displayedSubtitle?.text == "Reviewing · #1")
        #expect(rows.first { $0.title == "B" }?.displayedSubtitle?.text == "Awaiting review · #2")
        let local = SidebarDerivation.lists(SidebarSource(local: ShepherdState(agents: [lead, a, b, reader])))
        #expect(local.orchestrators.first { $0.title == "A" }?.displayedSubtitle?.text == "Reviewing · #1")
        var quiet = record
        quiet.quiet(reader.id, minutes: 20, at: now)
        var changed = record
        changed.pullRequestSeen(a.id, .init(number: 1, url: "A", merged: false, head: "def"), at: now)
        for stale in [paired(quiet), paired(changed), paired(record, offline: true)] {
            #expect(stale.first { $0.title == "A" }?.displayedSubtitle?.text == "Awaiting review · #1")
            #expect(stale.first { $0.title == "Lead" }?.displayedSubtitle?.text == "2 awaiting review")
        }
    }

    @Test func reviewDecisionsAndChecksReachTheRowWithoutRepeatingItsBadge() throws {
        let now = Date(timeIntervalSince1970: 1)
        var lead = agent("Lead"), child = agent("Change", .done)
        child.startedBy = StartedBy(agentID: lead.id, agentTitle: "Lead", at: 1, depth: 1)
        var record = OrchestratorLead()
        let id = try record.add(.init(title: "Change", brief: "Work", spaceID: lead.spaceID), at: now)
        _ = record.claim(id, thread: child.id, branch: "change", at: now)
        var pull = OrchestratorPullRequest(number: 1234, url: "u", merged: false, head: "abc", checks: .passed, availability: .open)
        record.turnEnded(child.id, text: "Opened", pullRequest: pull, at: now)
        func check(_ title: String) throws {
            lead.orchestrator = record
            let link = SidebarPullRequest(badge: .init("#1234", color: .sh.running), line: "Pull request #1234")
            let source = SidebarSource(local: ShepherdState(agents: [lead, child]), pullRequests: [child.id: link])
            let rows = SidebarDerivation.lists(source).orchestrators
            let row = try #require(rows.first { $0.title == "Change" })
            #expect(row.displayedSubtitle?.text == title)
            #expect(row.pullRequest == link.badge)
            #expect(row.displayedSubtitle?.ownLine == true)
            for words in [row.help, row.accessibilityLabel] {
                #expect(words.contains(title))
                #expect(words.components(separatedBy: "#1234").count == 2)
            }
            #expect(rows.first?.subtitle?.text == "1 " + title.lowercased())
        }
        for (action, title) in [(OrchestratorReviewMark.Action.changesRequested, "Changes requested"),
                                (.verifying, "Verifying"), (.readyToMerge, "Ready to merge")] {
            try record.markReview(id, head: "abc", action: action, evidence: "Reviewed", proof: .github, at: now)
            try check(title)
        }
        pull.head = "def"
        record.pullRequestSeen(child.id, pull, at: now)
        try check("Awaiting review")
        pull.checks = .failed
        record.pullRequestSeen(child.id, pull, at: now)
        try check("Checks failed")
        pull.merged = true
        record.pullRequestSeen(child.id, pull, at: now)
        try check("Merged")
    }

    /// Every review stage on one lead: the lead names the most pressing, each child its own, and a badged
    /// row never repeats its number. Only synthetic state and derived rows: no session server or GitHub.
    @Test func reviewStagesAcrossLeadAndChildren() throws {
        let now = Date(timeIntervalSince1970: 1)
        let space = SpaceID()
        var lead = Agent(name: "Release", spaceID: space, tabID: TabID(), paneID: PaneID(), status: .done)
        var record = OrchestratorLead()
        var children: [Agent] = []
        var links: [AgentID: SidebarPullRequest] = [:]
        for name in ["Search", "Menu", "Layout", "Forms", "Settings", "Tabs", "Read search"] {
            let reviewing = name == "Read search"
            let id = try record.add(.init(title: name, brief: "Work", spaceID: space, reviews: reviewing ? 1 : nil), at: now)
            var child = Agent(name: name, spaceID: space, tabID: TabID(), paneID: PaneID(), status: reviewing ? .working : .done)
            child.startedBy = StartedBy(agentID: lead.id, agentTitle: lead.name, at: Double(id), depth: 1)
            children.append(child)
            _ = record.claim(id, thread: child.id, branch: name, at: now)
            _ = record.started(id, thread: child.id, model: nil)
            guard !reviewing else { continue }
            let number = 1450 + id
            let pull = OrchestratorPullRequest(number: number, url: name, merged: id == 6, head: "abc", checks: .passed, availability: .open)
            record.turnEnded(child.id, text: "Opened", pullRequest: pull, at: now)
            if id <= 3 {
                links[child.id] = SidebarPullRequest(badge: .init("#\(number)", color: .sh.running), line: "Pull request #\(number)")
            }
        }
        for (id, action) in [(3, OrchestratorReviewMark.Action.changesRequested), (4, .verifying), (5, .readyToMerge)] {
            try record.markReview(id, head: "abc", action: action, evidence: "Review", proof: .github, at: now)
        }
        lead.orchestrator = record
        let source = SidebarSource(local: ShepherdState(agents: [lead] + children), pullRequests: links)
        let rows = SidebarDerivation.lists(source).orchestrators
        #expect(rows.compactMap { $0.displayedSubtitle?.text } == [
            "1 changes requested", "Reviewing", "Awaiting review", "Changes requested",
            "Verifying · #1454", "Ready to merge · #1455", "Merged · #1456"
        ])
        #expect(rows.first?.displayedSubtitle?.ownLine == true)
    }

    @Test func verificationHoldNamesItsDependencyAndState() throws {
        let now = Date(timeIntervalSince1970: 1)
        let space = SpaceID()
        var lead = Agent(name: "Release", spaceID: space, tabID: TabID(), paneID: PaneID(), status: .done)
        var record = OrchestratorLead()
        var children: [Agent] = []
        for name in ["Change", "Other", "Worker"] {
            let id = try record.add(.init(title: name, brief: "Work", spaceID: space), at: now)
            var child = Agent(name: name, spaceID: space, tabID: TabID(), paneID: PaneID(),
                              status: name == "Worker" ? .working : .done)
            child.startedBy = StartedBy(agentID: lead.id, agentTitle: lead.name, at: Double(id), depth: 1)
            children.append(child)
            _ = record.claim(id, thread: child.id, branch: name, at: now)
            _ = record.started(id, thread: child.id, model: nil)
            if name != "Worker" {
                record.turnEnded(child.id, text: "Opened", pullRequest: .init(
                    number: 1450 + id, url: name, merged: false, head: "abc", checks: .absent, availability: .open), at: now)
            }
        }
        try record.markReview(1, head: "abc", action: .verifying, evidence: "Waiting", waitingOn: 3, at: now)
        try record.markReview(2, head: "abc", action: .verifying, evidence: "Suite", at: now)
        func outcome(dependency: OrchestratorWork?) throws -> (text: String, tone: SHSidebarRow.Subtitle.Tone)? {
            SidebarDerivation.outcome(try #require(record[1]), stage: record.reviewStage(for: 1, agents: []), dependency: dependency)
        }
        #expect(try outcome(dependency: record[3])?.text == "Waiting on W3 · #1451")
        #expect(try outcome(dependency: record[3])?.tone == .quiet)
        #expect(SidebarDerivation.summary(record, agents: []) == ["1 verifying", "1 waiting on W3", "1 working"])
        lead.orchestrator = record
        let rows = SidebarDerivation.lists(SidebarSource(local: ShepherdState(agents: [lead] + children))).orchestrators
        #expect(rows.first { $0.title == "Change" }?.displayedSubtitle?.text == "Waiting on W3 · #1451")
        #expect(rows.first { $0.title == "Change" }?.displayedSubtitle?.tone == .quiet)
        #expect(rows.first?.displayedSubtitle?.text == "1 verifying")
        // A failed, settled or cleared dependency reads as such, and wants the lead's attention.
        record.turnFailed(children[2].id, "Host lost", at: now)
        #expect(try outcome(dependency: record[3])?.text == "Waiting on W3 · failed · #1451")
        #expect(try outcome(dependency: record[3])?.tone == .attention)
        let settledThread = AgentID()
        let settled = try record.add(.init(title: "Settled", brief: "Work", spaceID: space), at: now)
        _ = record.claim(settled, thread: settledThread, branch: "settled", at: now)
        _ = record.started(settled, thread: settledThread, model: nil)
        record.turnEnded(settledThread, text: "Opened", pullRequest: .init(
            number: 1459, url: "settled", merged: false, head: "shead", checks: .passed, availability: .open), at: now)
        record.pullRequestSeen(settledThread, .init(number: 1459, url: "settled", merged: true, head: "shead",
                                                   checks: .passed, availability: .open), at: now)
        try record.markReview(1, head: "abc", action: .verifying, evidence: "Waiting", waitingOn: settled, at: now)
        #expect(try outcome(dependency: record[settled])?.text == "Waiting on W\(settled) · merged · #1451")
        #expect(try outcome(dependency: record[settled])?.tone == .attention)
        #expect(try outcome(dependency: nil)?.text == "Waiting on W\(settled) · cleared · #1451")
        #expect(try outcome(dependency: nil)?.tone == .attention)
    }

    private func branch(_ states: [OrchestratorWork.State]) throws -> [Agent] {
        var lead = agent("lead", .working)
        var record = OrchestratorLead()
        var children: [Agent] = []
        let now = Date(timeIntervalSince1970: 1)
        for state in states {
            var child = agent(state.rawValue, state == .working ? .working : .done)
            let id = try record.add(.init(title: child.name, brief: "Fix", spaceID: child.spaceID), at: now)
            guard record.claim(id, thread: child.id, branch: "fix", at: now),
                  record.started(id, thread: child.id, model: nil) else { throw OrchestratorRefusal("Fixture failed") }
            child.startedBy = StartedBy(agentID: lead.id, agentTitle: "lead", at: Double(id), depth: 1)
            child.worktreePath = "/fixture/\(id)"
            child.worktreeBranch = "fix"
            child.checkout = .init(branch: "fix", changedFiles: 2)
            switch state {
            case .merged:
                record.pullRequestSeen(child.id, .init(number: 1, url: "u", merged: true), at: now)
            case .inReview:
                record.turnEnded(child.id, text: "Opened the pull request", pullRequest: nil, at: now)
            case .failed:
                record.turnFailed(child.id, "It broke", at: now)
            case .needsYou:
                record.needsPerson(child.id, "Pick one", tellLead: false, at: now)
            case .working:
                break
            case .waiting, .done, .stopped:
                try record.settle(id, state, note: "", at: now)
            }
            children.append(child)
        }
        lead.orchestrator = record
        return [lead] + children
    }

    @Test func acknowledgedWorkersFoldOnlyWhileEligibleAndUnblocked() throws {
        var agents = try branch([.done])
        agents[1].startedBy?.orchestratorWork = 1
        agents[1].completedAt = 1000
        func visible() -> [String] {
            SidebarDerivation.lists(.init(local: ShepherdState(agents: agents)))
                .presented(selected: nil, shortcuts: false).orchestrators.map(\.title)
        }
        #expect(visible() == ["lead", "done"])
        agents[0].orchestrator?.work[0].reportReceipt = UUID()
        agents[0].orchestrator?.work[0].reportedAt = Date(timeIntervalSince1970: 1)
        #expect(visible() == ["lead"])
        agents[1].completedAt = 2000
        #expect(visible() == ["lead", "done"])
        agents[1].completedAt = 1000
        agents[0].orchestrator?.work[0].retirementIssue = "Thread kept: unknown files"
        #expect(visible() == ["lead", "done"])
        agents[1].startedBy?.orchestratorWork = nil
        #expect(visible() == ["lead", "done"])
    }

    @Test func managedWorkersStayReachableUntilTheHostRetiresThem() throws {
        var agents = try branch([.merged])
        agents[1].startedBy?.orchestratorWork = 1
        agents[0].orchestrator?.work[0].retirementIssue = "Thread kept: uncommitted changes"
        let rows = SidebarDerivation.lists(.init(local: ShepherdState(agents: agents))).presented(selected: nil, shortcuts: false)
        #expect(rows.orchestrators.map(\.title) == ["lead", "merged"])
        #expect(rows.orchestrators.last?.displayedSubtitle?.text == "Thread kept: uncommitted changes")
        #expect(!rows.items(collapsed: []).contains { if case .pastWork = $0 { true } else { false } })
    }

    @Test(arguments: [false, true])
    func pastWorkKeepsDirtyThreadsReachableWithoutCountingThem(paired: Bool) throws {
        let agents = try branch([.stopped, .working, .done, .merged])
        let state = ShepherdState(agents: agents)
        let raw = paired ? lists([.init(id: studio, name: "Studio", state: state)]) : SidebarDerivation.lists(.init(local: state))
        let closed = raw.presented(selected: nil, shortcuts: true)
        #expect(closed.orchestrators.map(\.title) == ["lead", "working"])
        #expect(closed.orchestrators.first?.fold == nil)
        #expect(raw.shortcutRows.map(\.title) == ["lead", "working"])
        #expect(raw.visibleRows(collapsed: []).map(\.title) == ["lead", "working"])
        let past = try #require(raw.orchestrators.first { $0.title == "stopped" })
        let key = try #require(past.pastKey)
        #expect(closed.items(collapsed: []).contains(.pastWork(.init(key: key), count: 3, lead: closed.orchestrators[0].id)))
        #expect(raw.sentFoldsToReveal(for: closed.orchestrators[0].id).isEmpty)
        #expect(raw.sentFoldsToReveal(for: closed.orchestrators[1].id).isEmpty)
        let keys = Set(raw.sentFoldsToReveal(for: past.id))
        #expect(keys == [key])
        let opened = raw.presented(selected: past.id, shortcuts: true, openFolds: keys)
        #expect(opened.orchestrators.map(\.title) == ["lead", "working", "stopped", "done", "merged"])
        #expect(opened.orchestrators[2].selected && opened.orchestrators[2].worktree)
        #expect(raw.shortcutRows(collapsed: [], openFolds: keys)[2].id == past.id)
        let items = opened.items(collapsed: [], openRunGroups: keys)
        #expect(items.contains(.pastWork(.init(key: key, open: true), count: 3, lead: closed.orchestrators[0].id)))
        #expect(items.scrollID(of: past.id) == AnyHashable(SentRowID(row: past.id)))
        #expect(raw.presented(selected: past.id, shortcuts: false).orchestrators.count == 2)
        #expect(state.agents[1].checkout?.changedFiles == 2)
    }

    @Test(arguments: [false, true])
    func pastWorkDisclosureAndCursor(paired: Bool) throws {
        let state = ShepherdState(agents: try branch([.working, .done, .inReview, .failed, .stopped]))
        let raw = paired ? lists([.init(id: studio, name: "Studio", state: state)]) : SidebarDerivation.lists(.init(local: state))
        let root = try #require(raw.orchestrators.first)
        let parentKey = try #require(root.fold?.key)
        let past = try #require(raw.orchestrators.first { $0.title == "done" })
        let pastKey = try #require(past.pastKey)
        let cursor = PadSidebarCursor()
        var open: Set<String> = []
        func toggle(_ key: String) { open.formSymmetricDifference([key]) }
        func visible() -> [SidebarListRow] { raw.visibleRows(collapsed: [], openRunGroups: open) }
        func press(_ action: ListNavigation.Action) {
            let handled = cursor.handle(action, rows: visible(), reveal: { _ in },
                                        confirmDelete: { _ in Issue.record("Targeted a hidden row") })
            #expect(handled)
        }
        cursor.activate(root, select: { open.formUnion(raw.sentFoldsToReveal(for: root.id)) }, toggle: toggle)
        #expect(open.isEmpty && visible().count == 1)
        let chevron = try #require(cursor.disclosure(root, cursorParent: nil, toggle: toggle))
        chevron.toggle()
        #expect(open == [parentKey])
        #expect(visible().map(\.title) == ["lead", "working", "inReview", "failed"])
        #expect(raw.sentFoldsToReveal(for: visible()[1].id) == [parentKey])
        #expect(raw.sentFoldsToReveal(for: past.id) == [parentKey, pastKey])
        toggle(pastKey)
        #expect(visible().map(\.title) == ["lead", "working", "inReview", "failed", "done", "stopped"])
        cursor.activate(past, select: {}, toggle: toggle)
        toggle(pastKey)
        #expect(cursor.target(in: visible()) == nil)
        press(.archive)
        press(.archiveConfirm)
        press(.moveNext)
        press(.movePrevious)
        #expect(cursor.target(in: visible()) != nil)
        #expect(open == [parentKey])
        toggle(parentKey)
        open.formUnion(raw.sentFoldsToReveal(for: past.id))
        #expect(visible().contains { $0.id == past.id })
    }

    @Test func pastWorkFollowsTheLeadWhenAChildMovesMacs() throws {
        var agents = try branch([.done, .working, .inReview, .done, .done])
        agents[5].status = .working
        let lead = agents[0]
        let moved = Array(agents.dropFirst())
        var pins = FleetSidebarState()
        pins.pin(.init(host: build, agent: agents[4].id))
        func listing(_ original: [Agent], _ destination: [Agent]) -> SidebarLists {
            lists([.init(id: studio, name: "A", state: .init(agents: original)),
                   .init(id: build, name: "B", state: .init(agents: destination))], state: pins)
        }
        let raw = listing([lead], moved)
        let root = SidebarRowID.remote(.init(hostID: studio, agentID: lead.id))
        let child = SidebarRowID.remote(.init(hostID: build, agentID: agents[1].id))
        let row = try #require(raw.orchestrators.first { $0.id == child })
        #expect(row.sentRoot == root && row.subtitle?.text == "Done")
        let key = try #require(row.pastKey)
        let open = SidebarSent.foldKey(root)
        #expect(raw.sentFoldsToReveal(for: child) == [open, key])
        let visible = raw.presented(selected: nil, shortcuts: false, openFolds: [open])
        #expect(visible.orchestrators.map(\.id) == [root] + [2, 3, 5].map { SidebarRowID.remote(.init(hostID: build, agentID: agents[$0].id)) })
        #expect(visible.pinned.map(\.id) == [.remote(.init(hostID: build, agentID: agents[4].id))])
        #expect(raw.visibleRows(collapsed: [], openRunGroups: [open, key]).contains { $0.id == child })

        // A same-ID local sender takes precedence. A second copy of a child on the
        // original Mac also prevents borrowing that copy's settled outcome.
        var other = lead
        other.orchestrator = OrchestratorLead()
        let near = listing([lead], [other] + moved)
        let nearRow = try #require(near.orchestrators.first { $0.id == child })
        #expect(nearRow.sentRoot == .remote(.init(hostID: build, agentID: other.id)))
        #expect(nearRow.pastKey == nil)
        let duplicate = listing([lead, agents[1]], moved)
        let duplicateRow = try #require(duplicate.orchestrators.first { $0.id == child })
        #expect(duplicateRow.pastKey == nil)
    }

    @Test func pastWorkProtectsAttentionPinsDescendantsAndUserStops() throws {
        var agents = try branch([.working, .done, .done, .done, .failed, .inReview, .needsYou, .done, .done])
        let now = Date(timeIntervalSince1970: 2)
        _ = agents[0].orchestrator?.stop(at: now)
        agents[1].status = .idle
        agents[2].status = .blocked
        agents[3].lastFailure = "Retry"
        var live = agent("live", .working)
        live.startedBy = StartedBy(agentID: agents[4].id, agentTitle: "done", at: 10, depth: 2)
        var pins = FleetSidebarState()
        pins.pin(FleetRef(host: studio, agent: agents[8].id))
        let raw = lists([.init(id: studio, name: "Studio", state: .init(agents: agents + [live]))], state: pins)
        #expect(raw.pinned.map(\.id) == [.remote(.init(hostID: studio, agentID: agents[8].id))])
        #expect(raw.needsYou.map(\.id) == [.remote(.init(hostID: studio, agentID: agents[2].id))])
        let root = try #require(raw.orchestrators.first?.fold)
        let visible = raw.presented(selected: nil, shortcuts: false, openFolds: [root.key])
        let expected = (Array(agents.prefix(8)) + [live]).map { SidebarRowID.remote(.init(hostID: studio, agentID: $0.id)) }
        #expect(visible.orchestrators.map(\.id) == expected)
        #expect(raw.orchestrators.last?.pastKey != nil)
    }

    @Test func pastWorkIsScopedToOneLeadAndResumedWorkReturns() throws {
        var first = try branch([.done])
        let second = try branch([.done])
        let raw = SidebarDerivation.lists(.init(local: .init(agents: first + second)))
        let row = try #require(raw.orchestrators.first { $0.id == .local(first[1].id) })
        let shown = raw.visibleRows(collapsed: [], openRunGroups: Set(raw.sentFoldsToReveal(for: row.id)))
        #expect(shown.contains { $0.id == row.id })
        #expect(!shown.contains { $0.id == .local(second[1].id) })
        try first[0].orchestrator?.resumed(1, at: Date(timeIntervalSince1970: 2))
        let resumed = SidebarDerivation.lists(.init(local: .init(agents: first)))
        #expect(resumed.shortcutRows.map(\.id) == first.map { .local($0.id) })
    }

    /// Clear Past Work through the sidebar, across a reload: the settled disclosure goes, while the retained threads
    /// stay reachable under the lead and open dependencies, pins, Needs You and unread user-facing work are untouched.
    /// Clearing a collapsed Past work exposes no old rows: cleared quiet threads leave the lead's visible rows even
    /// expanded, until a new completion brings one back.
    @Test func clearPastWorkRemovesTheSettledDisclosureAndKeepsTheRest() throws {
        let now = Date(timeIntervalSince1970: 1)
        var lead = agent("lead", .working, at: 8)
        var record = OrchestratorLead()
        var children: [Agent] = []
        func child(_ name: String, _ status: AgentStatus, at: Double, id: Int) -> Agent {
            var child = agent(name, status, at: at)
            child.startedBy = StartedBy(agentID: lead.id, agentTitle: "lead", at: Double(id), depth: 1)
            return child
        }
        // Settled history with its threads retained: consumed routine turns, already seen.
        var settled: [Agent] = []
        for (offset, name) in ["settled-done", "settled-merged", "settled-stopped"].enumerated() {
            var worker = child(name, .done, at: Double(7 - offset), id: offset + 1)
            worker.completedAt = 1000
            worker.seenCompletedAt = 1000
            settled.append(worker)
        }
        let done = try record.add(.init(title: "Done", brief: "Do it", kind: .research, spaceID: SpaceID()), at: now)
        _ = record.claim(done, thread: settled[0].id, branch: "done", at: now)
        _ = record.started(done, thread: settled[0].id, model: nil)
        record.turnEnded(settled[0].id, text: "Found it", pullRequest: nil, at: now)
        record.updates.removeAll { $0.work == done } // Lead heard the report.
        try record.settle(done, .done, note: "", at: now)
        let merged = try record.add(.init(title: "Merged", brief: "Do it", spaceID: SpaceID()), at: now)
        _ = record.claim(merged, thread: settled[1].id, branch: "merged", at: now)
        _ = record.started(merged, thread: settled[1].id, model: nil)
        record.turnEnded(settled[1].id, text: "Opened the pull request", pullRequest: nil, at: now)
        record.pullRequestSeen(settled[1].id, .init(number: 1551, url: "u", merged: true), at: now)
        record.updates.removeAll { $0.work == merged }
        let stopped = try record.add(.init(title: "Stopped", brief: "Do it", spaceID: SpaceID()), at: now)
        _ = record.claim(stopped, thread: settled[2].id, branch: "stopped", at: now)
        _ = record.started(stopped, thread: settled[2].id, model: nil)
        try record.settle(stopped, .stopped, note: "", at: now)
        children += settled
        // Open work: running, asking the person, failed, and waiting on the running work.
        let running = child("running", .working, at: 4, id: 4)
        let runningWork = try record.add(.init(title: "Running", brief: "Do it", spaceID: SpaceID()), at: now)
        _ = record.claim(runningWork, thread: running.id, branch: "running", at: now)
        _ = record.started(runningWork, thread: running.id, model: nil)
        children.append(running)
        var asking = child("asking", .blocked, at: 5, id: 5)
        asking.waitingOn = "Which one?"
        asking.waitingReason = "which?"
        let askingWork = try record.add(.init(title: "Asking", brief: "Do it", spaceID: SpaceID()), at: now)
        _ = record.claim(askingWork, thread: asking.id, branch: "asking", at: now)
        _ = record.started(askingWork, thread: asking.id, model: nil)
        record.needsPerson(asking.id, "Pick one", tellLead: false, at: now)
        children.append(asking)
        let failed = child("failed", .done, at: 3, id: 6)
        let failedWork = try record.add(.init(title: "Failed", brief: "Do it", spaceID: SpaceID()), at: now)
        _ = record.claim(failedWork, thread: failed.id, branch: "failed", at: now)
        _ = record.started(failedWork, thread: failed.id, model: nil)
        record.turnFailed(failed.id, "It broke", at: now)
        children.append(failed)
        let next = try record.add(.init(title: "Next", brief: "Do it", spaceID: SpaceID(), after: [runningWork]), at: now)
        // Ordinary completed children: one sent by a plain thread, one recordless under the lead with no clearing
        // mark. Missing records alone prove nothing, so both stay visible before and after clearing unrelated work.
        let sender = agent("sender", .idle, at: 9)
        var plainChild = agent("plain-child", .done, at: 10)
        plainChild.startedBy = StartedBy(agentID: sender.id, agentTitle: "sender", at: 7, depth: 1)
        plainChild.completedAt = 800
        plainChild.seenCompletedAt = 800
        var legacy = agent("legacy", .done, at: 11)
        legacy.startedBy = StartedBy(agentID: lead.id, agentTitle: "lead", at: 8, depth: 1)
        legacy.completedAt = 700
        legacy.seenCompletedAt = 700
        let pinned = agent("pinned", .idle, at: 2)
        var fresh = agent("fresh", .done, at: 1)
        fresh.completedAt = 900
        var pins = FleetSidebarState()
        pins.pin(FleetRef(host: studio, agent: pinned.id))
        lead.orchestrator = record
        let agents = [lead] + children + [sender, plainChild, legacy, pinned, fresh]
        func project(_ agents: [Agent]) -> SidebarLists {
            lists([.init(id: studio, name: "Studio", state: ShepherdState(agents: agents))], state: pins)
        }
        func expanded(_ lists: SidebarLists) throws -> SidebarLists {
            // Past the lead's fold: with folded children the disclosure's carrier row is hidden too.
            let fold = try #require(lists.orchestrators.first { $0.title == "lead" }?.fold?.key)
            return lists.presented(selected: nil, shortcuts: false, openFolds: [fold])
        }
        func disclosures(_ lists: SidebarLists) throws -> [(count: Int, lead: SidebarRowID)] {
            try expanded(lists).items(collapsed: []).compactMap {
                if case .pastWork(_, let count, let lead) = $0 { (count, lead) } else { nil }
            }
        }
        let leadRow = SidebarRowID.remote(.init(hostID: studio, agentID: lead.id))
        let before = project(agents)
        #expect(try disclosures(before).count == 1)
        #expect(try disclosures(before).first?.count == 3)
        #expect(try disclosures(before).first?.lead == leadRow)
        #expect(try expanded(before).orchestrators.map(\.title) == ["lead", "running", "asking", "failed", "legacy"])
        #expect(try expanded(before).recents.map(\.title) == ["sender", "plain-child"])
        #expect(SidebarDerivation.summary(try #require(agents[0].orchestrator), agents: agents)
            == ["1 needs you", "1 failed", "1 working", "1 waiting", "1 merged"])

        var cleared = agents
        #expect(cleared[0].orchestrator?.clearPastWork() == 3)
        // Across a reload: what was cleared stays cleared, and the projection reads the loaded state.
        let reloaded = try JSONDecoder().decode(ShepherdState.self, from: JSONEncoder().encode(ShepherdState(agents: cleared)))
        let after = project(reloaded.agents)
        #expect(try disclosures(after).isEmpty, "no settled rows, no disclosure")
        let kept = try #require(reloaded.agents.first { $0.id == lead.id }?.orchestrator)
        #expect(kept.work.map(\.id) == [runningWork, askingWork, failedWork, next])
        let nextWork = try #require(kept[next])
        #expect(nextWork.after == [runningWork] && kept.blocker(of: nextWork) == "Waiting for W\(runningWork)")
        #expect(SidebarDerivation.summary(kept, agents: reloaded.agents) == ["1 needs you", "1 failed", "1 working", "1 waiting"])
        let nested = after.orchestrators.map(\.title)
        #expect(["settled-done", "settled-merged", "settled-stopped"].allSatisfy(nested.contains), "retained threads stay reachable")
        #expect(after.activity.map(\.title).contains("settled-merged"), "history still reaches the #1551 thread")
        #expect(try expanded(after).orchestrators.map(\.title) == ["lead", "running", "asking", "failed", "legacy"],
            "clearing a collapsed Past work exposes no old rows, even expanded")
        #expect(try expanded(after).recents.map(\.title) == ["sender", "plain-child"],
            "ordinary completed children stay visible after clearing unrelated work")
        #expect(after.orchestrators.first { $0.title == "lead" }?.help.contains("1 waiting") == true)
        #expect(after.needsYou.map(\.title) == ["asking"])
        let failedRow = try #require(after.orchestrators.first { $0.title == "failed" })
        #expect(failedRow.subtitle?.text == "Failed")
        #expect(failedRow.subtitle?.tone == .failed)
        #expect(after.pinned.map(\.title) == ["pinned"])
        #expect(after.done.map(\.title) == ["fresh"])

        // A subsequent new completion brings its thread back; the other cleared quiet threads stay out.
        var completed = reloaded.agents
        let settledDone = try #require(completed.firstIndex { $0.name == "settled-done" })
        completed[settledDone].completedAt = 2000
        let latest = project(completed)
        #expect(try expanded(latest).orchestrators.map(\.title)
            == ["lead", "settled-done", "running", "asking", "failed", "legacy"])
        #expect(latest.done.map(\.title) == ["fresh"], "a nested unread row reads under its lead")
    }

    /// Sent counts skip cleared quiet threads: with only one, the lead carries no "sent, back" line and shows alone,
    /// while an unread one still counts and shows.
    @Test func sentCountsSkipClearedQuietThreadsButKeepUnreadOnes() throws {
        let now = Date(timeIntervalSince1970: 1)
        var lead = agent("lead", .working, at: 3)
        var quiet = agent("quiet", .done, at: 1)
        quiet.startedBy = StartedBy(agentID: lead.id, agentTitle: "lead", at: 1, depth: 1)
        quiet.completedAt = 1000
        quiet.seenCompletedAt = 1000
        var record = OrchestratorLead()
        let done = try record.add(.init(title: "Done", brief: "Do it", kind: .research, spaceID: SpaceID()), at: now)
        _ = record.claim(done, thread: quiet.id, branch: "quiet", at: now)
        _ = record.started(done, thread: quiet.id, model: nil)
        record.turnEnded(quiet.id, text: "Found it", pullRequest: nil, at: now)
        record.updates.removeAll { $0.work == done } // Lead heard the report.
        try record.settle(done, .done, note: "", at: now)
        let cleared = record.clearPastWork()
        #expect(cleared == 1)
        lead.orchestrator = record
        let raw = SidebarDerivation.lists(.init(local: .init(agents: [lead, quiet])))
        #expect(raw.orchestrators.map(\.title) == ["lead", "quiet"], "the raw lists keep it reachable")
        #expect(raw.orchestrators.first?.subtitle == nil, "nothing visible to count")
        #expect(raw.presented(selected: nil, shortcuts: false).orchestrators.map(\.title) == ["lead"])

        var unread = agent("unread", .done, at: 2)
        unread.startedBy = StartedBy(agentID: lead.id, agentTitle: "lead", at: 2, depth: 1)
        unread.completedAt = 1000
        let mixed = SidebarDerivation.lists(.init(local: .init(agents: [lead, quiet, unread])))
        #expect(mixed.orchestrators.first?.subtitle?.text == "1 sent, 1 back")
        #expect(mixed.presented(selected: nil, shortcuts: false).orchestrators.map(\.title) == ["lead", "unread"])
    }

    @Test func completionsAreTheOnesFleetStateObserved() {
        let ref = FleetRef(host: studio, agent: AgentID(rawValue: "done"))
        var done = agent("done", .done, at: 9)
        done.id = ref.agent
        let fleet = FleetHost(id: studio, name: "Studio", address: "127.0.0.1", port: 1, phase: .connected, state: ShepherdState(agents: [done]))
        var state = FleetSidebarState()
        state.reconcile([fleet], sessions: [:])
        let completions = SidebarPaired.completions(state)
        #expect(completions[.remote(RemoteAgentRef(hostID: studio, agentID: ref.agent))]?.finished == true)
        #expect(SidebarPaired.seen(state).isEmpty)
        state.markSeen([ref])
        #expect(SidebarPaired.seen(state).count == 1)
    }
}
