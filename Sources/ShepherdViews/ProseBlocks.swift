import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// Parsed Markdown as the blocks ShepherdUI draws, the same on every platform. Fenced code keeps its own view per app: the Mac
/// highlights it with tree-sitter, which iOS does not link.
@MainActor public enum ProseBlocks {
    /// The parsed blocks for `SHAgentProse`, their inline runs styled once per text
    /// (`SHProseInline`, or `inline`: a gate's kept parses).
    public static func styled(_ blocks: [NativeMarkdownBlock],
                            inline: @MainActor (String) -> AttributedString = { SHProseInline.attributed($0) }) -> [SHProseBlock] {
        blocks.map { block in
            switch block {
            case .heading(let level, let text): .heading(level: level, text: inline(text))
            case .paragraph(let text): .paragraph(inline(text))
            case .quote(let inner): .quote(styled(inner, inline: inline))
            case .code(let text, let language): .code(text, language: language)
            case .rule: .rule
            case .list(let ordered, let start, let items):
                .list(ordered: ordered, start: start, items: items.map {
                    SHProseListItem(text: inline($0.text), task: $0.task.map { $0 == .done ? .done : .open },
                                    children: styled($0.children, inline: inline))
                })
            case .table(let table): .table(Self.table(table, inline: inline))
            case .image(let alt, let source): .image(SHProseImage(alt: alt, source: source))
            case .details(let summary, let inner): .details(summary: inline(summary), blocks: styled(inner, inline: inline))
            case .footnotes(let notes):
                .footnotes(notes.map { SHProseFootnote(number: $0.number, text: inline($0.text)) })
            }
        }
    }

    public static func table(_ table: NativeMarkdownTable,
                           inline: @MainActor (String) -> AttributedString = { SHProseInline.attributed($0) }) -> SHProseTable {
        SHProseTable(
            alignments: table.alignments.map {
                switch $0 {
                case .none, .leading: .leading
                case .center: .center
                case .trailing: .trailing
                }
            },
            header: table.header.map(inline),
            rows: table.rows.map { $0.map(inline) },
            markdown: table.source)
    }

    /// Every inline text `styled` styles, in document order.
    public static func inlineTexts(_ blocks: [NativeMarkdownBlock]) -> [String] {
        var texts: [String] = []
        func walk(_ blocks: [NativeMarkdownBlock]) {
            for block in blocks {
                switch block {
                case .heading(_, let text), .paragraph(let text): texts.append(text)
                case .quote(let inner): walk(inner)
                case .list(_, _, let items):
                    for item in items { texts.append(item.text); walk(item.children) }
                case .table(let table): texts += table.header; texts += table.rows.joined()
                case .details(let summary, let inner): texts.append(summary); walk(inner)
                case .footnotes(let notes): texts += notes.map(\.text)
                case .code, .rule, .image: break
                }
            }
        }
        walk(blocks)
        return texts
    }
}
