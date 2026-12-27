import Foundation
import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import UIKit

// Home track's screens. Each waits for Home's thread digests before its shot, so Needs you and
// Recents show what the snapshots say.
extension FixtureCatalog {
    static var home: [FixtureScreen] {
        let settle: @MainActor (MobileApp) async -> Void = { app in await HomeFeed.of(app.hosts).refresh() }
        let answers: @MainActor (MobileApp) async -> Void = { app in
            await settle(app)
            guard app.navigator.layout != .pad else { return }
            SidebarAutomationsCheck.enableAccessibility()
            await FixtureCheck.wait("the question", seconds: 10) { SidebarAutomationsCheck.labels().contains("Is this a regression from #231?") }
            let labels = SidebarAutomationsCheck.labels()
            FixtureCheck.report("FIXTURE CHECK \(labels.contains(HomeFixtureData.triageMessage) ? "ok" : "FAILED"): a confirm shows what it approves")
            let asked = labels.count { $0 == "Is this a regression from #231?" }
            FixtureCheck.report("FIXTURE CHECK \(asked == 1 ? "ok" : "FAILED"): the question is asked once (\(asked))")
        }
        let fleet = HomeFixtureData.fleet()
        var icons = FixtureData.hosts()
        icons[0].state.sidebarIcons = [FixtureData.shepherdSpace.id.rawValue: HomeFixtureData.logo]
        var family = ThreadFixtures.hosts()[0]
        family.state.automations = []
        family.state.agents.removeAll { $0.id == FixtureData.dock }
        for index in family.state.agents.indices where family.state.agents[index].id != FixtureData.extensions {
            family.state.agents[index].startedBy = StartedBy(agentID: FixtureData.extensions, agentTitle: "Plan shepherd extensions",
                                                            at: FixtureData.start + Double(index), depth: 1)
            if family.state.agents[index].id == FixtureData.deletion { family.state.agents[index].engine = .kestrel }
        }
        let orchestrated = HomeFixtureData.orchestrated()
        // A flattened chain: only the middle thread crosses from acme-web to acme-api.
        var chain = family
        if let index = chain.state.agents.firstIndex(where: { $0.id == FixtureData.preview }) {
            chain.state.agents[index].spaceID = FixtureData.orbitSpace.id
            chain.state.agents[index].startedBy = StartedBy(agentID: FixtureData.deletion, agentTitle: "Fix remote subagent deletion",
                                                            at: FixtureData.start + 10, depth: 2)
        }
        return [
            FixtureScreen(name: "home", prepare: settle),
            // An Orchestrator with its threads under it, each saying what its work has come to; and the form that starts one.
            FixtureScreen(name: "sidebar-orchestrators", hosts: orchestrated, prepare: settle),
            // Home on a Mac with Orchestrators on and none made yet, for the flow that starts the first.
            FixtureScreen(name: "home-orchestrators-none", hosts: HomeFixtureData.withOrchestrators(NewThreadFixtures.hosts()), prepare: settle),
            FixtureScreen(name: "newthread-orchestrator", hosts: HomeFixtureData.withOrchestrators(NewThreadFixtures.hosts()), presented: .newThread(.orchestrator(host: FixtureData.studio)), prepare: settle),
            FixtureScreen(name: "sidebar-icons", hosts: icons, prepare: settle),
            FixtureScreen(name: "sidebar-chain", hosts: [chain], prepare: settle),
            FixtureScreen(name: "sidebar-chain-selected", hosts: [chain], routes: [.thread(FixtureData.ref(FixtureData.preview))], prepare: settle),
            FixtureScreen(name: "sidebar-family", hosts: [family], prepare: settle),
            FixtureScreen(name: "sidebar-family-selected", hosts: [family], routes: [.thread(FixtureData.ref(FixtureData.preview))], prepare: settle),
            // Thread groups (GroupsB): Checkout launch gathers threads of Studio and build-01, its question in Needs you too; New Group's sheet.
            FixtureScreen(name: "sidebar-thread-home", hosts: HomeFixtureData.grouped(), prepare: settle),
            FixtureScreen(name: "sidebar-thread-groups", hosts: HomeFixtureData.grouped(), routes: [.thread(FixtureData.ref(FixtureData.preview))],
                          prepare: settle),
            FixtureScreen(name: "thread-groups-new", hosts: HomeFixtureData.grouped(),
                          presented: .search(.nameGroup(threads: [FixtureData.ref(FixtureData.extensions)], group: nil)), prepare: settle),
            // The phone's Home answers in place: a confirm says what it approves, once, though its thread is in a group too.
            FixtureScreen(name: "home-answers", hosts: HomeFixtureData.groupedAsking(), prepare: answers),
            // The same when another thread started the one that asks, so it is listed under its starter too.
            FixtureScreen(name: "home-answers-started", hosts: HomeFixtureData.startedAsking(), prepare: answers),
            FixtureScreen(name: "home-fleet", hosts: fleet, prepare: { app in
                await settle(app)
                await HostNoticeCheck.run(app, label: "Retry MacBook Air") { app in app.hosts.host(FixtureData.laptop)?.phase == .connecting }
            }),
            FixtureScreen(name: "home-empty", hosts: []),
            // The iPhone's and the closed Duo's thread rows (rows boards): a finished row offers the swipes' actions to VoiceOver,
            // its Pin pins, and the shot is its Delete's confirmation.
            FixtureScreen(name: "home-swipes", prepare: { app in await settle(app); await ThreadRowSwipeCheck.run(app) }),
            // Macs that take neither Mute nor Delete, as while they are offline: a row's swipe has only Pin.
            FixtureScreen(name: "home-pin-only", hosts: HomeFixtureData.pinOnly(), prepare: settle),
            // iPad: the overview with nothing in its columns and Macs that cannot be reached: one (as the closed screen
            // shows it), then more than a screen holds, which scrolls so New thread stays reachable.
            FixtureScreen(name: "overview-offline-one", hosts: HomeFixtureData.offline(1), prepare: { app in
                SidebarAutomationsCheck.enableAccessibility()
                if app.navigator.layout == .pad { await OverviewOpenCheck.waitForOverview(app) }
                await FixtureCheck.wait("the build-01 notice to be drawn", seconds: 10) {
                    SidebarAutomationsCheck.all.contains { $0.accessibilityLabel == "build-01" && !$0.accessibilityFrame.isEmpty }
                }
            }),
            FixtureScreen(name: "overview-offline-many", hosts: HomeFixtureData.offline(24, refusing: true), prepare: { app in
                await OverviewScrollCheck.run(app)
            }),
            // iPad: hosts with no threads, so the overview is its empty state.
            FixtureScreen(name: "home-nothreads", hosts: [FixtureHostData(id: FixtureData.studio, name: "Studio", state: ShepherdState())],
                          prepare: settle),
            // iPad: the overview with the sidebar out (portrait), and its rows and Open pressed.
            FixtureScreen(name: "overview", hosts: fleet, prepare: { app in await settle(app); await OverviewOpenCheck.hideSidebar(app) }),
            FixtureScreen(name: "overview-open", hosts: fleet, prepare: { app in
                await settle(app)
                await OverviewOpenCheck.hideSidebar(app)
                await OverviewOpenCheck.run(app)
            }),
            FixtureScreen(name: "home-quiet", hosts: HomeFixtureData.quiet(), prepare: settle),
            FixtureScreen(name: "needsyou", hosts: fleet, routes: [.home(.needsYou)], prepare: settle),
            FixtureScreen(name: "needsyou-empty", hosts: HomeFixtureData.quiet(), routes: [.home(.needsYou)], prepare: settle),
            FixtureScreen(name: "automations", hosts: fleet, routes: [.home(.automations)], prepare: settle),
            FixtureScreen(name: "more", hosts: fleet, routes: [.home(.more)], prepare: settle),
            // The Designs tab while no host serves designs: its root says why (DuoClosedHome).
            FixtureScreen(name: "designs-unserved", hosts: fleet, routes: [.designs(.list)], prepare: settle),
            // The laptop is up but refuses the phone's token, instead of being unreachable.
            FixtureScreen(name: "home-refused", hosts: FixtureData.refusingLaptop(fleet), prepare: { app in
                await settle(app)
                await HostNoticeCheck.run(app, label: "Add MacBook Air again with a code") { app in app.navigator.presented?.route == .settings(.host(nil)) }
            }),
            FixtureScreen(name: "more-refused", hosts: FixtureData.refusingLaptop(fleet), routes: [.home(.more)], prepare: settle),
            // iPad: the sidebar over a portrait thread (run with --sidebar).
            FixtureScreen(name: "home-sidebar", hosts: fleet, routes: [.thread(FixtureData.ref(FixtureData.preview))], prepare: settle),
            // The sidebar's Automations group: runs of two hosts, one waiting on you (in Needs you only),
            // a long name and the empty case. The first also presses a row and a run through accessibility. The two that check
            // show the sidebar, which an upright iPad keeps away; a phone layout has none and verify.py leaves them out there.
            FixtureScreen(name: "sidebar-automations", hosts: HomeFixtureData.withRuns(), routes: [.thread(FixtureData.ref(FixtureData.preview))],
                          prepare: { app in await settle(app); app.navigator.padColumns = .all; await SidebarAutomationsCheck.run(app) }),
            FixtureScreen(name: "sidebar-automations-long", hosts: HomeFixtureData.withRuns(longName: true),
                          routes: [.thread(FixtureData.ref(FixtureData.preview))], prepare: settle),
            FixtureScreen(name: "sidebar-automations-none", hosts: HomeFixtureData.quiet(),
                          routes: [.thread(FixtureData.ref(FixtureData.preview))], prepare: { app in
                              await settle(app)
                              app.navigator.padColumns = .all
                              SidebarAutomationsCheck.enableAccessibility()
                              try? await Task.sleep(for: .seconds(1))
                              let labels = SidebarAutomationsCheck.labels()
                              // The destination row reads "Loops"; a group header would read "Loops, <n>".
                              FixtureCheck.report(labels.contains("Loops") && !labels.contains { $0.hasPrefix("Loops,") }
                                  ? "FIXTURE CHECK ok: no Loops group without runs" : "FIXTURE CHECK FAILED: the empty sidebar's labels \(labels.filter { $0.hasPrefix("Loops") })")
                          }),
            // The Mac's thread groups and row menu, read in the sidebar (iPad, open Duo): Working, Done with Mark
            // all seen, and Pinned. The check pins a thread through the store the menu calls, reads the groups as drawn, and
            // confirms nothing reached a host (the fixture host refuses and prints any mutation).
            FixtureScreen(name: "sidebar-groups", hosts: fleet, routes: [.thread(FixtureData.ref(FixtureData.preview))],
                          prepare: { app in await settle(app); app.navigator.padColumns = .all; await SidebarGroupsCheck.run(app) }),
            // home-fleet after another device opened Studio's finished thread: its host says so, and it leaves Done here
            // (on an iPad with --sidebar, the sidebar's Done too).
            FixtureScreen(name: "home-done-seen", hosts: HomeFixtureData.seenElsewhere(), prepare: settle),
            // The thread's long-press menu with Copy Transcript (S5): a context menu needs a press
            // the headless harness can't do, so the run presents the menu's rows in a sheet instead.
            FixtureScreen(name: "thread-menu", prepare: { app in
                await settle(app)
                await ThreadMenuFixture.present(app)
            }),
            FixtureScreen(name: "copy-confirmation", hosts: ThreadMenuFixture.copyHosts(), prepare: ThreadMenuFixture.copy),
            // Stop all working threads (the overflow menu's item): the confirm names the three working threads of the fleet
            // (an automation's run is left out), and the result it ends in. The fixture host refuses a real stop, so the
            // result is set as `StopAllWorking.run` would leave it.
            FixtureScreen(name: "stop-all-confirm", hosts: fleet, prepare: { app in
                await settle(app)
                app.navigator.stopAll.confirming = app.hosts.stopAllTargets(includeProjects: false).targets
            }),
            FixtureScreen(name: "stop-all-result", hosts: fleet, prepare: { app in
                await settle(app)
                app.navigator.stopAll.outcome = StopAllWorking.Outcome(
                    stopped: 2, failures: [.init(name: "Restyle native UI", message: "The session changed. Refresh the thread and try again.")])
            }),
        ]
    }
}

