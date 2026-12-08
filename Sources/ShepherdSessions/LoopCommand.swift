import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// `Shepherd --loop …`: what `shepherd-cli loop` runs, for agents and scripts outside Shepherd (Claude Code, Codex, a cron job). It reads
/// this Mac's own host over `host.sock`, as the app does, and prints what `loop_list` and `loop_read` say (`LoopContext`), or drops a
/// signal in a goal loop's inbox. Local only: it never reaches another Mac.
///
///     loop list [--json]
///     loop context <loop> [--json]
///     loop signal <loop> <file|->
public enum LoopCommand {
    public static let argument = "--loop"
    /// The exit status for words it doesn't take, when no host answers on `host.sock`, and when the host refuses.
    public static let usageStatus: Int32 = 2
    public static let notRunningStatus: Int32 = 3
    public static let refusedStatus: Int32 = 4
    /// The most of a signal it sends (the inbox keeps 64 KB of the newest files in all).
    public static let signalLimit = 64 * 1024

    public static let usage = """
    Usage: shepherd-cli loop list [--json]
           shepherd-cli loop context <loop> [--json]
           shepherd-cli loop signal <loop> <file|->

    <loop> is a loop's id or its name. context prints what an agent's loop_read gets; signal drops a file (or stdin) in a
    goal loop's inbox, which its next Suggest step reads.
    """

    public enum Request: Equatable, Sendable {
        case list(json: Bool)
        case context(loop: String, json: Bool)
        /// A signal named for its file ("stdin" for `-`).
        case signal(loop: String, name: String, text: String)
    }

    public struct Failure: Error, Equatable, CustomStringConvertible {
        public var status: Int32
        public var message: String
        public var description: String { message }
        public init(_ status: Int32, _ message: String) {
            self.status = status
            self.message = message
        }
    }

