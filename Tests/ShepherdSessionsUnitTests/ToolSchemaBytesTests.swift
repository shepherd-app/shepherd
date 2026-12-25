import Foundation
import Testing
@testable import ShepherdSessions

/// Swift's dictionary order changes with each process, and a provider's prompt cache needs the same tools in the same
/// bytes after a restart. Two encodes in one process share an order, so these compare with bytes written out here.
@Suite("Tool schema bytes")
struct ToolSchemaBytesTests {
    /// Arrays are out of alphabetical order on purpose: only keys are sorted.
    private static var schema: [String: Any] { [
        "type": "object", "required": ["path", "edits"], "additionalProperties": false,
        "properties": [
            "path": ["type": "string", "description": "A file, as src/a.swift", "minLength": 1] as [String: Any],
            "edits": ["type": "array", "maxItems": 9, "items": ["type": "string", "enum": ["z", "a", "m"]] as [String: Any]] as [String: Any],
            "mode": ["type": "string", "default": "fast"],
        ] as [String: Any],
    ] }
    private static let schemaText = #"{"additionalProperties":false,"properties":{"#
        + #""edits":{"items":{"enum":["z","a","m"],"type":"string"},"maxItems":9,"type":"array"},"#
        + #""mode":{"default":"fast","type":"string"},"#
        + #""path":{"description":"A file, as src/a.swift","minLength":1,"type":"string"}},"#
        + #""required":["path","edits"],"type":"object"}"#

    private static var frame: [String: Any] { ["type": "register_tools", "id": "1", "tools": [
        ["name": "write", "description": "Writes", "parameters": schema],
        ["name": "edit", "description": "Edits", "parameters": schema],
    ] as [[String: Any]]] }
    private static let frameText = #"{"id":"1","tools":[{"description":"Writes","name":"write","parameters":"# + schemaText
        + #"},{"description":"Edits","name":"edit","parameters":"# + schemaText + #"}],"type":"register_tools"}"# + "\n"

    /// What `write` put in a pipe, up to its end.
    private func written(_ write: (FileHandle) throws -> Void) throws -> String {
        let pipe = Pipe()
        try write(pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.close()
        return String(decoding: try pipe.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
    }

    @Test func anAdapterLine() throws {
        #expect(try written { try AdapterLines.write(Self.frame, to: $0) } == Self.frameText)
    }

    @Test func theClaudeRelaysToolList() throws {
        let relay = ClaudeToolRelay { _ in }
        relay.register([["name": "terminal_read", "description": "Reads", "parameters": Self.schema],
                        ["name": "app_open", "description": "Opens", "parameters": Self.schema]])
        let text = try written {
            relay.peer = $0
            relay.receive(["jsonrpc": "2.0", "id": 7, "method": "tools/list"])
        }
        // This reply has always escaped its slashes.
        let schema = Self.schemaText.replacingOccurrences(of: "/", with: #"\/"#)
        #expect(text == #"{"id":7,"jsonrpc":"2.0","result":{"tools":[{"annotations":{"readOnlyHint":true},"description":"Reads","inputSchema":"# + schema
            + #","name":"terminal_read"},{"description":"Opens","inputSchema":"# + schema + #","name":"app_open"}]}}"# + "\n")
    }

    @Test func aHelpersCommand() throws {
        let pipe = Pipe()
        func copy(_ handle: FileHandle) -> Int32 { fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0) }
        // Never started, so nothing is read, watched or signalled: only its input is used.
        let helper = ChildProcess(adopting: .init(pid: 0, input: copy(pipe.fileHandleForWriting), output: copy(.nullDevice), errors: copy(.nullDevice),
                                                  parts: Data(), skipping: false, stderr: ""))
        #expect(helper.send(Self.frame))
        helper.closeInput()
        try pipe.fileHandleForWriting.close()
        #expect(String(decoding: try pipe.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self) == Self.frameText)
    }
}