/// Presents a thread's long-press menu rows for the headless render (S5). Aired as a sheet: the
/// harness can't long-press, and the rows it shows are the menu's own `ThreadRowMenuItems`.
@MainActor enum ThreadMenuFixture {
    static func copyHosts() -> [FixtureHostData] {
        var hosts = FixtureData.hosts()
        hosts[0].reply = { request in
            guard case .nativeThread(let id, FixtureData.preview, .transcriptSnapshot(nil, nil)) = request else { return nil }
            let page = FixtureData.snapshot([FixtureData.user("0", "Check the acme-web sidebar.", at: 0)])
            return .nativeThread(id: id, result: .snapshot(value: page))
        }
        return hosts
    }

    static func copy(_ app: MobileApp) async {
        AgentActions.copyTranscript(FixtureData.ref(FixtureData.preview), hosts: app.hosts, navigator: app.navigator)
        await FixtureCheck.wait("transcript copy result", seconds: 8) { app.navigator.presented != nil }
        guard case .search(.problem(title: "Transcript copied", message: _))? = app.navigator.presented?.route,
              UIPasteboard.general.string == "user: Check the acme-web sidebar." else {
            FixtureCheck.fail("Copy Transcript did not set the pasteboard and present its confirmation")
        }
        FixtureCheck.report("FIXTURE CHECK ok: copied transcript and presented confirmation")
    }

