import Foundation
import ShepherdRemote
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp

extension ThreadPreviewTests {
    /// The slash menu's rows as the SlashMenu board draws them, with a long name and a prompt.
    static let slashCommands = [
        SHSlashCommand(name: "review", description: "Open the review pane on working-tree changes"),
        SHSlashCommand(name: "resume", description: "Pick a previous session to continue", arguments: "[session]"),
        SHSlashCommand(name: "reload", description: "Reload extensions, skills and prompt templates"),
        SHSlashCommand(name: "release-notes", description: "Draft release notes from commits since the last tag", arguments: "[tag]", tag: "prompt"),
    ]

    /// The SlashMenu board at the app's sizes: the slash menu over an 820pt composer card (typed "/s", a long name, a
    /// prompt, the highlighted row's ⏎).
    func composerMenus() async throws {
        let column: CGFloat = 820
        let size = CGSize(width: 924, height: 1110)
        let commands = [
            SHSlashCommand(name: "shepherd-subagents-fleet", description: "Run a fleet of subagents over the plan's steps and gather their results",
                           arguments: "[plan]", tag: "skill"),
            SHSlashCommand(name: "shepherd-subagents", description: "Spawn a subagent for one task"),
            SHSlashCommand(name: "ship-it", description: "Commit, push and open a pull request for the working tree", tag: "prompt"),
            SHSlashCommand(name: "summarize-session", description: "Write a summary of this session into NOTES.md", tag: "prompt"),
        ]
        func card(_ draft: String) -> some View {
            SHComposer(isFocused: true) {
                Text(draft).font(.sh(.body)).foregroundStyle(Color.sh.textPrimary).frame(maxWidth: .infinity, alignment: .leading)
            } controls: {
                Button {} label: { SHModelSettingsLabel(model: "claude-opus-4-8-thinking-max", thinking: "Max") }.buttonStyle(.shComposerChip())
                Spacer(minLength: 8)
                SHComposerActionButton(.send, enabled: true) {}
            }
        }
        try await Preview.render("composer-menus", size: size) {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: AppLayout.menuGap) {
                    SHSlashMenu(commands: commands, total: 23, query: "s", selection: .constant(0)) { _ in }
                    card("/s")
                }
                .frame(width: column)
                VStack(alignment: .leading, spacing: AppLayout.menuGap) {
                    SHSlashMenu(commands: Self.slashCommands, total: 23, query: "re", selection: .constant(3)) { _ in }
                    card("/re")
                }
                .frame(width: column)
            }
            .padding(32)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color.sh.bgWindow)
        }
    }
}

