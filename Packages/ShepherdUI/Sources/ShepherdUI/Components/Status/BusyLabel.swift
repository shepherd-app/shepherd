import SwiftUI

/// A busy word: "Loading…", "Saving…", "Checking…". Nothing in Shepherd spins; work in progress is
/// words that shimmer (`shShimmer(active:)`, a Core Animation band that rests while its layout is
/// hidden and is plain under Reduce Motion). Use it where a busy place has no words of its own;
/// where it does, shimmer those instead.
public struct SHBusyLabel: View {
    let title: String
    let font: Font?

    public init(_ title: String, font: Font? = nil) {
        self.title = title
        self.font = font
    }

    public var body: some View {
        Text(title)
            .font(font ?? .sh(.caption))
            .lineLimit(1)
            .shShimmer(active: true)
    }
}

extension View {
    /// Words that say a page is waiting: shown only once the wait is long enough to notice, so a quick answer never flashes them.
    public func shOnLongWait() -> some View { modifier(LongWait()) }
}

private struct LongWait: ViewModifier {
    @State private var noticed = false

    func body(content: Content) -> some View {
        content
            .opacity(noticed ? 1 : 0)
            .accessibilityHidden(!noticed)
            .task {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { noticed = true }
            }
    }
}