    static func present(_ app: MobileApp) async {
        let ref = FixtureData.ref(FixtureData.preview)
        await FixtureCheck.wait("preview thread listed", seconds: 10) {
            app.hosts.host(ref.host)?.agent(ref.agent) != nil
        }
        guard let host = app.hosts.host(ref.host), let agent = host.agent(ref.agent) else {
            FixtureCheck.fail("preview thread missing for thread-menu")
        }
        let abilities = FleetThreadAbilities(agent: agent, state: host.state,
            connected: host.phase.isConnected, capabilities: host.capabilities)
        FixtureCheck.report(abilities.connected
            ? "FIXTURE CHECK ok: preview thread connected for thread-menu"
            : "FIXTURE CHECK FAILED: preview thread offline for thread-menu")
        let view = ThreadRowMenuItems(thread: ref, abilities: abilities, hostName: host.name)
            .environment(app.hosts)
            .environment(app.navigator)
            .environment(\.mobileApp, app)
        let sheet = UIHostingController(rootView: NavigationStack { List { view }.navigationTitle(agent.name) })
        sheet.modalPresentationStyle = .formSheet
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard var top = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else {
            FixtureCheck.fail("no key window for thread-menu")
        }
        while let presented = top.presentedViewController { top = presented }
        top.present(sheet, animated: false)
    }
}

/// The iPad overview opens what it lists: a running row, a finished row and a Needs you card's Open, each pressed the
/// way VoiceOver activates it, open their threads.
@MainActor enum OverviewOpenCheck {
    /// Portrait shows the sidebar over the overview at first: put it away once the split view has settled.
    static func hideSidebar(_ app: MobileApp) async {
        try? await Task.sleep(for: .seconds(1))
        app.navigator.padColumns = .detailOnly
        try? await Task.sleep(for: .seconds(1))
    }

    /// Wait for the overview to be drawn, not just for the split-view binding to change.
    static func waitForOverview(_ app: MobileApp) async {
        await FixtureCheck.wait("the Overview to be drawn with the sidebar out", seconds: 10) {
            if app.navigator.padColumns != .detailOnly {
                app.navigator.padColumns = .detailOnly
                return false
            }
            guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows).first(where: \.isKeyWindow) else { return false }
            let screen = UIAccessibility.convertToScreenCoordinates(window.bounds, in: window)
            let visible = SidebarAutomationsCheck.all.filter { $0.accessibilityFrame.intersects(screen) }
            return visible.contains { $0.accessibilityLabel?.hasPrefix("Overview") == true && $0.accessibilityTraits.contains(.header) }
                && !visible.contains { $0.accessibilityLabel == "Projects" }
        }
    }

    static func run(_ app: MobileApp) async {
        func check(_ ok: Bool, _ what: String) { FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(what)") }
        SidebarAutomationsCheck.enableAccessibility()
        try? await Task.sleep(for: .seconds(1))
        let model = HomeFeed.of(app.hosts).model
        let cases: [(String, String, AgentRef?)] = [
            ("a running row", model.running.first?.title ?? "-", model.running.first?.ref.agentRef),
            ("a finished row", model.finished.first?.title ?? "-", model.finished.first?.ref.agentRef),
            ("a Needs you card's Open", "Open \(model.needsYou.first?.thread ?? "-")", model.needsYou.first?.ref.agentRef),
        ]
        for (what, label, ref) in cases {
            app.navigator.padSelection = nil
            await hideSidebar(app)
            check(app.navigator.padColumns == .detailOnly, "the sidebar is out, so only the overview's element matches")
            // The overview's element, not the sidebar's row of the same thread (the sidebar is out).
            guard let ref, let element = SidebarAutomationsCheck.all.first(where: { $0.accessibilityLabel?.hasPrefix(label) == true }) else {
                check(false, "\(what) to press (\(label))")
                continue
            }
            let pressed = element.accessibilityActivate()
            await FixtureCheck.wait("\(what) to open its thread", seconds: 5) { app.navigator.selectedThread == ref }
            check(pressed && app.navigator.selectedThread == ref, "pressing \(what) opens its thread")
        }
        app.navigator.padSelection = nil
    }
}

