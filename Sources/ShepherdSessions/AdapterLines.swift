import Foundation

/// One JSON object a line, as an adapter speaks to the host and to its engine.
struct AdapterLines {
    struct TooLong: Error {}
    static let limit = 64 * 1024 * 1024

    private var buffer = Data()

    /// Adds what was read and gives `line` each whole non-empty line. Throws past `limit` of an unfinished one.
    mutating func take(_ bytes: ArraySlice<UInt8>, line: (Data) throws -> Void) throws {
        let offset = buffer.endIndex
        buffer.append(contentsOf: bytes)
        var start = buffer.startIndex, scan = offset
        while let newline = buffer[scan...].firstIndex(of: 10) {
            let data = buffer[start..<newline]
            start = newline + 1
            scan = start
            if !data.isEmpty { try line(data) }
        }
        buffer.removeFirst(start - buffer.startIndex)
        guard buffer.count <= Self.limit else { throw TooLong() }
    }

    /// Keys are sorted: Swift's own order changes with each process, and these lines carry tool schemas.
    static func write(_ frame: [String: Any], to file: FileHandle) throws {
        var data = try JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys, .withoutEscapingSlashes])
        data.append(10)
        try file.write(contentsOf: data)
    }
}
