import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

@MainActor
enum OrchestratorFixtures {
    // The simulator resolves the host and the screen separately. Both need the same entry IDs.
    static let screens: [FixtureScreen] = {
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
                .init(kind: .lead, text: "Rowan found the cause. Reconnecting replays the last delivery, and the phone treats it as a new one."),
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
                let entry = work == replay.id ? evidence : progress
                return .orchestrators(id: id, result: .init(entries: [entry]))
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
}
