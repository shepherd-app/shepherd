import SwiftUI
import ShepherdUI

// The surfaces the touch boards share (the gt- cards, rows, switch and floating bar of
// MobileChanges, MobilePRDetail, MobileIssue, MobileIPList): the Changes, Commit and Issues & PRs
// screens all draw them.

/// The rule between a card's rows, inset to where their text starts.
struct ReviewRowRule: View {
    var body: some View {
        SHHairline().padding(.leading, MobileLayout.gutter)
    }
}

/// A card's padded block (a comment, a note): 14 over 16.
extension View {
    func reviewCardPadding() -> some View {
        padding(.horizontal, MobileLayout.gutter).padding(.vertical, SH.Space.l + SH.Space.xxs)
    }
}

/// A section's head above a card (the boards' quiet head): "Files" in 13 secondary, a count after
/// it, a note at the trailing edge.
struct ReviewSectionHead: View {
    let title: String
    var count: String? = nil
    var note: String? = nil
    /// What the note says where the head is too narrow for it (the half-open Duo).
    var shortNote: String? = nil

    var body: some View {
        let sh = Color.sh
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
            Text(title).font(.shSans(MobileLayout.touchDetailFont, .medium)).foregroundStyle(sh.textSecondary)
            if let count {
                Text(count).font(.shSans(MobileLayout.touchDetailFont)).foregroundStyle(sh.textTertiary)
            }
            Spacer(minLength: SH.Space.s)
            if let note {
                ViewThatFits(in: .horizontal) {
                    Text(note).lineLimit(1)
                    Text(shortNote ?? note).lineLimit(1).minimumScaleFactor(0.8)
                }
                .font(.shSans(MobileLayout.touchDetailFont, .medium))
                .foregroundStyle(sh.textSecondary)
            }
        }
        .padding(.horizontal, SH.Space.xs)
        .padding(.top, SH.Space.m)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The floating bar at a screen's bottom (MobileChanges' Send 1 comment | Commit…, MobilePRDetail's
/// Ask agent | Review… | Merge…): a 52pt glass capsule, its items equal, a rule between them. It
/// rides the bottom safe area, so the page scrolls under it.
struct ReviewGlassBar<Content: View>: View {
    var horizontalInset: CGFloat = MobileLayout.gutter
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 0) {
            Group(subviews: content()) { subviews in
                ForEach(subviews) { subview in
                    if subview.id != subviews.first?.id {
                        SHHairline(.vertical).frame(height: MobileLayout.touchBarRuleHeight)
                    }
                    subview
                }
            }
        }
        .reviewGlassCapsule(horizontalInset: horizontalInset)
    }
}

extension View {
    /// The bar's body: a 52pt glass capsule inset from the sides, on a fade out of the page above.
    func reviewGlassCapsule(horizontalInset: CGFloat = MobileLayout.gutter) -> some View {
        padding(.horizontal, SH.Space.xs)
            .frame(minHeight: MobileLayout.touchBarHeight)
            .glassEffect(.regular, in: Capsule())
            .padding(.horizontal, horizontalInset)
            .padding(.bottom, SH.Space.xs)
            .floatingBarFade()
    }

    /// What a floating bottom bar stands on: room above it that fades out of the page, then the
    /// window's color down to the screen's edge. Apply it to the whole width, outside the bar's insets.
    func floatingBarFade() -> some View {
        padding(.top, MobileLayout.touchBarFade)
            .background(
                LinearGradient(colors: [Color.sh.bgWindow.opacity(0), Color.sh.bgWindow], startPoint: .top, endPoint: .center)
                    .allowsHitTesting(false)
            )
            // Under the safe area the bar rides. Filled apart from the gradient, whose end point follows its height.
            .background(alignment: .bottom) {
                Color.clear
                    .frame(height: SH.Space.xxs)
                    .background(Color.sh.bgWindow, ignoresSafeAreaEdges: .bottom)
                    .allowsHitTesting(false)
            }
    }
}

/// Unposted or unsent comments (MobilePRLineComments): the count, Discard and the action in the
/// glass bar, the action on an ink pill.
struct ReviewCommentsBar: View {
    let count: String
    let detail: String
    var sending = false
    let sendTitle: String
    let onDiscard: () -> Void
    let onSend: () -> Void

    var body: some View {
        let sh = Color.sh
        HStack(spacing: SH.Space.l) {
            Image(systemName: "bubble.left")
                .font(.shSans(MobileLayout.touchBodyFont + 2))
                .foregroundStyle(sh.textSecondary)
                .padding(.leading, SH.Space.m)
                .accessibilityHidden(true)
            (Text(count).font(.shSans(MobileLayout.touchBodyFont, .semibold)).foregroundStyle(sh.textPrimary)
                + Text(detail.isEmpty ? "" : " \(detail)").font(.shSans(MobileLayout.touchDetailFont)).foregroundStyle(sh.textSecondary))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: SH.Space.s)
            Button("Discard", action: onDiscard)
                .font(.shSans(MobileLayout.touchBodyFont))
                .foregroundStyle(sh.textSecondary)
                .buttonStyle(.plain)
                .disabled(sending)
                .accessibilityHint("Deletes the comments you haven't sent")
            Button(action: onSend) { Text(sendTitle).shShimmer(active: sending) }
                .buttonStyle(.shTouchPrimaryCompact)
                .disabled(sending)
        }
        .padding(.trailing, SH.Space.xs)
        .reviewGlassCapsule()
    }
}

/// One item of the glass bar: its title over the item's whole share of the bar. `emphasis` is the
/// bar's main action in semibold; `dim` an action set back in secondary.
struct ReviewGlassBarItem: View {
    enum Emphasis { case regular, main, dim }

    let title: String
    var emphasis: Emphasis = .regular
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let sh = Color.sh
        Button(action: action) {
            Text(title)
                .font(.shSans(MobileLayout.touchBodyFont, emphasis == .main ? .semibold : emphasis == .dim ? .regular : .medium))
                .foregroundStyle(emphasis == .dim ? sh.textSecondary : sh.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: SH.Height.touch)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : MobileLayout.touchDisabledOpacity)
    }
}

/// A reason, as a card (MobilePRMerge's "Merging is blocked"): a red glyph, the title in semibold,
/// the words under it in secondary.
struct ReviewNoticeCard: View {
    let title: String
    let message: String

    var body: some View {
        let sh = Color.sh
        HStack(alignment: .top, spacing: SH.Space.l) {
            Image(systemName: "exclamationmark.triangle")
                .font(.shSans(MobileLayout.touchBodyFont + 1))
                .foregroundStyle(sh.failed)
                .padding(.top, SH.Space.xxs)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                Text(title).font(.shSans(MobileLayout.touchBodyFont, .semibold)).foregroundStyle(sh.textPrimary)
                Text(message)
                    .font(.shSans(MobileLayout.touchBodyFont))
                    .lineSpacing(SH.Space.xxs)
                    .foregroundStyle(sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .reviewCardPadding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .shCard(radius: MobileLayout.touchCardRadius, lift: true)
        .accessibilityElement(children: .combine)
    }
}
