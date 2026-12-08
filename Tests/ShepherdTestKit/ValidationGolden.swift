import Foundation

/// Ordered observations from an unchanged reference implementation, compared as canonical JSON.
public final class ValidationGolden {
    public let seed: Any
    private let observations: [[String: Any]]
    private let original: [String: Any]
    private var index = 0
    /// What the scenario produced, in order, when regenerating.
    private var recorded: [[String: Any]] = []

    /// `scripts/regenerate_golden.py` sets `SHEPHERD_REGENERATE_GOLDEN=1`. Then goldens are written
    /// from what the code produces instead of compared; review the fixture's diff before committing.
    public static var regenerating: Bool {
        ProcessInfo.processInfo.environment["SHEPHERD_REGENERATE_GOLDEN"] == "1"
    }

    /// Pass `#filePath` from a Swift file directly inside a test target directory under `Tests/`.
    public static func check(_ filename: String, from source: StaticString, completion: String,
                             excluding: Set<String> = [], isolation: isolated (any Actor)? = #isolation,
                             _ scenario: (ValidationGolden) async throws -> Void) async throws {
        let directory = ValidationEvidence.directory
        do {
            let golden = try ValidationGolden(read(filename, from: source), excluding: excluding)
            try await scenario(golden)
            if regenerating {
                try golden.writeRegenerated(filename, from: source, excluding: excluding)
                return
            }
            if golden.index < golden.observations.count {
                throw Difference(expected: try display(golden.observations[golden.index]), actual: "<no observation>")
            }
            for step in ["compare-golden", "complete"] {
                try ValidationEvidence.record(in: directory, step: step, status: "passed", expected: completion, actual: completion)
            }
        } catch {
            let diff = error as? Difference ?? Difference(expected: completion, actual: "Scenario threw: \(error)")
            try? ValidationEvidence.record(in: directory, step: "compare-golden", status: "failed",
                                           expected: diff.expected, actual: diff.actual)
            throw diff
        }
    }

    public static func check(_ filename: String, from source: StaticString, step: String, completion: String,
                             _ scenario: ([String: Any]) throws -> Void) throws {
        let directory = ValidationEvidence.directory
        do {
            try scenario(read(filename, from: source))
            try ValidationEvidence.record(in: directory, step: step, status: "passed", expected: completion, actual: completion)
        } catch {
            let diff = error as? Difference ?? Difference(expected: completion, actual: "\(filename): \(error)")
            try? ValidationEvidence.record(in: directory, step: step, status: "failed",
                                           expected: diff.expected, actual: diff.actual)
            throw diff
        }
    }

    private static func read(_ filename: String, from source: StaticString) throws -> [String: Any] {
        try object(Data(contentsOf: fixtureURL(filename, from: source)))
    }

    /// Writes the recorded fields back over the golden's rows, in order. Rows the scenario skipped
    /// (excluded or unreached) keep their place and their fields.
    private func writeRegenerated(_ filename: String, from source: StaticString, excluding: Set<String>) throws {
        var rows = (original["observations"] as? [[String: Any]]) ?? []
        let positions = rows.indices.filter { !excluding.contains(rows[$0]["step"] as? String ?? "") }
        for (offset, observed) in recorded.enumerated() {
            if offset < positions.count {
                // The step too: a scenario that gained a row shifts every later one down a place.
                rows[positions[offset]]["step"] = observed["step"]
                rows[positions[offset]]["fields"] = observed["fields"]
            } else {
                rows.append(observed)
            }
        }
        var document = original
        document["observations"] = rows
        try Self.write(document, filename, from: source)
    }

    /// Replaces one top-level key of a golden (for goldens compared as a whole, not row by row).
    public static func regenerate(_ filename: String, from source: StaticString, key: String, value: Any) throws {
        var document = try object(Data(contentsOf: fixtureURL(filename, from: source)))
        document[key] = value
        try write(document, filename, from: source)
    }

    private static func write(_ document: [String: Any], _ filename: String, from source: StaticString) throws {
        try Data((format(document) + "\n").utf8).write(to: fixtureURL(filename, from: source))
    }

