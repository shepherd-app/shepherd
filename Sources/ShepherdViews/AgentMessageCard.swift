import SwiftUI
import ShepherdUI
import ShepherdRemote

extension EnvironmentValues {
    /// Which of the thread's agent messages are open.
    @Entry public var agentMessageExpansion: NativeAgentMessageExpansion? = nil
}

/// A message another agent sent, where a message from the person would stand: the sender's
/// name and first words, opening to the full original body in place. `Code` is the app's
/// fenced-block renderer.
///
/// The card takes standalone presentation inputs (`NativeAgentMessageContent`) until the host
/// API lands; then it takes the protocol's `NativeAgentMessage` and threads wire it where a
/// work report's card stands today.
public struct AgentMessageCard<Code: SHProseCode>: View, Equatable {
    /// The card's id (its bubble's, once wired in): what the expansion keeps.
    let id: String
    let content: NativeAgentMessageContent
    /// When it arrived, ms.
    let at: Double?

    public init(id: String, content: NativeAgentMessageContent, at: Double?) {
        self.id = id
        self.content = content
        self.at = at
    }

    nonisolated public static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.content == b.content && a.at == b.at }

    public var body: some View {
        let time = at.map { nativeClockText($0, meridiem: Self.meridiem) }
        SHWorkReportCard(title: nil, time: nil, label: content.title) {
            AgentMessageRow<Code>(id: id, content: content, time: time)
        }
    }

    private static var meridiem: Bool {
        #if os(macOS)
        false
        #else
        true
        #endif
    }
}

private struct AgentMessageRow<Code: SHProseCode>: View {
    let id: String
    let content: NativeAgentMessageContent
    let time: String?
    @Environment(\.agentMessageExpansion) private var expansion
    @Environment(\.shThreadLinks) private var threads
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @State private var ownExpansion = NativeAgentMessageExpansion()
    @State private var copied = false

    private var narrow: Bool {
        #if os(iOS)
        sizeClass != .regular
        #else
        false
        #endif
    }

    private var name: String { content.displayName }

    var body: some View {
        let state = expansion ?? ownExpansion
        let open = state.open.contains(id)
        // Only an open message asks whether its thread is still there, so a closed one never redraws for it.
        let thread = open ? content.senderID.flatMap { threads?.links[$0.lowercased()] } : nil
        SHAgentMessageRow(name: name, line: content.previewLine, time: time, isOpen: open,
                          isFull: state.full.contains(id), narrow: narrow, actions: open ? actions(thread) : [],
                          toggle: { state.toggle(id) }, showFull: { state.showFull(id) }) {
            AgentMessageBody<Code>(content: content).equatable()
        }
        .shAnimation(.disclosure, value: open)
    }

    private func actions(_ thread: SHThreadLink?) -> [SHWorkReportAction] {
        var actions: [SHWorkReportAction] = []
        if let thread, let threads {
            actions.append(SHWorkReportAction("Open thread", spoken: "Open \(name)’s thread") { threads.open(thread.id) })
        }
        #if os(macOS)
        // Touch copies from a selection, as the boards draw it.
        if !content.body.isEmpty {
            actions.append(SHWorkReportAction(copied ? "Copied" : "Copy message", spoken: copied ? "Copied" : "Copy \(name)’s message") {
                copyToClipboard(content.body)
                copied = true
            })
        }
        #endif
        return actions
    }
}

/// The sender's words, parsed when the card opens. They are another agent's: no live pages and no pictures from the host.
private struct AgentMessageBody<Code: SHProseCode>: View, Equatable {
    let content: NativeAgentMessageContent

    nonisolated static func == (a: Self, b: Self) -> Bool { a.content == b.content }

    var body: some View {
        SHAgentProse<Code>(ProseBlocks.styled(content.blocks), maxWidth: .infinity)
            .environment(\.shProseHTML, false)
            .environment(\.shProsePictures, nil)
            #if os(macOS)
            .environment(\.shProseSize, .small)
            #endif
    }
}
