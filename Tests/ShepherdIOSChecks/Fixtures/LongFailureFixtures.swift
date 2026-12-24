import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// A failed call whose reason is a sentence, its line opened: the reason truncates, and the thread stays the screen's width.
extension FixtureCatalog {
    static var longFailure: [FixtureScreen] {
        typealias F = FixtureData
        let failed = F.tool("c2", "bash", args: #"{"command":"make soak"}"#,
                            output: "The long soak of the fictional staging deployment stopped before it could write its report to disk",
                            error: true, at: 2_000)
        let snapshot = ThreadFixtures.rpc(F.snapshot([F.user("c1", "Run the soak.", at: 0), failed,
                                                      F.assistant("c3", "The soak failed.", at: 4_000)]))
        let line = nativeActivityBurst([NativeActivityCall(failed)]).label
        return [FixtureScreen(name: "thread-long-failure", hosts: ThreadFixtures.hosts(preview: snapshot),
                              routes: [.thread(F.ref(F.preview))], prepare: { _ in
            SidebarAutomationsCheck.enableAccessibility()
            @MainActor func shows(_ text: String) -> Bool { SidebarAutomationsCheck.all.contains { $0.accessibilityLabel?.contains(text) == true } }
            await FixturePress.press(anyOf: ["Worked for"], prefix: true, "the finished turn opens") { shows(line) }
            await FixturePress.press(anyOf: [line], prefix: true, "the failed line opens") { shows("make soak") }
            let width = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.bounds.width ?? 0
            let widest = SidebarAutomationsCheck.all.map(\.accessibilityFrame.maxX).max() ?? 0
            FixtureCheck.check(width > 0 && widest <= width + 1, "the opened failed row stays on screen (\(widest) of \(width) pt)")
        })]
    }
}
