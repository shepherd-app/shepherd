import Foundation

/// The `<tag nonce>` markers the message fences share. Messages keep them in transcripts, so the
/// bytes must not change.
enum NonceFence {
    /// `body` between one record's markers.
    static func wrap(_ body: String, tag: String, nonce: String) -> String {
        "<\(tag) nonce=\"\(nonce)\">\n\(body)\n</\(tag) nonce=\"\(nonce)\">\n"
    }

    /// A record as JSON with sorted keys; "{}" when it can't be written.
    static func json(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// `text` starts with `preamble` and an opening marker.
    static func opens(_ text: String, preamble: String, tag: String) -> Bool {
        text.hasPrefix(preamble + "\n<\(tag) nonce=\"")
    }

    /// The one record's body a message starts with, and what follows its blank line.
    static func parseOne(_ message: String, preamble: String, tag: String) -> (body: Substring, rest: Substring)? {
        let head = preamble + "\n<\(tag) nonce=\""
        guard message.hasPrefix(head) else { return nil }
        let rest = message.dropFirst(head.count)
        let nonce = hex(rest)
        guard nonce.count == 12, rest.dropFirst(12).hasPrefix("\">\n") else { return nil }
        let body = rest.dropFirst(15)
        let close = "\n</\(tag) nonce=\"\(nonce)\">\n\n"
        guard let end = body.range(of: close) else { return nil }
        return (body[..<end.lowerBound], body[end.upperBound...])
    }

    /// The records a message starts with, every one between markers of one nonce and at most
    /// `limit` of them, then a blank line, and what follows it.
    static func parseAll<Record: Decodable>(_ message: String, preamble: String, tag: String,
                                            limit: Int) -> (records: [Record], rest: Substring)? {
        guard opens(message, preamble: preamble, tag: tag) else { return nil }
        var rest = message.dropFirst((preamble + "\n").count)
        let nonce = hex(rest.dropFirst("<\(tag) nonce=\"".count))
        guard nonce.count == 12 else { return nil }
        let start = "<\(tag) nonce=\"\(nonce)\">\n"
        let close = "\n</\(tag) nonce=\"\(nonce)\">\n"
        var records: [Record] = []
        while rest.hasPrefix(start) {
            let body = rest.dropFirst(start.count)
            guard let end = body.range(of: close),
                  let record = try? JSONDecoder().decode(Record.self, from: Data(body[..<end.lowerBound].utf8)) else {
                return nil
            }
            records.append(record)
            rest = body[end.upperBound...]
            guard records.count <= limit else { return nil }
        }
        guard !records.isEmpty, rest.hasPrefix("\n") else { return nil }
        return (records, rest.dropFirst())
    }

    /// The lowercase hex run a nonce is read from.
    private static func hex(_ text: Substring) -> Substring {
        text.prefix { $0.isHexDigit && ($0.isNumber || $0.isLowercase) }
    }
}
