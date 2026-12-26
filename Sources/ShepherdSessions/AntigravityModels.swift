import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// agy's models, read through `agy acp` without sending a prompt or choosing anything, and whether it is signed in.
enum AntigravityModels {
    enum Failure: Error, LocalizedError, CustomStringConvertible, Equatable {
        case signedOut, unavailable

        var description: String {
            switch self {
            case .signedOut: "Sign in to Antigravity in Settings ▸ Antigravity."
            case .unavailable: "Antigravity didn't return its models."
            }
        }
        var errorDescription: String? { description }
    }

    /// The probe's one conversation, reused so agy's history doesn't gain one at every look.
    private struct Saved: Codable {
        var sessionId: String
    }

    /// `agy login --status`: 0 signed in, 1 not; nil when it said neither.
    static func signedIn(binary: URL, environment: [String: String], timeout: TimeInterval = 10) -> Bool? {
        guard let result = try? BoundedCommand.run([binary.path, "login", "--status"], environment: environment, input: Data(),
                                                   timeout: timeout, outputLimit: 64 << 10) else { return nil }
        return result.status == 0 ? true : result.status == 1 ? false : nil
    }

    /// Only the current model's thought levels are known: reading another's means selecting it, and Google's docs don't say
    /// that agy leaves the person's own default alone then.
    static func probe(binary: URL, home: URL, environment: [String: String], timeout: TimeInterval = 15) throws -> ModelListing {
        let directory = home.appendingPathComponent("probe", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("session.json")
        var session = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) }?.sessionId

        var lines = AntigravityLines()
        var models = [String](), current: String?, levels = [String]()
        var named: [(id: String, name: String?)] = []
        var signedOut = false, nextID = 0, skipped = 0
        /// What the reply awaited answers.
        var step = "initialize"

        func send(_ method: String, _ params: AntigravityFrame) throws -> Data {
            nextID += 1
            var data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": nextID, "method": method, "params": params],
                                                  options: .withoutEscapingSlashes)
            data.append(10)
            return data
        }
        func open(resuming: Bool) throws -> Data {
            step = resuming ? "resume" : "new"
            var params: AntigravityFrame = ["cwd": directory.path, "mcpServers": [AntigravityFrame]()]
            if resuming { params["sessionId"] = session }
            return try send(resuming ? "session/resume" : "session/new", params)
        }
        /// The next request, or nil when the probe is over.
        func take(_ frame: AntigravityFrame) throws -> Data? {
            if frame["method"] != nil {
                guard let id = frame["id"] else { return Data() }
                var data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id,
                    "error": ["code": -32601, "message": "Method not found"] as AntigravityFrame])
                data.append(10)
                return data
            }
            guard frame["id"] as? Int == nextID else { return Data() }
            let result = frame["result"] as? AntigravityFrame
            let code = (frame["error"] as? AntigravityFrame)?["code"] as? Int
            if code == -32000 { signedOut = true; return nil }
            switch step {
            case "initialize":
                guard result?["protocolVersion"] as? Int == 1 else { return nil }
                return try open(resuming: session != nil)
            case "resume", "new":
                let options = result?["configOptions"]
                guard let option = AntigravityOption.find("model", in: options) else {
                    // Lost, or resumed without its options, which agy need not send: a new one replaces it, once.
                    return step == "resume" ? try open(resuming: false) : nil
                }
                if step == "new" {
                    guard let id = result?["sessionId"] as? String else { return nil }
                    session = id
                    try JSONEncoder().encode(Saved(sessionId: id)).write(to: file, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                }
                models = option.choices.map { $0.value }.filter(AntigravityHarness.validModel)
                skipped = option.choices.count - models.count
                named = option.choices.map { ("google/" + $0.value, $0.name) }
                current = option.current.flatMap { models.contains($0) ? $0 : nil }
                levels = AntigravityOption.find("thought_level", in: options)?.levels ?? []
                step = "close"
                return try send("session/close", ["sessionId": session ?? ""])
            default: return nil
            }
        }

        let hello = try send("initialize", ["protocolVersion": 1, "clientInfo": ["name": "shepherd", "version": "1"],
            "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false] as AntigravityFrame])
        do {
            _ = try BoundedCommand.run([binary.path, "acp"], directory: directory, directoryFD: nil, environment: environment,
                input: hello, timeout: timeout, outputLimit: 8 << 20, exchange: { chunk in
                    var reply = Data()
                    for frame in try lines.append(chunk) {
                        guard let data = try take(frame) else { return nil }
                        reply.append(data)
                    }
                    return reply
                })
        } catch BoundedCommand.Failure.timedOut where !models.isEmpty {
            // Only the close went unanswered.
        }
        if signedOut { throw Failure.signedOut }
        guard !models.isEmpty else { throw Failure.unavailable }
        if skipped > 0 { ShepherdLog.warning("Antigravity listed \(skipped) models whose ids Shepherd can't use") }
        let ids = models.map { "google/" + $0 }
        let known = current.map { "google/" + $0 }
        return ModelListing(models: ids, defaultModel: known ?? ids.first, withoutThinking: levels.isEmpty ? known.map { [$0] } ?? [] : [],
                            thinkingLevels: levels.isEmpty ? nil : known.map { [$0: levels] },
                            names: ModelListing.names(named.filter { ids.contains($0.id) }))
    }
}

/// The last probe's answer: an unchanged agy is asked again after an hour, for new models, or on Check again (`clear`). A failure is kept a minute, or
/// until a picker's Try again (`forgetFailure`).
final class AntigravityModelCache: @unchecked Sendable {
    static let shared = AntigravityModelCache()

    private struct Entry {
        var binary: String
        var modified: Date?
        var until: Date
        var answer: Result<ModelListing, any Error>
    }

    /// One probe at a time; the probe blocks, so this is never called on the server queue or main.
    private let lock = NSLock()
    private var entry: Entry?

    func models(binary: URL, fresh: Bool = false, now: () -> Date = { Date() }, probe: () throws -> ModelListing) throws -> ModelListing {
        lock.lock()
        defer { lock.unlock() }
        let modified = (try? FileManager.default.attributesOfItem(atPath: binary.path))?[.modificationDate] as? Date
        if !fresh, let entry, entry.binary == binary.path, entry.modified == modified, now() < entry.until { return try entry.answer.get() }
        let answer = Result(catching: probe)
        let until = if case .success = answer { now().addingTimeInterval(3600) } else { now().addingTimeInterval(60) }
        entry = Entry(binary: binary.path, modified: modified, until: until, answer: answer)
        return try answer.get()
    }

    func forgetFailure() {
        lock.lock()
        defer { lock.unlock() }
        if case .failure? = entry?.answer { entry = nil }
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        entry = nil
    }
}
