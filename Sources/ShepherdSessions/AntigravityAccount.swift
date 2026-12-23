import Foundation
import ShepherdProtocol

/// What Settings ▸ Antigravity reads of the installed agy, as the one row of its account answer, and agy's own
/// `agy login`. agy does the sign-in and keeps it: Shepherd reads no token, email or plan, only
/// the quota `agy usage` answers.
public struct AntigravityAccount: Sendable {
    public static let provider = "google"
    public static let unknownSignIn = "Couldn’t check sign-in."

    let discovery: AntigravityDiscovery
    let catalog: AntigravityModelCache
    /// nil where there is no folder to keep limits in: none are read.
    let usage: AntigravityUsage?

    /// `home` is Antigravity's own folder under Shepherd's support directory.
    public init(home: URL) {
        discovery = .shared
        catalog = .shared
        usage = AntigravityUsage(home: home)
    }

    init(discovery: AntigravityDiscovery, catalog: AntigravityModelCache, usage: AntigravityUsage? = nil) {
        self.discovery = discovery
        self.catalog = catalog
        self.usage = usage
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
        case true?:
            row.auth = .signedIn
            let known = usage?.known()
            row.usage = known?.windows
            row.usageObservedAt = known?.observedAt
        case false?: usage?.clear()
        case nil: row.problem = Self.unknownSignIn
        }
        return row
    }

    /// Asks agy for the limits again when the kept ones are a minute old, and says whether they changed. Blocking.
    public func refreshUsage() -> Bool {
        guard let usage, case .ready(_, let binary) = discovery.refresh() else { return false }
        let environment = AntigravityHarness.environment(inherited: discovery.inherited(), loginPath: discovery.loginPath)
        return usage.refresh(binary: binary, environment: environment)
    }

    package enum SignIn: Sendable {
        /// agy opens this Mac's browser, which answers on agy's loopback.
        case browser
        /// Google's page shows a code, which comes back through `Attempt.send`: for a browser on another device.
        case code
    }

    /// A sign-in under way, as its owner cancels or answers it.
    package final class Attempt: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var answer = Data()

        package init() {}
        package func cancel() { lock.withLock { cancelled = true } }
        package var isCancelled: Bool { lock.withLock { cancelled } }
        package func send(_ code: String) { lock.withLock { answer = Data((code + "\n").utf8) } }

        fileprivate func take() throws -> Data {
            try lock.withLock {
                if cancelled { throw CancellationError() }
                defer { answer = Data() }
                return answer
            }
        }
    }

    package static let signInFailed = RemoteCreateAgentError("Google sign-in didn’t finish. Try signing in again.")
    private static let unconfirmed = RemoteCreateAgentError("Google sign-in finished, but Antigravity couldn’t confirm it was saved. "
        + "Check that this Mac’s login keychain is unlocked, then try again.")

    /// Runs `agy login` until the person approves it, it fails, `attempt` is cancelled or the time runs out. `page` is
    /// told Google's address and nothing else agy prints. Blocking.
    package func login(_ flow: SignIn, attempt: Attempt, timeout: TimeInterval = 300,
                       page: @escaping @Sendable (String) -> Void) throws {
        guard case .ready(_, let binary) = discovery.refresh() else {
            throw RemoteCreateAgentError(discovery.unavailableReason ?? Self.signInFailed.message)
        }
        let environment = AntigravityHarness.environment(inherited: discovery.inherited(), loginPath: discovery.loginPath)
        let deadline = ContinuousClock.now + .seconds(timeout)
        // The next account's limits aren't this one's.
        usage?.clear()
        defer { usage?.clear() }
        var lines = Data(), found = false
        let result: BoundedCommand.Result
        do {
            result = try BoundedCommand.run([binary.path, "login"] + (flow == .code ? ["--no-browser"] : []),
                directoryFD: nil, environment: environment, timeout: timeout, outputLimit: 64 << 10,
                exchange: { chunk in
                    guard !found else { return Data() }
                    lines.append(chunk)
                    guard lines.count <= 64 << 10 else { throw Self.signInFailed }
                    while !found, let end = lines.firstIndex(of: 10) {
                        let words = String(decoding: lines[..<end], as: UTF8.self).split(whereSeparator: \.isWhitespace)
                        lines.removeSubrange(...end)
                        if let address = words.map(String.init).first(where: { HostSignInProgress.antigravityAuthorizationURL($0) != nil }) {
                            found = true
                            page(address)
                        }
                    }
                    return Data()
                },
                // Polled whether or not agy says anything, so it keeps the time and hears a cancel.
                streamInput: {
                    guard ContinuousClock.now < deadline else { throw Self.signInFailed }
                    return try attempt.take()
                })
        } catch let error as RemoteCreateAgentError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.signInFailed
        }
        guard result.status == 0 else { throw Self.signInFailed }
        guard AntigravityModels.signedIn(binary: binary, environment: environment) == true else { throw Self.unconfirmed }
    }

    /// Asks agy for its models again next time. Blocking: it waits for a probe under way.
    public func forgetModels() { catalog.clear() }
}
