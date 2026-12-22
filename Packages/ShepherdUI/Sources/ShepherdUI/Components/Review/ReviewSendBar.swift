import SwiftUI

/// Unsent comments (ChangesStates › ReviewSendBar; ChangesSplit, iPadReview, iPadReviewSplit): a
/// `bgRaised` bar under a strong line, a bubble glyph, "1 comment" in semibold and "on outbox.go,
/// not sent yet", then Discard and Send to agent. It replaced the overall-comment box: anything
/// else is said in the thread. Only there while there are unsent comments.
public struct SHReviewSendBar: View {
    let count: String
    let detail: String
    let sending: Bool
    let onDiscard: () -> Void
    let onSend: () -> Void
    /// Post the comments on GitHub as a review instead (a pull request's Changes tab).
    let onPost: (() -> Void)?
    /// The main button's words: "Send to agent", or "Post on GitHub" over a pull request's diff.
    let sendTitle: String

    public init(count: String, detail: String, sending: Bool = false,
                sendTitle: String = "Send to agent", onDiscard: @escaping () -> Void, onSend: @escaping () -> Void,
                onPost: (() -> Void)? = nil) {
        self.onPost = onPost
        self.sendTitle = sendTitle
        self.count = count
        self.detail = detail
        self.sending = sending
        self.onDiscard = onDiscard
        self.onSend = onSend
    }

    /// The boards' `.gch-send`: 46pt on `bgRaised` under a line, a bubble, "**1 comment** on outbox.go, not sent yet", then Discard,
    /// Comment on GitHub and Send to agent as plain words (the send in 600 with its chord).
    public var body: some View {
        let sh = Color.sh
        HStack(spacing: SH.Space.m) {
            HStack(spacing: SH.Space.m) {
                Image(systemName: "bubble.left").font(.sh(.ui)).foregroundStyle(sh.textSecondary).accessibilityHidden(true)
                Text("\(Text(count).fontWeight(.semibold).foregroundStyle(sh.textPrimary)) \(Text(detail).foregroundStyle(sh.textSecondary))")
                    .font(.sh(.ui, weight: .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: SH.Space.m)
            Button("Discard", action: onDiscard)
                .buttonStyle(.shBar)
                .foregroundStyle(sh.textSecondary)
                .disabled(sending)
                .accessibilityHint("Deletes the comments you haven't sent")
            if let onPost {
                Button("Comment on GitHub", action: onPost)
                    .buttonStyle(.shBar)
                    .disabled(sending)
                    .help("Post your comments on the pull request as a review")
            }
            Button(action: onSend) {
                HStack(spacing: SH.Space.s) {
                    Text(sendTitle).fontWeight(.semibold).shShimmer(active: sending)
                    Text("⌘↩").font(.sh(.micro, weight: .regular)).foregroundStyle(sh.textTertiary)
                }
            }
            .buttonStyle(.shBar)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(sending)
            .help("\(sendTitle) (⌘↩)")
            .accessibilityHint(sendTitle == "Send to agent" ? "Sends your comments as the agent's next message" : sendTitle)
        }
        .padding(.leading, SH.Space.xl)
        .padding(.trailing, SH.Space.l - SH.Space.xxs)
        .frame(maxWidth: .infinity, minHeight: SHChangesMetrics.sendBarHeight, alignment: .leading)
        .background(sh.bgRaised)
        .overlay(alignment: .top) { SHHairline() }
        .accessibilityElement(children: .contain)
    }
}

#Preview("Review send bar") {
    SHPreviewBoth {
        VStack(spacing: 0) {
            SHReviewSendBar(count: "1 comment", detail: "on outbox.go, not sent yet", onDiscard: {}, onSend: {})
        }
        .frame(width: 620)
    }
}
