import Foundation
import ShepherdCore
import ShepherdProtocol

/// The host's MCP client for Goal loops, with no model: one tool call for an MCP metric's reading or
/// an MCP source's poll. Without a bundled SDK it uses the native client; otherwise it runs
/// pi's own MCP runtime (`Extensions/shepherd-loop-mcp.mjs` on the
/// engine's node, as `pi mcp list` does), so a call reaches the servers a thread in the loop's folder
/// would load, with the same Keychain values (`context.environment`) and the same sign-ins, refreshed
/// as a thread refreshes them. Nothing here knows a service.
///
/// What a tool answers is data: it is parsed for a number or a list of items here, and items reach a
/// step only fenced in its prompt (`LoopPrompt.signalBlock`). The parsing is pure.
public enum LoopMCP {
    public static let timeout: TimeInterval = 120
    public static let outputLimit = 8 << 20
    /// Items one poll keeps, and each item's largest text in the inbox.
    public static let itemLimit = 20
    public static let itemBytes = 4 * 1024

    public struct Failure: Error, Equatable, CustomStringConvertible {
        public var description: String
        /// A configuration problem a retry won't fix (no such server, a sign-in needed).
        public var permanent: Bool
        public init(_ description: String, permanent: Bool = false) {
            self.description = description
            self.permanent = permanent
        }
    }

    /// Where a call runs: the loop's folder (whose `.shepherd/mcp.json` applies), the space whose
    /// sign-ins it uses (`ProjectSettingsStore.mcpSpace`), and the MCP servers' Keychain values.
    public struct Context: Sendable, Equatable {
        public var directory: String
        public var space: String
        public var environment: [String: String]

        public init(directory: String, space: String, environment: [String: String] = [:]) {
            self.directory = directory
            self.space = space
            self.environment = environment
        }
    }

    /// One call: the tool's arguments as a JSON object.
    public struct Request: Sendable, Equatable {
        public var server: String
        public var tool: String
        public var arguments: Data

        public init(server: String, tool: String, arguments: Data) {
            self.server = server
            self.tool = tool
            self.arguments = arguments
        }

