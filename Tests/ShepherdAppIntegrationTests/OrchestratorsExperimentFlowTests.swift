import AppKit
import SwiftUI
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// Settings ▸ Experiments ▸ Orchestrators, pressed through accessibility on a real scratch host that has the switch. The row stands
/// where Projects was, the switch is the host's (its capability list, changed over its settings request), and an old Projects
/// preference of this Mac never brings Projects back. Off removes the sidebar section and the open page; on reopens nothing.
@Suite("Orchestrators experiment", .mainActorExclusive)
@MainActor
struct OrchestratorsExperimentFlowTests {
    /// The sidebar section and the Experiments list, both reading the view model as the app's windows do.
    private struct Surfaces: View {
        let vm: ShepherdViewModel

        var body: some View {
            HStack(alignment: .top) {
                OrchestratorSidebarSection(vm: vm).frame(width: 230)
                ExperimentsSettings(model: vm.suggestions, instructions: vm.instructions, settings: vm.settings,
                                    showsProjects: vm.legacyProjectsServed, orchestrators: vm.orchestratorsExperimentRow,
                                    openInstructions: {})
            }
        }
    }

    @Test func theSwitchIsTheHostsAndRemovesAndRestoresTheSidebarInPlaceOfProjects() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]) {
            await completingScenario { try await Self.pressTheSwitch() }
        }
        expectScenarioCompleted(result)
    }

    private static func switchNode(_ window: OffscreenWindow, _ label: String) -> AccessibilityNode? {
        window.elements().first { $0.label == label && ($0.role == "AXCheckBox" || $0.role == "AXSwitch") }
    }

    private static func pressTheSwitch() async throws {
        AccessibilityNode.enable()
        try StubPi.installAsEngine()
        // A host with the switch, on to begin with; this Mac's old Projects preference is on too.
        let app = try AppHarness(orchestrators: true)
        defer { app.stop() }
        app.settings.projectsEnabled = true
        let vm = try await app.start()
        let window = OffscreenWindow(size: CGSize(width: 1010, height: 730), dark: true, Surfaces(vm: vm))
        func capture(_ name: String) throws {
            guard let dir = ProcessInfo.processInfo.environment["SHEPHERD_PREVIEW_DIR"] else { return }
            let host = window.host
            window.layout()
            let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("experiment-\(name).png"))
        }
        defer { window.close() }

        // On: the Orchestrators row is where Projects was, with no Projects row, whatever the old preference says.
        try await eventuallyOnMain("the Orchestrators switch to attach") { switchNode(window, "Orchestrators") != nil }
        #expect(switchNode(window, "Projects") == nil, "an updated host has no Projects row")
        #expect(vm.orchestratorsAvailable && !vm.projectsEnabled && !vm.legacyProjectsServed)
        #expect(window.controls().contains { $0.label == "New Orchestrator" }, "the sidebar section is drawn")
        let control = try #require(window.controls().first { $0.label == "Orchestrators" && $0.role == switchNode(window, "Orchestrators")?.role })
        #expect(ControlPress.undersized([control], minimum: .desktop).isEmpty, "the Orchestrators switch is \(control)")

        try capture("on")
        // Refusing an active turn must leave the same team available to stop.
        try window.press("New Orchestrator")
        let lead = try #require(vm.orchestrators?.client)
        lead.draft = "stall"
        await lead.send()
        try window.press("Orchestrators", role: #require(switchNode(window, "Orchestrators")?.role))
        let refusal = "Stop active Orchestrator work before turning this off."
        try await eventuallyOnMain("the switch request to finish") {
            vm.orchestratorsSwitch.problem != nil || !vm.orchestratorsAvailable
        }
        try #require(vm.orchestratorsSwitch.problem == refusal)
        try await eventuallyOnMain("the host's Stop instruction", timeout: .seconds(5)) {
            window.elements().contains { [$0.value, $0.label, $0.help].compactMap { $0 }.contains(refusal) }
        }
        #expect(vm.orchestratorsExperimentRow?.isOn == true && vm.orchestratorsExperimentRow?.canChange == true)
        try capture("refused")
        lead.draft = "Stop"
        await lead.send()
        try await eventuallyAsync("the lead to stop") { await app.server.hostUpdateIsIdle() }
        #expect(lead.thread?.leads.first?.stopped == true)

        // A conversation open, then off: the host stops serving, the sidebar and the page go, and nothing is a Projects page.
        #expect(vm.destination == .project && vm.shownDestination == .project)
        try window.press("Orchestrators", role: #require(switchNode(window, "Orchestrators")?.role))
        try await eventuallyOnMain("Orchestrators to turn off") { !vm.orchestratorsAvailable }
        try await eventuallyOnMain("the sidebar section to go") {
            window.layout()
            return !window.controls().contains { $0.label == "New Orchestrator" }
        }
        #expect(vm.destination == nil && vm.shownDestination != .project, "the open page closed")
        #expect(vm.orchestrators == nil && !vm.projectsEnabled && switchNode(window, "Projects") == nil,
                "off never falls back to Projects, even with the old preference on")
        #expect(app.settings.projectsEnabled, "the old preference is left as it was")
        try await eventuallyOnMain("switch is ready again") { vm.orchestratorsExperimentRow?.canChange == true }
        window.host.appearance = NSAppearance(named: .aqua)
        try capture("off")
        let row = try #require(vm.orchestratorsExperimentRow, "the host still has the switch")
        #expect(!row.isOn && row.canChange, "the row reads off and can be turned on again")
        #expect(vm.orchestratorsSwitch.problem == nil && vm.orchestratorsSwitch.target == nil)

        // On again: the section returns, and nothing reopens itself.
        try window.press("Orchestrators", role: #require(switchNode(window, "Orchestrators")?.role))
        try await eventuallyOnMain("Orchestrators to turn back on") { vm.orchestratorsAvailable }
        try await eventuallyOnMain("the sidebar section to return") {
            window.layout()
            return window.controls().contains { $0.label == "New Orchestrator" }
        }
        #expect(vm.destination == nil && vm.shownDestination != .project, "turning it on reopened a page")
        #expect(!vm.projectsEnabled && switchNode(window, "Projects") == nil)
    }
}
