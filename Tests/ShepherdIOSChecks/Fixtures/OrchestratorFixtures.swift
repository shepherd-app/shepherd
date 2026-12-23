import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

@MainActor
enum OrchestratorFixtures {
    // The simulator resolves the host and the screen separately. Both need the same entry IDs.
    static var screens: [FixtureScreen] { base + flows + OrchestratorSwitchFixtures.screens + OrchestratorComposerFixtures.screens }

    private static let base: [FixtureScreen] = {
        let lead = OrchestratorSummary(name: "Atlas delivery", revision: 8, working: 1)
        let rowan = OrchestratorEngineer(name: "Rowan", expertise: "Notification delivery")
        let kai = OrchestratorEngineer(name: "Kai", expertise: "Regression testing")
        let group = OrchestratorInitiative(title: "Notifications")
        let replay = OrchestratorAssignment(engineerID: rowan.id, initiativeID: group.id, spaceID: .init(),
            title: "Ignore replayed notifications", phase: .reported, detail: "Ready for review")
        let test = OrchestratorAssignment(engineerID: kai.id, initiativeID: group.id, spaceID: replay.spaceID,
            title: "Test reconnecting on iPhone", phase: .running, detail: "Checking delayed deliveries")
        let transcript = OrchestratorResult(leads: [lead], engineers: [rowan, kai], initiatives: [group],
            assignments: [replay, test], entries: [
                .init(kind: .person, text: "I got the same notification twice when I went back online. Can you fix it?"),
                .init(kind: .lead, text: "## Duplicate delivery\nReconnecting replays the last **delivery ID**, and the phone treats it as a new one.\n\n```swift\nguard seen.insert(id).inserted else { return }\n```"),
                .init(kind: .person, text: "Will the fix delay new notifications?"),
                .init(kind: .lead, text: "No. We check the delivery ID instead of waiting. Rowan’s replay test now shows one alert. Kai is checking the same case on iPhone.")
            ])
        var host = FixtureHostData(id: FixtureData.studio, name: "Studio", state: ShepherdState())
        host.capabilities = host.defaultCapabilities + [RemoteProtocol.orchestratorsCapability]
        let evidence = OrchestratorEntry(kind: .evidence,
            text: "ReplayTests: delivered the same ID twice, saw one alert. Two different IDs still produced two alerts.",
            assignmentID: replay.id, attemptID: replay.attemptID)
        let progress = OrchestratorEntry(kind: .progress, text: test.detail, assignmentID: test.id, attemptID: test.attemptID)
        host.reply = { request in
            guard case .orchestrators(let id, let op) = request else { return nil }
            switch op {
            case .list: return .orchestrators(id: id, result: .init(leads: [lead]))
            case .read(lead.id): return .orchestrators(id: id, result: transcript)
            case .history(lead.id, let work?, _):
                guard work == replay.id else { return .orchestrators(id: id, result: .init(entries: [progress])) }
                return .orchestrators(id: id, result: .init(entries: [
                    .init(kind: .instruction, text: "Check whether reconnecting can deliver an alert twice.",
                          assignmentID: replay.id, attemptID: replay.attemptID),
                    .init(kind: .engineer, text: "**Confirmed.** The phone handled the same delivery twice. I added a check for `deliveryID` and replayed both cases.",
                          assignmentID: replay.id, attemptID: replay.attemptID),
                    evidence
                ]))
            default: return nil
            }
        }
        return ["orchestrator", "orchestrator-evidence"].map { name in
            FixtureScreen(name: name, hosts: [host], tab: .projects, prepare: { app in
                SidebarAutomationsCheck.enableAccessibility()
                let owner = FixtureData.studio
                await FixtureCheck.wait("host connected to the lead", seconds: 10) {
                    app.orchestrators.session(owner) != nil
                }
                if app.navigator.layout == .phone {
                    await FixtureCheck.wait("fixture lead is available", seconds: 15) {
                        app.orchestrators.session(owner)?.client.leads.first?.id == lead.id
                    }
                    await TriggerFlowCheck.press(lead.name, prefix: true)
                } else {
                    app.orchestrators.select(lead.id, host: owner)
                    app.navigator.openOrchestrator(host: owner)
                }
                await FixtureCheck.wait("lead conversation is loaded", seconds: 8) {
                    app.orchestrators.session(owner)?.client.thread?.entries.last?.id == transcript.entries.last?.id
                }
                if name == "orchestrator-evidence" {
                    await FixtureCheck.wait("Work or its visible rows", seconds: 8) {
                        TriggerFlowCheck.element("Work") != nil || TriggerFlowCheck.element(replay.title, prefix: true) != nil
                    }
                    if TriggerFlowCheck.element(replay.title, prefix: true) == nil {
                        // A UIKit toolbar item's accessibility element can precede the actionable button.
                        await FixtureCheck.wait("Work accepts activation", seconds: 8) {
                            for item in SidebarAutomationsCheck.all where item.accessibilityLabel == "Work" {
                                if item.accessibilityActivate() { return true }
                                if let button = item as? UIControl, button.isEnabled {
                                    button.sendActions(for: .primaryActionTriggered)
                                    return true
                                }
                            }
                            return false
                        }
                    }
                    await TriggerFlowCheck.press(replay.title, prefix: true)
                    await FixtureCheck.wait("read-only evidence was fetched", seconds: 8) {
                        app.orchestrators.session(owner)?.client.inspection?.entries.last?.attemptID == replay.attemptID
                    }
                }
            })
        }
    }()

