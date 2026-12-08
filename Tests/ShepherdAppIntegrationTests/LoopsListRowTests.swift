import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp

/// A Loops list row, drawn in a real window and read through its accessibility tree: what the
/// Automations table's row said must still show. A trigger's problem ("Paused · Its tracker
/// source failed: …") sits under the name in place of where it runs, and VoiceOver reads both.
/// SwiftUI draws the tree only for a process an assistive client is attached to, so each
/// scenario runs in its own process.
@Suite("Loops list row", .integrationTimeLimit)
struct LoopsListRowTests {
    @Test func aPausedTriggersReasonShowsUnderTheName() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.showing(reason: "Its tracker source failed: the server isn't running. Fix it, then resume.") }
        }
    }

    @Test func aFailingMetricsPauseShowsUnderTheName() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.showing(reason: "Its metric failed 3 readings in a row: exit 1. Fix it, then resume.") }
        }
    }

    @Test func withoutAProblemTheRowSaysWhereItRuns() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.showing(reason: nil) }
        }
    }

    // MARK: Scenarios

    @MainActor
    private static func showing(reason: String?) async throws {
        AccessibilityNode.enable()
        let loop = Automation(name: "Bug triage", prompt: "p", cwd: "/tmp", enabled: true,
                              loop: LoopSpec(goal: "No open bugs older than a week", placement: .auto))
        let key = AutomationKey(host: PageHost.localID, automation: loop.id)
        let host = AutomationHost(id: PageHost.localID, name: PageHost.localName, connected: true, manageable: true,
                                  state: ShepherdState(automations: [loop]), triggers: true)
        let status = reason.map { AutomationTriggerStatus(state: .paused, reason: $0) } ?? AutomationTriggerStatus(state: .active)
        let model = AutomationsPageModel.make(hosts: [host], runs: [key: []], selection: nil, filter: "", triggers: [key: status])
        let row = try #require(model.rows.first)
        let note = reason.map { "Paused · " + $0 }
        #expect(row.note == note)

        let window = OffscreenWindow(size: CGSize(width: 900, height: 120), dark: true,
                                     LoopTableRowView(row: row, actions: AutomationsPageActions(
                                        setFilter: { _ in }, select: { _ in }, setEnabled: { _, _ in }, run: { _ in }, stop: { _ in },
                                        openThread: { _ in }, delete: { _ in }, edit: { _ in }, create: {})))
        defer { window.close() }
        window.layout()
        let nodes = AccessibilityNode.all(under: window.host)
        let texts = nodes.compactMap { [$0.label, $0.value].compactMap { $0 }.first { !$0.isEmpty } }
        // What shows under the name: the problem while there is one, else where it runs.
        if let note {
            #expect(texts.contains(note), "the reason shows under the name: \(texts)")
            #expect(!texts.contains("Auto"), "the reason takes the where-it-runs line: \(texts)")
        } else {
            #expect(texts.contains("Auto"), "where it runs shows under the name: \(texts)")
        }
        // VoiceOver reads the problem and where it runs on the row.
        let label = try #require(nodes.compactMap(\.label).first { $0.hasPrefix("Bug triage, on") }, "the row's button: \(texts)")
        #expect(label.contains("runs on Auto"))
        if let note { #expect(label.contains(note), "VoiceOver reads the reason: \(label)") }
    }
}
