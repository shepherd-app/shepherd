import SwiftUI

// New thread's "Where it runs" (FleetNewThread): the rows of the place menu's section, which ranks every Mac by room.
// Plain values in; the app derives them (`FleetWherePicker`) and decides what a pick does.

/// One row of the popover: Auto, or a Mac.
public struct SHFleetPlaceRow: Identifiable, Equatable, Sendable {
    /// How the row's gauge and word are colored.
    public enum Tone: Sendable { case good, warn, bad, quiet }

    public var id: String
    public var title: String
    /// "18% CPU · 41 GB free · plugged in".
    public var detail: String
    /// 0...1.
    public var room: Double
    /// "most", "little", "asleep", or the Mac Auto would pick.
    public var roomWord: String
    public var tone: Tone
    public var isCurrent: Bool
    public var isEnabled: Bool

    public init(id: String, title: String, detail: String, room: Double, roomWord: String, tone: Tone, isCurrent: Bool, isEnabled: Bool = true) {
        self.id = id
        self.title = title
        self.detail = detail
        self.room = room
        self.roomWord = roomWord
        self.tone = tone
        self.isCurrent = isCurrent
        self.isEnabled = isEnabled
    }
}

public enum SHFleetPlaceMetrics {
    /// The popover: 430pt wide, its rows a check, the words and a 100pt room column holding a meter 4pt tall (FleetNewThread).
    public static let width: CGFloat = 430
    static let mark: CGFloat = 16
    static let roomColumn: CGFloat = 100
    static let gaugeHeight: CGFloat = 4
}

/// A row of the place menu's Where it runs section (FleetNewThread): a check, the Mac's name over what it is doing, and its room as a meter over a word.
/// The pointer or the keyboard highlights it; a disabled Mac reads quiet and takes no click.
public struct SHFleetPlaceMenuRow: View, Equatable {
    let row: SHFleetPlaceRow
    let word: String
    let highlighted: Bool
    let index: Int
    let onHighlight: (Int) -> Void
    let action: () -> Void

    public init(_ row: SHFleetPlaceRow, word: String, highlighted: Bool, index: Int, onHighlight: @escaping (Int) -> Void, action: @escaping () -> Void) {
        self.row = row
        self.word = word
        self.highlighted = highlighted
        self.index = index
        self.onHighlight = onHighlight
        self.action = action
    }

    public nonisolated static func == (a: SHFleetPlaceMenuRow, b: SHFleetPlaceMenuRow) -> Bool {
        a.row == b.row && a.word == b.word && a.highlighted == b.highlighted && a.index == b.index
    }

    public var body: some View {
        let sh = Color.sh
        HStack(spacing: SH.Space.m) {
            Image(systemName: "checkmark")
                .font(.sh(.caption, weight: .semibold))
                .foregroundStyle(sh.textPrimary)
                .opacity(row.isCurrent ? 1 : 0)
                .frame(width: SHFleetPlaceMetrics.mark)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                Text(row.title)
                    .font(.sh(.ui, weight: .medium))
                    .foregroundStyle(row.isEnabled ? sh.textPrimary : sh.textTertiary)
                    .lineLimit(1)
                Text(row.detail)
                    .font(.sh(.caption, weight: .regular))
                    .foregroundStyle(sh.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: SH.Space.xs) {
                SHMeter(fraction: row.room, height: SHFleetPlaceMetrics.gaugeHeight)
                Text(word).font(.sh(.caption, weight: .regular)).foregroundStyle(sh.textSecondary).lineLimit(1)
            }
            .frame(width: SHFleetPlaceMetrics.roomColumn, alignment: .trailing)
        }
        .padding(.horizontal, SH.Space.m)
        .padding(.vertical, SH.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(highlighted && row.isEnabled ? sh.bgSelected : .clear, in: RoundedRectangle(cornerRadius: SH.Radius.s))
        .contentShape(RoundedRectangle(cornerRadius: SH.Radius.s))
        .onHover { if $0 { onHighlight(index) } }
        .onTapGesture { if row.isEnabled { action() } }
        .opacity(row.isEnabled ? 1 : 0.7)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.title), \(row.roomWord), \(row.detail)" + (row.isCurrent ? ", chosen" : ""))
        .accessibilityAddTraits(highlighted ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { if row.isEnabled { action() } }
    }
}
