import AppKit
import ShepherdTestSupport
import SwiftUI
import Testing
@testable import ShepherdApp
@testable import TerminalSurfaceKit

/// The terminal draws with Metal, so VoiceOver reads only what its surface says of itself. The
/// accessibility tree is process-wide, so the scenario runs in its own process.
@Suite("Terminal accessibility", .mainActorExclusive)
@MainActor
struct TerminalAccessibilityTests {
    @Test func theShownSurfaceIsATextAreaWithItsNameAndRows() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await TerminalAccessibilityTests.readingTheSurface() }
        }
    }

    static func readingTheSurface() async throws {
        AccessibilityNode.enable()
        let model = TerminalSurfaceModel()
        model.accessibilityLabel = RemotePaneSession.spokenName(hostName: "build-01", isLocalHost: false)
        let window = OffscreenWindow(size: CGSize(width: 800, height: 400))
        defer { window.close() }
        window.show(TerminalSurfaceView(model: model, isFocused: false))
        model.feed(Data("hello from the shell".utf8))

        func terminal() -> AccessibilityNode? {
            window.layout()
            return AccessibilityNode.all(under: window.host).first { $0.role == "AXTextArea" }
        }
        try await eventuallyOnMain("the surface's rows") { terminal()?.value?.contains("hello from the shell") == true }
        #expect(terminal()?.label == "Terminal on build-01", "a name given before the view exists")

        model.setRenderingActive(false)
        try await eventuallyOnMain("the hidden surface to leave the tree") { terminal() == nil }
        model.setRenderingActive(true)
        try await eventuallyOnMain("the surface back") { terminal() != nil }

        model.accessibilityLabel = RemotePaneSession.spokenName(hostName: "studio", isLocalHost: false)
        #expect(terminal()?.label == "Terminal on studio")
        #expect(RemotePaneSession.spokenName(hostName: "studio", isLocalHost: true) == "Terminal")
    }
}
