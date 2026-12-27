import Foundation
import ShepherdCore
import ShepherdProtocol

/// A thread's conversation carried from one harness to another, in the message shape the RPC wire speaks
/// (`RPCMessage`, what `get_messages` answers): pi's session (`.jsonl`, docs/session-format.md) to the seed another
/// harness takes in (`AgentHarnessLaunch.seedHistory`), and another harness's transcript back into pi's session.
///
/// Each direction adds only messages newer than the newest the destination holds, so a thread that goes back keeps
/// everything that harness had (its reasoning signatures, its extensions' entries) and gains what was said elsewhere.
/// Reasoning a provider sealed for itself never crosses: only readable reasoning goes, and pi is told the replies came
/// from another harness (`api` "kestrel:…"), so it never sends them back as the model's own reasoning.
enum HarnessHistory {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    // MARK: - pi's session

    /// One line of pi's session: its fields and its bytes.
    struct Line {
        var fields: [String: Any]
        var data: Data
        var id: String? { fields["id"] as? String }
        var type: String { fields["type"] as? String ?? "" }
    }

    /// The entries of pi's current branch, oldest first (the newest entry is pi's leaf), with every id the file uses.
    static func piBranch(_ data: Data) -> (branch: [Line], ids: Set<String>) {
        var lines: [Line] = []
        for raw in data.split(separator: 10) {
            guard let fields = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { continue }
            lines.append(Line(fields: fields, data: Data(raw)))
        }
        let entries = lines.filter { $0.type != "session" && $0.id != nil }
        var byID: [String: Line] = [:]
        for entry in entries { byID[entry.id!] = entry }
        var branch: [Line] = []
        var next = entries.last
        var seen = Set<String>()
        while let entry = next, let id = entry.id, seen.insert(id).inserted {
            branch.append(entry)
            next = (entry.fields["parentId"] as? String).flatMap { byID[$0] }
        }
        return (branch.reversed(), Set(byID.keys))
    }

    static func milliseconds(_ iso: Any?) -> Double? { PiSessionPreview.milliseconds(iso as? String) }

    static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func iso(_ milliseconds: Double) -> String { isoFormatter.string(from: Date(timeIntervalSince1970: milliseconds / 1000)) }

    /// A message's content without what a provider sealed for itself: thinking as a reader can read it (an encrypted
    /// summary read out, a redacted block dropped), no text or call signatures.
    static func readable(_ message: [String: Any]) -> [String: Any] {
        guard let content = message["content"] as? [[String: Any]] else { return message }
        var message = message
        message["content"] = content.compactMap { block -> [String: Any]? in
            var block = block
            switch block["type"] as? String {
            case "thinking":
                guard let data = try? JSONSerialization.data(withJSONObject: block),
                      case .thinking(let text)? = try? JSONDecoder().decode(RPCContentBlock.self, from: data), !text.isEmpty else { return nil }
                return ["type": "thinking", "thinking": text]
            case "text":
                block.removeValue(forKey: "textSignature")
            case "toolCall":
                block.removeValue(forKey: "thoughtSignature")
            default:
                break
            }
            return block
        }
        return message
    }