    // MARK: Work list, returning to the chat, and a busy team

    /// The same host the first screens use, with the reads these scenarios need.
    private static func host(lead: OrchestratorSummary, result: OrchestratorResult, older: [OrchestratorEntry] = [],
                             history: @escaping (OrchestratorAssignment) -> [OrchestratorEntry]) -> FixtureHostData {
        var host = FixtureHostData(id: FixtureData.studio, name: "Studio", state: ShepherdState())
        host.capabilities = host.defaultCapabilities + [RemoteProtocol.orchestratorsCapability]
        if result.schedule != nil { host.capabilities?.append(RemoteProtocol.orchestratorSchedulerCapability) }
        host.reply = { request in
            guard case .orchestrators(let id, let op) = request else { return nil }
            switch op {
            case .list: return .orchestrators(id: id, result: .init(leads: [lead]))
            case .read(lead.id): return .orchestrators(id: id, result: result)
            case .history(lead.id, nil, let cursor?) where cursor == result.before:
                return .orchestrators(id: id, result: .init(entries: older))
            case .history(lead.id, let work?, _):
                guard let assignment = result.assignments.first(where: { $0.id == work }) else { return nil }
                return .orchestrators(id: id, result: .init(entries: history(assignment)))
            default: return nil
            }
        }
        return host
    }

    /// Opens the lead the way a person does: the row on a phone, the sidebar selection on an iPad.
    static func openLead(_ app: MobileApp, _ lead: OrchestratorSummary, last: UUID?) async {
        SidebarAutomationsCheck.enableAccessibility()
        let owner = FixtureData.studio
        await FixtureCheck.wait("host connected to the lead", seconds: 10) { app.orchestrators.session(owner) != nil }
        if app.navigator.layout == .phone {
            await FixtureCheck.wait("fixture lead is available", seconds: 15) {
                app.orchestrators.session(owner)?.client.leads.first?.id == lead.id
            }
            await press(anyOf: [lead.name], prefix: true, "pressed \"\(lead.name)\"") { TriggerFlowCheck.element("Message to agent") != nil }
        } else {
            app.orchestrators.select(lead.id, host: owner)
            app.navigator.openOrchestrator(host: owner)
        }
        await FixtureCheck.wait("lead conversation is loaded", seconds: 8) {
            app.orchestrators.session(owner)?.client.thread?.entries.last?.id == last
        }
    }