/// A host that is not connected is told on Home, and on the iPad overview with the sidebar out: its notice is drawn, and
/// pressing its button (the way VoiceOver activates it) does what the button says.
@MainActor enum HostNoticeCheck {
    static func run(_ app: MobileApp, label: String, pressed effect: (MobileApp) -> Bool) async {
        func check(_ ok: Bool, _ what: String) { FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(what)") }
        SidebarAutomationsCheck.enableAccessibility()
        if app.navigator.layout == .pad { await OverviewOpenCheck.waitForOverview(app) }
        func notice() -> NSObject? {
            SidebarAutomationsCheck.all.first { $0.accessibilityLabel == label && !$0.accessibilityFrame.isEmpty }
        }
        // The tree fills in once SwiftUI has an assistive client; a notice that never draws fails here, not on a missing button.
        await FixtureCheck.wait("the host notice's button (\(label))", seconds: 10) { notice() != nil }
        guard let button = notice() else { return check(false, "the host notice's button is drawn (\(label))") }
        check(button.accessibilityActivate() && effect(app), "pressing \(label) does what it says")
        // The shot shows the notice, not the sheet Add a Mac opened; the runner lets the dismissal settle before it.
        app.navigator.dismissPresented()
    }
}

/// With nothing in the overview's columns, the notices and New thread scroll when they outgrow the screen: scrolled to the end,
/// the last control is inside the window. (Without a scroll view they run off the bottom with no way to reach them.)
@MainActor enum OverviewScrollCheck {
    static func run(_ app: MobileApp) async {
        func check(_ ok: Bool, _ what: String) { FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(what)") }
        guard app.navigator.layout == .pad else { return }
        SidebarAutomationsCheck.enableAccessibility()
        await OverviewOpenCheck.waitForOverview(app)
        await FixtureCheck.wait("the first offline Mac's notice to be drawn", seconds: 10) {
            SidebarAutomationsCheck.all.contains { $0.accessibilityLabel == "Add build-01 again with a code" && !$0.accessibilityFrame.isEmpty }
        }
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow),
              let scroll = largestScrollView(in: window) else {
            return check(false, "a scroll view holds the overflowing overview content")
        }
        func viewport() -> CGRect {
            let safe = UIAccessibility.convertToScreenCoordinates(window.bounds.inset(by: window.safeAreaInsets), in: window)
            let bounds = UIAccessibility.convertToScreenCoordinates(scroll.bounds.inset(by: scroll.safeAreaInsets), in: scroll)
            return bounds.intersection(safe)
        }
        let contentID = "overview-content-new-thread"
        let identifier = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
        func hasID(_ element: NSObject, _ id: String) -> Bool {
            // SwiftUI's AX node implements the getter without declaring protocol conformance.
            element.responds(to: identifier) && element.value(forKey: NSStringFromSelector(identifier)) as? String == id
        }
        func newThreadIsVisible(_ elements: [NSObject], in viewport: CGRect) -> Bool {
            elements.contains { element in
                let frame = element.accessibilityFrame
                return element.accessibilityLabel == "New thread" && hasID(element, contentID)
                    && !frame.isEmpty && viewport.contains(frame)
            }
        }
        check(!newThreadIsVisible(SidebarAutomationsCheck.all, in: viewport()), "the overflowing fixture starts with the content New thread out of view")
        // The cards are lazy, so their height estimate moves as the rows are built. Poll until the
        // end and a fully visible content button hold still together.
        var held = 0, height = scroll.contentSize.height
        await FixtureCheck.wait("the content New thread to fit in the visible scroll viewport", seconds: 15) {
            let end = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
            let still = abs(scroll.contentOffset.y - end) < 1 && scroll.contentSize.height == height
                && newThreadIsVisible(SidebarAutomationsCheck.all, in: viewport())
            held = still ? held + 1 : 0
            height = scroll.contentSize.height
            if held >= 10 { return true }
            scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: end), animated: false)
            return false
        }
        let visible = viewport()
        let elements = SidebarAutomationsCheck.all
        // Duo puts the toolbar in a side rail; do not infer which button it is from its position.
        let toolbarOnly = elements.filter {
            $0.accessibilityLabel == "New thread" && hasID($0, "overview-toolbar-new-thread") && !$0.accessibilityFrame.isEmpty
        }
        check(!toolbarOnly.isEmpty, "the toolbar's New thread is drawn")
        check(!newThreadIsVisible(toolbarOnly, in: visible), "the toolbar action alone cannot satisfy the content visibility assertion")
        check(newThreadIsVisible(elements, in: visible), "scrolled to the end, the content New thread fits in the visible scroll viewport")
    }

    private static func largestScrollView(in view: UIView) -> UIScrollView? {
        var found: [UIScrollView] = []
        func walk(_ view: UIView) {
            if let scroll = view as? UIScrollView, !(scroll is UICollectionView), !(scroll is UITextView),
               scroll.contentSize.height > scroll.bounds.height { found.append(scroll) }
            view.subviews.forEach(walk)
        }
        walk(view)
        return found.max { $0.contentSize.height < $1.contentSize.height }
    }
}

/// The iPad overview stays between the sidebar and the rail: with the sidebar docked (the split view brings it back after the
/// fixture hides it) the review queue row and the first Open button sit inside the window's safe area, and clear of the sidebar.
@MainActor enum OverviewFitCheck {
    static func run(_ app: MobileApp) async {
        func check(_ ok: Bool, _ what: String) { FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(what)") }
        SidebarAutomationsCheck.enableAccessibility()
        let titles = ["Review queue"] + HomeFeed.of(app.hosts).model.needsYou.map { "Open \($0.thread)" }
        func drawn() -> [NSObject] { SidebarAutomationsCheck.all.filter { element in titles.contains { element.accessibilityLabel?.hasPrefix($0) == true } } }
        await FixtureCheck.wait("the overview's rows to be drawn", seconds: 10) { drawn().count == titles.count }
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).first(where: \.isKeyWindow) else {
            return check(false, "a key window")
        }
        let safe = window.bounds.inset(by: window.safeAreaInsets)
        // A sidebar that slides over the overview (portrait) covers it by design; only a docked one takes room.
        let left = app.navigator.padColumns == .detailOnly || app.navigator.padSidebarOverlays ? safe.minX : MobileLayout.sidebarWidth
        let placed = drawn()
        check(placed.count == titles.count, "the overview's rows are drawn (\(placed.count) of \(titles.count))")
        check(placed.allSatisfy { $0.accessibilityFrame.minX >= left - 0.5 && $0.accessibilityFrame.maxX <= safe.maxX + 0.5 },
              "no overview row runs under the sidebar (to \(left)) or the rail (from \(safe.maxX))")
    }
}

