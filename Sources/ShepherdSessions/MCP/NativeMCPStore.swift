import Foundation

/// OAuth state shared with pi and the Kestrel credential responder. Preserve opaque fields and
/// unrelated servers. The lock and atomic replacement follow pi's private JSON file convention.
public struct NativeMCPStore: Sendable {
    private let home: URL
    private var file: URL { home.appendingPathComponent("mcp-auth.json") }
    public init(home: URL) { self.home = home }

    public enum Failure: Error { case invalidStore, invalidState }

    public func read(_ signIn: KestrelMCP.SignIn) throws -> Data? {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        if data.isEmpty { return nil }
        guard let states = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalidStore }
        for key in KestrelMCPCredentials.Stored.keys(signIn, piHome: home) {
            guard let value = states[key] else { continue }
            guard let entry = value as? [String: Any] else { throw Failure.invalidState }
            return try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
        }
        return nil
    }

    /// A nil state signs out, including any older key that would otherwise sign this server back in.
    public func write(_ state: Data?, for signIn: KestrelMCP.SignIn) throws {
        let value = try state.map { data in
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.invalidState }
            return object
        }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let notes = try PiSettingsFile(url: file).update { states in
            // PiSettingsFile treats a failed read as empty. Never replace an unreadable credential store.
            if states.isEmpty, FileManager.default.fileExists(atPath: file.path) { _ = try Data(contentsOf: file) }
            let keys = KestrelMCPCredentials.Stored.keys(signIn, piHome: home)
            for key in keys.dropFirst() { states[key] = nil }
            states[keys[0]] = value
            return []
        }
        guard notes.isEmpty else { throw Failure.invalidStore }
    }
}
