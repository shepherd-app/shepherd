import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

extension EnvironmentValues {
    /// The thread's compaction lines: which show what the agent kept.
    @Entry public var compactionExpansion: NativeCompactionExpansion? = nil
}

/// A compaction where it happened, and what the agent kept, opened in place.
public struct CompactionItem: View {
    let row: NativeCompactionRow
    @Environment(\.compactionExpansion) private var expansion
    @State private var ownExpanded = false

    /// GXCompacted says the sizes in words ("Compacted automatically, 184k to 23k"); a size alone
    /// (while it runs) stays beside the title.
    private static func words(_ row: NativeCompactionRow) -> String {
        guard let tokens = row.tokens, tokens.contains("→") else { return row.title }
        return row.title + ", " + tokens.replacingOccurrences(of: " → ", with: " to ")
    }

    private static func sizes(_ row: NativeCompactionRow) -> String? {
        row.tokens?.contains("→") == true ? nil : row.tokens
    }

    private var expanded: Bool { expansion?.isExpanded(row.id) ?? ownExpanded }

    public init(row: NativeCompactionRow) { self.row = row }

    public var body: some View {
        let open = expanded && !row.sections.isEmpty
        VStack(alignment: .leading, spacing: SHCompactionMetrics.openGap) {
            SHCompactionDivider(
                title: Self.words(row), tokens: Self.sizes(row),
                tone: SHCompactionDivider.Tone(row.tone),
                running: row.running, expanded: row.sections.isEmpty ? nil : open, help: row.error) {
                if let expansion { expansion.toggle(row.id) } else { ownExpanded.toggle() }
            }
            if open {
                SHCompactionSummary(size: row.summarySize,
                                    sections: row.sections.map { SHSummarySection(id: $0.id, title: $0.title, text: $0.text, files: $0.files) }) {
                    copyToClipboard(row.summary ?? "")
                }
                .shTransition(.content)
            }
        }
        .padding(.vertical, SH.Space.xs)
        .shAnimation(.disclosure, value: open)
    }
}

extension SHCompactionDivider.Tone {
    init(_ tone: NativeCompactionRow.Tone) {
        switch tone {
        case .normal: self = .normal
        case .warning: self = .warning
        case .quiet: self = .quiet
        }
    }
}
