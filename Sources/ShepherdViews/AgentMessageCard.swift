import SwiftUI
import ShepherdUI
import ShepherdRemote

extension EnvironmentValues {
    /// Which of the thread's agent messages are open.
    @Entry public var agentMessageExpansion: NativeAgentMessageExpansion? = nil
}

/// Messages other agents sent in one delivery (AgentOriginCard), where a message from the
/// person would stand: a row per message, each opening to its full original body in place.
/// `Code` is the app's fenced-block renderer.
///
/// The card takes standalone presentation inputs until the host API lands; then it takes the
/// protocol's messages and threads wire it where a work report's card stands today.
public struct AgentMessageCard<Code: SHProseCode>: View, Equatable {
    let messages: [NativeAgentMessageItem]
    /// When they arrived, ms.
    let at: Double?

    public init(messages: [NativeAgentMessageItem], at: Double?) {
        self.messages = messages
        self.at = at
    }

    nonisolated public static func == (a: Self, b: Self) -> Bool { a.messages == b.messages && a.at == b.at }

    public var body: some View {
        let title = nativeAgentMessagesTitle(messages.map(\.content))
        let time = at.map { nativeClockText($0, meridiem: Self.meridiem) }
        let several = messages.count > 1
        SHWorkReportCard(title: several ? title : nil, time: several ? time : nil, label: title) {
            ForEach(messages) { item in
                AgentMessageRow<Code>(item: item, time: several ? nil : time, ruled: item.id != messages.first?.id)
            }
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
    let item: NativeAgentMessageItem
    let time: String?
    let ruled: Bool
    @Environment(\.agentMessageExpansion) private var expansion
    @Environment(\.shThreadLinks) private var threads
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @State private var ownExpansion = NativeAgentMessageExpansion()

    private var narrow: Bool {
        #if os(iOS)
        sizeClass != .regular
        #else
        false
        #endif
    }

    private var name: String { item.content.displayName }

    var body: some View {
        let state = expansion ?? ownExpansion
        let open = state.open.contains(item.id)
        // Only an open message asks whether its thread is still there, so a closed one never redraws for it.
        // A closed thread has none to ask for.
        let thread = open && item.content.kind != .gone ? item.content.senderID.flatMap { threads?.links[$0.lowercased()] } : nil
        SHAgentMessageRow(reference: item.content.reference, name: name, kind: SHAgentMessageKind(item.content.kind),
                          line: item.content.previewLine, time: time, isOpen: open,
                          isFull: state.full.contains(item.id), narrow: narrow, ruled: ruled,
                          actions: open ? actions(thread) : [],
                          toggle: { state.toggle(item.id) }, showFull: { state.showFull(item.id) }) {
            AgentMessageBody<Code>(content: item.content).equatable()
        }
        .shAnimation(.disclosure, value: open)
    }

    private func actions(_ thread: SHThreadLink?) -> [SHWorkReportAction] {
        guard let thread, let threads else { return [] }
        return [SHWorkReportAction("Open thread", spoken: "Open \(name)’s thread") { threads.open(thread.id) }]
    }
}

/// The sender's words, parsed when the row opens. They are another agent's: no live pages and no pictures from the host.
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

extension SHAgentMessageKind {
    init(_ kind: NativeAgentMessageKind) {
        switch kind {
        case .note: self = .note
        case .steer: self = .steer
        case .gone: self = .gone
        }
    }
}
