import Foundation
import ShepherdCore
import ShepherdProtocol

/// Settings on the iPhone and the iPad: each page's value on the list, and what a host's form says. The rows' own words are
/// `SettingsCatalog`'s.
public enum HostSettingsPresentation {
    /// Defaults' value: the model as its harness names it ("Claude Opus"), else without its provider ("claude-opus"), or
    /// "Agent’s default".
    public static func defaultsValue(_ settings: HostSettings, names: ModelNameLookup = .none) -> String {
        guard let model = settings.defaultModel, !model.isEmpty else { return "Agent’s default" }
        return names.name(of: model) ?? model.split(separator: "/").last.map(String.init) ?? model
    }

    /// Extensions' value: how many load, Shepherd's that are on and the host's own ("6").
    public static func extensionsValue(_ settings: HostSettings) -> String {
        String(settings.bundledExtensions.filter(\.on).count + settings.installedExtensions.count)
    }

    /// Pi's system addendum is separate from shared instructions.
    public static func instructionsValue(_ snapshot: InstructionsSnapshot) -> String {
        snapshot.agents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "None" : InstructionFile.agents.fileName
    }

    /// Experiments' value: "1 on" or "Off" (Suggested instructions is the one experiment).
    public static func experimentsValue(on: Bool) -> String {
        on ? "1 on" : "Off"
    }

    /// The agent a host runs, as About says it: "agent 0.87.1". Beside the Pi page (the iPad's
    /// list foot) it names the program, "pi 0.87.1", as the Mac's Settings footer does.
    public static func agentVersion(_ settings: HostSettings?, namingPi: Bool = false) -> String? {
        settings?.piVersion.map { "\(namingPi ? "pi" : "agent") \($0)" }
    }

    /// A host's form: what happens to its agents when Shepherd is quit there
    /// (`HostSettings.backgroundService`); nil when the host doesn't say.
    public static func backgroundService(_ settings: HostSettings?, host: String) -> String? {
        switch settings?.backgroundService {
        case true?: "\(host) keeps agents running when Shepherd is quit."
        case false?: "\(host) stops its agents when Shepherd is quit. Turn on Shepherd in Login Items on the Mac to keep them running."
        case nil: nil
        }
    }
}
