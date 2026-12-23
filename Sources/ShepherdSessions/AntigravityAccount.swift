import Foundation
import ShepherdProtocol

/// What Settings ▸ Antigravity reads of the installed agy, as the one row of its account answer. agy owns the sign-in:
/// Shepherd reads no token, email or plan.
public struct AntigravityAccount: Sendable {
    public static let provider = "google"
    public static let unknownSignIn = "Couldn’t check sign-in."

    let discovery: AntigravityDiscovery
    let catalog: AntigravityModelCache

    public init() {
        discovery = .shared
        catalog = .shared
    }

    init(discovery: AntigravityDiscovery, catalog: AntigravityModelCache) {
        self.discovery = discovery
        self.catalog = catalog
    }

    /// `detail` is the version of an agy threads can run on; without one, `problem` says why none can. With one, `auth`
    /// is the sign-in, and `problem` that it couldn't be checked. Blocking: it may verify agy and run it.
    public func read(force: Bool) -> HostProviderStatus {
        var row = HostProviderStatus(id: Self.provider, name: "Google", badge: "Subscription", auth: .notSignedIn)
        let status = discovery.refresh(force: force)
        guard case .ready(let version, let binary) = status else {
            row.problem = status.reason
            return row
        }
        row.detail = version
        let environment = AntigravityHarness.environment(inherited: discovery.inherited(), loginPath: discovery.loginPath)
        switch AntigravityModels.signedIn(binary: binary, environment: environment) {
        case true?: row.auth = .signedIn
        case false?: break
        case nil: row.problem = Self.unknownSignIn
        }
        return row
    }

    /// Asks agy for its models again next time. Blocking: it waits for a probe under way.
    public func forgetModels() { catalog.clear() }
}
