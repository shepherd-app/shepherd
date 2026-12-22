import Foundation

/// Whether this build talks to sandbox or production APNs.
///
/// The `aps-environment` entitlement is set per build configuration via `$(APS_ENVIRONMENT)`:
/// - **Debug** → `development` (APNs sandbox)
/// - **Release / Nightly** → `production` (APNs production; TestFlight uses production)
///
/// This enum mirrors that with `#if DEBUG`. No receipt sniffing, no private entitlement APIs.
enum PushEnvironment: String, Codable, Sendable {
    case sandbox, production

    /// Matches the `aps-environment` entitlement for this build configuration.
    static let current: PushEnvironment = {
        #if DEBUG
        return .sandbox
        #else
        return .production
        #endif
    }()
}
