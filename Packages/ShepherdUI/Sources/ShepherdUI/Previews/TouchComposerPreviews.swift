import SwiftUI

#Preview("Touch queue") {
    SHPreviewBoth {
        SHTouchQueueCard(count: 3) {
            VStack(spacing: 0) {
                SHTouchQueueRow("Don't touch the migrations in this PR.", kind: .steering, back: {})
                    .overlay(alignment: .top) { SHHairline() }
                SHTouchQueueRow("Also cover partial refunds in the tests.", kind: .queued(number: 1), steer: {}).overlay(alignment: .top) { SHHairline() }
                SHTouchQueueRow("Then open a draft PR.", images: 2, kind: .queued(number: 2), held: true).overlay(alignment: .top) { SHHairline() }
                SHTouchQueueRow("Keep the PR title short", kind: .deleted, undo: {}).overlay(alignment: .top) { SHHairline() }
            }
        } options: {
            Button("Clear the queue", role: .destructive) {}
        }
        .frame(width: 360)
    }
}

#Preview("Touch queue, paused") {
    SHPreviewBoth {
        SHTouchQueueCard(count: 2, paused: "The queue waits for you: send it, steer it in, or send a new message.", resume: {}) {
            VStack(spacing: 0) {
                SHTouchQueueRow("Also cover partial refunds in the tests.", kind: .queued(number: 1))
                SHTouchQueueRow("Then open a draft PR.", kind: .queued(number: 2)).overlay(alignment: .top) { SHHairline() }
            }
        } options: {
            Button("Send all now") {}
        }
        .frame(width: 360)
    }
}

/// The shared + and model chip: a thread's pill (42pt, 4 inset), and New thread's row (44pt, 8 inset, the harness's mark).
#Preview("Attach and model chip") {
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            HStack(spacing: SH.Space.s) {
                SHTouchAttachLabel()
                SHTouchModelChipLabel(model: "claude-opus", thinking: "Medium")
                SHTouchModelChipLabel(model: "claude-opus", changeable: false)
            }
            HStack(spacing: SH.Space.s) {
                SHTouchAttachLabel(side: SH.Height.touch)
                SHTouchModelChipLabel(model: "gpt-6", harness: "kestrel", padding: SH.Space.m, minHeight: SH.Height.touch)
            }
        }
        .padding(SH.Space.l)
    }
}

#Preview("Capsule composer") {
    SHPreviewBoth {
        VStack(spacing: SH.Space.xl) {
            SHCapsuleComposer {
                Text("Follow up…").font(.sh(.body)).foregroundStyle(.sh.textTertiary).frame(maxWidth: .infinity, alignment: .leading)
            } action: {
                SHComposerActionButton(.send, enabled: false) {}
            }
            SHCapsuleComposer {
                Text("Keep the PR title short").font(.sh(.body)).frame(maxWidth: .infinity, alignment: .leading)
            } action: {
                SHComposerActionButton(.send) {}
            }
        }
        .frame(width: 360)
    }
}

#Preview("Capsule composer, stacked") {
    // DuoComposerA: iPhone Duo's front screen, the words over the buttons.
    SHPreviewBoth {
        VStack(spacing: SH.Space.xl) {
            ForEach(["", "Tag 2.4 once the checklist passes, then post the notes in releases"], id: \.self) { draft in
                SHCapsuleComposer {
                    Image(systemName: "plus").frame(width: SHTouchComposerMetrics.attachSize, height: SHTouchComposerMetrics.attachSize)
                } field: {
                    Text(draft.isEmpty ? "Follow up…" : draft).font(.sh(.body))
                        .foregroundStyle(draft.isEmpty ? Color.sh.textTertiary : Color.sh.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } trailing: {
                    Text("claude-opus-5-5 Medium").font(.shSans(SHTouchComposerMetrics.chipSize)).foregroundStyle(Color.sh.textSecondary)
                } action: {
                    SHComposerActionButton(.send, enabled: !draft.isEmpty) {}
                }
                .stacked(true)
            }
        }
        .frame(width: 332)
    }
}

#Preview("Command list") {
    SHPreviewBoth {
        VStack(spacing: SH.Space.xl) {
            SHTouchCommandList(commands: [
                SHTouchCommand(name: "review", description: "Open the review pane on working-tree changes"),
                SHTouchCommand(name: "resume", description: "Pick a previous session to continue", arguments: "[session]"),
                SHTouchCommand(name: "release-notes", description: "Draft release notes since the last tag", arguments: "[tag]", tag: "prompt"),
            ], total: 23, query: "re", wide: false) { _ in }
            SHTouchCommandList(commands: [
                SHTouchCommand(name: "reload", description: "Reload extensions, skills and prompt templates"),
            ], total: 23, query: "rel", wide: true) { _ in }
        }
        .frame(width: 480)
    }
}

#Preview("Question") {
    SHPreviewBoth {
        VStack(spacing: SH.Space.xl) {
            SHQuestionCard(count: 2, question: "How should I handle Orbit's uncommitted edits?", hide: {}) {
                SHQuestionDetails("Orbit is 50 commits behind and has 11 uncommitted files.\n\nNothing on Orbit is overwritten.")
                VStack(spacing: SH.Space.xxs) {
                    SHQuestionRadioRow(SHQuestionDockOption(number: 1, title: "Compare, keep what's unique, then go through GitHub",
                                                            detail: "New branch and PR for anything not merged.", recommended: true),
                                       picked: true, showsNumber: false) {}
                    SHQuestionRadioRow(SHQuestionDockOption(number: 2, title: "Leave Orbit alone and deploy from a clean checkout"),
                                       picked: false, showsNumber: false) {}
                }
                .padding(.horizontal, -SH.Space.m)
                HStack {
                    Spacer()
                    Button("Skip") {}.buttonStyle(.sh(.ghost, size: .l))
                    Button("Answer") {}.buttonStyle(.sh(.primary, size: .l))
                }
            }
            SHQuestionCard(question: "Rename the new tokens, or replace the old ones everywhere?", hide: {}) {
                VStack(spacing: SH.Space.xxs) {
                    SHQuestionRadioRow(SHQuestionDockOption(number: 1, title: "Replace everywhere"), picked: true, showsNumber: false) {}
                    SHQuestionRadioRow(SHQuestionDockOption(number: 2, title: "Rename new ones"), picked: false, showsNumber: false) {}
                }
                .padding(.horizontal, -SH.Space.m)
                HStack {
                    Button("Skip") {}.buttonStyle(.sh(.ghost, size: .l))
                    Button("Answer") {}.buttonStyle(.sh(.primary, size: .l))
                }
            }
            SHQuestionCardHiddenLine(question: "How should I handle Orbit's uncommitted edits?") {}
        }
        .frame(width: 400)
    }
}
