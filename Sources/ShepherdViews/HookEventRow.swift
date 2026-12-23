import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// A hook row's sizes (HookThreadScene): the Mac's 26pt row, a touch target's height on iOS.
enum HookRowMetrics {
    /// The row's glyph: 13pt in a 13pt column, 8pt before the verb.
    static let glyph: CGFloat = 13
    #if os(iOS)
    static let height: CGFloat = SH.Height.touch
    #else
    static let height: CGFloat = 26
    #endif
    /// The box and the link sit under the verb: past the glyph and its gap.
    static let indent: CGFloat = glyph + SH.Space.m
    /// The output box: mono 12 on 19pt lines.
    static let boxText: CGFloat = 12
    static let boxLine: CGFloat = 19.0 / 12
}

extension NativeHookRow.Kind {
    @MainActor var glyph: Image {
        switch self {
        case .ran: SHGlyph.resolved.image
        case .denied: Image(systemName: "xmark")
        case .sentBack: Image(systemName: "arrow.uturn.backward")
        case .added: Image(systemName: "plus")
        case .failed: Image(systemName: "exclamationmark.triangle")
        case .context: Image(systemName: "doc.plaintext")
        case .asked: Image(systemName: "questionmark.circle")
        case .systemMessage: Image(systemName: "info.circle")
        }
    }

    @MainActor var color: Color {
        switch self {
        case .ran, .systemMessage: Color.sh.textTertiary
        case .denied: Color.sh.failed
        case .sentBack, .failed, .asked: Color.sh.lantern
        case .added, .context: Color.sh.running
        }
    }
}

/// One hook's row: its glyph, the verb, the event and what it looked at, then (open) a box with
/// what the hook said and the command's meta, and Open hook.
public struct HookEventRow: View, Equatable {
    let row: NativeHookRow
    let maxWidth: CGFloat
    let openHook: ((String) -> Void)?
    @State private var open = true

    /// `open` opens the hook's editor by its hash; nil draws no Open hook.
    public init(row: NativeHookRow, maxWidth: CGFloat = SHThreadMetrics.proseMeasure, open: ((String) -> Void)? = nil) {
        self.row = row
        self.maxWidth = maxWidth
        openHook = open
    }

    nonisolated public static func == (a: Self, b: Self) -> Bool { a.row == b.row }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { if row.hasBox { withSHAnimation(.disclosure) { open.toggle() } } } label: {
                HStack(spacing: SH.Space.m) {
                    row.kind.glyph.font(.shSans(HookRowMetrics.glyph - SH.Space.xxs, .medium)).foregroundStyle(row.kind.color)
                        .frame(width: HookRowMetrics.glyph, height: HookRowMetrics.glyph)
                    Text(row.verb).font(.sh(.ui, weight: .regular)).foregroundStyle(row.kind == .failed && row.verb == "A hook failed" ? Color.sh.failed : Color.sh.textPrimary)
                        .lineLimit(1).layoutPriority(1)
                    if !row.detail.isEmpty {
                        Text(row.detail).font(.sh(.code)).foregroundStyle(Color.sh.textTertiary).lineLimit(1).truncationMode(.tail)
                    }
                    if row.hasBox { HookChevron(open: open) }
                }
                .padding(.horizontal, SH.Space.s)
                .frame(height: HookRowMetrics.height)
                .contentShape(Rectangle())
            }
            .buttonStyle(.shRow(focusColor: .sh.running))
            .padding(.leading, -SH.Space.s)
            .disabled(!row.hasBox)
            .accessibilityLabel(row.spoken)
            .accessibilityValue(row.hasBox ? (open ? "Expanded" : "Collapsed") : "")
            if open, row.hasBox {
                // The board's output box: a quiet `bgHover` tile at radius 8, mono 12 on 19pt lines in `textSecondary`,
                // the command's meta in `textTertiary`.
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(row.lines.enumerated()), id: \.offset) { _, line in
                        Text(line.isEmpty ? " " : line).shText(size: HookRowMetrics.boxText, mono: true, lineHeight: HookRowMetrics.boxLine)
                            .foregroundStyle(Color.sh.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let meta = row.meta {
                        Text(meta).shText(size: HookRowMetrics.boxText, mono: true, lineHeight: HookRowMetrics.boxLine)
                            .foregroundStyle(Color.sh.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .textSelection(.enabled)
                .padding(.horizontal, SH.Space.l).padding(.vertical, SH.Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.sh.bgHover, in: RoundedRectangle(cornerRadius: SH.Radius.m))
                .padding(.leading, HookRowMetrics.indent)
                .padding(.top, SH.Space.xs).padding(.bottom, SH.Space.s)
                .shTransition(.disclosure)
            }
            if case .openHook(let hash)? = row.link, let openHook {
                Button { openHook(hash) } label: {
                    Text("Open hook").font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary)
                        .frame(minHeight: HookRowMetrics.height).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.leading, HookRowMetrics.indent)
            }
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
    }
}

/// The boards' fold chevron: down, turned over while open.
private struct HookChevron: View {
    let open: Bool
    var body: some View {
        Image(systemName: "chevron.down").font(.sh(.micro)).foregroundStyle(Color.sh.textTertiary)
            .rotationEffect(.degrees(open ? 180 : 0))
            .shAnimation(.disclosure, value: open)
            .accessibilityHidden(true)
    }
}