/// The sidebar's groups as VoiceOver reads them: each thread once, a pinned one only under Pinned, and Mark all seen.
@MainActor enum SidebarGroupsCheck {
    static func run(_ app: MobileApp) async {
        func check(_ ok: Bool, _ what: String) { FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(what)") }
        let sidebar = SidebarThreads.of(app.hosts)
        let pinned = AgentRef(host: FixtureData.buildBox, agent: FixtureData.buffer)
        if !sidebar.isPinned(pinned) { sidebar.togglePin(pinned) }
        SidebarAutomationsCheck.enableAccessibility()
        try? await Task.sleep(for: .seconds(1))
        let labels = SidebarAutomationsCheck.labels()
        let groups = sidebar.groups(HomeFeed.of(app.hosts).model)
        check(groups.pinned.map(\.ref) == [pinned.fleetRef], "the store pins one thread (\(groups.pinned.map(\.ref)))")
        check(labels.contains { $0.hasPrefix("Pinned") } && labels.contains { $0.hasPrefix("Working") },
              "Pinned and Working headers are drawn (\(labels.filter { $0.hasPrefix("Pinned") || $0.hasPrefix("Working") }))")
        check(labels.filter { $0.contains("Fix terminal output buffer") }.count == 1, "the pinned thread is drawn once")
        check(!groups.done.isEmpty == labels.contains("Mark all seen"), "Mark all seen shows exactly when Done has rows")
        sidebar.togglePin(pinned)
    }
}

/// Hosts for Home's screens: every kind of Needs you item, threads running with a command, an
/// automation run, and a host offline.
enum HomeFixtureData {
    static let restyle = AgentID(rawValue: "agent-restyle")
    static let triage = AgentID(rawValue: "agent-triage")
    static let merge = AgentID(rawValue: "agent-merge")
    static let migrations = AgentID(rawValue: "agent-migrations")
    static let hiddenSpace = Space(id: SpaceID(rawValue: "space-automations"), name: "Automations", path: "/Users/dev", hidden: true)

    /// `fleet`, with both finished threads' completions named by their hosts and Studio's opened on another device.
    static func seenElsewhere() -> [FixtureHostData] {
        var hosts = fleet()
        for host in hosts.indices {
            for agent in hosts[host].state.agents.indices where hosts[host].state.agents[agent].status == .done {
                hosts[host].state.agents[agent].completedAt = 1_700
                if hosts[host].state.agents[agent].id == FixtureData.deletion { hosts[host].state.agents[agent].seenCompletedAt = 1_700 }
            }
        }
        return hosts
    }

    static func fleet() -> [FixtureHostData] {
        let started = Date().timeIntervalSince1970 * 1000
        return [
            FixtureHostData(id: FixtureData.studio, name: "Studio", state: ShepherdState(
                spaces: [FixtureData.shepherdSpace, FixtureData.orbitSpace, hiddenSpace],
                agents: [
                    FixtureData.agent(FixtureData.preview, "Investigate SwiftUI live preview", .working),
                    FixtureData.agent(FixtureData.extensions, "Plan shepherd extensions", .working),
                    FixtureData.agent(FixtureData.dock, "Dock review pane", .blocked),
                    FixtureData.agent(FixtureData.deletion, "Fix remote subagent deletion", .done, space: FixtureData.orbitSpace),
                    FixtureData.agent(merge, "Merge PR #24 after CI", .working, space: hiddenSpace),
                ],
                automations: [
                    Automation(id: AutomationID(rawValue: "auto-merge"), name: "Merge PR #24 after CI", prompt: "Merge PR #24 once CI is green",
                               cwd: "/Users/dev/acme-web", agentID: merge),
                    Automation(id: AutomationID(rawValue: "auto-cleanup"), name: "Stale branch cleanup", prompt: "Delete merged branches",
                               cwd: "/Users/dev/acme-api", enabled: false),
                ]),
                threads: [
                    FixtureData.preview: command("git push origin main", startedAgo: 21_000, at: started),
                    FixtureData.extensions: command("swift build", startedAgo: 130_000, at: started),
                    FixtureData.dock: question(at: started),
                    FixtureData.deletion: finished(at: started - 3_700_000),
                    merge: command("gh pr checks 24 --watch", startedAgo: 240_000, at: started),
                ]),
            FixtureHostData(id: FixtureData.buildBox, name: "build-01", state: ShepherdState(
                spaces: [FixtureData.shepherdSpace, hiddenSpace],
                agents: [
                    FixtureData.agent(restyle, "Restyle native UI", .working),
                    FixtureData.agent(FixtureData.buffer, "Fix terminal output buffer", .idle),
                    FixtureData.agent(triage, "Triage new Sentry issues", .blocked, space: hiddenSpace),
                    FixtureData.agent(migrations, "Nightly migrations dry run", .done),
                ],
                automations: [
                    Automation(id: AutomationID(rawValue: "auto-triage"), name: "Triage new Sentry issues", prompt: "Triage new issues",
                               cwd: "/srv/checkout-svc", agentID: triage),
                    Automation(id: AutomationID(rawValue: "auto-bump"), name: "Weekly dependency bump", prompt: "Bump dependencies",
                               cwd: "/srv/checkout-svc"),
                ]),
                threads: [
                    restyle: subagentAsking(at: started),
                    FixtureData.buffer: finished(at: started - 7_200_000),
                    triage: FixtureData.snapshot([
                        FixtureData.user("t1", "Triage the new Sentry issues in checkout-svc.", at: started - FixtureData.start - 3_660_000),
                        FixtureData.assistant("t2", "NilPointer in PlaceOrder started 40 minutes after #231 merged.",
                                              at: started - FixtureData.start - 3_600_000),
                    ], running: true, dialogs: [NativeThreadDialog(id: "d-triage", kind: .confirm, title: "Is this a regression from #231?",
                                                                   message: triageMessage)]),
                    migrations: finished(at: started - 43_200_000),
                ]),
            FixtureHostData(id: FixtureData.laptop, name: "MacBook Air", state: ShepherdState(), online: false),
        ]
    }

