import CryptoKit
import Foundation

/// What the ported extensions share beyond `ShepherdTools+Helpers.swift`: JavaScript's string and number behaviour where
/// the extension's output depends on it, and the end of the server's life.
extension ShepherdTools {
    /// `value.slice(0, max)`: the first `max` UTF-16 code units. A cut between the halves of a pair drops the half.
    static func jsSlice(_ value: String, _ max: Int) -> String {
        let units = Array(value.utf16)
        guard units.count > max else { return value }
        var end = max
        if end > 0, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
        return String(decoding: units[0..<end], as: UTF16.self)
    }

    /// A reply's text cut to `limit` UTF-8 bytes on a character boundary, with `mark` where it was cut.
    static func clipBytes(_ body: String, limit: Int = 64 * 1024, mark: String = "\n[truncated]") -> String {
        guard body.utf8.count > limit else { return body }
        var cut = String(decoding: Array(body.utf8.prefix(limit - mark.utf8.count)), as: UTF8.self)
        while cut.last == "\u{FFFD}" { cut.removeLast() }
        return cut + mark
    }

    /// `encodeURIComponent`.
    static func encodeURIComponent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.remove(charactersIn: "\u{0080}"..."\u{10FFFF}")
        allowed.insert(charactersIn: "-_.!~*'()")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// A stable ID for one call, in a UUID's spelling, as the extensions derive an operation's: the digest of what names it.
    static func operationID(_ parts: String...) -> String {
        let hex = SHA256.hash(data: Data(parts.joined(separator: ":").utf8)).map { String(format: "%02x", $0) }.joined()
        let at = { (from: Int, to: Int) in String(hex.dropFirst(from).prefix(to - from)) }
        return "\(at(0, 8))-\(at(8, 12))-\(at(12, 16))-\(at(16, 20))-\(at(20, 32))"
    }

    /// `n.toLocaleString("en-US")`: whole numbers with thousands separators.
    static func grouped(_ value: Double) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 3
        return formatter.string(from: NSNumber(value: value)) ?? numberText(value)
    }

    /// An integer as a JavaScript program holds one: a whole number, not a boolean.
    static func integer(_ value: Any?) -> Int? {
        guard let double = number(value), double.rounded() == double, abs(double) < 9_007_199_254_740_992 else { return nil }
        return Int(double)
    }

    /// Ends what a tool started that outlives a call: the computer use driver. The server runs it before it exits.
    static func shutdown() {
        ComputerUse.session.shutdown()
    }
}