    /// The visible navigation bar's system Back, asked the way VoiceOver's escape gesture asks it: the real pop, with the same
    /// interactive-transition bookkeeping, and no dependence on how this OS names or exposes the back button.
    private static func escapeVisibleBar() -> Bool {
        func bars(in view: UIView, into found: inout [UINavigationBar]) {
            if let bar = view as? UINavigationBar { found.append(bar) }
            for sub in view.subviews { bars(in: sub, into: &found) }
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows where !window.isHidden {
                var found: [UINavigationBar] = []
                bars(in: window, into: &found)
                for bar in found where !bar.isHidden && bar.alpha > 0 && bar.backItem != nil
                    && bar.convert(bar.bounds, to: nil).intersects(window.bounds) {
                    let nav = bar.delegate as? UINavigationController
                    if let nav, nav.viewControllers.count < 2 || nav.transitionCoordinator != nil { continue }
                    if bar.accessibilityPerformEscape() { return true }
                    if let nav, nav.accessibilityPerformEscape() { return true }
                }
            }
        }
        return false
    }

    /// Presses the first activatable control with this label. The toolbar, a back button and a heading can share one.
    @discardableResult
    private static func activate(_ label: String, prefix: Bool, goingBack: Bool) -> Bool {
        if goingBack, escapeVisibleBar() { return true }
        let matches = SidebarAutomationsCheck.all.filter { element in
            guard let text = element.accessibilityLabel else { return false }
            return prefix ? text.hasPrefix(label) : text == label
        }
            .filter { $0.accessibilityTraits.contains(.button) && !$0.accessibilityTraits.contains(.selected)
                && !$0.accessibilityFrame.isEmpty && !$0.accessibilityTraits.contains(.notEnabled) }
            .sorted { $0.accessibilityFrame.minY < $1.accessibilityFrame.minY }
        for item in matches {
            if let button = item as? UIControl, button.isEnabled, button.allControlEvents.contains(.touchUpInside) {
                button.sendActions(for: .touchUpInside)
                return true
            }
            if item.accessibilityActivate() { return true }
            if let button = item as? UIControl, button.isEnabled, button.allControlEvents.contains(.primaryActionTriggered) {
                button.sendActions(for: .primaryActionTriggered)
                return true
            }
        }
        return false
    }

