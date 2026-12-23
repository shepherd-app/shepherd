import Foundation

/// `Resources/stub-agy.py` installed as an executable named `agy` in a test's own folder, with the scenario it follows.
/// It is unsigned, so a test gives the discovery a verifier that accepts it.
public struct StubAgy: Sendable {
    public let directory: URL
    public var executable: URL { directory.appendingPathComponent("agy") }

    /// One launch of the stub, as it saw it.
    public struct Launch: Decodable, Sendable {
        public var argv: [String]
        public var cwd: String
        /// The names of its environment variables.
        public var env: [String]
    }

    public init(in directory: URL, version: String = "1.6.2", versionStatus: Int = 0, versionHangs: Bool = false,
                signedIn: Bool = true, acp: [String: String] = [:]) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = Bundle.module.url(forResource: "stub-agy", withExtension: "py")!
        try FileManager.default.copyItem(at: source, to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        try script(version: version, versionStatus: versionStatus, versionHangs: versionHangs, signedIn: signedIn, acp: acp)
    }

    /// Installed under `root` as Shepherd's own copy is (`HarnessRuntimeStore`).
    public init(installedIn root: URL, version: String = "1.6.2", versionStatus: Int = 0, versionHangs: Bool = false,
                signedIn: Bool = true, acp: [String: String] = [:]) throws {
        let folder = root.appendingPathComponent("antigravity", isDirectory: true)
        try self.init(in: folder.appendingPathComponent("versions/1.6.2", isDirectory: true), version: version, versionStatus: versionStatus,
                      versionHangs: versionHangs, signedIn: signedIn, acp: acp)
        try Data(#"{"active":"1.6.2"}"#.utf8).write(to: folder.appendingPathComponent("current.json"))
    }

    public func script(version: String = "1.6.2", versionStatus: Int = 0, versionHangs: Bool = false,
                       signedIn: Bool = true, acp: [String: String] = [:]) throws {
        var orders: [String: Any] = ["version": version, "versionStatus": versionStatus, "versionHangs": versionHangs,
                                     "signedIn": signedIn]
        orders.merge(acp as [String: Any]) { $1 }
        try JSONSerialization.data(withJSONObject: orders)
            .write(to: directory.appendingPathComponent("scenario.json"), options: .atomic)
    }

    /// The JSON-RPC lines the adapter wrote to `agy acp`, in order.
    public func received() -> [String] {
        struct Line: Decodable { var stdin: String }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("log.jsonl")) else { return [] }
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? JSONDecoder().decode(Line.self, from: Data($0)).stdin }
    }

    /// How each `agy acp` heard it should end, in order: `input closed` or `signalled`.
    public func endings() -> [String] {
        struct Line: Decodable { var ended: String }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("log.jsonl")) else { return [] }
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? JSONDecoder().decode(Line.self, from: Data($0)).ended }
    }

    /// The process a `stick` or `background` prompt left behind.
    public var grandchild: Int32? {
        (try? String(contentsOf: directory.appendingPathComponent("grandchild.pid"), encoding: .utf8)).flatMap { Int32($0) }
    }

    public func launches() -> [Launch] {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("log.jsonl")) else { return [] }
        return data.split(separator: UInt8(ascii: "\n")).compactMap { try? JSONDecoder().decode(Launch.self, from: Data($0)) }
    }
}
