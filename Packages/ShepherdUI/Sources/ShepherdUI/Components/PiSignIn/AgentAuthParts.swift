import SwiftUI

// An agent's thread once it can't start because it isn't signed in (PiAuthStates,
// AgentNotSignedIn).

/// "Not signed in to Anthropic" (`AgentNotSignedInCard(provider:)`): a raised card at the end of
/// the thread with Use another model and Sign in to <provider> as words.
public struct SHAgentNotSignedInCard<Models: View>: View {
    let provider: String
    let model: String?
    let reason: String
    let time: String?
    let signIn: () -> Void
    let models: Models

    /// `reason` follows "This agent uses `model`." ("Anthropic’s sign-in was skipped when your pi
    /// came over, so the agent is waiting for you. Your message is kept."). `models` is Use another
    /// model's control.
    public init(provider: String, model: String?, reason: String, time: String? = nil, signIn: @escaping () -> Void,
                @ViewBuilder models: () -> Models) {
        self.provider = provider
        self.model = model
        self.reason = reason
        self.time = time
        self.signIn = signIn
        self.models = models()
    }

    public var body: some View {
        let sh = Color.sh
        let M = SHPiSignInMetrics.self
        // The board's card (`gss-card`): a raised, lifted card at radius 14, 14 over and 16 in; the title, a line under it, and the
        // two actions as words at the right.
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: SH.Space.l) {
                Text("Not signed in to \(provider)")
                    .font(.shSans(M.noticeTitleSize, .semibold))
                    .foregroundStyle(sh.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let time {
                    Text(time).font(.shMono(M.timeSize)).foregroundStyle(sh.textTertiary).fixedSize()
                }
            }
            message
                .shText(size: M.noticeTitleSize, lineHeight: M.noticeLine)
                .foregroundStyle(sh.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.top, M.noticeGap)
            HStack(spacing: M.footerGap) {
                Spacer(minLength: 0)
                models
                Button(action: signIn) {
                    Text("Sign in to \(provider)").font(.shSans(M.noticeTitleSize, .medium)).foregroundStyle(sh.textPrimary)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, M.noticeActionsTop)
        }
        .padding(.vertical, M.noticeVertical)
        .padding(.horizontal, M.noticeHorizontal)
        .frame(maxWidth: .infinity, alignment: .leading)
        .shCard(radius: M.noticeRadius, lift: true)
        .accessibilityElement(children: .contain)
    }

    private var message: Text {
        guard let model else { return Text(reason) }
        return Text("This agent uses ") + Text(model).font(.shMono(SHPiSignInMetrics.noticeMonoSize)).foregroundColor(Color.sh.textPrimary) + Text(". ") + Text(reason)
    }
}
