import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// A turn's thinking (`SHThinking`): live, or finished with its Markdown, parsed once per
/// change (`NativeTurnPresentation`), styled here only when this row's own inputs change, so a
/// reply streaming under it leaves it alone. One view for both, so "Thinking…" settles into
/// "Thought for Ns" in place.
public struct ThinkingRow: View, Equatable {
    let seconds: Double?
    let blocks: [NativeMarkdownBlock]
    let live: Bool
    /// Live thinking: when the host saw it start (ms), for its clock; nil draws none.
    let since: Double?
    let isExpanded: Bool
    let toggle: () -> Void
    @State private var gate = ProseInlineGate()
    @State private var landed = 0

    public init(seconds: Double?, blocks: [NativeMarkdownBlock], live: Bool, since: Double? = nil, isExpanded: Bool, toggle: @escaping () -> Void) {
        self.seconds = seconds
        self.blocks = blocks
        self.live = live
        self.since = since
        self.isExpanded = isExpanded
        self.toggle = toggle
    }

    nonisolated public static func == (lhs: ThinkingRow, rhs: ThinkingRow) -> Bool {
        lhs.seconds == rhs.seconds && lhs.live == rhs.live && lhs.since == rhs.since && lhs.isExpanded == rhs.isExpanded
            && lhs.blocks == rhs.blocks
    }

    public var body: some View {
        let _ = landed
        let shown = gate.blocks(for: blocks) { [$landed] in $landed.wrappedValue &+= 1 }
        let blocks = ProseBlocks.styled(shown.blocks, inline: shown.attributed)
        let expanded = Binding(get: { isExpanded }, set: { if $0 != isExpanded { toggle() } })
        // Live: the shared summary so far opens under "Thinking… · 30s" (ResponseVisibility › B);
        // with none, the live line and its clock.
        live
            ? SHThinking.live(since: since.map { Date(timeIntervalSince1970: $0 / 1000) }, blocks: blocks,
                              isExpanded: expanded)
            : SHThinking(nativeThoughtText(seconds), blocks: blocks, isExpanded: expanded,
                         spokenTitle: nativeThoughtSpokenText(seconds))
    }
}
