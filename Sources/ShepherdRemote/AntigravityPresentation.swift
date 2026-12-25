import Foundation
import ShepherdProtocol

/// What Settings ▸ Antigravity says, on the Mac, iPhone and iPad. `account` is the host's one row: its `detail` is the
/// version of an installed agy threads can run on, and without it `problem` says why none can. `harness` is the host's switch row,
/// which stands in until the account is read.
public struct AntigravityPresentation: Equatable, Sendable {
    public static let fullAccess = "Antigravity threads run with full access: they edit files and run commands without asking. "
        + "Deny rules in your own Antigravity settings still apply."
    public static let restricted = "Loops and threads sent from another Mac ask first, and so do the threads they start, "
        + "unless your own Antigravity settings allow it."
    public static let asking = "Antigravity threads ask before acting. Allow and deny rules in your own Antigravity settings still apply."
    /// What the page says Antigravity threads may do, which Ask before acting decides.
    public static func access(asks: Bool) -> [String] { asks ? [asking] : [fullAccess, restricted] }
    public static let thisMac = "this Mac"
    /// The host's `problem` when Antigravity isn't installed. Nothing is broken then, so it isn't drawn as a problem.
    public static let notInstalled = "Install Antigravity in Settings ▸ Antigravity on this Mac."

    public var account: HostProviderStatus?
    public var harness: HostSettings.Harness?
    /// The Mac agy is on, as the sentences name it.
    public var host: String
    /// Whether the version line says "installed on": the Mac's page does, a phone's names the Mac alone.
    public var saysInstalled: Bool

    public init(account: HostProviderStatus?, harness: HostSettings.Harness?, host: String = AntigravityPresentation.thisMac,
                saysInstalled: Bool = true) {
        self.account = account
        self.harness = harness
        self.host = host
        self.saysInstalled = saysInstalled
    }

    /// Only an agy that threads can run on has a switch.
    public var offersSwitch: Bool { harness?.installed == true }

    /// The line under Antigravity: its version, or why no thread can run on it.
    public var status: String {
        if let account {
            if let version = account.detail { return installed(version) }
            return onHost(account.problem ?? "")
        }
        switch harness?.installed {
        case true?: return installed(harness?.note ?? "")
        case false?: return harness?.note ?? ""
        // Nothing known yet, for the moment it takes to hear.
        case nil: return ""
        }
    }

    /// Not on the host at all, as Claude Code can be, rather than there and unusable.
    public var isMissing: Bool {
        guard let account else { return harness?.installed == false && harness?.note == "Not installed" }
        return account.detail == nil && account.problem == Self.notInstalled
    }

    /// Whether `status` is a problem to draw as one: an agy is there and no thread can run on it.
    public var statusFailed: Bool {
        guard let account, account.detail == nil, account.problem != nil else { return false }
        return !isMissing
    }

    /// The line under Google, its limits once the host has them; nil while no agy can run.
    public var signIn: String? {
        guard let account, account.detail != nil else { return nil }
        if account.auth == .signedIn { return HostInventoryPresentation.subscriptionUsage(account) ?? "Signed in" }
        if account.problem != nil { return onHost(account.problem ?? "") }
        return "Not signed in"
    }

    public var offersSignIn: Bool {
        guard let account else { return false }
        return account.detail != nil && account.auth != .signedIn
    }

    /// Whether something couldn't be read, so looking again may help. A sign-in looks by itself.
    public var offersCheck: Bool { statusFailed || signInFailed }

    /// Whether `signIn` is a problem: agy didn't say whether it is signed in.
    public var signInFailed: Bool {
        guard let account else { return false }
        return account.detail != nil && account.auth != .signedIn && account.problem != nil
    }

    private func installed(_ version: String) -> String {
        saysInstalled ? "\(version) installed on \(host)" : "\(version) on \(host)"
    }

    /// The host words its reasons about itself.
    private func onHost(_ sentence: String) -> String {
        sentence.replacingOccurrences(of: Self.thisMac, with: host)
    }
}
