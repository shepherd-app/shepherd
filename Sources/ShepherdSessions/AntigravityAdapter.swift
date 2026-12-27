import Darwin
import Foundation

/// Where a stop signal's byte goes. A signal handler can reach nothing but a global.
nonisolated(unsafe) private var stopSignalPipe: Int32 = -1

/// Stdio boundary for `Shepherd --antigravity-rpc`: one thread, agy's Agent Client Protocol on one side and the host's
/// wire on the other. https://agentclientprotocol.com/protocol/v1/schema.md
public enum AntigravityAdapter {
    public static func run() throws {
        try run(environment: ProcessInfo.processInfo.environment, stop: try stopSignals())
    }

    /// Turns SIGTERM and SIGHUP into something to read, so a stop still ends agy in order. Handlers, not `SIG_IGN`, which agy
    /// would inherit.
    private static func stopSignals() throws -> Int32 {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw AntigravityFailure("Couldn't start agy.") }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(ends[1], F_SETFL, O_NONBLOCK)
        stopSignalPipe = ends[1]
        for number in [SIGTERM, SIGHUP] {
            signal(number) { _ in
                let earlier = errno
                var byte: UInt8 = 1
                _ = Darwin.write(stopSignalPipe, &byte, 1)
                errno = earlier
            }
        }
        return ends[0]
    }

    /// `verify` accepts a test's unsigned stub in place of Google's signature. `stop` is readable once the adapter should end.
    static func run(environment: [String: String], cwd: String = FileManager.default.currentDirectoryPath,
                    host input: FileHandle = .standardInput, output hostOutput: FileHandle = .standardOutput,
                    stop: Int32 = -1, verify: (URL) throws -> Void = { try AntigravityInstallation.verify($0) },
                    stopTimeout: Duration = .seconds(10), grace: TimeInterval = 2) throws {
        let configuration = try AntigravityConfiguration(environment: environment, cwd: cwd)
        let childEnvironment = configuration.childEnvironment(environment)
        try check(URL(fileURLWithPath: configuration.binary), environment: childEnvironment, verify: verify)

        let process = Process(), agyInput = Pipe(), agyOutput = Pipe()
        process.executableURL = URL(fileURLWithPath: configuration.binary)
        process.arguments = configuration.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: configuration.cwd, isDirectory: true)
        process.standardInput = agyInput
        process.standardOutput = agyOutput
        // Never read or logged: agy's diagnostics can hold secrets.
        process.standardError = FileHandle.nullDevice
        // agy runs its own commands. The thread's marker finds what they leave running when the thread goes; the scope says they
        // are commands, so an updated host doesn't restart agy under one.
        var agyEnvironment = childEnvironment
        if let marker = environment[ThreadProcessSweep.threadKey] {
            agyEnvironment[ThreadProcessSweep.threadKey] = marker
            agyEnvironment[ThreadProcessSweep.bashKey] = ThreadProcessSweep.harnessScope(adapter: getpid())
        }
        process.environment = agyEnvironment
        let bridge = try AntigravityBridge(configuration: configuration,
                                           host: { try AdapterLines.write($0, to: hostOutput) },
                                           server: { try AdapterLines.write($0, to: agyInput.fileHandleForWriting) },
                                           stopTimeout: stopTimeout)
        do { try process.run() } catch { throw AntigravityFailure("Couldn't start agy.") }
        let tree = OwnedProcessTree(root: process.processIdentifier)
        defer {
            bridge.saveUnfinished()
            end(process, tree: tree, input: agyInput.fileHandleForWriting, grace: grace)
        }
        // Only now, or agy and every command it runs would ignore it too.
        signal(SIGPIPE, SIG_IGN)
        do {
            try bridge.initialize()
            try pump(bridge, host: input, agy: agyOutput.fileHandleForReading, stop: stop, process: process)
        } catch let failure as AntigravityFailure {
            _ = try? bridge.fail(failure.message)
            throw failure
        } catch {
            // Never print a frame or agy's words.
            throw (try? bridge.disconnected()) ?? AntigravityFailure("Antigravity disconnected. Retry to resume the thread.")
        }
    }

    /// The installed file is looked at again at every launch: it may have been replaced since the host found it.
    private static func check(_ binary: URL, environment: [String: String], verify: (URL) throws -> Void) throws {
        do { try verify(binary) } catch {
            throw AntigravityFailure(AntigravityInstallation.Status.unsigned.reason ?? "")
        }
        let result = try? BoundedCommand.run([binary.path, "--version"], environment: environment, input: Data(),
                                             timeout: 10, outputLimit: 4 << 10)
        guard let result, result.status == 0,
              let version = AntigravityInstallation.version(in: String(decoding: result.output, as: UTF8.self)) else {
            throw AntigravityFailure(AntigravityInstallation.Status.unreadable.reason ?? "")
        }
        guard AntigravityInstallation.isSupported(version) else {
            throw AntigravityFailure(AntigravityInstallation.Status.tooOld(version: version).reason ?? "")
        }
    }

    /// Ends our own agy and what it started, never anything found by name: its input first, then SIGTERM, then SIGKILL.
    private static func end(_ process: Process, tree: OwnedProcessTree, input: FileHandle, grace: TimeInterval) {
        tree.capture()
        try? input.close()
        func wait(while busy: () -> Bool) {
            let deadline = Date(timeIntervalSinceNow: grace)
            while busy(), Date() < deadline {
                tree.capture()
                usleep(20_000)
            }
        }
        wait { process.isRunning }
        for signal in [SIGTERM, SIGKILL] {
            guard process.isRunning || tree.hasLiveDescendants else { return }
            tree.signalDescendants(signal)
            tree.signalRoot(signal)
            wait { process.isRunning || tree.hasLiveDescendants }
        }
    }

    /// How far below agy an MCP server it starts may be: it can run them through helpers of its own.
    static let toolDepth = 3

    /// Owns the translator on one thread. Returns when the host closes its end or `stop` is readable.
    private static func pump(_ bridge: AntigravityBridge, host: FileHandle, agy: FileHandle, stop: Int32, process: Process) throws {
        // Skill changes arrive on this loop too, so nothing else writes to the host.
        let changes = Pipe()
        let queue = DispatchQueue(label: "shepherd.antigravity.skills")
        let watcher = FleetWatcher(queue: queue) { try? changes.fileHandleForWriting.write(contentsOf: Data([1])) }
        let roots = bridge.configuration.skillRoots.filter { FileManager.default.fileExists(atPath: $0.path) }
        queue.sync { watcher.watch(trees: roots) }
        defer { queue.sync { watcher.stop() } }
        var lines = [AntigravityLines(), AntigravityLines()]
        var toolLines = AntigravityLines()
        var bytes = [UInt8](repeating: 0, count: 65536)
        while true {
            let channel = bridge.channel
            var descriptors = [host.fileDescriptor, agy.fileDescriptor, changes.fileHandleForReading.fileDescriptor, stop]
            if let channel { descriptors.append(channel.descriptor) }
            var wait: Int32 = 500
            if let deadline = bridge.deadline {
                let left = ContinuousClock.now.duration(to: deadline).components
                wait = Int32(clamping: max(0, min(500, left.seconds * 1000 + left.attoseconds / 1_000_000_000_000_000 + 1)))
            }
            var polled = descriptors.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let count = poll(&polled, nfds_t(polled.count), wait)
            if count == -1 && errno == EINTR { continue }
            guard count >= 0 else { throw try bridge.disconnected() }
            try bridge.tick()
            // Something agy started can hold its output open after agy has gone.
            if count == 0, !process.isRunning { throw try bridge.disconnected() }
            for i in polled.indices where polled[i].revents != 0 {
                if i == 2 {
                    if read(polled[i].fd, &bytes, bytes.count) > 0 { try bridge.skillsChanged() }
                    continue
                }
                // After agy's descriptor: what it had already said is taken first.
                if i == 3 { return }
                if i == 4 {
                    // A session opened since the poll has a channel of its own.
                    guard let channel, channel === bridge.channel else { continue }
                    if channel.acceptIfListening(parent: process.processIdentifier, depth: toolDepth) {
                        toolLines = AntigravityLines()
                        continue
                    }
                }
                let n = read(polled[i].fd, &bytes, bytes.count)
                if n == -1 && errno == EINTR { continue }
                if i == 4 {
                    guard n > 0 else {
                        channel?.disconnect()
                        try bridge.relay.cancelAll()
                        continue
                    }
                    for frame in try toolLines.append(bytes.prefix(n)) { try channel?.receive(frame, relay: bridge.relay) }
                    continue
                }
                guard n > 0 else {
                    if i == 0 { return }
                    throw try bridge.disconnected()
                }
                for frame in try lines[i].append(bytes.prefix(n)) {
                    if i == 0 { try bridge.receiveHost(frame) } else { try bridge.receiveServer(frame) }
                }
            }
        }
    }
}

/// Newline-delimited JSON as it arrives: one object a line, none longer than `limit`.
struct AntigravityLines {
    private let limit: Int
    private var buffer = Data()

    init(limit: Int = 64 * 1024 * 1024) { self.limit = limit }

    mutating func append<Bytes: Collection>(_ bytes: Bytes) throws -> [AntigravityFrame] where Bytes.Element == UInt8 {
        let scanned = buffer.count
        buffer.append(contentsOf: bytes)
        var frames = [AntigravityFrame]()
        var start = buffer.startIndex, scan = buffer.startIndex + scanned
        while let newline = buffer[scan...].firstIndex(of: 10) {
            let line = buffer[start..<newline]
            start = newline + 1
            scan = start
            guard !line.isEmpty else { continue }
            guard line.count <= limit else { throw AntigravityFailure("Antigravity response too large.") }
            guard let frame = (try? JSONSerialization.jsonObject(with: line)) as? AntigravityFrame else {
                throw AntigravityFailure("Invalid Antigravity response.")
            }
            frames.append(frame)
        }
        buffer.removeSubrange(buffer.startIndex..<start)
        guard buffer.count <= limit else { throw AntigravityFailure("Antigravity response too large.") }
        return frames
    }
}
