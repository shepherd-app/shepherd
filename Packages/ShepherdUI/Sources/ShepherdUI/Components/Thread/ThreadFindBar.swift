import SwiftUI

/// The find bar's size: as wide as a field that holds a few words and "12 of 120".
public enum SHThreadFindMetrics {
    public static let width: CGFloat = 340
    /// From the top of the thread and from its trailing edge.
    public static let inset: CGFloat = SH.Space.m
}

/// Find in a thread (⌘F, Mac and iPad): a field, the match count, Previous and Next, and Close, floating over the top of the
/// transcript as a popover does. ↩ goes to the next match and ⇧↩ to the previous one; Esc closes (on iOS the caller adds ⇧↩). The caller owns the field's focus, so it can give the field the keyboard as the bar opens and hand it back as it closes.
public struct SHThreadFindBar: View {
    @Binding var query: String
    /// What the field and the bar are called: "Find in thread" here, "Find in Page" over a web page.
    let prompt: String
    /// "3 of 12", "No matches"; empty while there is no query.
    let count: String
    let focus: FocusState<Bool>.Binding
    let next: () -> Void
    let previous: () -> Void
    let close: () -> Void

    public init(query: Binding<String>, count: String, focus: FocusState<Bool>.Binding,
                next: @escaping () -> Void, previous: @escaping () -> Void, close: @escaping () -> Void,
                prompt: String = "Find in thread") {
        _query = query
        self.prompt = prompt
        self.count = count
        self.focus = focus
        self.next = next
        self.previous = previous
        self.close = close
    }

    public var body: some View {
        let sh = Color.sh
        let none = count.isEmpty || count == "No matches"
        HStack(spacing: SH.Space.s) {
            Image(systemName: "magnifyingglass")
                .font(.sh(.ui))
                .foregroundStyle(sh.textTertiary)
                .accessibilityHidden(true)
            TextField("", text: $query, prompt: Text(prompt).foregroundStyle(sh.textTertiary))
                .textFieldStyle(.plain)
                .font(.sh(.body))
                .foregroundStyle(sh.textPrimary)
                .tint(sh.lantern)
                .focused(focus)
                .accessibilityLabel(prompt)
                #if os(macOS)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) { previous() } else { next() }
                    return .handled
                }
                #endif
                .onKeyPress(.escape) {
                    close()
                    return .handled
                }
                // iOS: Return, which a text field takes before any key press handler (the caller gives it ⇧↩ as a key command, and
                // the keyboard back after Return ends editing).
                .onSubmit(next)
            Text(count)
                .font(.sh(.caption))
                .monospacedDigit()
                .foregroundStyle(sh.textTertiary)
                .fixedSize()
            HStack(spacing: SH.Space.xxs) {
                Button(action: previous) { Image(systemName: "chevron.up") }
                    .accessibilityLabel("Previous match")
                    .shHelp("Previous match", shortcut: "⇧↩")
                Button(action: next) { Image(systemName: "chevron.down") }
                    .accessibilityLabel("Next match")
                    .shHelp("Next match", shortcut: "↩")
            }
            .disabled(none)
            Button(action: close) { Image(systemName: "xmark") }
                .accessibilityLabel("Close find")
                .shHelp("Close", shortcut: "Esc")
        }
        .buttonStyle(.shIcon(size: SH.Height.controlS))
        .padding(.leading, SH.Space.m)
        .padding(.trailing, SH.Space.xs)
        .frame(width: SHThreadFindMetrics.width, height: SH.Height.controlL + SH.Space.s)
        .shPopover()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(prompt)
    }
}

#Preview("Thread find bar") {
    struct Bar: View {
        @State var query: String
        let count: String
        @FocusState var focused: Bool
        var body: some View { SHThreadFindBar(query: $query, count: count, focus: $focused, next: {}, previous: {}, close: {}) }
    }
    return SHPreviewBoth {
        VStack(spacing: SH.Space.l) {
            Bar(query: "", count: "")
            Bar(query: "otters", count: "3 of 12")
            Bar(query: "walrus", count: "No matches")
        }
        .padding(SH.Space.xl)
    }
}