    /// The words after `--loop`. `read` reads a signal's file, or stdin for `-`.
    public static func parse(_ arguments: [String], read: (String) throws -> Data) throws(Failure) -> Request {
        let json = arguments.contains("--json")
        let words = arguments.filter { $0 != "--json" }
        switch (words.first, words.count) {
        case ("list", 1): return .list(json: json)
        case ("context", 2): return .context(loop: words[1], json: json)
        case ("signal", 3) where !json:
            let data: Data
            do { data = try read(words[2]) } catch { throw Failure(usageStatus, "can't read \(words[2]): \(error.localizedDescription)") }
            guard data.count <= signalLimit else { throw Failure(usageStatus, "\(words[2]) is over \(signalLimit / 1024) KB; send the part that matters") }
            let text = String(decoding: data, as: UTF8.self)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure(usageStatus, "the signal is empty") }
            return .signal(loop: words[1], name: words[2] == "-" ? "stdin" : (words[2] as NSString).lastPathComponent, text: text)
        default:
            throw Failure(usageStatus, usage)
        }
    }

    /// What the command reads from the host: its loops, and one loop's request. A test stands in for the host.
    public struct Host: Sendable {
        public var automations: @Sendable () async throws -> [Automation]
        public var request: @Sendable (AutomationID, RemoteAutomationRequest) async throws -> RemoteAutomationResult

        public init(automations: @escaping @Sendable () async throws -> [Automation],
                    request: @escaping @Sendable (AutomationID, RemoteAutomationRequest) async throws -> RemoteAutomationResult) {
            self.automations = automations
            self.request = request
        }
    }

    /// One loop in `--json`: what `context` prints as text, with what a script reads without parsing it.
    public struct LoopJSON: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        /// "goal" or "run".
        public var shape: String
        public var enabled: Bool
        public var goal: String?
        /// The latest cycle, for a goal loop that has run one.
        public var cycle: LoopCycle?
        /// `loop_read`'s text (`context` only).
        public var context: String?
    }

    /// Runs `request` against `host` and returns what it prints.
    public static func run(_ request: Request, host: Host, now: Date = Date()) async throws -> String {
        let automations = try await host.automations()
        switch request {
        case .list(let json):
            var latest: [AutomationID: LoopCycle] = [:]
            for automation in automations where automation.loop != nil {
                latest[automation.id] = try await cycles(automation.id, host: host).last
            }
            guard json else { return LoopContext.list(automations) { latest[$0] } }
            return try encode(automations.map { item($0, cycle: latest[$0.id], context: nil) })
        case .context(let name, let json):
            let automation = try find(name, in: automations)
            var cycles: [LoopCycle] = [], readings: [LoopReading] = [], journal: [LoopJournalEntry] = []
            if automation.loop != nil {
                cycles = try await self.cycles(automation.id, host: host)
                if case .readings(let read) = try await host.request(automation.id, .readings(since: nil)) { readings = read }
                if case .journal(let page) = try await host.request(automation.id, .journal(before: nil, limit: LoopContext.journalLimit, kind: nil)) {
                    journal = page.entries.reversed()
                }
            }
            let text = LoopContext.text(automation, cycles: cycles, readings: readings, journal: journal, now: now)
            guard json else { return text }
            return try encode(item(automation, cycle: cycles.last, context: text))
        case .signal(let name, let file, let text):
            let automation = try find(name, in: automations)
            guard automation.loop != nil else { throw Failure(refusedStatus, "\(automation.name) is a run loop: only a goal loop has an inbox") }
            _ = try await host.request(automation.id, .addSignal(name: file, text: text))
            return "Saved \(file) in \(automation.name)'s inbox; its next Suggest step reads it."
        }
    }

    /// A loop by its id, else by its name (any case).
    static func find(_ name: String, in automations: [Automation]) throws(Failure) -> Automation {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let byID = automations.first(where: { $0.id.rawValue.caseInsensitiveCompare(wanted) == .orderedSame }) { return byID }
        let named = automations.filter { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }
        guard named.count <= 1 else { throw Failure(refusedStatus, "more than one loop is named \(wanted): use its id (shepherd-cli loop list)") }
        guard let found = named.first else { throw Failure(refusedStatus, "no loop is named \(wanted) (shepherd-cli loop list)") }
        return found
    }

    private static func cycles(_ id: AutomationID, host: Host) async throws -> [LoopCycle] {
        guard case .cycles(let cycles) = try await host.request(id, .cycles(limit: 20)) else { return [] }
        return cycles.sorted { $0.number < $1.number }
    }

    private static func item(_ automation: Automation, cycle: LoopCycle?, context: String?) -> LoopJSON {
        LoopJSON(id: automation.id.rawValue, name: automation.name, shape: automation.isGoalLoop ? "goal" : "run",
                 enabled: automation.enabled, goal: automation.loop?.goal, cycle: cycle, context: context)
    }

    private static func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    /// The host whose local socket is `socket`, as the app reads it.
    public static func host(socket: String) -> (Host, disconnect: @Sendable () -> Void) {
        let client = RemoteHostClient(localSocket: socket)
        let state = LoopCommandState()
        let host = Host(automations: {
            if let known = state.automations { return known }
            let read = try await client.connect(host: "", port: 0, token: "", clientName: "Shepherd").automations
            state.automations = read
            return read
        }, request: { id, request in try await client.automation(id, request: request) })
        return (host, { client.disconnect() })
    }

    /// The command: prints the answer (or why there is none, on stderr) and exits.
    public static func main(socket: String, arguments: [String]) -> Never {
        let request: Request
        do {
            request = try parse(arguments) { path in
                path == "-" ? FileHandle.standardInput.readDataToEndOfFile() : try Data(contentsOf: URL(fileURLWithPath: path))
            }
        } catch {
            FileHandle.standardError.write(Data("shepherd: \(error.message)\n".utf8))
            exit(error.status)
        }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: Result<String, Failure> = .failure(Failure(notRunningStatus, "Shepherd isn't running"))
        Task {
            let (host, disconnect) = Self.host(socket: socket)
            defer { disconnect() }
            do {
                outcome = .success(try await run(request, host: host))
            } catch let failure as Failure {
                outcome = .failure(failure)
            } catch RemoteHostClientError.rejected(_, let message) {
                outcome = .failure(Failure(refusedStatus, message))
            } catch {
                outcome = .failure(Failure(notRunningStatus, "Shepherd isn't running"))
            }
            done.signal()
        }
        done.wait()
        switch outcome {
        case .success(let text):
            print(text)
            exit(0)
        case .failure(let failure):
            FileHandle.standardError.write(Data("shepherd: \(failure.message)\n".utf8))
            exit(failure.status)
        }
    }
}

/// The automations the command read once.
private final class LoopCommandState: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Automation]?
    var automations: [Automation]? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
