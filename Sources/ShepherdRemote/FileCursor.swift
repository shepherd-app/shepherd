/// The caret's line and column, from 1 (the status bar's "Ln 94, Col 48").
public struct FileCursor: Equatable, Sendable {
    public var line: Int
    public var column: Int
    public var label: String { "Ln \(line), Col \(column)" }

    public init(line: Int = 1, column: Int = 1) {
        self.line = line
        self.column = column
    }
}
