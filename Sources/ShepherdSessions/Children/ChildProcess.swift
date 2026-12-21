import Darwin
import Foundation

/// One helper's process, speaking the RPC wire on its stdin and stdout, as the pi runtime's `spawn` does: frames up to
/// 8 MiB, and one larger dropped (not fatal) when nothing reads its type (`agent_end` repeats the whole run).
final class ChildProcess: @unchecked Sendable {
    static let maxFrame = 8 * 1024 * 1024
    /// The frames the runtime acts on; an oversized frame of any other type is dropped.
    static let received: Set<String> = ["response", "tool_execution_start", "tool_execution_end", "message_start", "message_end", "extension_ui_request", "agent_settled", "tool_request", "tool_cancel"]

    let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let lock = NSLock()
    private var stderrTail = ""
    private var stdinClosed = false
    private let writer = DispatchSemaphore(value: 1)
    private var exitSeen = false
    private var drained = false
    private var exitStatus: (code: Int32?, signal: Int32?) = (nil, nil)
    private let readerDone = DispatchSemaphore(value: 0)

    /// Each frame, on the reader's thread, in order.
    var onFrame: (([String: Any]) -> Void)?
    /// The protocol broke (a frame past the cap, or not JSON): the runtime stops the helper.
    var onProtocolError: ((String) -> Void)?
    /// Stdout was read: the stall watch's clock.
    var onOutput: (() -> Void)?
    /// After the process exited and its output was read: exit code (nil when signalled) and signal.
    var onClose: ((Int32?, Int32?) -> Void)?

    init(argv: [String], environment: [String: String], cwd: String) {
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
    }

    var pid: Int32 { process.processIdentifier }
    var stderr: String { lock.withLock { stderrTail } }

    func start() throws {
        let fd = input.fileHandleForWriting.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0, fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            self.closeInput()
            let signalled = process.terminationReason == .uncaughtSignal
            self.lock.withLock {
                self.exitSeen = true
                self.exitStatus = (signalled ? nil : process.terminationStatus, signalled ? process.terminationStatus : nil)
            }
            // Drain buffered protocol bytes before closing; don't wait forever for a command that left inherited stdio open.
            DispatchQueue.global().async {
                if self.readerDone.wait(timeout: .now() + 0.5) == .timedOut {
                    try? self.output.fileHandleForReading.close()
                    _ = self.readerDone.wait(timeout: .now() + 1)
                }
                self.closeOnce()
            }
        }
        try process.run()
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()
        try? input.fileHandleForReading.close()
        Thread.detachNewThread { [weak self] in self?.readFrames() }
        Thread.detachNewThread { [weak self] in self?.readErrors() }
    }

    private func closeOnce() {
        let status: (Int32?, Int32?)? = lock.withLock {
            guard !drained else { return nil }
            drained = true
            return exitStatus
        }
        if let status { onClose?(status.0, status.1) }
    }

    /// One JSON line to the helper; false when it can't take it.
    @discardableResult
    func send(_ object: [String: Any], timeout: TimeInterval = 2) -> Bool {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return false }
        data.append(10)
        // Serialize frames, but never hold the lifecycle lock while waiting for pipe space. Close and
        // cancellation can interrupt even a multi-megabyte prompt to a helper that stopped reading.
        let deadline = DispatchTime.now() + timeout
        guard writer.wait(timeout: deadline) == .success else { return false }
        defer { writer.signal() }
        var sent = 0
        while sent < data.count, DispatchTime.now() < deadline {
            var descriptor = pollfd(fd: -1, events: Int16(POLLOUT), revents: 0)
            let count = lock.withLock { () -> Int in
                guard !stdinClosed else { return -1 }
                descriptor.fd = input.fileHandleForWriting.fileDescriptor
                let n = data.withUnsafeBytes { Darwin.write(descriptor.fd, $0.baseAddress! + sent, data.count - sent) }
                return n < 0 && (errno == EAGAIN || errno == EINTR) ? 0 : n
            }
            if count < 0 { return false }
            if count == 0 { _ = poll(&descriptor, 1, 20) }
            else { sent += count }
        }
        guard sent == data.count else {
            // Never append another frame to a partially written line.
            closeInput()
            onProtocolError?("Child stopped reading commands")
            return false
        }
        return true
    }

    /// EOF on stdin: an RPC helper flushes its session and exits.
    func closeInput() {
        lock.withLock {
            guard !stdinClosed else { return }
            stdinClosed = true
            try? input.fileHandleForWriting.close()
        }
    }

    func signal(_ signal: Int32) {
        guard process.isRunning else { return }
        kill(process.processIdentifier, signal)
    }

    private func readFrames() {
        defer { readerDone.signal() }
        let fd = output.fileHandleForReading.fileDescriptor
        var parts = Data(), skipping = false, failed = false
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            onOutput?()
            guard !failed else { continue }
            var start = 0
            while start < n {
                let newline = chunk[start..<n].firstIndex(of: 10)
                let end = newline ?? n
                if skipping {
                    guard newline != nil else { break }
                    skipping = false
                    start = end + 1
                    continue
                }
                parts.append(contentsOf: chunk[start..<end])
                if parts.count > Self.maxFrame {
                    let type = Self.frameType(parts.prefix(128))
                    if type == nil || Self.received.contains(type!) {
                        failed = true
                        onProtocolError?("RPC frame exceeds 8 MiB\(type.map { " (\($0))" } ?? "")")
                        break
                    }
                    parts = Data()
                    if newline == nil { skipping = true; break }
                    start = end + 1
                    continue
                }
                guard newline != nil else { break }
                start = end + 1
                let line = parts
                parts = Data()
                guard !line.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) else { continue }
                guard let frame = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                    failed = true
                    onProtocolError?("Invalid child protocol: not JSON")
                    break
                }
                onFrame?(frame)
            }
        }
    }

    private static func frameType(_ head: Data) -> String? {
        let text = String(decoding: head, as: UTF8.self)
        return text.firstMatch(of: #/^\s*\{\s*"type"\s*:\s*"([^"]{1,64})"/#).map { String($0.output.1) }
    }

    private func readErrors() {
        let fd = errors.fileHandleForReading.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            let text = String(decoding: chunk[0..<n], as: UTF8.self)
            lock.withLock { stderrTail = String((stderrTail + text).suffix(16 * 1024)) }
        }
    }

    /// The helper's descendants, deepest last reversed: a process group leader stands for its group (negative), as the pi
    /// runtime signals them. Never the helper's own group.
    static func descendants(of pid: Int32) -> [Int32] {
        let ps = Process(), out = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,ppid=,pgid="]
        ps.standardOutput = out
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        let rows = String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> (Int32, Int32, Int32)? in
            let words = line.split(separator: " ").compactMap { Int32($0) }
            return words.count == 3 ? (words[0], words[1], words[2]) : nil
        }
        var owned: [Int32: Int32] = [pid: pid], order: [Int32] = []
        var changed = true
        while changed {
            changed = false
            for (child, parent, group) in rows where owned[parent] != nil && owned[child] == nil {
                owned[child] = child == group ? -child : child
                order.append(child)
                changed = true
            }
        }
        return order.reversed().compactMap { owned[$0] }
    }
}