    /// What pi's session holds as another harness takes it: `messages`, the conversation as the thread shows it, and
    /// `context`, what pi last gave its model (a compaction's summary first). Nil when pi said nothing yet.
    static func seed(piSession data: Data) -> Data? {
        let branch = piBranch(data).branch
        var messages: [[String: Any]] = []
        // How many messages came before each entry, to count what a compaction kept (`canBeKept`).
        var before: [String: Int] = [:], count = 0, seen = 0
        for entry in branch {
            let time = milliseconds(entry.fields["timestamp"])
            if messages.count > seen {
                seen = messages.count
                if canBeKept(messages[seen - 1]) { count += 1 }
            }
            if let id = entry.id { before[id] = count }
            switch entry.type {
            case "message":
                guard var message = entry.fields["message"] as? [String: Any], message["role"] as? String != "system" else { continue }
                if message["timestamp"] == nil, let time { message["timestamp"] = time }
                message = readable(message)
                if saidNothing(message) { continue }
                messages.append(message)
            case "compaction":
                var summary: [String: Any] = ["role": "compactionSummary", "summary": entry.fields["summary"] as? String ?? "",
                                              "tokensBefore": entry.fields["tokensBefore"] ?? 0, "timestamp": time ?? 0]
                summary["keptMessages"] = (entry.fields["firstKeptEntryId"] as? String).flatMap { before[$0] }.map { count - $0 }
                messages.append(summary)
            case "branch_summary":
                messages.append(["role": "branchSummary", "summary": entry.fields["summary"] as? String ?? "", "timestamp": time ?? 0])
            case "custom_message":
                var message: [String: Any] = ["role": "custom", "content": entry.fields["content"] ?? [], "timestamp": time ?? 0]
                for key in ["customType", "display", "details"] { message[key] = entry.fields[key] }
                messages.append(message)
            default:
                continue
            }
        }
        guard !messages.isEmpty else { return nil }
        // What pi's model was last given, by pi's own rule (`buildSessionContext`).
        let entries = branch.compactMap { try? JSONDecoder().decode(PiSessionPreview.Entry.self, from: $0.data) }
        let encoder = JSONEncoder()
        let context = PiSessionPreview.messages(entries).filter { $0.role != "system" && reachesModel($0) }.compactMap { message -> Any? in
            guard let data = try? encoder.encode(message) else { return nil }
            return try? JSONSerialization.jsonObject(with: data)
        }
        return try? JSONSerialization.data(withJSONObject: ["version": 1, "messages": messages, "context": context])
    }

    /// Another harness's transcript (one RPC message a line) as a seed: the conversation, whose context the harness
    /// taking it derives (from its newest compaction summary on).
    static func seed(transcript: URL) -> Data? {
        guard let data = try? Data(contentsOf: transcript) else { return nil }
        let messages = data.split(separator: 10).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            .filter { !isNote($0) && !isPrivateSummary($0) }.map(readable)
        guard !messages.isEmpty else { return nil }
        return try? JSONSerialization.data(withJSONObject: ["version": 1, "messages": messages])
    }

    /// What a seed gives a harness that takes history only as text and already holds the conversation up to `cutoff`.
    struct Handover {
        /// The messages new to its transcript.
        let messages: [[String: Any]]
        /// What its model is given: no picture's data.
        let context: [[String: Any]]
        /// The context is all the conversation comes to, so it goes to a new session of the harness's own, in place of
        /// anything still waiting to be given.
        let whole: Bool
    }

    /// The new messages, or the whole conversation (the seed's own context, else from the newest compaction on) for a
    /// harness that has none of it and where the host asked for that (`wholeKey`). Nil when there is nothing to give.
    static func handover(_ seed: [String: Any], after cutoff: Double?) -> Handover? {
        let all = seed["messages"] as? [[String: Any]] ?? [], given = seed["context"] as? [[String: Any]]
        let fresh = all.filter { ($0["timestamp"] as? Double ?? 0) > cutoff ?? -1 }
        let whole = cutoff == nil || seed[wholeKey] as? Bool == true
        guard !(whole ? all : fresh).isEmpty else { return nil }
        let context = whole ? given ?? sinceCompaction(all) : given == nil ? sinceCompaction(fresh) : fresh
        return Handover(messages: fresh, context: context.map(withoutImages), whole: whole)
    }