    /// The fleet with a second live run on build-01 (and, with `longName`, a very long name on Studio's), so the group lists
    /// the runs of two connected hosts beside the attention run (triage), which stays in Needs you only.
    static func withRuns(longName: Bool = false) -> [FixtureHostData] {
        var hosts = fleet()
        let started = Date().timeIntervalSince1970 * 1000
        hosts[1].state.agents[3] = FixtureData.agent(migrations, "Nightly migrations dry run", .working, space: hiddenSpace)
        hosts[1].state.automations.append(Automation(id: AutomationID(rawValue: "auto-migrations"), name: "Nightly migrations dry run",
                                                     prompt: "Dry-run migrations", cwd: "/srv/checkout-svc", agentID: migrations))
        hosts[1].threads[migrations] = command("make migrate-dry-run", startedAgo: 95_000, at: started)
        if longName {
            hosts[0].state.agents[4].name = "Merge the release pull request after every required check on every platform has finished"
        }
        return hosts
    }

    static let triageMessage = "NilPointer in PlaceOrder started 40 minutes after #231 merged."

    /// `grouped()` with the thread that asks for a yes or no in a group too.
    static func groupedAsking() -> [FixtureHostData] {
        var hosts = grouped()
        hosts[1].state.agents[2].group = hosts[1].state.agents[0].group
        return hosts
    }

    /// The fleet with build-01's asking thread started by another of its threads.
    static func startedAsking() -> [FixtureHostData] {
        var hosts = fleet()
        let starter = hosts[1].state.agents[0]
        hosts[1].state.automations.removeAll { $0.agentID == triage }
        hosts[1].state.agents[2].startedBy = StartedBy(agentID: starter.id, agentTitle: starter.name, at: FixtureData.start, depth: 1)
        return hosts
    }

    /// The fleet with Checkout launch across two Macs (Studio's question and preview, build-01's restyle) and Q3 cleanup on build-01.
    static func grouped() -> [FixtureHostData] {
        var hosts = fleet()
        let launch = ThreadGroup(id: "group-launch", name: "Checkout launch"), cleanup = ThreadGroup(id: "group-cleanup", name: "Q3 cleanup")
        for index in hosts[0].state.agents.indices where [FixtureData.dock, FixtureData.preview].contains(hosts[0].state.agents[index].id) {
            hosts[0].state.agents[index].group = launch
            if hosts[0].state.agents[index].id == FixtureData.dock { hosts[0].state.agents[index].engine = .kestrel }
        }
        hosts[1].state.agents[0].group = launch
        hosts[1].state.agents[1].group = cleanup
        return hosts
    }

    static func withOrchestrators(_ hosts: [FixtureHostData]) -> [FixtureHostData] {
        var hosts = hosts
        hosts[0].capabilities = (hosts[0].capabilities ?? hosts[0].defaultCapabilities) + [RemoteProtocol.orchestratorsCapability]
        return hosts
    }

    /// Studio with Orchestrators on: one whose threads work, ask, and wait for a merge, and one piece not started.
    static func orchestrated() -> [FixtureHostData] {
        var host = ThreadFixtures.hosts()[0]
        host.capabilities = host.defaultCapabilities + [RemoteProtocol.orchestratorsCapability]
        host.state.automations = []
        let now = Date(timeIntervalSince1970: FixtureData.start / 1000), space = FixtureData.shepherdSpace.id
        // The one that asks first: on a real host the thread that needs the person is the one whose agent asked.
        let workers = host.state.agents.filter { $0.id != FixtureData.extensions }.sorted { $0.status == .blocked && $1.status != .blocked }.map(\.id).prefix(2)
        var lead = OrchestratorLead()
        for (index, thread) in workers.enumerated() {
            guard let id = try? lead.add(.init(title: "Piece \(index + 1)", brief: "Do it", spaceID: space), at: now) else { continue }
            _ = lead.claim(id, thread: thread, branch: "orchestrator/w\(id)", at: now)
            _ = lead.started(id, thread: thread, model: nil)
            if index == 0 { lead.needsPerson(thread, "Asked you a question in its thread", tellLead: false, at: now) }
            if index == 1 { lead.turnEnded(thread, text: "Opened it", pullRequest: .init(number: 412, url: "https://example.com/412", merged: false), at: now) }
        }
        _ = try? lead.add(.init(title: "Add low-stock filter", brief: "Do it", spaceID: space, after: [1]), at: now)
        host.state.agents.removeAll { $0.id != FixtureData.extensions && !workers.contains($0.id) }
        for index in host.state.agents.indices {
            if host.state.agents[index].id == FixtureData.extensions {
                host.state.agents[index].name = "Storefront"
                host.state.agents[index].orchestrator = lead
            } else {
                host.state.agents[index].startedBy = StartedBy(agentID: FixtureData.extensions, agentTitle: "Storefront",
                                                               at: FixtureData.start + Double(index), depth: 1)
            }
        }
        return [host]
    }

    /// `count` Macs with a notice and no thread. Unreachable ones keep retrying, so their notices flip between Retry and
    /// Connecting; `refusing` ones are up and refuse the token, which holds still.
    static func offline(_ count: Int, refusing: Bool = false) -> [FixtureHostData] {
        (1...count).map {
            FixtureHostData(id: UUID(), name: String(format: "build-%02d", $0), state: ShepherdState(), online: refusing, refusesToken: refusing)
        }
    }

    /// The fleet on hosts that can neither mute nor delete a thread.
    static func pinOnly() -> [FixtureHostData] {
        let missing = [RemoteProtocol.agentActionsCapability, RemoteProtocol.worktreeActionsCapability, RemoteProtocol.pushMuteCapability]
        return FixtureData.hosts().map { host in
            var host = host
            host.capabilities = host.defaultCapabilities.filter { !missing.contains($0) }
            return host
        }
    }

