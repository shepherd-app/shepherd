import SwiftUI

/// Why something can't start and what to do about it (HarnessReadyMac, HarnessReadyTouch): a raised card with the failed triangle, a
/// title, a quiet line under it, and its actions as words, the first the way forward. In a thread it stands where the reply
/// would; on touch, New thread shows it under the field. Plain values in; what an action does is the caller's.
public struct SHStartProblemCard: View {
    public struct Action: Identifiable {
        public var id: String { title }
        let title: String
        let perform: () -> Void

        public init(_ title: String, perform: @escaping () -> Void) {
            self.title = title
            self.perform = perform
        }
    }

    let title: String
    let message: String
    let source: String?
    let time: String?
    let details: [String]
    let actions: [Action]
    @State private var showsDetails = false

    /// `source` says what was starting and where ("Kestrel, gpt-6, Medium, on Studio"); `details` the harness's own last lines, behind
    /// Details.
    public init(title: String, message: String, source: String? = nil, time: String? = nil, details: [String] = [], actions: [Action]) {
        self.title = title
        self.message = message
        self.source = source
        self.time = time
        self.details = details
        self.actions = actions
    }

    public var body: some View {
        let sh = Color.sh
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
            Image(systemName: "exclamationmark.triangle")
                .font(.sh(.ui, weight: .medium))
                .foregroundStyle(AgentState.failed.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: SH.Space.s) {
                HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
                    Text(title)
                        .font(.sh(.ui, weight: .semibold))
                        .foregroundStyle(sh.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                    if let time { Text(time).font(.sh(.caption)).foregroundStyle(sh.textTertiary).fixedSize() }
                }
                if !message.isEmpty {
                    Text(message)
                        .font(.sh(.ui, weight: .regular))
                        .foregroundStyle(sh.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let source { Text(source).font(.sh(.caption)).foregroundStyle(sh.textTertiary) }
                if !actions.isEmpty || !details.isEmpty { actionRow }
                if showsDetails {
                    Text(details.joined(separator: "\n"))
                        .font(.sh(.mono))
                        .foregroundStyle(sh.textSecondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(SH.Space.m)
                        .background(sh.bgSunken, in: RoundedRectangle(cornerRadius: SH.Radius.m))
                }
            }
        }
        .padding(.vertical, SH.Space.l)
        .padding(.horizontal, SH.Space.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .shCard(radius: SH.Radius.xxl, lift: true)
        .accessibilityElement(children: .contain)
    }

    /// The words wrap onto more lines where one can't hold them (a narrow phone, a large text size).
    private var actionRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
            SHFlowLayout(spacing: SH.Space.xl, lineSpacing: 0) {
                ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                    Button(action: action.perform) {
                        Text(action.title)
                            .font(.sh(.ui, weight: .medium))
                            .foregroundStyle(index == 0 ? Color.sh.textPrimary : Color.sh.textSecondary)
                            .frame(minHeight: Self.actionHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !details.isEmpty {
                Button { withSHAnimation(.disclosure) { showsDetails.toggle() } } label: {
                    HStack(spacing: SH.Space.xs) {
                        Text("Details").font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary)
                        SHTurningChevron(isOpen: showsDetails)
                    }
                    .frame(minHeight: Self.actionHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showsDetails ? "Expanded" : "Collapsed")
            }
        }
    }

    #if os(macOS)
    private static let actionHeight = SH.Height.controlS
    #else
    private static let actionHeight = SH.Height.touch
    #endif
}

#Preview("Start problem card") {
    let card = VStack(spacing: SH.Space.xl) {
        SHStartProblemCard(title: "Couldn’t start: Kestrel isn’t signed in to OpenAI",
                           message: "Nothing has run. Your message is saved here. Sign in, then retry, or choose another model.",
                           source: "Kestrel, gpt-6, Medium, on Studio", time: "5:54 PM", details: ["No credentials for openai"],
                           actions: [.init("Sign in to OpenAI") {}, .init("Retry") {}, .init("Choose model") {}])
        SHStartProblemCard(title: "No harness is set up on Studio",
                           message: "Turn on a harness that’s installed on Studio. To install another, use Shepherd on that Mac.",
                           actions: [.init("Set up harnesses") {}])
    }
    .padding(SH.Space.xl)
    .frame(width: 560)
    .background(Color.sh.bgWindow)
    VStack(spacing: 0) {
        card.environment(\.colorScheme, .light)
        card.environment(\.colorScheme, .dark)
    }
}