    /// An archive cutoff proves only what to append, not what the native model knows.
    /// Check again when the adapter opens: the binding can disappear after measurement.
    static func adopting(_ seed: [String: Any], lines: [Data], canResume: Bool) throws -> Handover? {
        let last = try lines.last.map { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let cutoff = last.map { $0?["timestamp"] as? Double ?? -1 }
        if canResume, cutoff != nil { return handover(seed, after: cutoff) }
        var whole = seed
        whole[wholeKey] = true
        guard let moved = handover(whole, after: cutoff) else { return nil }
        let context: [[String: Any]]
        if lines.isEmpty || seed["context"] != nil {
            // Pi seeds and prepared digests already supply effective context.
            context = moved.context
        } else {
            let held = try lines.map { line -> [String: Any] in
                guard let row = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return row
            }.filter { !isNote($0) && !isPrivateSummary($0) }
            context = sinceCompaction(held + moved.messages).map(withoutImages)
        }
        return Handover(messages: moved.messages, context: try bounded(context, budget: seed[fallbackKey] as? Int), whole: true)
    }

    static func nativeID(_ value: Any?) -> String? {
        guard let id = value as? String, !id.isEmpty,
              id.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return id
    }

    /// A fresh native session must never mistake excerpts for a delta. Only its model
    /// input changes; messages (including media, tool IDs and timestamps) remain intact.
    enum Transfer: Equatable {
        case unmeasured, delta(Int), whole(Int), digest(Int)

        static func choose(sizes: (new: Int, whole: Int), waiting: (bytes: Int, refused: Bool, startsOver: Bool),
                           limit: Int) -> Self {
            // Allow for the adapters' quotation and a smaller window than advertised after refusal.
            let budget = max(0, (waiting.refused ? limit / 2 : limit) - 256)
            if !waiting.refused, !waiting.startsOver, sizes.new <= budget - waiting.bytes { return .delta(budget) }
            return sizes.whole <= budget ? .whole(budget) : .digest(budget)
        }

        func prepare(_ seed: Data) throws -> Data {
            let budget: Int
            switch self {
            case .unmeasured: return seed
            case .delta(let bytes), .whole(let bytes), .digest(let bytes): budget = bytes
            }
            guard var document = try JSONSerialization.jsonObject(with: seed) as? [String: Any] else {
                throw Failure(description: "Could not read the conversation. Retry the switch.")
            }
            // Native history can disappear on any later launch, even after successful delivery.
            document[fallbackKey] = budget
            if case .whole = self { document[wholeKey] = true }
            if case .digest = self {
                guard let history = handover(document, after: nil) else {
                    throw Failure(description: "Could not read the conversation. Retry the switch.")
                }
                document[wholeKey] = true
                document["context"] = try digestContext(history.context, budget: budget)
            }
            return try JSONSerialization.data(withJSONObject: document, options: .withoutEscapingSlashes)
        }
    }

    static let fallbackKey = "fallbackContextBytes"

    /// On missing native state the delta no longer represents the thread. Rebuild
    /// from effective history, still reserving the adapter's quotation overhead.
    static func fallbackContext(_ messages: [[String: Any]], budget: Int?) throws -> [[String: Any]] {
        let context = handover(["messages": messages], after: nil)?.context ?? []
        return try bounded(context, budget: budget)
    }

    private static func bounded(_ context: [[String: Any]], budget: Int?) throws -> [[String: Any]] {
        let limit = budget ?? (handoverLimit(window: nil) - 256)
        if try JSONSerialization.data(withJSONObject: context, options: .withoutEscapingSlashes).count <= limit { return context }
        return try digestContext(context, budget: limit)
    }

    /// The host's word in a seed that the harness starts over with all of it.
    static let wholeKey = "whole"

    /// The most conversation, in bytes of JSON, handed to a model whose window is `window` tokens: about half of it, which
    /// leaves room for the harness's own prompt, its tools and the turn. A longer one is compacted before it moves.
    static func handoverLimit(window: Int?) -> Int { min((window ?? 200_000) * 3 / 2, 900_000) }

    /// The size of what `seed` hands to a harness whose transcript is `held`: only what is new to it, and all of it.
    static func handoverSizes(seed: Data, held: Data?) -> (new: Int, whole: Int) {
        guard let document = (try? JSONSerialization.jsonObject(with: seed)) as? [String: Any] else { return (0, 0) }
        let last = held?.split(separator: 10).last.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        func size(_ handover: Handover?) -> Int {
            handover.flatMap { try? JSONSerialization.data(withJSONObject: $0.context, options: .withoutEscapingSlashes) }?.count ?? 0
        }
        return (size(handover(document, after: last.map { $0["timestamp"] as? Double ?? -1 })), size(handover(document, after: nil)))
    }

    /// `AgentHarness.pendingHandover`, as an adapter saved it in its binding, `file`, under `key`.
    static func pending(_ key: String, nativeKey: String = "sessionId", in file: URL?) -> (bytes: Int, refused: Bool, startsOver: Bool) {
        guard let file, let data = try? Data(contentsOf: file),
              let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (0, false, true) }
        return ((saved[key] as? String)?.utf8.count ?? 0, saved["refused"] != nil, nativeID(saved[nativeKey]) == nil)
    }

