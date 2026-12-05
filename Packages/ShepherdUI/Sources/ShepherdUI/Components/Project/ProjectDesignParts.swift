import SwiftUI

// The Files tab's design sections (Projects · Designs, "1 · Files"): a quiet section title with its count and one action, a row
// for the Project's design system, and a row per linked design. Plain values in, actions out.

/// "Designs 3" with "Add design…" at its end: 12.5 `textTertiary`, the count beside the title, the action as a plain link.
public struct SHLeadSectionTitle: View {
    let title: String
    let count: Int?
    let action: (label: String, run: () -> Void)?
    /// The action's glyph: "plus" for an add, none for a change.
    let actionSymbol: String?

    public init(_ title: String, count: Int? = nil, action: (label: String, run: () -> Void)? = nil, actionSymbol: String? = "plus") {
        self.title = title
        self.count = count
        self.action = action
        self.actionSymbol = actionSymbol
    }

    public var body: some View {
        HStack(spacing: SH.Space.s) {
            Text(title).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary)
                .accessibilityAddTraits(.isHeader)
            if let count { Text("\(count)").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textTertiary).monospacedDigit() }
            Spacer(minLength: SH.Space.m)
            if let action {
                Button(action: action.run) {
                    HStack(spacing: SH.Space.xs) {
                        if let actionSymbol { Image(systemName: actionSymbol).accessibilityHidden(true) }
                        Text(action.label)
                    }
                    .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary)
                        .padding(.horizontal, SH.Space.s)
                        .frame(minHeight: SHLeadMetrics.toolbarButtonHeight)
                        .contentShape(RoundedRectangle(cornerRadius: SH.Radius.s))
                }
                .buttonStyle(SHLeadRowPress())
            }
        }
        .padding(.horizontal, SH.Space.m)
        .frame(minHeight: SHLeadMetrics.groupHeaderHeight)
    }
}

/// One design in a Project: the design glyph on a raised tile, its name over a quiet line ("3 boards · Acme web"), an optional
/// badge ("Made here") and "Open". A design gone from the owner reads dimmed and opens nothing.
public struct SHLeadDesignRow: View, Equatable {
    let name: String
    let detail: String
    let badge: String?
    let available: Bool
    let hint: String
    let action: () -> Void

    public init(name: String, detail: String, badge: String? = nil, available: Bool = true, hint: String = "Opens the design",
                action: @escaping () -> Void) {
        self.name = name
        self.detail = detail
        self.badge = badge
        self.available = available
        self.hint = hint
        self.action = action
    }

    public nonisolated static func == (a: SHLeadDesignRow, b: SHLeadDesignRow) -> Bool {
        a.name == b.name && a.detail == b.detail && a.badge == b.badge && a.available == b.available
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: SH.Space.m) {
                Image(systemName: "pencil.tip")
                    .font(.system(size: SHLeadMetrics.footerGlyph))
                    .foregroundStyle(Color.sh.textSecondary)
                    .frame(width: SHLeadMetrics.designTile, height: SHLeadMetrics.designTile)
                    .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.s))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(name).font(.sh(.ui, weight: .medium)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
                    Text(detail).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary).lineLimit(1)
                }
                Spacer(minLength: SH.Space.s)
                if let badge {
                    Text(badge).font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary)
                        .padding(.horizontal, SH.Space.s).padding(.vertical, SH.Space.xxs)
                        .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SH.Radius.s))
                }
                if available { Text("Open").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textPrimary) }
            }
            .padding(EdgeInsets(top: SH.Space.xs, leading: SH.Space.s, bottom: SH.Space.xs, trailing: SH.Space.l))
            .frame(maxWidth: .infinity, minHeight: SHLeadMetrics.threadRowHeight, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: SH.Radius.s))
            .opacity(available ? 1 : SHLeadMetrics.unavailableOpacity)
        }
        .buttonStyle(SHLeadRowPress())
        .disabled(!available)
        .accessibilityLabel([name, detail, badge].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(available ? hint : "No longer on this project's Mac")
    }
}

/// A Project design's chat (Projects · Designs "2 · A project design open"): the brief the Project sent, under "From Acme Pay", as a
/// full-width bubble rather than the person's own. Which messages are the brief comes from the design task's operations, never text.
public struct SHProjectBrief: Equatable, Sendable {
    public let from: String
    public let operations: Set<UUID>

    public init(from: String, operations: Set<UUID>) {
        self.from = from
        self.operations = operations
    }
}

extension EnvironmentValues {
    /// Set around a Project design's chat; nil everywhere else.
    @Entry public var shProjectBrief: SHProjectBrief? = nil
}

public struct SHProjectBriefTurn: View, Equatable {
    let from: String
    let text: String

    public init(from: String, text: String) {
        self.from = from
        self.text = text
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.xs) {
            Text(from).font(.sh(.caption)).foregroundStyle(Color.sh.textTertiary)
            Text(text).font(.sh(.body)).foregroundStyle(Color.sh.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, SHUserBubbleMetrics.standard.vertical)
                .padding(.horizontal, SHUserBubbleMetrics.standard.horizontal)
                .background {
                    RoundedRectangle(cornerRadius: SHUserBubbleMetrics.radius).fill(Color.sh.bgBubble)
                        .shBorder(SHUserBubbleMetrics.line, radius: SHUserBubbleMetrics.radius)
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