    /// Two hosts with threads and nothing waiting on the user.
    static func quiet() -> [FixtureHostData] {
        let started = Date().timeIntervalSince1970 * 1000
        return [
            FixtureHostData(id: FixtureData.studio, name: "Studio", state: ShepherdState(spaces: [FixtureData.shepherdSpace], agents: [
                FixtureData.agent(FixtureData.preview, "Investigate SwiftUI live preview", .idle),
                FixtureData.agent(FixtureData.extensions, "Plan shepherd extensions", .working),
            ]), threads: [
                FixtureData.preview: finished(at: started - 600_000),
                FixtureData.extensions: command("swift test --filter ThreadRows", startedAgo: 45_000, at: started),
            ]),
            FixtureHostData(id: FixtureData.buildBox, name: "build-01", state: ShepherdState()),
        ]
    }

    /// A thread running `command`, started `startedAgo` ms before `now` (ms since epoch).
    static func command(_ command: String, startedAgo: Double, at now: Double) -> NativeThreadSnapshot {
        let begin = now - FixtureData.start - startedAgo
        let args = String(data: try! JSONSerialization.data(withJSONObject: ["command": command]), encoding: .utf8)!
        return FixtureData.snapshot([
            FixtureData.user("c1", "Keep going.", at: begin - 5_000),
            FixtureData.tool("c2", "bash", args: args, output: "", status: "running", at: begin + 2_000),
        ], running: true)
    }

    /// A finished thread whose last message landed at `at` (ms since epoch).
    static func finished(at: Double) -> NativeThreadSnapshot {
        FixtureData.snapshot([
            FixtureData.user("f1", "Fix it.", at: at - FixtureData.start - 60_000),
            FixtureData.assistant("f2", "Done.", at: at - FixtureData.start),
        ])
    }

    /// The foundation's question thread, asked 14 minutes before `now` (ms since epoch).
    static func question(at now: Double) -> NativeThreadSnapshot {
        var snapshot = FixtureData.questionThread()
        let shift = now - FixtureData.start - 840_000
        snapshot.messages = snapshot.messages.map { message in
            var message = message
            message.timestamp = message.timestamp.map { $0 + shift }
            return message
        }
        return snapshot
    }

    /// A running thread whose reviewer subagent asked its parent a question, offering two answers.
    /// It is the parent's to answer, so the thread is not in Needs you.
    static func subagentAsking(at now: Double) -> NativeThreadSnapshot {
        let text = "Two token names collide. Rename the new ones, or replace the old ones everywhere?"
        var reviewer = ChildRun(runID: "run-reviewer", label: "reviewer", state: "running", startedAt: now - 120_000,
                                needsAttention: true, attentionText: text, role: "reviewer")
        reviewer.question = ChildQuestion(text: text, options: ["Replace everywhere", "Rename new ones"])
        return FixtureData.snapshot([
            FixtureData.user("s1", "Restyle the native UI on the new tokens."),
            FixtureData.assistant("s2", SubagentFixtures.spawnNote, at: now - FixtureData.start - 120_000),
        ], running: true, subagents: [reviewer])
    }
}

/// The iPad sidebar's Automations group, read and pressed through the accessibility tree (no touches, no focus).
@MainActor enum SidebarAutomationsCheck {
    static func elements(under object: NSObject, into found: inout [NSObject], depth: Int = 0) {
        guard depth < 60 else { return }
        if let view = object as? UIView {
            if view.isAccessibilityElement { found.append(view) }
            if let list = view.accessibilityElements { for item in list { if let item = item as? NSObject { elements(under: item, into: &found, depth: depth + 1) } } }
            else if !view.isAccessibilityElement {
                let count = view.accessibilityElementCount()
                if count != NSNotFound, count > 0 {
                    for index in 0..<count { if let item = view.accessibilityElement(at: index) as? NSObject { elements(under: item, into: &found, depth: depth + 1) } }
                }
            }
            for subview in view.subviews { elements(under: subview, into: &found, depth: depth + 1) }
        } else {
            found.append(object)
            if let list = object.accessibilityElements { for item in list { if let item = item as? NSObject { elements(under: item, into: &found, depth: depth + 1) } } }
        }
    }

    /// Each element once, whichever path of the tree reached it.
    static var all: [NSObject] {
        var found: [NSObject] = []
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows { elements(under: window, into: &found) }
        }
        var seen = Set<ObjectIdentifier>()
        return found.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    static func labels() -> [String] { all.compactMap(\.accessibilityLabel) }

    /// SwiftUI draws its accessibility tree only while an assistive client is attached. The Debug fixture app asks for
    /// the automation mode XCUITest uses (the same private switch, in a build no one ships).
    static func enableAccessibility() {
        guard let handle = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let symbol = dlsym(handle, "_AXSSetAutomationEnabled") else { return print("FIXTURE ACCESSIBILITY unavailable") }
        typealias Setter = @convention(c) (Bool) -> Void
        unsafeBitCast(symbol, to: Setter.self)(true)
    }

