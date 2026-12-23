import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Shepherd's own copy of Google's Antigravity CLI (`agy`): what it must be before a thread runs on it.
public enum AntigravityInstallation: HarnessProgram {
    typealias Status = HarnessProgramStatus<AntigravityInstallation>

    public static let engine = AgentEngine.antigravity
    public static let program = "agy"
    /// The first version whose `agy acp` Shepherd runs.
    public static let minimumVersion = "1.6.1"
    public static let team = "EQHXZ8M8AV"
    public static let discovery = AntigravityDiscovery(runtimes: .own)
    public static let stillChecking = "Shepherd is still checking Antigravity on this Mac. Try again."

    public static func reason(_ status: HarnessProgramStatus<AntigravityInstallation>) -> String? {
        switch status {
        case .missing: AntigravityPresentation.notInstalled
        case .unsigned: "Antigravity isn’t signed by Google, so Shepherd won’t run it. Reinstall it."
        case .unreadable: "Couldn’t read Antigravity’s version. Check again, or reinstall it."
        case .tooOld(let version): "Antigravity \(version) is too old. Update it to \(minimumVersion) or later."
        case .ready: nil
        }
    }

    /// The version in what `agy --version` printed, as written; nil when its first line names none.
    public static func version(in output: String) -> String? {
        guard let line = output.split(whereSeparator: \.isNewline).first,
              let match = line.firstMatch(of: #/(?:^|[^0-9.])([0-9]{1,8}\.[0-9]{1,8}\.[0-9]{1,8})/#) else { return nil }
        return String(match.1)
    }

    public static func environment(support: URL, loginPath: String?) -> [String: String] {
        AntigravityHarness.environment(inherited: ProcessInfo.processInfo.environment, loginPath: loginPath)
    }
}

public typealias AntigravityDiscovery = HarnessDiscovery<AntigravityInstallation>

extension HarnessDiscovery<AntigravityInstallation> {
    /// Signs in from a terminal: agy opens the browser itself. The variable stops agy from updating the managed copy.
    public var signInCommand: String? {
        guard case .ready(_, let binary)? = snapshot else { return nil }
        return "\(AntigravityHarness.noUpdates.name)=\(AntigravityHarness.noUpdates.value) \(CaptureSummary.shellQuoted(binary.path)) login"
    }
}
