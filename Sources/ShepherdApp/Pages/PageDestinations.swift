import AppKit
import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdRemote
import ShepherdSidebar

/// The Automations page in the main column: its model from the view model, every host's runs
/// read again as runs start, settle or end, and the editor.
struct AutomationsDestination: View {
    var vm: ShepherdViewModel
    var chrome = PageHeaderChrome()
    @State private var editor: AutomationEditorTarget?

    var body: some View {
        let _ = SHRenderProbe.tick("page.automations")
        // The page's times ("6h ago", "tomorrow 09:00", "Working, 4m") move on by themselves: nothing else redraws an idle page.
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            // A Goal loop opens on its own page; the list stays mounted beneath nothing else.
            if let key = vm.loopPage, let page = loopPageModel(key) {
                LoopPage(model: page, runs: loopRuns(key), tab: Binding(get: { vm.loopPageTab }, set: { vm.loopPageTab = $0 }),
                         actions: loopActions(key), chrome: chrome)
                    .id(key)
                    .task(id: key) { await vm.loadLoop(key) }
            } else {
                AutomationsPage(model: vm.automationsPage, actions: actions, chrome: chrome)
            }
        }
            .task(id: vm.automationRunsSignature) { await vm.loadAutomationPageRuns() }
            // Every Goal loop and the digest.
            .task { await vm.loadLoops() }
            .sheet(item: Binding(get: { vm.loopPickRequest.map(LoopPickTarget.init) }, set: { vm.loopPickRequest = $0?.key })) { target in
                LoopPickSheet(vm: vm, key: target.key) { vm.loopPickRequest = nil }
                    .dialogSheetFrame()
            }
            .onAppear {
                vm.refreshAutomationTriggers()
                takeEditRequest()
            }
            // A sidebar row's Edit…, whether the page was open already or not.
            .onChange(of: vm.automationEditRequest) { takeEditRequest() }
            // A host's trigger status, now and every 30 s while the page is on screen.
            .task { await vm.watchRemoteAutomationTriggers() }
            .sheet(item: $editor) { target in
                AutomationEditorSheet(vm: vm, target: target) { editor = nil }
                    .dialogSheetFrame()
            }
    }

    private func takeEditRequest() {
        guard let key = vm.automationEditRequest else { return }
        vm.automationEditRequest = nil
        editor = .edit(key)
    }

    private var actions: AutomationsPageActions {
        AutomationsPageActions(
            setFilter: { vm.automationsPageFilter = $0 },
            select: { vm.automationsPageSelection = $0 },
            setEnabled: { vm.setAutomationEnabled($0, $1) },
            run: { vm.runAutomation($0) },
            stop: { vm.stopAutomation($0) },
            openThread: { vm.openThread($0) },
            delete: { vm.deleteAutomation($0) },
            edit: { editor = .edit($0) },
            create: { editor = .new },
            pause: { vm.pauseAutomationTrigger($0) },
            resume: { vm.resumeAutomationTrigger($0) },
            runEvent: { vm.runPendingAutomationEvent($0, eventID: $1) },
            dismissEvent: { vm.dismissAutomationEvent($0, eventID: $1) },
            setAllPaused: { vm.setAllAutomationTriggersPaused(host: $0, $1) },
            openURL: { NSWorkspace.shared.open($0) },
            openLoop: { vm.openLoop($0) },
            pick: { vm.loopPickRequest = $0 },
            harnessSettings: openHarnessSettings)
    }

    private func openHarnessSettings(_ key: AutomationKey, _ engine: AgentEngine) {
        vm.openHarnessSettings(engine, hostID: key.host == PageHost.localID ? nil : key.host)
    }

    // MARK: Loops

    private func loopPageModel(_ key: AutomationKey) -> LoopPageModel? {
        guard let automation = vm.savedAutomation(key) else { return nil }
        let row = vm.automationsPage.rows.first { $0.key == key }
        let hostName = key.host == PageHost.localID ? nil : vm.automationHosts.first { $0.id == key.host }?.name
        let status = vm.automationTriggersByKey[key]
        let agents = Set(vm.automationHosts.first { $0.id == key.host }?.state.agents.map(\.id) ?? [])
        return LoopPageModel.make(key: key, automation: automation, record: vm.loopRecords[key]?.verifyingThreads(agents),
                                  runCount: vm.automationRunsByKey[key]?.count ?? 0, canEdit: row?.canEdit ?? false,
                                  canRun: row?.canRun ?? false, paused: status.map { $0.state == .paused }, hostName: hostName,
                                  sources: status?.sources ?? [])
    }

    /// The loop's runs as the Automations detail lists them: each step thread, newest first.
    private func loopRuns(_ key: AutomationKey) -> AutomationsPageDetail? {
        let detail = AutomationsPageModel.make(hosts: vm.automationHosts, runs: vm.automationRunsByKey, selection: key, filter: "",
                                  triggers: vm.automationTriggersByKey, allPaused: vm.automationTriggersAllPaused,
                                  runProblems: vm.automationRunProblems, names: ModelNames.shared.lookup).loopRuns
        return detail?.key == key ? detail : nil
    }

    private func loopActions(_ key: AutomationKey) -> LoopPageActions {
        LoopPageActions(
            edit: { editor = .edit(key) },
            run: { vm.runAutomation(key) },
            pause: { vm.pauseAutomationTrigger(key) },
            resume: { vm.resumeAutomationTrigger(key) },
            openThread: { agent in vm.openThread(FleetRef(host: key.host, agent: agent)) },
            openRun: { vm.openThread($0) },
            openURL: { NSWorkspace.shared.open($0) },
            pick: { vm.loopPickRequest = key },
            send: { vm.performLoopControl(key, $0) },
            olderEntries: { Task { await vm.loadOlderJournal(key) } },
            harnessSettings: { openHarnessSettings(key, $0) })
    }
}

/// The pick sheet's item.
struct LoopPickTarget: Identifiable {
    let key: AutomationKey
    var id: AutomationKey { key }
}