        public init?(_ call: LoopMCPCall, since: Date) {
            guard let object = call.arguments(since: since),
                  let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return nil }
            self.init(server: call.server.trimmingCharacters(in: .whitespacesAndNewlines),
                      tool: call.tool.trimmingCharacters(in: .whitespacesAndNewlines), arguments: data)
        }
    }

    /// Makes a call and answers the tool's result (MCP's `CallToolResult`) as JSON.
    public typealias Caller = @Sendable (Request, Context) async throws(Failure) -> Data

    // MARK: Reading a result (pure)

    /// What a tool answered: its `structuredContent`, else its text content read as JSON, else that
    /// text. A result marked `isError` is a failure with its text.
    public static func value(of result: Data) throws(Failure) -> Any {
        guard let object = try? JSONSerialization.jsonObject(with: result, options: [.fragmentsAllowed]) as? [String: Any] else {
            throw Failure("The MCP tool answered with something other than a tool result.")
        }
        let text = ((object["content"] as? [[String: Any]]) ?? [])
            .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n")
        if object["isError"] as? Bool == true {
            throw Failure("The tool answered with an error: \(String(text.prefix(200)))")
        }
        if let structured = object["structuredContent"], !(structured is NSNull) { return structured }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let json = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed]) { return json }
        return text
    }

    /// The value at a dot path ("data.issues", "items.0.count"); an empty path is the value itself.
    public static func lookup(_ value: Any, path: String) -> Any? {
        var current: Any? = value
        for key in path.split(separator: ".").map(String.init) where !key.isEmpty {
            if let object = current as? [String: Any] {
                current = object[key]
            } else if let list = current as? [Any], let index = Int(key), list.indices.contains(index) {
                current = list[index]
            } else {
                return nil
            }
        }
        return current
    }

    /// A metric's reading in a result: the number at `path` (a list there counts its items, a text
    /// is read for its last number); without a path, the result's own number, its length when it is
    /// a list, or else the last number in its text.
    public static func number(in result: Data, path: String?) throws(Failure) -> Double {
        let value = try Self.value(of: result)
        let path = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let found = path.isEmpty ? value : lookup(value, path: path) else {
            throw Failure("The tool's result has nothing at \(path).")
        }
        if let number = found as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite {
            return number.doubleValue
        }
        if let list = found as? [Any] { return Double(list.count) }
        let text: String
        if let string = found as? String { text = string }
        else if let data = try? JSONSerialization.data(withJSONObject: found, options: [.sortedKeys]) { text = String(decoding: data, as: UTF8.self) }
        else { text = "" }
        guard let number = lastNumber(text) else {
            throw Failure(path.isEmpty ? "The tool answered no number." : "The tool's \(path) is no number.")
        }
        return number
    }

    /// The last number in `text` ("p95: 412 ms" reads 412; "1,204 open" reads 1204).
    static func lastNumber(_ text: String) -> Double? {
        let numbers = text.matches(of: #/-?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?(?:[eE][-+]?\d+)?/#)
        guard let last = numbers.last, let value = Double(last.output.replacingOccurrences(of: ",", with: "")), value.isFinite else { return nil }
        return value
    }

    /// One item a source found: the value that names it, and its JSON for the inbox.
    public struct Item: Equatable, Sendable {
        public var id: String
        public var text: String
    }

    /// A source's items in a result: the list at `path` (or the result when it is a list, else its
    /// first list), each named by the value at `id`. Items with no id are skipped; each item's text is
    /// its JSON, cut to `itemBytes`.
    public static func items(in result: Data, path: String?, id: String) throws(Failure) -> [Item] {
        let value = try Self.value(of: result)
        let path = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let list: [Any]
        if !path.isEmpty {
            guard let found = lookup(value, path: path) as? [Any] else { throw Failure("The tool's result has no list at \(path).") }
            list = found
        } else if let found = value as? [Any] {
            list = found
        } else if let object = value as? [String: Any],
                  let first = object.keys.sorted().lazy.compactMap({ object[$0] as? [Any] }).first {
            list = first
        } else {
            throw Failure("The tool's result has no list of items. Name where they are.")
        }
        return list.compactMap { item -> Item? in
            guard let raw = lookup(item, path: id) else { return nil }
            let key: String
            if let string = raw as? String { key = string }
            else if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() { key = number.stringValue }
            else { return nil }
            guard !key.isEmpty else { return nil }
            let data = (try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys, .prettyPrinted, .fragmentsAllowed])) ?? Data()
            return Item(id: key, text: AutomationRunText.bounded(String(decoding: data, as: UTF8.self), bytes: itemBytes))
        }
    }

    // MARK: Calling (processes)

    /// The caller that runs pi's MCP runtime for `pi`'s home and engine.
    public static func bridge(_ pi: PiSetup) -> Caller {
        { request, context throws(Failure) in
            try await call(request, context: context, pi: pi)
        }
    }

    static func call(_ request: Request, context: Context, pi: PiSetup) async throws(Failure) -> Data {
        // Only a custom, single-file engine with an explicit SDK can override the host.
        guard pi.engine.command.count == 1, pi.engine.version != nil, pi.engine.packageDirectory != nil else {
            return try await NativeMCP.call(request, context: context, home: pi.files)
        }
        let script: URL
        do { script = try PiSignInScript.install(in: pi.home, name: "shepherd-loop-mcp.mjs") } catch {
            throw Failure("Shepherd couldn't install its MCP helper: \(error)")
        }
        guard let line = PiLaunch.loopMCP(home: pi.files, script: script.path) else {
            throw Failure("This Shepherd has no pi engine to call MCP servers with.", permanent: true)
        }
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.hasPrefix("SHEPHERD_") && key != ShepherdPaths.supportDirectoryEnvKey { environment[key] = nil }
        environment.merge(context.environment) { _, value in value }
        let arguments = (try? JSONSerialization.jsonObject(with: request.arguments)) ?? [String: Any]()
        let payload: [String: Any] = ["server": request.server, "tool": request.tool, "arguments": arguments,
                                      "cwd": (context.directory as NSString).expandingTildeInPath, "space": context.space,
                                      "timeoutMs": Int((timeout - 10) * 1000)]
        guard let input = try? JSONSerialization.data(withJSONObject: payload) else { throw Failure("The MCP call's arguments aren't JSON.") }
        let result: BoundedCommand.Result
        do {
            result = try await Task.detached {
                try BoundedCommand.run(line.argv, environment: environment, input: input, timeout: timeout, outputLimit: outputLimit)
            }.value
        } catch let failure as BoundedCommand.Failure {
            switch failure {
            case .timedOut: throw Failure("\(request.server) didn't answer within \(Int(timeout)) seconds.")
            case .outputTooLarge: throw Failure("\(request.server)'s \(request.tool) answered more than \(outputLimit >> 20) MB.")
            case .terminating: throw Failure("Shepherd is quitting.")
            case .spawn(let code), .io(let code): throw Failure("The MCP call couldn't run: \(String(cString: strerror(code))).")
            }
        } catch {
            throw Failure("The MCP call couldn't run: \(error)")
        }
        return try answer(result.output, status: result.status)
    }

    /// The bridge's one line: the tool's result, or why there is none.
    static func answer(_ output: Data, status: Int32) throws(Failure) -> Data {
        let line = output.split(separator: 0x0A).last { !$0.isEmpty }.map { Data($0) } ?? Data()
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            throw Failure(status == 127 ? "Shepherd can't find its pi's runtime." : "The MCP helper stopped (status \(status)).")
        }
        guard object["ok"] as? Bool == true else {
            let code = object["code"] as? String ?? "failed"
            throw Failure(object["message"] as? String ?? "The MCP call failed.",
                          permanent: ["not_configured", "disabled", "needs_sign_in"].contains(code))
        }
        guard let result = object["result"], let data = try? JSONSerialization.data(withJSONObject: result) else {
            throw Failure("The MCP tool answered nothing.")
        }
        return data
    }
}

/// `Extensions/shepherd-loop-scope.ts`: a Goal loop step's MCP scope, loaded after pi's MCP for step
/// threads alone (`MCPLaunch.scopedToLoop`).
public enum LoopScopeExtension {
    public static let environmentKey = "SHEPHERD_LOOP_MCP"

    public static func installedPath() throws -> String {
        let directory = ShepherdPaths.supportDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try EmbeddedExtensions.install("shepherd-loop-scope.ts", at: directory.appendingPathComponent("shepherd-loop-scope.ts")).path
    }

    /// What the extension reads: the loop's servers and its write policy.
    public static func scope(_ spec: LoopSpec) -> String {
        let object: [String: Any] = ["servers": spec.mcpServers,
                                     "writes": ["steps": spec.writes.steps.map(\.rawValue), "tools": spec.writes.tools]]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

extension MCPLaunch {
    /// This launch for a Goal loop's step thread: only the loop's MCP servers are listed and callable,
    /// and its write tools run only in the steps the loop allows (`LoopWritePolicy`).
    public func scopedToLoop(_ spec: LoopSpec, install: () throws -> String = LoopScopeExtension.installedPath) rethrows -> MCPLaunch {
        var launch = self
        launch.extensions.append(try install())
        launch.environment[LoopScopeExtension.environmentKey] = LoopScopeExtension.scope(spec)
        return launch
    }
}
