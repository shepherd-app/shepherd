import Darwin
import Foundation
import Testing
@testable import ShepherdSessions

/// Reads one pipe to its end on a background thread while the test writes. Only the descriptor
/// number crosses threads; EOF is guaranteed because the test closes every write end (below) and
/// every end here is close-on-exec, so no child of a parallel test can inherit one and hold it open.
private final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Data, Error> = .success(Data())

    func take(descriptor: Int32) {
        var data = Data(), chunk = [UInt8](repeating: 0, count: 65536)
        var failure: Error?
        while failure == nil {
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count > 0 { data.append(contentsOf: chunk[..<count]) }
            else if count == 0 || errno != EINTR {
                if count < 0 { failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                break
            }
        }
        lock.withLock { result = failure.map(Result.failure) ?? .success(data) }
    }

    func bytes() throws -> Data { try lock.withLock { result }.get() }
}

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

    /// Both ends close-on-exec: a child started by another parallel test must never inherit
    /// the write end and hold EOF open. Best effort; when it fails the test behaves as before.
    private static func closeOnExec(_ pipe: Pipe) {
        for handle in [pipe.fileHandleForReading, pipe.fileHandleForWriting] {
            let descriptor = handle.fileDescriptor, flags = fcntl(descriptor, F_GETFD)
            if flags >= 0 { _ = fcntl(descriptor, F_SETFD, flags | FD_CLOEXEC) }
        }
    }

    /// What `write` put in a pipe, up to its end. The reader drains while `write` runs, so the
    /// write never waits for a reader no matter how large the payload grows past the pipe buffer.
    private func written(_ write: (FileHandle) throws -> Void) throws -> String {
        let pipe = Pipe()
        // The background reader uses the raw descriptor: hold the pipe (and its ends) alive past
        // the join on every path, since the compiler may otherwise release it after its last use.
        defer { withExtendedLifetime(pipe) {} }
        Self.closeOnExec(pipe)
        let drained = PipeDrain(), reading = DispatchGroup()
        reading.enter()
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        DispatchQueue.global().async { drained.take(descriptor: descriptor); reading.leave() }
        do {
            try write(pipe.fileHandleForWriting)
            try pipe.fileHandleForWriting.close()
        } catch {
            // The reader must still see EOF and be joined before the pipe deallocates its ends.
            try? pipe.fileHandleForWriting.close()
            reading.wait()
            throw error
        }
        reading.wait()
        return try String(decoding: drained.bytes(), as: UTF8.self)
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

    /// A frame larger than the pipe buffer must stream through the drain, not deadlock
    /// waiting for a reader that only starts after the write.
    @Test func aFrameLargerThanThePipeBuffer() throws {
        let big = String(repeating: "0123456789abcdef", count: 8192)  // 128 KB
        #expect(try written { try AdapterLines.write(["data": big], to: $0) } == #"{"data":""# + big + #""}"# + "\n")
    }

    /// A write that throws still closes the write end and joins the reader: the test sees the
    /// write's own error instead of hanging.
    @Test func aFailedWriteStillReleasesTheReader() {
        struct Boom: Error {}
        var seen: Error?
        do { _ = try written { _ in throw Boom() } } catch { seen = error }
        #expect(seen is Boom)
    }

    @Test func aHelpersCommand() throws {
        let pipe = Pipe()
        // As in `written`: the reader's descriptor must stay the pipe's until it is joined.
        defer { withExtendedLifetime(pipe) {} }
        Self.closeOnExec(pipe)
        func copy(_ handle: FileHandle) -> Int32 { fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0) }
        // Never started, so nothing is read, watched or signalled: only its input is used.
        let helper = ChildProcess(adopting: .init(pid: 0, input: copy(pipe.fileHandleForWriting), output: copy(.nullDevice), errors: copy(.nullDevice),
                                                  parts: Data(), skipping: false, stderr: ""))
        // The helper's reader, as in production: it drains while `send` writes.
        let drained = PipeDrain(), reading = DispatchGroup()
        reading.enter()
        let descriptor = pipe.fileHandleForReading.fileDescriptor
        DispatchQueue.global().async { drained.take(descriptor: descriptor); reading.leave() }
        #expect(helper.send(Self.frame))
        helper.closeInput()
        do {
            try pipe.fileHandleForWriting.close()
        } catch {
            // The reader must still see EOF and be joined before the pipe deallocates its ends.
            try? pipe.fileHandleForWriting.close()
            reading.wait()
            throw error
        }
        reading.wait()
        #expect(String(decoding: try drained.bytes(), as: UTF8.self) == Self.frameText)
    }
}
