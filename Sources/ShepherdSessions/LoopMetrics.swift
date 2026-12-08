import Foundation
import ShepherdCore

/// Reads a Goal loop's metric with no model: a command's number, a GitHub Actions workflow's pass
/// rate or median duration, or a GitHub search's count. Each read runs through the login shell (so
/// the person's `gh` and PATH apply) in the loop's folder, for at most `timeout` seconds and
/// `outputLimit` bytes of output. Output is data: it is parsed for a number and never reaches a
/// prompt. The parsing is pure, so tests cover it without processes.
///
/// The `agent` source has no reader here: its value comes from a step thread (`loop_metric`), which
/// can read it with the loop's MCP servers or the web, and the host records it with
/// `AutomationTriggers.recordReading`. A source the host reads itself (an MCP tool call, say) is
/// one more case in `read` plus its parser.
public enum LoopMetrics {
    public static let timeout: TimeInterval = 120
    public static let outputLimit = 64 * 1024

    public struct Failure: Error, Equatable, CustomStringConvertible {
        public var description: String
        public init(_ description: String) { self.description = description }
    }

    // MARK: Parsing (pure)

    /// The reading in a command's output: its last non-empty line is `{"value": n}`, or the last
    /// number on that line ("p95: 412 ms" reads 412). Terminal colors are ignored.
    public static func parse(_ output: String) -> Double? {
        let plain = output.replacingOccurrences(of: #"\u001B\[[0-9;?]*[A-Za-z]"#, with: "", options: .regularExpression)
        guard let line = plain.split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) }).last(where: { !$0.isEmpty }) else { return nil }
        if line.hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let value = object["value"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            return finite(value.doubleValue)
        }
        let numbers = line.matches(of: #/-?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?(?:[eE][-+]?\d+)?/#)
        guard let last = numbers.last else { return nil }
        return finite(Double(last.output.replacingOccurrences(of: ",", with: "")))
    }

    /// One finished workflow run, as `gh run list --json conclusion,startedAt,updatedAt` gives it.
    public struct Run: Decodable, Equatable {
        public var conclusion: String?
        public var startedAt: Date?
        public var updatedAt: Date?

        public init(conclusion: String?, startedAt: Date? = nil, updatedAt: Date? = nil) {
            self.conclusion = conclusion
            self.startedAt = startedAt
            self.updatedAt = updatedAt
        }
    }

    /// A workflow's pass rate (percent of runs that passed) or median duration (seconds) over the
    /// newest `count` runs that passed or failed. Cancelled and skipped runs don't count.
    public static func ci(_ runs: [Run], measure: LoopMetricSpec.CIMeasure, count: Int) throws(Failure) -> Double {
        let passed: Set = ["success"], failed: Set = ["failure", "timed_out", "startup_failure"]
        let counted = runs.filter { passed.contains($0.conclusion ?? "") || failed.contains($0.conclusion ?? "") }.prefix(max(1, count))
        guard !counted.isEmpty else { throw Failure("The workflow has no finished runs on the default branch yet.") }
        switch measure {
        case .passRate:
            return Double(counted.filter { passed.contains($0.conclusion ?? "") }.count) / Double(counted.count) * 100
        case .medianDuration:
            let durations = counted.compactMap { run -> Double? in
                guard let start = run.startedAt, let end = run.updatedAt else { return nil }
                return max(0, end.timeIntervalSince(start))
            }.sorted()
            guard !durations.isEmpty else { throw Failure("The workflow's runs have no times.") }
            let middle = durations.count / 2
            return durations.count % 2 == 1 ? durations[middle] : (durations[middle - 1] + durations[middle]) / 2
        }
    }

    public static func parseRuns(_ output: Data) throws(Failure) -> [Run] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return try decoder.decode([Run].self, from: output) } catch {
            throw Failure("gh answered with something other than workflow runs.")
        }
    }

    /// The search scoped to `repo` unless it already names a repository, an owner or an organization.
    public static func scopedQuery(_ query: String, repo: String?) -> String {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = query.split(separator: " ").contains { term in
            ["repo:", "org:", "user:"].contains { term.lowercased().hasPrefix($0) }
        }
        guard !scoped, let repo else { return query }
        return "repo:\(repo) \(query)"
    }

    /// A command that couldn't finish, in words for a pause reason.
    static func failure(_ failure: BoundedCommand.Failure) -> Failure {
        switch failure {
        case .timedOut: Failure("The metric took longer than \(Int(timeout)) seconds to read.")
        case .outputTooLarge: Failure("The metric printed more than \(outputLimit / 1024) KB.")
        case .terminating: Failure("Shepherd is quitting.")
        case .spawn(let code), .io(let code): Failure("The metric couldn't run: \(String(cString: strerror(code))).")
        }
    }

    /// What a failed command printed, in words for a pause reason: its last error lines.
    static func failure(status: Int32, errors: Data, output: Data) -> Failure {
        let text = String(decoding: errors.isEmpty ? output : errors, as: UTF8.self)
        if status == 127 || text.contains("command not found") {
            return Failure("A command the metric runs isn't installed: \(tail(text))")
        }
        if text.contains("gh auth login") || text.contains("HTTP 401") {
            return Failure("gh isn't signed in. Run gh auth login, then resume.")
        }
        if text.localizedCaseInsensitiveContains("rate limit") { return Failure("GitHub rate limit reached.") }
        let detail = tail(text)
        return Failure("The metric's command exited with \(status)\(detail.isEmpty ? "" : ": \(detail)")")
    }

    private static func tail(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return String(lines.suffix(2).joined(separator: " ").prefix(200))
    }

    private static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    // MARK: Reading (processes)

    /// Reads `metric` in `directory` with the person's login shell. `ghPath` names `gh` when it
    /// isn't on their PATH.
    public static func read(_ metric: LoopMetricSpec, directory: String, ghPath: String? = nil) async throws(Failure) -> Double {
        let gh = ghPath.map { "'\($0.replacingOccurrences(of: "'", with: "'\\''"))'" } ?? "gh"
        switch metric.source {
        case .command(let command):
            let output = try await run(command, arguments: [], directory: directory)
            guard let value = parse(String(decoding: output, as: UTF8.self)) else {
                throw Failure("The metric's command printed no number on its last line.")
            }
            return value
        case .ci(let workflow, let measure, let runs):
            // Arguments go as $1 and $2, never into the script's text.
            let script = #"branch=$(\#(gh) repo view --json defaultBranchRef --jq .defaultBranchRef.name) || exit $?; "#
                + #"\#(gh) run list --workflow "$1" --branch "$branch" --status completed --limit "$2" --json conclusion,startedAt,updatedAt"#
            let output = try await run(script, arguments: [workflow, String(min(200, runs * 2))], directory: directory)
            return try ci(parseRuns(output), measure: measure, count: runs)
        case .githubCount(let query):
            let repo = await originRepo(directory)
            let output = try await run(#"\#(gh) api -X GET search/issues -f q="$1" -F per_page=1 --jq .total_count"#,
                                       arguments: [scopedQuery(query, repo: repo)], directory: directory)
            guard let value = parse(String(decoding: output, as: UTF8.self)) else {
                throw Failure("GitHub's search answered without a count.")
            }
            return value
        case .agent:
            throw Failure("A step thread reads this metric; the host doesn't.")
        case .mcp:
            // The trigger clock reads it through the loop's MCP server (`AutomationTriggers.readMCP`).
            throw Failure("An MCP metric is read through its server, not a command.")
        }
    }

    /// Runs `script` with `arguments` through the login shell in `directory`, with Homebrew's
    /// usual places after the person's PATH.
    private static func run(_ script: String, arguments: [String], directory: String) async throws(Failure) -> Data {
        let folder = URL(fileURLWithPath: (directory as NSString).expandingTildeInPath, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure("The loop's folder \(directory) doesn't exist.")
        }
        var environment = ProcessInfo.processInfo.environment
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["NO_COLOR"] = "1"
        let argv = ["/bin/zsh", "-l", "-c", #"PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"; "# + script, "zsh"] + arguments
        let result: BoundedCommand.Result
        do {
            result = try await Task.detached {
                try BoundedCommand.run(argv, directory: folder, environment: environment, timeout: timeout, outputLimit: outputLimit)
            }.value
        } catch let failure as BoundedCommand.Failure {
            throw Self.failure(failure)
        } catch {
            throw Failure("The metric couldn't run: \(error)")
        }
        guard result.status == 0 else { throw failure(status: result.status, errors: result.errors, output: result.output) }
        return result.output
    }

    private static func originRepo(_ directory: String) async -> String? {
        let path = (directory as NSString).expandingTildeInPath
        let result = try? await Task.detached {
            try BoundedCommand.run(["/usr/bin/git", "-C", path, "remote", "get-url", "origin"], timeout: 10)
        }.value
        guard let result, result.status == 0 else { return nil }
        return GitHubActivity.repo(fromRemote: String(decoding: result.output, as: UTF8.self))
    }
}

extension LoopMetricSpec {
    /// Where a reading leaves the goal: `met` when it meets the target; `slipped` when it misses
    /// the target by more than `slipPercent`, or is that much worse than `baseline` (the reading
    /// before the last Reflect); otherwise `working`.
    func goalState(_ value: Double, baseline: Double?) -> LoopGoalState {
        if meets(value) { return .met }
        if worse(value, than: target) { return .slipped }
        if let baseline, worse(value, than: baseline) { return .slipped }
        return .working
    }

    /// `value` is more than `slipPercent` worse than `reference` (any worse when it is 0).
    private func worse(_ value: Double, than reference: Double) -> Bool {
        let gap = better == .lower ? value - reference : reference - value
        guard gap > 0 else { return false }
        return reference == 0 || gap / abs(reference) * 100 > slipPercent
    }

    /// "412 ms", "97%": the value in the metric's unit, for notifications and the digest.
    func formatted(_ value: Double) -> String {
        LoopDigest.format(value, unit: unit)
    }
}
