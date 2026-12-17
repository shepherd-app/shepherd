import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Settings ▸ Experiments ▸ Orchestrators, operated the way a person does: the switch on a host that has it (off, so neither
/// Projects nor Orchestrators are offered), on, refused while an engineer is working, Stop, off, and on again with the conversation
/// where it was. The host answers from one state (`OrchestratorSwitchState`) and announces capability changes without reconnecting.
@MainActor
enum OrchestratorSwitchFixtures {
    static let refusal = "Stop active Orchestrator work before turning this off."

    /// The host's side: the switch, and whether an engineer is working. Read and written from the host's connection threads.
    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        private var active = true
        private var refused = 0
        var enabled: Bool { lock.withLock { on } }
        var working: Bool { lock.withLock { active } }
        var refusals: Int { lock.withLock { refused } }
        func set(enabled: Bool) { lock.withLock { on = enabled } }
        func stop() { lock.withLock { active = false } }
        func refuse() { lock.withLock { refused += 1 } }
        func reset() { lock.withLock { (on, active, refused) = (false, true, 0) } }
    }

    static let screens: [FixtureScreen] = {
        let state = State()
        let owner = FixtureData.studio
        let rowan = OrchestratorEngineer(name: "Rowan", expertise: "Notification delivery")
        let group = OrchestratorInitiative(title: "Notifications")
        let work = OrchestratorAssignment(engineerID: rowan.id, initiativeID: group.id, spaceID: .init(),
            title: "Ignore replayed notifications", phase: .running, detail: "Replaying the reconnect case")
        let leadID = OrchestratorID()
        let reply = OrchestratorEntry(kind: .lead, text: "Rowan is replaying the reconnect case. I will report when it is checked.")
        let request = OrchestratorEntry(kind: .person, text: "Why did I get the same notification twice?")

        @Sendable func summary() -> OrchestratorSummary {
            OrchestratorSummary(id: leadID, name: "Atlas delivery", revision: state.working ? 3 : 4, working: state.working ? 1 : 0)
        }
        @Sendable func result() -> OrchestratorResult {
            var assignment = work
            if !state.working { assignment.phase = .stopped }
            return OrchestratorResult(leads: [summary()], engineers: [rowan], initiatives: [group], assignments: [assignment],
                                      entries: [request, reply])
        }
        @Sendable func settings() -> HostSettings {
            var settings = FixtureData.hostSettings()
            settings.orchestratorsEnabled = state.enabled
            return settings
        }

        var host = FixtureHostData(id: owner, name: "Studio", state: ShepherdState())
        // An updated host with its switch off: the switch is offered, Orchestrators and legacy Projects are not.
        host.capabilities = host.defaultCapabilities
        let on = host.defaultCapabilities + [RemoteProtocol.orchestratorsCapability]
        let off = host.defaultCapabilities
        host.reply = { request in
            switch request {
            case .hostSettings(let id, .fetch):
                return .hostSettings(id: id, settings: settings())
            case .orchestrators(let id, let operation):
                guard state.enabled else {
                    return .error(id: id, code: "unsupported", message: "Orchestrators are off on this host.")
                }
                switch operation {
                case .list: return .orchestrators(id: id, result: .init(leads: [summary()]))
                case .read: return .orchestrators(id: id, result: result())
                case .history: return .orchestrators(id: id, result: .init(entries: [OrchestratorEntry(kind: .progress, text: work.detail, assignmentID: work.id)]))
                default: return nil
                }
            default: return nil
            }
        }
        host.accepts = { request in
            switch request {
            case .hostSettings(let id, .change(.orchestratorsEnabled(let turnOn))):
                // The host's own refusal: its words reach the page unchanged.
                if !turnOn && state.enabled && state.working {
                    state.refuse()
                    return .error(id: id, code: "settings_failed", message: refusal)
                }
                state.set(enabled: turnOn)
                FixtureHost.running(owner)?.push(capabilities: turnOn ? on : off)
                return .hostSettings(id: id, settings: settings())
            case .orchestrators(let id, .message(_, _, _, let text)) where text.lowercased() == "stop":
                state.stop()
                return .orchestrators(id: id, result: result())
            default: return nil
            }
        }

        return [
            FixtureScreen(name: "orchestrators-switch", hosts: [host], routes: [.settings(.experiments)], tab: .settings,
                          prepare: { app in
                SidebarAutomationsCheck.enableAccessibility()
                let store = SettingsStore.of(app.hosts)
                let label = "Orchestrators on Studio"
                @MainActor func pressSwitch() async {
                    // The capabilities push can arrive before the settings reply.
                    await FixtureCheck.wait("the switch to accept another press", seconds: 8) {
                        TriggerFlowCheck.element(label)?.accessibilityTraits.contains(.notEnabled) == false
                    }
                    await TriggerFlowCheck.press(label)
                }
                @MainActor func check(_ ok: Bool, _ what: String) { TriggerFlowCheck.check(ok, what) }
                @MainActor func served() -> Bool { app.hosts.host(owner)?.supports(RemoteProtocol.orchestratorsCapability) == true }
                @MainActor func checkEnabled() async {
                    await FixtureCheck.wait("the host to accept the switch", seconds: 8) { state.enabled }
                    await FixtureCheck.wait("the host to announce Orchestrators", seconds: 8) {
                        served() && app.orchestrators.entry == .orchestrators && app.orchestrators.session(owner) != nil
                    }
                    // The lead list normally refreshes only while its tab is open.
                    guard let client = app.orchestrators.session(owner)?.client else { FixtureCheck.fail("Missing client") }
                    await client.refresh()
                    check(client.leads.first?.id == leadID, "the host still serves the same lead")
                }

                // Off: the row stands where Projects was, and neither feature is offered.
                await FixtureCheck.wait("Experiments shows the Orchestrators switch", seconds: 12) { TriggerFlowCheck.element(label) != nil }
                check(TriggerFlowCheck.element("Projects on Studio") == nil, "Experiments has no Projects switch")
                check(TriggerFlowCheck.element("Manage a team of engineers in one conversation") != nil, "the row says what Orchestrators do")
                check(!served() && app.orchestrators.entry == .none && app.orchestrators.session(owner) == nil,
                      "with the switch off there is neither a Projects nor an Orchestrators entry")

                // On: the host announces it, and Orchestrators stand where Projects were.
                await pressSwitch()
                await checkEnabled()
                check(state.enabled && store.hostSettings.problem == nil, "the host turned Orchestrators on without a problem")

                // Refused while an engineer works: the host's words, and the switch stays on.
                await pressSwitch()
                await FixtureCheck.wait("the host's refusal", seconds: 12) { store.hostSettings.problem == refusal }
                await FixtureCheck.wait("the refusal on the page", seconds: 8) { TriggerFlowCheck.element(refusal, prefix: true) != nil }
                check(state.refusals == 1 && served() && state.enabled && app.orchestrators.entry == .orchestrators,
                      "refused: Orchestrators stay on and keep their entry")
                await FixtureCheck.wait("the settings read back as on", seconds: 8) {
                    store.hostSettings.settings(of: store.hosts[0])?.orchestratorsEnabled == true
                }

                // Stop through the lead, as a person does, then turn it off.
                app.orchestrators.select(leadID, host: owner)
                await app.orchestrators.session(owner)?.client.refresh()
                await FixtureCheck.wait("the lead's conversation", seconds: 8) {
                    app.orchestrators.session(owner)?.client.thread?.entries.last?.id == reply.id
                }
                if let client = app.orchestrators.session(owner)?.client {
                    client.draft = "stop"
                    await client.send()
                }
                await FixtureCheck.wait("the work to stop", seconds: 8) { !state.working }
                let unsent = "Check the retry path next."
                app.orchestrators.session(owner)?.client.draft = unsent
                await pressSwitch()
                await FixtureCheck.wait("the host to stop serving Orchestrators", seconds: 12) {
                    !served() && app.orchestrators.entry == .none && app.orchestrators.session(owner) == nil
                }
                check(!state.enabled && store.hostSettings.problem == nil, "after Stop the host turned Orchestrators off")

                // On again: the same lead and conversation come back.
                await pressSwitch()
                await checkEnabled()
                app.orchestrators.select(leadID, host: owner)
                await app.orchestrators.session(owner)?.client.refresh()
                check(app.orchestrators.session(owner)?.client.draft == unsent, "the unsent draft survives the switch")
                check(state.enabled && app.orchestrators.session(owner)?.client.thread?.entries.contains(where: { $0.id == reply.id }) == true,
                      "turned on again with the conversation intact")
            }, setup: { state.reset() }),
        ]
    }()
}
