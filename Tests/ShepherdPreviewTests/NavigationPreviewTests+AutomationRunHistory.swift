import AppKit
import Foundation
import ShepherdCore
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions
@testable import ShepherdSidebar

extension PreviewTests {
    @Test func automationStartupRecovery() async throws {
        let failed = Automation(name: "Nightly migrations dry run", prompt: "Run pending migrations against a copy of production.",
                                cwd: "/tmp/acme", trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=2;BYMINUTE=0")),
                                model: "kestrel:openai/gpt-6")
        let space = Space(name: "Automations", path: "/tmp/acme", hidden: true)
        let agent = Agent(id: AgentID(), name: "Check CI", spaceID: space.id, tabID: TabID(), status: .idle)
        let original = Agent(name: "Original attempt", spaceID: space.id, tabID: TabID(), status: .idle)
        let starting = Automation(name: "Check CI", prompt: "Check CI.", cwd: space.path, agentID: agent.id)
        let host = AutomationHost(id: PageHost.localID, name: PageHost.localName, connected: true, manageable: true,
                                  state: ShepherdState(spaces: [space], agents: [agent, original], automations: [failed, starting]), triggers: true)
        let key = AutomationKey(host: host.id, automation: failed.id)
        let now = Date().timeIntervalSince1970
        let reason = "Kestrel isn't signed in to OpenAI."
        let runs = [key: [AutomationRun(startedAt: now - 60, endedAt: now - 59, result: .failed, agentID: original.id, trigger: "Daily", failure: reason,
                                       startup: .init(phase: .failed, recovery: .signIn, engine: .kestrel))],
                    AutomationKey(host: host.id, automation: starting.id): [AutomationRun(startedAt: now, result: .running, agentID: agent.id,
                                                                                             startup: .init(phase: .pending, engine: .codex))]]
        let model = AutomationsPageModel.make(hosts: [host], runs: runs, selection: key, filter: "")
        #expect(model.detail?.uncertainRun?.agent?.agent == original.id)
        #expect(model.detail?.startupIssue?.message.contains(reason) == true)
        #expect(model.detail?.startupIssue?.settingsEngine == .kestrel)
        #expect(model.detail?.canRun == true && model.detail?.canEdit == true)
        try await Preview.render("automation-startup-recovery", size: CGSize(width: 1440 - AppLayout.sidebarDefaultWidth, height: 848)) {
            AutomationsPage(model: model, actions: Self.noAutomationActions)
        }
    }

    @Test func automationStartupRecoveryLoop() async throws {
        let automation = Automation(name: "Checkout latency", prompt: "Reduce latency", cwd: "/tmp/acme",
                                    loop: LoopSpec(goal: "Reduce checkout latency"))
        let key = AutomationKey(host: PageHost.localID, automation: automation.id)
        let step = LoopStepRecord(step: .suggest, agentID: AgentID(), state: .failed, startedAt: 100, endedAt: 120,
                                  failure: "Harness timed out.", startup: .init(phase: .failed, delivery: .uncertain))
        let cycle = LoopCycle(number: 8, startedAt: 100, phase: .suggesting, steps: [step])
        let model = try #require(LoopPageModel.make(key: key, automation: automation, record: LoopRecord(cycles: [cycle]),
                                                    runCount: 1, canEdit: true, canRun: false, paused: nil, hostName: nil))
        let host = AutomationHost(id: key.host, name: "Studio", connected: true, manageable: true, state: ShepherdState(automations: [automation]))
        let legacy = AutomationRun(startedAt: 50, endedAt: 60, result: .failed)
        let page = AutomationsPageModel.make(hosts: [host], runs: [key: [legacy]], selection: key, filter: "")
        #expect(page.detail == nil && page.loopRuns?.runs.first?.word == "failed")
        #expect(model.steps.first?.retryAfterConfirmation == true)
        #expect(model.deliveryHistory.first?.agent == step.agentID)
        try await Preview.render("loop-uncertain", size: CGSize(width: 1440 - AppLayout.sidebarDefaultWidth, height: 848)) {
            LoopPage(model: model, runs: nil, tab: .constant(.cycle), actions: LoopPageActions())
        }
        try await Preview.render("loop-uncertain-history", size: CGSize(width: 1440 - AppLayout.sidebarDefaultWidth, height: 848)) {
            LoopPage(model: model, runs: page.loopRuns, tab: .constant(.runs), actions: LoopPageActions())
        }
    }

    /// A host whose run history file can't be read says which file and how to fix it, where the runs would be.
    @Test func automationsPageDamagedRunHistory() async throws {
        let automation = Automation(name: "Check the build", prompt: "Check build status.", cwd: "/tmp/acme")
        let key = AutomationKey(host: PageHost.localID, automation: automation.id)
        let host = AutomationHost(id: PageHost.localID, name: PageHost.localName, connected: true, manageable: true,
                                  state: ShepherdState(automations: [automation]), triggers: true)
        let root = try makeScratchDirectory("acme")
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("automation-runs.json")
        try Data("{".utf8).write(to: url)
        let problem = try #require(AutomationRunLog(url: url).problem)
        let model = AutomationsPageModel.make(hosts: [host], runs: [:], selection: key, filter: "", runProblems: [key: problem])
        #expect(model.detail?.banner?.message == problem)
        try await Preview.render("page-automations-damaged-run-history",
                                 size: CGSize(width: 1440 - AppLayout.sidebarDefaultWidth, height: 848)) {
            AutomationsPage(model: model, actions: Self.noAutomationActions)
        }
    }
}
