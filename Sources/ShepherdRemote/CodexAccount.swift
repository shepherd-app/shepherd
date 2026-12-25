import Foundation
import ShepherdProtocol

/// Settings ▸ Codex's words, the same on the Mac, the iPhone and the iPad. The host keeps the one sign-in.
public struct CodexAccount: Sendable {
    /// What a Codex thread may do, which Ask before acting decides.
    public static func access(asks: Bool) -> String {
        asks ? "Codex threads work in a sandbox and ask before going outside it."
            : "Codex threads run with full access: they change files and run commands without asking."
    }
    public static let home = "Codex keeps its own sign-in here. Threads don't use the sign-in, settings or history in ~/.codex, "
        + "except its hooks while the .codex reader in Settings ▸ Hooks is on."
    /// The host's note when it has no Codex.
    public static let notInstalled = "Not installed"
    public static let deviceHelp = "If ChatGPT refuses the code, turn on device code sign-in in ChatGPT's security settings."

    /// Never let a paired host send a sign-in to another site, a custom scheme or a lookalike domain.
    public static func verificationURL(_ address: String?) -> URL? {
        HostSignInProgress.codexVerificationURL(address)
    }

    /// What signing in to `row` would replace, as Codex keeps one login; nil when it replaces nothing.
    public static func replaces(_ row: HostProviderStatus, among rows: [HostProviderStatus]) -> String? {
        guard !row.isSignedIn, let other = rows.first(where: { $0.id != row.id && $0.isSignedIn }) else { return nil }
        return other.badge == "Subscription" ? "This replaces your ChatGPT sign-in." : "This replaces your API key."
    }

    public static func subscription(_ row: HostProviderStatus) -> String {
        switch row.auth {
        case .signedIn: HostInventoryPresentation.subscriptionUsage(row) ?? row.detail.flatMap { $0.isEmpty ? nil : $0 } ?? "Signed in"
        case .expired: "Expired · sign in again"
        case .signingIn: "Signing in…"
        default: "Use your ChatGPT plan"
        }
    }

    public static func key(_ row: HostProviderStatus) -> String {
        row.auth == .apiKey ? row.detail ?? "API key saved" : "No API key"
    }

    /// What a client says under a host's Codex switch when its codex can't run threads; `note` is that host's row.
    public static func unavailable(note: String, host: String) -> String {
        if note == notInstalled { return "Install Codex on \(host) in Shepherd Settings before signing in." }
        if note == "Checking" { return "Checking Codex on \(host)…" }
        // "0.140.0, needs 0.154.0" (`CodexHarness.note`).
        let parts = note.components(separatedBy: ", needs ")
        if parts.count == 2 { return "Codex \(parts[0]) is too old. Update it to \(parts[1]) or later." }
        return "\(note.trimmingCharacters(in: CharacterSet(charactersIn: ".")))."
    }
}
