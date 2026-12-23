import AppKit
import ShepherdRemote
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp
@testable import ShepherdUI

@Suite("Thread link preview", .integrationTimeLimit)
struct ThreadLinkPeekTests {
    @Test func bothActionsAreAboveTheLastChipAndOpenDismissesThePreview() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.lastReply() }
        }
    }

    @MainActor private static func lastReply() async throws {
        AccessibilityNode.enable()
        let link = SHThreadLink(id: UUID().uuidString.lowercased(), title: "Pick a retention window", state: .running,
                                location: "This Mac", project: "orders-db")
        var opened: String?
        let links = SHThreadLinks([link]) { opened = $0 }
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        links.copy = { clipboard.setString($0, forType: .string) }
        var snapshot = ComposerThread.snapshot(messages: 12, commands: [])
        snapshot.messages[11].blocks = [.init(kind: .text, text: "Before merging, check \(link.markdown).")]
        let host = QueueFixture(snapshot)
        let store = NativeThreadStore()
        let window = OffscreenWindow(size: CGSize(width: 480, height: 500), dark: true,
            ThreadView(store: store, active: true, isFocused: false, request: { host.answer($0) }, commandKey: "peek")
                .environment(\.shThreadLinks, links)
                .environment(\.shThreadLinkPeekOpen, link.id)
                .environment(\._accessibilityReduceMotion, true))
        defer { store.stop(); window.close() }
        try await eventuallyOnMain("the last chip and its preview to draw") {
            store.ready && window.element("Copy link") != nil
        }
        let chip = try #require(window.controls().first { $0.label?.hasPrefix(link.title + ",") == true })
        let copy = try window.press("Copy link")
        try await eventuallyOnMain("copy confirmation") { window.element("Copied") != nil }
        #expect(clipboard.string(forType: .string) == link.markdown)
        let open = try window.press("Open thread")
        for control in [copy, open] {
            #expect(window.window.frame.contains(control.frame))
            #expect(control.frame.minY > chip.frame.maxY, "AppKit screen coordinates increase upwards")
        }
        try await eventuallyOnMain("opening the target dismisses its preview") {
            opened == link.id && window.element("Open thread") == nil
        }
    }
}
