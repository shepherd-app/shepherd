import Foundation
import ShepherdProtocol

/// The settings on Settings ▸ Pi ▸ Limits that pi reads itself from Shepherd's `settings.json`: its retries, how long it
/// waits on a silent model and how it keeps the prompt cache warm. The file is their only copy. Read and write off main.
public enum PiLimits {
    /// One at a time, so a read after a change sees it and two changes land in the order they came.
    public static let queue = DispatchQueue(label: "com.shepherd.pi-limits", qos: .userInitiated)

    public static let options = [HarnessSettings.Option.retries, HarnessSettings.Option.responseTimeout, HarnessSettings.Option.cacheWarming]

    /// What the file holds, as option values, with the defaults left out. A value the list doesn't offer comes back as it is.
    public static func values(in home: PiHome) -> [String: String] {
        guard let data = try? Data(contentsOf: home.settings),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var values: [String: String] = [:]
        let retry = settings["retry"] as? [String: Any]
        if retry?["enabled"] as? Bool == false {
            values[HarnessSettings.Option.retries] = "0"
        } else if let count = retry?["maxRetries"] as? Int {
            values[HarnessSettings.Option.retries] = String(count)
        }
        if let timeout = settings["httpIdleTimeoutMs"] as? Int { values[HarnessSettings.Option.responseTimeout] = String(timeout) }
        if let warming = settings["cacheWarming"] as? String { values[HarnessSettings.Option.cacheWarming] = warming }
        return values.filter { HarnessSettings.setting("pi", $0.key)?.defaultValue != $0.value }
    }

    /// Writes one choice; nil or the default takes Shepherd's keys back out (cache warming keeps the "streaming"
    /// Shepherd's pi always starts with). Every other key stays.
    public static func set(_ option: String, to value: String?, in home: PiHome) throws {
        try FileManager.default.createDirectory(at: home.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try PiSettingsFile(url: home.settings).update { settings in
            let chosen = value == HarnessSettings.setting("pi", option)?.defaultValue ? nil : value
            switch option {
            case HarnessSettings.Option.retries:
                var retry = settings["retry"] as? [String: Any] ?? [:]
                retry["enabled"] = nil
                retry["maxRetries"] = nil
                if chosen == "0" { retry["enabled"] = false } else if let count = chosen.flatMap(Int.init) { retry["maxRetries"] = count }
                settings["retry"] = retry.isEmpty ? nil : retry
            case HarnessSettings.Option.responseTimeout:
                settings["httpIdleTimeoutMs"] = chosen.flatMap(Int.init)
            case HarnessSettings.Option.cacheWarming:
                settings["cacheWarming"] = PiHome.cacheWarming(chosen)
            default: break
            }
            return []
        }
    }
}
