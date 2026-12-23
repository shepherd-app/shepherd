import SwiftUI

// PiAuthStates: every sign-in part in its states, light and dark.

#Preview("Sign-in sheet parts") {
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            SHSheetHeader("Sign in to Anthropic", subtitle: "With your Claude Pro or Max subscription", close: {})
            SHSignInSteps {
                SHSignInStepRow("Opened claude.ai in your browser", state: .done)
                SHSignInStepRow("Waiting for you in the browser", note: "Approve Shepherd on claude.ai. This closes by itself when you’re done.", state: .now)
                SHSignInStepRow("Save the sign-in to Shepherd’s pi", state: .pending)
            }
            SHDeviceCode("8F3K-Q2WD")
            SHFailureBox("Another sign-in is using localhost:1455",
                         detail: "Probably Codex CLI or your terminal pi’s /login, mid-way. Finish or cancel it there, then try again.")
            SHFailureBox("~/.pi/agent/auth.json", detail: "Unexpected token } in JSON at line 31, column 5", monoTitle: true, monoDetail: true)
            SHSheetFooter {
                Button("Copy link") {}.buttonStyle(.sh(.ghost))
            } actions: {
                Button("Cancel") {}.buttonStyle(.sh(.ghost))
                Button("Open browser again") {}.buttonStyle(.sh(.secondary))
            }
        }
        .frame(width: 500)
    }
}

#Preview("Agent not signed in") {
    SHPreviewBoth {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            SHAgentNotSignedInCard(provider: "Anthropic", model: "claude-opus",
                                   reason: "Anthropic’s sign-in was skipped when your pi came over, so the agent is waiting for you. Your message is kept.",
                                   time: "9:43 AM", signIn: {}) {
                Button("Use another model") {}.buttonStyle(.plain)
            }
            SHSidebarRow("Plan shepherd extensions", leading: .waiting, accessory: .text("waiting"))
                .frame(width: 232)
        }
        .frame(width: 760)
    }
}
