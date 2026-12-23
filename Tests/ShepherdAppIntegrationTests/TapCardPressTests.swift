import AppKit
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing

/// A card that opens on a tap gesture takes VoiceOver's press too. Its own process, as
/// `ControlPressTests`: attaching to SwiftUI's accessibility tree is process-wide.
@Suite("Tap card press", .integrationTimeLimit)
struct TapCardPressTests {
    @Test func pressingADesignSystemCardOpensIt() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.pressing() }
        }
    }

    @MainActor
    static func pressing() async throws {
        AccessibilityNode.enable()
        var opened = 0
        let window = OffscreenWindow(size: CGSize(width: 400, height: 200), dark: true,
                                     SHDesignSystemCard(name: "Acme", count: "3 designs", action: { opened += 1 }).padding(20))
        defer { window.close() }
        try window.press("Acme, 3 designs")
        #expect(opened == 1)
    }
}
