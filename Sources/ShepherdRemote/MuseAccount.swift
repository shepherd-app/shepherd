import Foundation
import ShepherdProtocol

/// The host owns both credentials. Only its subscription is shared with standalone Muse Code.
public struct MuseAccount: Sendable {
    public let host: String

    public init(host: String) { self.host = host }

    /// Never let a paired host send credentials to another site, a custom scheme, or a lookalike domain.
    public static func verificationURL(_ address: String?) -> URL? {
        HostSignInProgress.museVerificationURL(address)
    }

    public var sharing: String { "Shepherd shares this login with Muse Code on \(host)." }
    public var warning: String { "Signing out also signs out Muse Code on \(host)." }

    public func subscription(_ row: HostProviderStatus) -> String {
        switch row.auth {
        case .checkFailed: "Couldn’t check subscription"
        case .signedIn: HostInventoryPresentation.subscriptionUsage(row) ?? row.detail.flatMap { $0.isEmpty ? nil : $0 } ?? "Signed in on \(host)"
        case .expired: "Expired · sign in again"
        case .signingIn: "Signing in…"
        default: "Use your Muse Code plan"
        }
    }

    public static func key(_ row: HostProviderStatus) -> String {
        switch row.auth {
        case .checkFailed: "Couldn’t check API key"
        case .apiKey: row.detail ?? "API key saved"
        case .environment: row.detail.map { "From \($0)" } ?? "From the host’s environment"
        default: "No API key"
        }
    }
}