    /// A transcript seed names no context: its newest compaction summary, the messages that kept, and what followed.
    /// All of it when the summary does not say how many it kept (one carried from pi's session does not).
    private static func sinceCompaction(_ messages: [[String: Any]]) -> [[String: Any]] {
        // A summary the harness keeps to itself (`opaque`) stands for nothing anyone else can read.
        let messages = messages.filter { $0["opaque"] as? Bool != true }
        guard let at = messages.lastIndex(where: { $0["role"] as? String == "compactionSummary" }),
              let count = messages[at]["keptMessages"] as? Int else { return messages }
        let kept = messages[..<at].filter(canBeKept).suffix(max(0, count))
        return [messages[at]] + kept + messages[(at + 1)...]
    }

    /// A reply stopped before it said anything (pi stopped at a boundary for the move) has nothing to carry.
    private static func saidNothing(_ message: [String: Any]) -> Bool {
        message["role"] as? String == "assistant" && message["stopReason"] as? String == "aborted"
            && (message["content"] as? [[String: Any]] ?? []).allSatisfy { ($0["text"] as? String ?? "").isEmpty && $0["type"] as? String != "toolCall" }
    }

    /// Whether a compaction counts a message among those it kept: its model was given it, and it is no summary.
    static func canBeKept(_ message: [String: Any]) -> Bool {
        let role = message["role"] as? String, details = message["details"] as? [String: Any]
        return role != "compactionSummary" && role != "branchSummary"
            && reachesModel(role: role, customType: message["customType"] as? String, kind: details?["kind"] as? String, event: details?["event"] as? String)
    }

    /// The history goes to the model as text, where a picture's base64 is only characters.
    static func withoutImages(_ message: [String: Any]) -> [String: Any] {
        guard let content = message["content"] as? [[String: Any]] else { return message }
        var message = message
        message["content"] = content.map { $0["type"] as? String == "image" ? ["type": "text", "text": "[image]"] : $0 }
        return message
    }

    /// Whether pi's model is given a message of its context: the hooks' rows only when they carry what the agent should
    /// read, as their extension filters them (`shepherd-hooks.ts`).
    static func reachesModel(_ message: RPCMessage) -> Bool {
        reachesModel(role: message.role, customType: message.customType, kind: message.details?["kind"]?.stringValue,
                     event: message.details?["event"]?.stringValue)
    }

    private static func reachesModel(role: String?, customType: String?, kind: String?, event: String?) -> Bool {
        if role == "custom", customType == ToolHookRewrite.customType { return false }
        guard role == "custom", customType == "shepherd.hook" else { return true }
        return kind == "context" || (kind == "sentBack" && event != "PostToolUse")
    }