    /// No push, pop or sheet is still animating: a control pressed before that reports success and does nothing.
    private static func transitionsSettled() -> Bool {
        @MainActor func settled(_ controller: UIViewController) -> Bool {
            controller.transitionCoordinator == nil && controller.children.allSatisfy(settled)
        }
        return UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).compactMap(\.rootViewController).allSatisfy(settled)
    }

    /// Wait for a settled screen and activate once. An accepted press is not proof of navigation.
    static func press(anyOf labels: [String], prefix: Bool = false, _ what: String, goingBack: Bool = false,
                              until effect: () -> Bool) async {
        var pressed = false
        await FixtureCheck.wait(what, seconds: 12) {
            guard transitionsSettled() else { return false }
            if !pressed {
                pressed = labels.contains { activate($0, prefix: prefix, goingBack: goingBack) }
                return false
            }
            return effect()
        }
        TriggerFlowCheck.check(pressed && effect(), what)
    }

    /// The Work list: where the layout has no inspector beside the chat, the toolbar's Work opens it.
    private static func showWork(_ title: String) async {
        await FixtureCheck.wait("Work or its visible rows", seconds: 8) {
            TriggerFlowCheck.element("Work") != nil || TriggerFlowCheck.element(title, prefix: true) != nil
        }
        if TriggerFlowCheck.element(title, prefix: true) == nil {
            // The main thread's own time, which a busy machine doesn't stretch: a push that sends SwiftUI around the covered screens
            // spends seconds here.
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            await press(anyOf: ["Work"], "Work opens the list") { TriggerFlowCheck.element(title, prefix: true) != nil }
            let spent = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1_000_000
            TriggerFlowCheck.check(spent < 1_500, "Work opens without a layout loop (\(spent) ms of main-thread time)")
        }
        await FixtureCheck.wait("the Work list rows are drawn", seconds: 8) { TriggerFlowCheck.element(title, prefix: true) != nil }
    }

    private static func waitForRecord(_ assignment: OrchestratorAssignment) async {
        await FixtureCheck.wait("settled evidence destination", seconds: 8) {
            TriggerFlowCheck.element(assignment.detail, prefix: true) != nil && transitionsSettled()
        }
    }

    private static func waitForChat(_ lead: OrchestratorSummary) async {
        await FixtureCheck.wait("the composer is back", seconds: 8) { TriggerFlowCheck.element("Message to agent") != nil }
        await FixtureCheck.wait("the lead's name is intact", seconds: 8) { TriggerFlowCheck.element(lead.name, prefix: true) != nil }
    }

    private static func inspecting(_ app: MobileApp, _ id: AssignmentID?) -> Bool {
        app.orchestrators.session(FixtureData.studio)?.client.inspecting == id
    }

    /// Sets a SwiftUI search field's text the way typing does.
    private static func enter(_ text: String, intoFieldNamed name: String) -> Bool {
        func find(_ view: UIView) -> UITextField? {
            if let field = view as? UITextField, field.placeholder == name || field.accessibilityLabel == name { return field }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                guard let field = find(window) else { continue }
                field.text = text
                field.sendActions(for: .editingChanged)
                NotificationCenter.default.post(name: UITextField.textDidChangeNotification, object: field)
                return true
            }
        }
        return false
    }

    /// New registered screens (the first two are `base`): the intermediate Work list, evidence and back to the chat,
    /// and a busy team of thirty assignments across every status.
    static let flows: [FixtureScreen] = {
        // A short team.
        let lead = OrchestratorSummary(name: "Atlas delivery", revision: 8, working: 1)
        let rowan = OrchestratorEngineer(name: "Rowan", expertise: "Notification delivery")
        let kai = OrchestratorEngineer(name: "Kai", expertise: "Regression testing")
        let group = OrchestratorInitiative(title: "Notifications")
        let space = SpaceID()
        let replay = OrchestratorAssignment(engineerID: rowan.id, initiativeID: group.id, spaceID: space,
            title: "Ignore replayed notifications", phase: .reported, detail: "Ready for review")
        let test = OrchestratorAssignment(engineerID: kai.id, initiativeID: group.id, spaceID: space,
            title: "Test reconnecting on iPhone", phase: .running, detail: "Checking delayed deliveries")
        let question = OrchestratorEntry(kind: .person, text: "I got the same notification twice when I went back online. Can you fix it?")
        let diagnosis = OrchestratorEntry(kind: .lead, text: "Rowan found the cause. Reconnecting replays the last delivery.")
        let card = OrchestratorEntry(kind: .evidence,
            text: "ReplayTests: delivered the same ID twice, saw one alert.",
            assignmentID: replay.id, attemptID: replay.attemptID)
        let closing = OrchestratorEntry(kind: .lead, text: "Kai is checking the same case on iPhone.")
        let transcript = OrchestratorResult(leads: [lead], engineers: [rowan, kai], initiatives: [group],
            assignments: [replay, test], entries: [question, diagnosis, card, closing])
        let shortHost = host(lead: lead, result: transcript) { assignment in
            [OrchestratorEntry(kind: assignment.id == replay.id ? .evidence : .progress, text: assignment.detail,
                               assignmentID: assignment.id, attemptID: assignment.attemptID)]
        }

        var latest = transcript
        latest.entries = [closing]
        latest.before = closing.id
        let pagedHost = host(lead: lead, result: latest, older: [question, diagnosis, card]) { assignment in
            [.init(kind: .evidence, text: assignment.detail, assignmentID: assignment.id, attemptID: assignment.attemptID)]
        }

        // A busy team: thirty assignments, every status, one waiting for a model that is not available.
        let busyLead = OrchestratorSummary(name: "Harbor release", revision: 21, working: 6)
        let people = [("Rowan", "Notification delivery"), ("Kai", "Regression testing"), ("Mira", "Sync engine"),
                      ("Tobias", "Release tooling"), ("Ines", "Accessibility"), ("Odel", "Performance")]
            .map { OrchestratorEngineer(name: $0.0, expertise: $0.1) }
        let groups = ["Notifications", "Sync", "Release"].map { OrchestratorInitiative(title: $0) }
        let phases: [OrchestratorAssignment.Phase] = [.running, .reported, .queued, .waiting, .failed, .verified,
                                                      .stopping, .stopped, .unknown, .running]
        let topics = ["Check retry backoff", "Compare delivery IDs", "Draft release notes", "Retry the model call", "Fix the badge count",
                      "Verify the offline queue", "Stop the stale import", "Archive old drafts", "Confirm the handoff", "Profile the reconnect"]
        let unavailable = "Model unavailable"
        let waitDetail = "Waiting for the chosen model to come back"
        let assignments = (1...30).map { n -> OrchestratorAssignment in
            let phase = phases[(n - 1) % phases.count]
            return OrchestratorAssignment(engineerID: people[(n - 1) % people.count].id, initiativeID: groups[(n - 1) % groups.count].id,
                spaceID: space, title: String(format: "Task %02d · %@", n, topics[(n - 1) % topics.count]), phase: phase,
                detail: n == 4 ? waitDetail : "\(OrchestratorWork.word(phase).capitalized) on step \(n)",
                model: n == 4 ? unavailable : nil, updatedAt: Date().addingTimeInterval(-Double(n) * 120))
        }
        let statusRequest = OrchestratorEntry(kind: .person, text: "Where is the release?")
        let busyClosing = OrchestratorEntry(kind: .lead, text: "Thirty assignments are moving. Task 04 is waiting for its model.")
        var busy = OrchestratorResult(leads: [busyLead], engineers: people, initiatives: groups, assignments: assignments,
            entries: [statusRequest, busyClosing])
        busy.schedule = assignments.filter { $0.phase == .waiting || $0.phase == .queued }.enumerated().map { index, work in
            .init(work, position: index + 1, blockers: [work.detail])
        }
        let busyHost = host(lead: busyLead, result: busy) { assignment in
            [OrchestratorEntry(kind: assignment.phase == .failed ? .failure : .progress, text: assignment.detail,
                               assignmentID: assignment.id, attemptID: assignment.attemptID)]
        }
        let stuck = assignments[3]
        let running = assignments[0]
        let finished = assignments[5]

        // Work opened from the chat, one record, back to Work, back to the chat.
        @MainActor func listAndBack(_ app: MobileApp) async {
            await openLead(app, lead, last: closing.id)
            await showWork(test.title)
            TriggerFlowCheck.check(TriggerFlowCheck.element(replay.title, prefix: true) != nil, "the list shows the reported assignment")
            await press(anyOf: [replay.title], prefix: true, "pressed \"\(replay.title)\"") { inspecting(app, replay.id) }
            await FixtureCheck.wait("the record was fetched", seconds: 8) {
                app.orchestrators.session(FixtureData.studio)?.client.inspection?.entries.last?.attemptID == replay.attemptID
            }
            await waitForRecord(replay)
            await press(anyOf: ["Work", "Back"], "Back from the record to Work", goingBack: true) { inspecting(app, nil) }
            await FixtureCheck.wait("the Work list is back", seconds: 8) {
                inspecting(app, nil) && TriggerFlowCheck.element(test.title, prefix: true) != nil
            }
        }

        return [
            // The intermediate list only: both assignments, grouped by status.
            FixtureScreen(name: "orchestrator-work-list", hosts: [shortHost], tab: .projects, prepare: { app in
                await openLead(app, lead, last: closing.id)
                await showWork(test.title)
                TriggerFlowCheck.check(TriggerFlowCheck.element(replay.title, prefix: true) != nil, "the reported assignment is listed")
            }),
            // The Mac turns Orchestrators off with Work pushed over the chat, which hears of nothing while it is covered.
            FixtureScreen(name: "orchestrator-work-turned-off", hosts: [shortHost], tab: .projects, prepare: { app in
                await openLead(app, lead, last: closing.id)
                await showWork(test.title)
                // An open Duo has room for Work beside the chat, so it pushes nothing.
                let beside = UIDevice.current.userInterfaceIdiom == .phone && app.navigator.layout == .pad
                TriggerFlowCheck.check(app.navigator.orchestratorPath.contains(.projects(.orchestratorWork(host: FixtureData.studio))) != beside,
                                       beside ? "Work shows beside the chat" : "Work is pushed over the chat")
                FixtureHost.running(FixtureData.studio)?.push(capabilities: shortHost.defaultCapabilities.filter { $0 != RemoteProtocol.orchestratorsCapability })
                await FixtureCheck.wait("the host stops serving", seconds: 8) { app.orchestrators.session(FixtureData.studio) == nil }
                await FixtureCheck.wait("its screens leave the stack", seconds: 8) {
                    !app.navigator.orchestratorPath.contains { $0.isOrchestrator } && app.navigator.padOrchestratorHost == nil && transitionsSettled()
                }
                TriggerFlowCheck.check(TriggerFlowCheck.element(test.title, prefix: true) == nil, "no Work is left behind")
            }, frameWidth: UIDevice.current.userInterfaceIdiom == .pad ? 760 : nil),
            // iPad: a record opened in a narrow window and closed in a wide one is gone when it is narrow again.
            FixtureScreen(name: "orchestrator-record-resized", hosts: [shortHost], tab: .projects, prepare: { app in
                guard UIDevice.current.userInterfaceIdiom == .pad else { return }
                let navigator = app.navigator
                @MainActor func resize(_ width: CGFloat, _ layout: MobileNavigator.Layout) async {
                    FixtureWindows.shared.frameWidth = width
                    await FixtureCheck.wait("the \(Int(width)) pt layout", seconds: 12) { navigator.layout == layout && transitionsSettled() }
                    try? await Task.sleep(for: .seconds(1))
                }
                await openLead(app, lead, last: closing.id)
                guard let client = app.orchestrators.session(FixtureData.studio)?.client else { FixtureCheck.fail("Missing Orchestrator client") }
                client.inspect(replay.id)
                await FixtureCheck.wait("the record is pushed", seconds: 8) { navigator.projectsPath.last == .projects(.orchestratorRecord(host: FixtureData.studio)) }
                await resize(1000, .pad)
                TriggerFlowCheck.check(navigator.padOrchestratorHost == FixtureData.studio && client.inspecting == replay.id, "the chat and its record came along")
                client.inspect(nil)
                navigator.openOverview()
                await resize(500, .phone)
                navigator.tab = .projects
                try? await Task.sleep(for: .seconds(1))
                TriggerFlowCheck.check(!navigator.projectsPath.contains(where: \.isOrchestrator), "nothing of it is left on the stack: \(navigator.projectsPath)")
            }, frameWidth: UIDevice.current.userInterfaceIdiom == .pad ? 500 : nil),
            FixtureScreen(name: "orchestrator-older-evidence", hosts: [pagedHost], tab: .projects, prepare: { app in
                await openLead(app, lead, last: closing.id)
                guard let client = app.orchestrators.session(FixtureData.studio)?.client else {
                    FixtureCheck.fail("Missing Orchestrator client")
                }
                let store = client.threadStore(for: lead.id)
                await FixtureCheck.wait("native history is ready", seconds: 8) { store.messages.last?.entryID == closing.id.uuidString }
                await store.loadOlder()
                await client.refresh()
                await press(anyOf: ["Evidence from Rowan"], prefix: true, "older evidence opens its own assignment") { inspecting(app, replay.id) }
                await waitForRecord(replay)
            }),
            // Evidence opened from the chat card and left again: the chat, its composer and the lead's name are as they were.
            FixtureScreen(name: "orchestrator-evidence-return", hosts: [shortHost], tab: .projects, prepare: { app in
                await openLead(app, lead, last: closing.id)
                await press(anyOf: ["Evidence from Rowan"], prefix: true, "pressed \"Evidence from Rowan\"") { inspecting(app, replay.id) }
                await FixtureCheck.wait("the card's record was fetched", seconds: 8) {
                    app.orchestrators.session(FixtureData.studio)?.client.inspection?.entries.last?.attemptID == replay.attemptID
                }
                await waitForRecord(replay)
                await press(anyOf: [lead.name, "Back", "Work"], "Back from the record to the chat", goingBack: true) { inspecting(app, nil) }
                await FixtureCheck.wait("the record closed", seconds: 8) { inspecting(app, nil) }
                await waitForChat(lead)
            }),
            // Chat → Work → record → Work → chat, ending on the chat.
            FixtureScreen(name: "orchestrator-work-return-chat", hosts: [shortHost], tab: .projects, prepare: { app in
                await listAndBack(app)
                // With the inspector beside the chat the composer never left; otherwise the list is a screen over it.
                if TriggerFlowCheck.element("Message to agent") == nil {
                    await press(anyOf: [lead.name, "Back"], "Back from Work to the chat", goingBack: true) { TriggerFlowCheck.element("Message to agent") != nil }
                }
                await waitForChat(lead)
                TriggerFlowCheck.check(inspecting(app, nil), "no record is open on the chat")
            }),
            // The same flow stopped on the intermediate Work list, for its screenshot.
            FixtureScreen(name: "orchestrator-work-return-list", hosts: [shortHost], tab: .projects, prepare: { app in
                await listAndBack(app)
            }),
            // Thirty assignments: running, reported, queued, waiting, failed, verified, stopping, stopped and unconfirmed.
            FixtureScreen(name: "orchestrator-busy-work", hosts: [busyHost], tab: .projects, prepare: { app in
                await openLead(app, busyLead, last: busyClosing.id)
                TriggerFlowCheck.check(app.orchestrators.session(FixtureData.studio)?.client.thread?.assignments.count == 30, "thirty assignments were read")
                await showWork(running.title)
                for assignment in [running, assignments[1], assignments[4], finished, assignments[6], assignments[7], assignments[8]] {
                    await FixtureCheck.wait("\(assignment.title) is listed", seconds: 8) {
                        TriggerFlowCheck.element(assignment.title, prefix: true) != nil
                    }
                }
            }),
            // The assignment waiting for an unavailable model: its row says why, and its record names the model.
            FixtureScreen(name: "orchestrator-busy-unavailable-model", hosts: [busyHost], tab: .projects, prepare: { app in
                await openLead(app, busyLead, last: busyClosing.id)
                await showWork(stuck.title)
                await press(anyOf: [stuck.title], prefix: true, "pressed \"\(stuck.title)\"") { inspecting(app, stuck.id) }
                await FixtureCheck.wait("the waiting record is open", seconds: 8) {
                    app.orchestrators.session(FixtureData.studio)?.client.inspecting == stuck.id
                        && TriggerFlowCheck.element(waitDetail, prefix: true) != nil
                }
                TriggerFlowCheck.check(TriggerFlowCheck.element("Tobias · waiting · \(unavailable)") != nil, "the record names the unavailable model")
            }),
            // Search narrows thirty rows to the one whose model is unavailable.
            FixtureScreen(name: "orchestrator-busy-search", hosts: [busyHost], tab: .projects, prepare: { app in
                await openLead(app, busyLead, last: busyClosing.id)
                await showWork(running.title)
                await FixtureCheck.wait("type in the rendered search field", seconds: 8) {
                    enter("unavailable", intoFieldNamed: OrchestratorWork.searchPrompt)
                }
                await FixtureCheck.wait("search leaves only the waiting row", seconds: 8) {
                    TriggerFlowCheck.element(stuck.title, prefix: true) != nil && TriggerFlowCheck.element(running.title, prefix: true) == nil
                }
            })
        ]
    }()
}
