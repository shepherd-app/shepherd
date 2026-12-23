import Foundation
import ShepherdCore
import ShepherdProtocol

/// Shepherd's own copy of OpenAI's Codex CLI: what it must be before a thread runs on it.
public enum CodexInstallation: HarnessProgram {
    typealias Status = HarnessProgramStatus<CodexInstallation>

    public static let engine = AgentEngine.codex
    /// Codex finds its helpers from its own place, so the package's folders are kept as they are.
    public static let program = "bin/codex"
    /// The oldest version whose `codex app-server` Shepherd runs.
    public static let minimumVersion = "0.154.0"
    public static let team = "2DC432GLL2"
    public static let discovery = CodexDiscovery(runtimes: .own)
    public static let stillChecking = "Shepherd is still checking Codex. Try again."

    /// A paired Mac or a phone shows these as they are, so none says "this Mac".
    public static func reason(_ status: HarnessProgramStatus<CodexInstallation>) -> String? {
        switch status {
        case .missing: "Install Codex in Settings ▸ Codex."
        case .unsigned: "Codex isn’t signed by OpenAI, so Shepherd won’t run it. Reinstall it."
        case .unreadable: "Couldn’t read Codex’s version. Check again, or reinstall it."
        case .tooOld(let version): "Codex \(version) is too old. Update it to \(minimumVersion) or later."
        case .ready: nil
        }
    }

    /// The version in what `codex --version` printed (`codex-cli 0.154.0`); nil when no line names one.
    public static func version(in output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            if let match = line.firstMatch(of: #/^codex-cli ([0-9]{1,8}\.[0-9]{1,8}\.[0-9]{1,8})/#) { return String(match.1) }
        }
        return nil
    }

    public static func environment(support: URL, loginPath: String?) throws -> [String: String] {
        let home = support.appendingPathComponent("codex", isDirectory: true)
        try CodexHarness.makeHome(home)
        return CodexHarness.processEnvironment(inherited: ProcessInfo.processInfo.environment, loginPath: loginPath, home: home)
    }
}

public typealias CodexDiscovery = HarnessDiscovery<CodexInstallation>