    /// Writes `seed` where the harness reads it at its next start: `<directory>/<session>.json`, the person's alone.
    static func writeSeed(_ seed: Data, directory: URL, sessionID: String) throws -> URL {
        guard SkillsStore.isName(sessionID) else { throw PiHomeError("Not a valid session id: \(sessionID)") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(sessionID + ".json")
        try PiHome.write(seed, to: url, mode: 0o600)
        return url
    }

    // MARK: - The receiving harness's tool names

    /// A note a harness's model reads where a thread moved to it, so it calls that harness's tools by their own names:
    /// the history it takes holds the other harness's calls, and a model copies their names. A custom message nobody sees
    /// (`display` false), which each harness gives its model as a user message; never carried back across.
    static let noteType = "shepherd.harness"

    /// The note for Kestrel, taking over from pi: `readOnly` for a side chat, which only reads and searches.
    static func kestrelNote(readOnly: Bool) -> String {
        "[Shepherd] This thread moved here from Pi, whose tools have other names. Call this harness's tools by their own names: "
            + (readOnly ? "read, and search (Pi's grep)."
                : "shell for commands (Pi's bash, find and ls), and codemode for file work (read, edit, write, and search, which is Pi's grep).")
            + " Then go on where the conversation left off."
    }

    /// `seed` with `text` as its newest message, in the conversation and in what the model is given, when the conversation
    /// called tools (else there are no names to copy).
    static func withNote(_ seed: Data, text: String) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: seed)) as? [String: Any],
              var messages = object["messages"] as? [[String: Any]],
              messages.contains(where: { $0["role"] as? String == "assistant"
                  && ($0["content"] as? [[String: Any]] ?? []).contains { $0["type"] as? String == "toolCall" } }) else { return seed }
        let newest = messages.compactMap { $0["timestamp"] as? Double }.max() ?? Date().timeIntervalSince1970 * 1000
        let note: [String: Any] = ["role": "custom", "customType": noteType, "display": false,
                                   "content": [["type": "text", "text": text]], "timestamp": newest + 1]
        messages.append(note)
        object["messages"] = messages
        if var context = object["context"] as? [[String: Any]] {
            context.append(note)
            object["context"] = context
        }
        return (try? JSONSerialization.data(withJSONObject: object)) ?? seed
    }

    static func isNote(_ message: [String: Any]) -> Bool {
        message["role"] as? String == "custom" && message["customType"] as? String == noteType
    }

    /// A compaction the harness keeps the summary of to itself (Codex): a divider in the thread, and nothing another
    /// harness could put in the history's place.
    static func isPrivateSummary(_ message: [String: Any]) -> Bool {
        message["role"] as? String == "compactionSummary" && message["opaque"] as? Bool == true
    }

    // MARK: - The goal

    private static let goalType = "shepherd.goal"

    /// The goal pi's current branch holds, as `shepherd-goal.ts` restores it: the newest record, whose text may be an
    /// earlier one's. Nil for none, a cleared one or a record that can't be read.
    static func goal(piSession data: Data) -> NativeGoal? {
        var texts: [String: String] = [:]
        var goal: NativeGoal?
        for entry in piBranch(data).branch where entry.type == "custom" && entry.fields["customType"] as? String == goalType {
            goal = nil
            guard let record = entry.fields["data"] as? [String: Any], var fields = record["goal"] as? [String: Any],
                  let id = fields["id"] as? String else { continue }
            if let text = fields["text"] as? String { texts[id] = text } else { fields["text"] = texts[id] }
            guard let bytes = try? JSONSerialization.data(withJSONObject: fields),
                  let decoded = try? JSONDecoder().decode(NativeGoal.self, from: bytes), decoded.isValid else { continue }
            goal = decoded
        }
        return goal
    }

    /// Writes `goal`, or that there is none, as the newest leaf of pi's session.
    static func appendGoal(_ goal: NativeGoal?, sessionID: String, cwd: String, sessionsRoot: URL) throws {
        if goal != nil, !PiSessionFile.exists(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot),
           !PiSessionFile.seedIfMissing(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot) {
            throw Failure(description: "Pi's session could not be written.")
        }
        let file = PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot)
        let existing = file.flatMap { try? Data(contentsOf: $0) }
        // Nothing to clear where pi never had one.
        if goal == nil, existing.flatMap(self.goal(piSession:)) == nil { return }
        guard let file, let existing else { throw Failure(description: "Pi's session could not be read.") }
        let (branch, used) = piBranch(existing)
        var id: String
        repeat { id = String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8)) } while used.contains(id)
        let value: Any = try goal.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) } ?? NSNull()
        let parent: Any = branch.last?.id ?? NSNull()
        let line: [String: Any] = ["type": "custom", "customType": goalType, "data": ["version": 2, "goal": value], "id": id,
                                   "parentId": parent, "timestamp": iso(Date().timeIntervalSince1970 * 1000)]
        try append([line], to: file, after: existing)
    }

    /// `goal` as a move carries it: paused, as a stop leaves it, for the new engine to resume.
    static func carried(_ goal: NativeGoal?) -> NativeGoal? {
        guard var goal else { return nil }
        if goal.isActive {
            goal.state = .paused
            goal.reason = KestrelGoal.pausedReason
        }
        goal.runningSince = nil
        goal.restingUntil = nil
        goal.waitingFor = nil
        return goal
    }

    // MARK: - Into pi's session

    /// Appends to pi's session for `sessionID` in `cwd` the messages of another harness's `transcript` newer than pi's
    /// newest, then `model` and `thinking` as the session's model and level. Creates the session when pi has none. Returns
    /// how many messages were added.
    @discardableResult
    static func appendToPi(transcript: URL, sessionID: String, cwd: String, sessionsRoot: URL, model: String?,
                           thinking: ThinkingLevel? = nil) throws -> Int {
        guard let data = try? Data(contentsOf: transcript) else { throw Failure(description: "The conversation could not be read.") }
        let messages = data.split(separator: 10).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        if !PiSessionFile.exists(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot) {
            guard PiSessionFile.seedIfMissing(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot) else {
                throw Failure(description: "Pi's session could not be written.")
            }
        }
        guard let file = PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: sessionsRoot),
              let existing = try? Data(contentsOf: file) else { throw Failure(description: "Pi's session could not be read.") }
        let (branch, used) = piBranch(existing)
        var ids = used
        // What pi already holds: its newest message's time, and the entries a compaction may keep (newest last).
        var newest = 0.0
        var kept: [String] = []
        for entry in branch {
            if entry.type == "message", let message = entry.fields["message"] as? [String: Any] {
                newest = max(newest, message["timestamp"] as? Double ?? milliseconds(entry.fields["timestamp"]) ?? 0)
                if message["role"] as? String != "system", !saidNothing(readable(message)), let id = entry.id { kept.append(id) }
            } else if ["compaction", "branch_summary", "custom_message"].contains(entry.type) {
                newest = max(newest, milliseconds(entry.fields["timestamp"]) ?? 0)
                if entry.type == "custom_message", canBeKept(entry.fields.merging(["role": "custom"]) { $1 }), let id = entry.id { kept.append(id) }
            }
        }
        var parent = branch.last?.id
        var lines: [[String: Any]] = []
        func newID() -> String {
            while true {
                let id = String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8))
                if ids.insert(id).inserted { return id }
            }
        }
        func add(_ type: String, at time: Double, _ fields: [String: Any]) -> String {
            let id = newID()
            var entry = fields
            entry["type"] = type
            entry["id"] = id
            entry["parentId"] = parent ?? NSNull()
            entry["timestamp"] = iso(time)
            lines.append(entry)
            parent = id
            return id
        }
        // A note another harness's model was given (`noteType`) names that harness's tools, not pi's.
        for message in messages where !isNote(message) && !isPrivateSummary(message) {
            guard let time = message["timestamp"] as? Double, time > newest else { continue }
            switch message["role"] as? String {
            case "user", "assistant", "toolResult", "bashExecution":
                var message = readable(message)
                if message["role"] as? String == "assistant" {
                    // Another harness's reply: pi gives its next model the words and calls, never its reasoning.
                    let api = message["api"] as? String ?? "unknown"
                    if !["kestrel:", "claude:", "muse:", "codex:", "antigravity:"].contains(where: api.hasPrefix) { message["api"] = "kestrel:" + api }
                }
                kept.append(add("message", at: time, ["message": message]))
            case "custom":
                var fields: [String: Any] = ["content": message["content"] ?? []]
                for key in ["customType", "display", "details"] { fields[key] = message[key] }
                let added = add("custom_message", at: time, fields)
                if canBeKept(message) { kept.append(added) }
            case "compactionSummary":
                // What the other harness kept after its summary, as pi's compaction names it: the first entry kept.
                let count = message["keptMessages"] as? Int ?? 0
                let first = count > 0 && count <= kept.count ? kept[kept.count - count] : nil
                let fields: [String: Any] = ["summary": message["summary"] as? String ?? "",
                                             "tokensBefore": message["tokensBefore"] ?? 0]
                let added = add("compaction", at: time, fields)
                lines[lines.count - 1]["firstKeptEntryId"] = first ?? added
            case "branchSummary":
                _ = add("branch_summary", at: time, ["summary": message["summary"] as? String ?? "", "fromId": parent ?? NSNull()])
            default:
                continue
            }
        }
        let added = lines.count
        if let model, let slash = model.firstIndex(of: "/") {
            _ = add("model_change", at: Date().timeIntervalSince1970 * 1000,
                    ["provider": String(model[..<slash]), "modelId": String(model[model.index(after: slash)...])])
        }
        if let thinking {
            _ = add("thinking_level_change", at: Date().timeIntervalSince1970 * 1000, ["thinkingLevel": thinking.rawValue])
        }
        guard !lines.isEmpty else { return 0 }
        try append(lines, to: file, after: existing)
        return added
    }

    private static func append(_ lines: [[String: Any]], to file: URL, after existing: Data) throws {
        var bytes = Data()
        for line in lines {
            bytes.append(try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]))
            bytes.append(10)
        }
        let fd = open(file.path, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Failure(description: "Pi's session could not be written.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            // A session that ends without a newline gets one first, so the new lines are whole.
            if existing.last != 10, !existing.isEmpty { try handle.write(contentsOf: Data([10])) }
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        } catch {
            throw Failure(description: "Pi's session could not be written.")
        }
    }
}
