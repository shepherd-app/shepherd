import Foundation
import ShepherdCore

/// A Project's spend from its threads' pi session files (`ProjectUsage`). Each file holds every provider call the thread made with
/// the usage the provider reported for it; this is the sum pi's own `get_session_stats` makes (assistant and tool-result messages,
/// `usage` entries such as cache warming, and compaction and branch summaries), split by thread, helper and model.
///
/// A record is counted once across the whole Project: a helper started with `context: "fork"` begins with a copy of its parent's
/// conversation, and a moved thread can leave a second copy of its file, so a call already counted is never counted again. A
/// resumed thread or a follow-up appends to the same file, and pi's own retries are separate calls, each counted once.
enum ProjectUsageReader {
    /// One counted provider call (or other spend pi recorded).
    struct Record: Equatable {
        /// The same call in any copy of a conversation: what it is, when, by which model, and what it spent.
        var key: String
        var model: String
        var tokens: ProjectUsage.Tokens
        /// Milliseconds since the epoch, when the record says.
        var at: Double?
    }

    struct Helper {
        var id: String
        var name: String
        var session: Data?
        /// The helper file's records, already parsed (`ProjectUsageCache`); parsed from `session` when nil.
        var records: [Record]?
    }

    struct Thread {
        var usage: ProjectUsage.Thread
        /// Every copy of the thread's own session file found (usually one).
        var sessions: [Data]
        /// Each session file's records, already parsed (`ProjectUsageCache`); parsed from `sessions` when nil.
        var sessionRecords: [[Record]]?
        var helpers: [Helper]
    }

    /// One session file parsed: its spend records and the helpers it started.
    struct ParsedFile {
        var records: [Record]
        var helpers: [(id: String, name: String)]
    }

