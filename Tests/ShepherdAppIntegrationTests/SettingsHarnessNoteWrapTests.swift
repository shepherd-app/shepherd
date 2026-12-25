import AppKit
import ShepherdProtocol
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// A harness's notes carry its warnings and costs, so one too long for its line wraps rather than cuts off.
@Suite("A harness page's notes are read whole", .mainActorExclusive)
@MainActor
struct SettingsHarnessNoteWrapTests {
    @Test func aLongNoteWrapsAtALargerTextSize() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) { await completingScenario { await Self.wrapping() } }
        expectScenarioCompleted(result)
    }

    private static func wrapping() async {
        AccessibilityNode.enable()
        ThemeStore.shared.textScale = 1.3
        let settings = AppSettings(store: ScratchDefaults())
        let window = OffscreenWindow(size: CGSize(width: 500, height: 700), dark: false,
                                     HarnessOptionGroups(settings: settings, harness: "codex", groups: [.behavior]).frame(width: 500))
        defer { window.close() }
        window.layout()
        let note = HarnessSettings.setting("codex", HarnessSettings.Option.webAccess)?.subtitle
        let frame = window.elements().first { $0.value == note }?.frame
        let oneLine = SHTextStyle.caption.size * 1.3 * 2
        #expect((frame?.height ?? 0) > oneLine, "the warning takes a second line: \(String(describing: frame))")
    }
}
