import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

/// WorkedFor boards: a finished turn's work folded under "Worked for 6m 21s" above its reply, and the same fold opened, drawn by
/// the thread's own turn view over `nativeTurnPresentation` of pi's messages.
extension ThreadPreviewTests {
    @Test(arguments: [false, true])
    func threadWorkedFor(open: Bool) async throws {
        let t = ActivityThreads.now - 400_000
        let prompt = "Remove the visible speaker labels, and make tool rows show something useful, like a command or a path, instead of just “complete”."
        let messages = [
            ActivityThreads.assistant("a1", "I’ll remove the speaker labels first, then make tool rows show a command or path preview.",
                                      thinking: "The labels come from `ThreadSpeaker` in the desktop view.", seconds: 4, at: t + 5_000),
            ActivityThreads.tool("r1", "read", ["path": "DesktopNativeThreadView.swift"], output: "import SwiftUI", start: t + 9_000, end: t + 9_300),
            ActivityThreads.edit("e1", "DesktopNativeThreadView.swift", added: 58, removed: 41, at: t + 40_000),
            ActivityThreads.edit("e2", "ToolRowPreview.swift", added: 31, removed: 0, at: t + 90_000),
            ActivityThreads.assistant("a2", "The labels are gone and rows read their arguments. Running the focused test and a Mac build.", at: t + 200_000),
            ActivityThreads.tool("b1", "bash", ["command": "swift test --filter NativePresentation"],
                                 output: "Test run with 1 test in 1 suite passed after 0.1 seconds.", start: t + 210_000, end: t + 228_000),
            ActivityThreads.tool("b2", "bash", ["command": "scripts/build.py --dev"], output: "Build complete!", start: t + 230_000, end: t + 375_000),
            ActivityThreads.assistant("a3", "Removed the visible speaker labels and the desktop gutter. Your messages keep their own fill, so the two sides still read apart.\n\nThe focused regression test and the Mac dev build pass. Slash commands and image drops are next.", at: t + 381_000),
        ]
        let turn = nativeTurnPresentation(messages, live: false)
        #expect(turn.workFold(live: false) != nil)
        let size = CGSize(width: 1000, height: open ? 720 : 420)
        try await Preview.render("thread-worked-for-\(open ? "open" : "closed")", size: size) {
            VStack(alignment: .leading, spacing: AppLayout.turnItemSpacing) {
                UserTurn(bubbles: [UserTurn.Bubble(text: prompt, images: 0, caption: nil, pending: false)])
                AgentTurn(presentation: turn, live: false, startedAt: t, workOpen: open)
                Spacer(minLength: 0)
            }
            .frame(width: 720, alignment: .leading)
            .padding(32)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.sh.bgWindow)
        }
    }
}