    /// The fixtures' layout: two-space indent, sorted keys, `"key": value`, and one item per line.
    /// JSONSerialization's own pretty printer puts a space before the colon, which would churn every
    /// golden on its first regeneration.
    static func format(_ value: Any, indent: Int = 0) throws -> String {
        let pad = String(repeating: " ", count: indent)
        if let object = value as? [String: Any] {
            if object.isEmpty { return "{}" }
            let items = try object.keys.sorted().map { key in
                "\(pad)  \(try scalar(key)): \(try format(object[key] as Any, indent: indent + 2))"
            }
            return "{\n" + items.joined(separator: ",\n") + "\n\(pad)}"
        }
        if let array = value as? [Any] {
            if array.isEmpty { return "[]" }
            let items = try array.map { "\(pad)  \(try format($0, indent: indent + 2))" }
            return "[\n" + items.joined(separator: ",\n") + "\n\(pad)]"
        }
        return try scalar(value)
    }

    private static func scalar(_ value: Any) throws -> String {
        // JSONSerialization writes doubles with 17 digits (0.40000000000000002); Swift's description is the shortest form that reads back the same.
        if let number = value as? NSNumber, String(cString: number.objCType) == "d" { return "\(number.doubleValue)" }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: [value], options: [.withoutEscapingSlashes]),
                          as: UTF8.self)
        return String(text.dropFirst().dropLast())
    }

    private static func fixtureURL(_ filename: String, from source: StaticString) -> URL {
        URL(fileURLWithPath: String(describing: source)).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/\(filename)")
    }

    private init(_ json: [String: Any], excluding: Set<String>) throws {
        guard let seed = json["seed"], let observations = json["observations"] as? [[String: Any]] else {
            throw Difference(expected: "golden seed and observations", actual: try Self.display(json))
        }
        self.seed = seed
        self.original = json
        self.observations = observations.filter { !excluding.contains($0["step"] as? String ?? "") }
    }

    public func observe(_ step: String, _ actual: [String: Any]) throws {
        if Self.regenerating {
            recorded.append(["step": step, "fields": actual])
            return
        }
        let row = observations.indices.contains(index) ? observations[index] : nil
        guard let row, row["step"] as? String == step, let expected = row["fields"] as? [String: Any] else {
            throw Difference(expected: try Self.display(row), actual: try Self.display(["step": step, "fields": actual]))
        }
        index += 1
        try Self.compare(expected, actual, at: step)
    }

    public static func compare(_ expected: Any?, _ actual: Any?, at path: String) throws {
        var before: [String] = [], after: [String] = []
        func compare(_ path: String, _ old: Any?, _ new: Any?) throws {
            if let old = old as? [String: Any], let new = new as? [String: Any] {
                for key in Set(old.keys).union(new.keys).sorted() {
                    try compare("\(path).\(key)", old[key], new[key])
                }
            } else if let old = old as? [Any], let new = new as? [Any] {
                for i in 0..<max(old.count, new.count) {
                    try compare("\(path)[\(i)]", old.indices.contains(i) ? old[i] : nil, new.indices.contains(i) ? new[i] : nil)
                }
            } else {
                let old = try Self.display(old), new = try Self.display(new)
                if !old.utf8.elementsEqual(new.utf8) {
                    before.append("\(path) = \(old)")
                    after.append("\(path) = \(new)")
                }
            }
        }
        try compare(path, expected, actual)
        if !before.isEmpty {
            throw Difference(expected: before.joined(separator: "\n"), actual: after.joined(separator: "\n"))
        }
    }

    public static func object(_ data: Data) throws -> [String: Any] {
        let json = try JSONSerialization.jsonObject(with: data)
        guard let object = json as? [String: Any] else {
            throw Difference(expected: "JSON object", actual: try display(json))
        }
        return object
    }

    /// Replace known IDs and scratch path roots without masking unexpected values or reordering arrays.
    public static func normalize(_ value: Any, ids: [String: String] = [:], root: String? = nil) -> Any {
        if let object = value as? [String: Any] { return object.mapValues { normalize($0, ids: ids, root: root) } }
        if let array = value as? [Any] { return array.map { normalize($0, ids: ids, root: root) } }
        guard let text = value as? String else { return value }
        if let id = ids[text] { return id }
        if let root, text == root || text.hasPrefix(root + "/") { return "<root>" + text.dropFirst(root.count) }
        return text
    }

    private static func display(_ value: Any?) throws -> String {
        guard let value else { return "<missing>" }
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]),
                      as: UTF8.self)
    }

    public struct Difference: Error, CustomStringConvertible {
        public let expected: String
        public let actual: String

        public init(expected: String, actual: String) {
            self.expected = expected
            self.actual = actual
        }

        public var description: String { "Expected: \(expected)\nActual:   \(actual)" }
    }
}