    /// Spend that pi records: the entries `AgentSession.getSessionStats` adds up.
    static func records(_ data: Data) -> [Record] {
        lines(data, containing: Data(#""usage""#.utf8)).compactMap { object in
            let type = object["type"] as? String
            let usage: [String: Any]?, model: String, at: Double?, what: String
            switch type {
            case "message":
                guard let message = object["message"] as? [String: Any],
                      let role = message["role"] as? String, role == "assistant" || role == "toolResult" else { return nil }
                usage = message["usage"] as? [String: Any]
                model = name(provider: message["provider"], model: message["responseModel"] ?? message["model"])
                at = number(message["timestamp"]) ?? date(object["timestamp"])
                what = role
            case "usage", "compaction", "branch_summary":
                usage = object["usage"] as? [String: Any]
                // pi records no model for a compaction or branch summary.
                model = type == "usage" ? name(provider: object["provider"], model: object["model"]) : "summaries"
                at = date(object["timestamp"])
                what = type! + ":" + ((object["kind"] as? String) ?? "")
            default: return nil
            }
            guard let usage else { return nil }
            let tokens = ProjectUsage.Tokens(input: count(usage["input"]), output: count(usage["output"]),
                                             cacheRead: count(usage["cacheRead"]), cacheWrite: count(usage["cacheWrite"]),
                                             cost: number((usage["cost"] as? [String: Any])?["total"]) ?? 0)
            guard tokens.total > 0 || tokens.cost > 0 else { return nil }
            let stamp = at.map { String(format: "%.0f", $0) } ?? (object["id"] as? String ?? "")
            return Record(key: "\(what)|\(stamp)|\(model)|\(tokens.input)|\(tokens.output)|\(tokens.cacheRead)|\(tokens.cacheWrite)",
                          model: model, tokens: tokens, at: at)
        }
    }

    /// The helpers a thread started (`shepherd-children.ts` records each as a `shepherd-child` entry), in start order.
    static func helpers(_ data: Data) -> [(id: String, name: String)] {
        var seen = Set<String>()
        return lines(data, containing: Data(#""shepherd-child""#.utf8)).compactMap { object in
            guard object["type"] as? String == "custom", object["customType"] as? String == "shepherd-child",
                  let child = object["data"] as? [String: Any], let id = child["id"] as? String, isHelperID(id),
                  seen.insert(id).inserted else { return nil }
            let label = [child["name"], child["role"]].compactMap { ($0 as? String).flatMap { $0.isEmpty ? nil : $0 } }.first
            return (id, label ?? "helper")
        }
    }

    /// A helper's folder name, as `shepherd-children.ts` makes and checks it: never a path.
    static func isHelperID(_ id: String) -> Bool {
        id.hasPrefix("native-") && id.count <= 80
            && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
            && id.unicodeScalars.allSatisfy(\.isASCII)
    }

    /// Adds it all up. Threads are read in the order given, each before its helpers, so a forked copy is the original's.
    static func usage(_ threads: [Thread], now: Date) -> ProjectUsage {
        let measuredAt = now.timeIntervalSince1970 * 1000
        let hourAgo = measuredAt - 3_600_000
        var seen = Set<String>()
        var project = ProjectUsage(measuredAt: measuredAt)
        var projectModels: [String: ProjectUsage.Tokens] = [:]
        for thread in threads {
            var row = thread.usage
            var models: [String: ProjectUsage.Tokens] = [:]
            func count(_ list: [Record]) -> ProjectUsage.Tokens {
                var spent = ProjectUsage.Tokens()
                for record in list where seen.insert(record.key).inserted {
                    spent.add(record.tokens)
                    models[record.model, default: .init()].add(record.tokens)
                    projectModels[record.model, default: .init()].add(record.tokens)
                    if let at = record.at, at >= hourAgo, at <= measuredAt { row.lastHour.add(record.tokens) }
                }
                return spent
            }
            if !row.unavailable {
                for list in thread.sessionRecords ?? thread.sessions.map(records) { row.tokens.add(count(list)) }
                row.helpers = thread.helpers.map { helper in
                    ProjectUsage.Helper(id: helper.id, name: helper.name,
                                        tokens: helper.records.map(count) ?? helper.session.map { count(records($0)) } ?? .init())
                }.sorted { $0.tokens.total > $1.tokens.total }
                for helper in row.helpers { row.tokens.add(helper.tokens) }
            }
            row.models = sorted(models)
            project.tokens.add(row.tokens)
            project.threads.append(row)
        }
        project.models = sorted(projectModels)
        // Largest first; the coordinator leads a tie, then the Project's own task order.
        project.threads = project.threads.enumerated().sorted {
            ($0.element.tokens.total, $1.offset) > ($1.element.tokens.total, $0.offset)
        }.map(\.element)
        return project
    }

    // MARK: Parsing

    /// The JSON objects of the lines that contain `needle`; other lines are skipped without parsing (session files run to tens of
    /// megabytes, and most lines carry no usage).
    private static func lines(_ data: Data, containing needle: Data) -> [[String: Any]] {
        var objects: [[String: Any]] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[start..<end]
            if line.range(of: needle) != nil,
               let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { objects.append(object) }
            start = end < data.endIndex ? data.index(after: end) : end
        }
        return objects
    }

    private static func sorted(_ models: [String: ProjectUsage.Tokens]) -> [ProjectUsage.ModelShare] {
        models.map { ProjectUsage.ModelShare(model: $0.key, tokens: $0.value) }
            .sorted { ($0.tokens.total, $1.model) > ($1.tokens.total, $0.model) }
    }

    private static func name(provider: Any?, model: Any?) -> String {
        let provider = (provider as? String).flatMap { $0.isEmpty ? nil : $0 }
        let model = (model as? String).flatMap { $0.isEmpty ? nil : $0 }
        switch (provider, model) {
        case (let p?, let m?): return m.hasPrefix(p + "/") ? m : "\(p)/\(m)"
        case (nil, let m?): return m
        default: return "unknown"
        }
    }

    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    private static func count(_ value: Any?) -> Int {
        guard let double = number(value), double > 0, double < Double(Int.max) else { return 0 }
        return Int(double)
    }

    private static func date(_ value: Any?) -> Double? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date.timeIntervalSince1970 * 1000 }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text).map { $0.timeIntervalSince1970 * 1000 }
    }
}