    static func run(_ app: MobileApp) async {
        enableAccessibility()
        try? await Task.sleep(for: .seconds(1))
        print("FIXTURE ACCESSIBILITY \(all.count) elements, \(labels().count) labelled")
        for element in all.filter({ $0.accessibilityLabel?.contains("Triage") == true || $0.accessibilityLabel?.hasPrefix("Loops") == true }) {
            print("FIXTURE ELEMENT \(type(of: element)) \(element.accessibilityLabel ?? "") frame=\(element.accessibilityFrame)")
        }
        let model = HomeFeed.of(app.hosts).model
        let runs = model.automations.filter { $0.run != nil }
        let waiting = Set(model.needsYou.map(\.ref))
        func check(_ ok: Bool, _ what: String) { FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(what)") }
        let attention = runs.filter { $0.run.map(waiting.contains) == true }
        check(attention.count == 1, "the store has one run waiting on you (\(attention.count))")
        let listed = runs.filter { $0.run.map { !waiting.contains($0) } == true }
        check(Set(listed.map(\.hostName)) == ["Studio", "build-01"], "the group spans both connected hosts (\(listed.map { "\($0.hostName): \($0.name)" }))")
        let titles = labels()
        // The waiting run is a thread in Needs you (the Mac's rule); its automation's row says it asked.
        let triage = titles.filter { $0.hasPrefix("Triage new Sentry issues, loop, needs you") }
        check(triage.count == 1, "the attention run is drawn once, in Needs you (\(triage.count): \(triage))")
        // The Automations section is the Mac's: a header with its count and one row per active automation, on both hosts.
        let header = all.first { $0.accessibilityLabel?.hasPrefix("Loops, ") == true && $0.accessibilityTraits.contains(.header) }
        check(header != nil, "the Loops header reads its count (labels: \(titles.filter { $0.hasPrefix("Loops") }))")
        let rows = titles.filter { $0.contains(", loop, ") && $0.contains(" on ") }
        check(Set(rows.compactMap { $0.components(separatedBy: " on ").last?.components(separatedBy: ",").first }) == ["Studio", "build-01"],
              "an automation row for each host (\(rows))")
        if let frame = all.first(where: { $0.accessibilityLabel?.hasPrefix("Merge PR #24 after CI") == true })?.accessibilityFrame {
            // The regular-width sidebar's rows are DESIGN.md's one exception to 44pt.
            let least: CGFloat = app.navigator.layout == .pad ? 40 : 44
            check(frame.height >= least, "its hit area is at least \(Int(least))pt (\(Int(frame.height))pt)")
        }
        // Press an automation row the way VoiceOver activates it: it opens Automations.
        let row = all.first { $0.accessibilityLabel?.hasPrefix("Merge PR #24 after CI") == true }
        let opened = row?.accessibilityActivate() ?? false
        await FixtureCheck.wait("the Automations screen to open", seconds: 5) { app.navigator.padPath.last == .home(.automations) }
        check(opened && app.navigator.padPath.last == .home(.automations), "activating the row opens Automations")
        // Press the waiting run's thread: it opens. Opening Automations closed a portrait sidebar: show it again.
        app.navigator.open(.thread(FixtureData.ref(FixtureData.preview)))
        try? await Task.sleep(for: .seconds(1))
        app.navigator.padColumns = .all
        try? await Task.sleep(for: .seconds(1))
        if let run = attention.first?.run, let thread = all.first(where: { $0.accessibilityLabel?.hasPrefix("Triage new Sentry issues, loop, needs you") == true }) {
            let pressed = thread.accessibilityActivate()
            await FixtureCheck.wait("the run's thread to open", seconds: 5) { app.navigator.selectedThread == AgentRef(host: run.host, agent: run.agent) }
            check(pressed && app.navigator.selectedThread == AgentRef(host: run.host, agent: run.agent), "activating a run opens its thread")
        } else {
            check(false, "a run row to activate (labels: \(labels().prefix(40)))")
        }
        app.navigator.open(.thread(FixtureData.ref(FixtureData.preview)))
    }
}

/// A thread row's VoiceOver actions are the long-press menu's Pin, Mute and Delete, each once, and run as the menu's do. The
/// swipes themselves need a touch: UIFlows/RowSwipeFlows.
@MainActor enum ThreadRowSwipeCheck {
    static func run(_ app: MobileApp) async {
        // The iPad's and the open Duo's rows are the sidebar's, which neither swipe nor add these. At an accessibility text size
        // (run-simulator.sh -t) the finished row starts below the first screen, so the shot is Home as it opens.
        guard app.navigator.layout != .pad, !UIApplication.shared.preferredContentSizeCategory.isAccessibilityCategory else { return }
        func check(_ ok: Bool, _ what: String) { FixtureCheck.report("FIXTURE CHECK \(ok ? "ok" : "FAILED"): \(what)") }
        SidebarAutomationsCheck.enableAccessibility()
        let ref = FixtureData.ref(FixtureData.deletion)
        func row() -> NSObject? {
            SidebarAutomationsCheck.all.first { $0.accessibilityLabel?.hasPrefix("Fix remote subagent deletion") == true }
        }
        func names() -> [String] { row()?.accessibilityCustomActions?.map(\.name) ?? [] }
        func press(_ name: String) -> Bool {
            guard let action = row()?.accessibilityCustomActions?.first(where: { $0.name == name }) else { return false }
            if let handler = action.actionHandler { return handler(action) }
            guard let target = action.target as? NSObject, target.responds(to: action.selector) else { return false }
            _ = target.perform(action.selector, with: action)
            return true
        }
        await FixtureCheck.wait("the finished row's actions", seconds: 10) { names().contains("Delete") }
        for name in ["Pin", "Mute", "Delete"] {
            check(names().filter { $0 == name }.count == 1, "the row offers \(name) once (\(names()))")
        }
        let sidebar = SidebarThreads.of(app.hosts)
        check(press("Pin"), "Pin can be run")
        await FixtureCheck.wait("the thread to be pinned", seconds: 5) { sidebar.isPinned(ref) }
        await FixtureCheck.wait("the pinned row to offer Unpin", seconds: 5) { names().contains("Unpin") }
        check(press("Unpin"), "Unpin can be run")
        await FixtureCheck.wait("the thread to be unpinned", seconds: 5) { !sidebar.isPinned(ref) }
        await FixtureCheck.wait("the unpinned row's actions", seconds: 5) { names().contains("Delete") }
        check(press("Delete"), "Delete can be run")
        await FixtureCheck.wait("Delete's confirmation", seconds: 5) { app.navigator.presented?.route == .search(.delete(ref)) }
        check(app.navigator.presented?.route == .search(.delete(ref)) && app.hosts.host(ref.host)?.agent(ref.agent) != nil,
              "Delete asks first: the thread is still there")
    }
}

extension HomeFixtureData {
    /// A space's icon as a host sends it: a 48px PNG.
    static let logo: Data = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 48, height: 48), format: format).pngData { _ in
            UIColor.systemTeal.setFill()
            UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: 48, height: 48), cornerRadius: 12).fill()
            UIColor.white.setFill()
            let mountain = UIBezierPath()
            mountain.move(to: CGPoint(x: 6, y: 36))
            mountain.addLine(to: CGPoint(x: 24, y: 9))
            mountain.addLine(to: CGPoint(x: 42, y: 36))
            mountain.fill()
        }
    }()
}
