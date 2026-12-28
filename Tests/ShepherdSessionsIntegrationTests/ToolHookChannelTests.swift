// One hook channel under a burst of simultaneous hooks, and the hook client's retries.

import Darwin
import Foundation
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

@Suite("Tool hook channel", .integrationTimeLimit)
struct ToolHookChannelTests {
    /// A hook process as `--tool-hook` runs it: connect, hand over one frame, read one answer line.
    private static func hookClient(path: String, index: Int) -> ToolHookAnswer? {
        guard var address = try? SessionServer.socketAddress(for: path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard status == 0 else { close(fd); return nil }
        let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard (try? AdapterLines.write(["input": ["hook_event_name": "PreToolUse", "n": index]], to: socket)) != nil else { return nil }
        var reply = Data()
        while !reply.contains(10) {
            let chunk = socket.availableData
            if chunk.isEmpty { return nil }
            reply.append(chunk)
        }
        return try? JSONDecoder().decode(ToolHookAnswer.self, from: reply.prefix(while: { $0 != 10 }))
    }

    @Test func aBurstOfSimultaneousHooksAllGetAnswers() async throws {
        let channel = try ToolHookChannel(trusts: { _ in true })
        defer { channel.cleanup() }
        // The clients are this test process: its own parent is what the descent check looks for.
        let ppid = getppid(), path = channel.path, count = 32
        let expected = ToolHookAnswer(stdout: "yes")
        let answers = Locked([Int: ToolHookAnswer]())
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<count {
                group.addTask { await blocking { answers.withValue { $0[i] = Self.hookClient(path: path, index: i) } } }
            }
            var received: [String] = []
            var closed = 0, answered = 0
            try await eventually("all \(count) hooks to be answered") {
                var fds = channel.descriptors.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
                _ = poll(&fds, nfds_t(fds.count), 100)
                for fd in fds where fd.revents != 0 {
                    try channel.service(fd.fd, parent: ppid, receive: { key, _ in received.append(key) },
                                        closed: { _ in closed += 1 })
                }
                for key in received { channel.answer(key, expected); answered += 1 }
                received.removeAll()
                return answered == count
            }
            try await group.waitForAll()
            #expect(closed == 0, "no hook left before its answer")
            let final = answers.withValue { $0 }
            #expect(final.count == count && final.values.allSatisfy { $0 == expected }, "every hook got its answer")
        }
    }

    /// Answers one hook on a fresh listener: every wait bounded, teardown always runs.
    private static func answerOnceBounded(path: String, stdout: String) -> Bool {
        unlink(path)
        defer { unlink(path) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var address = try? SessionServer.socketAddress(for: path) else { return false }
        defer { close(fd) }
        let ok = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 && listen(fd, 4) == 0
            }
        }
        guard ok, let client = acceptWithin(fd, timeout: 10) else { return false }
        defer { close(client) }
        guard readLine(client, timeout: 10) != nil else { return false }
        guard var data = try? JSONEncoder().encode(ToolHookAnswer(stdout: stdout)) else { return false }
        data.append(10)
        return data.withUnsafeBytes { write(client, $0.baseAddress, $0.count) } == data.count
    }

    /// The listener binds only once the hook's first attempt has demonstrably failed, so the retry is
    /// deterministic: no race between a sleep and jittered backoff, and the attempt count proves it retried.
    @Test func aHookRetriesWhileItsListenerBinds() async throws {
        let path = try Self.shortSocketPath("late")
        defer { unlink(path) }
        let retrying = Gate()
        let attempts = Locked(0)
        let server = Task {
            try? await bounded("the hook's second attempt") { await retrying.wait() }
            return await blocking { Self.answerOnceBounded(path: path, stdout: "late") }
        }
        let answer = await blocking {
            ShepherdToolHook.ask(path, ["hook_event_name": "PreToolUse"], trusted: { _ in true }, onAttempt: { attempt in
                attempts.withValue { $0 = attempt }
                if attempt == 2 { retrying.open() }
            })
        }
        #expect(await server.value, "the listener served the retried hook")
        #expect(answer == ToolHookAnswer(stdout: "late"))
        #expect(attempts.withValue { $0 } >= 2, "the first attempt provably failed before the bind")
    }

    @Test func aHookThatCantReachItsHostFailsClosed() async throws {
        let path = try Self.shortSocketPath("nobody")
        defer { unlink(path) }
        let attempts = Locked(0)
        let start = ContinuousClock.now
        let answer = await blocking {
            ShepherdToolHook.ask(path, ["hook_event_name": "PreToolUse"], trusted: { _ in true }, onAttempt: { attempt in attempts.withValue { $0 = attempt } })
        }
        #expect(answer == nil, "an unreached hook blocks its call")
        #expect(attempts.withValue { $0 } == ShepherdToolHook.attempts, "but only after all \(ShepherdToolHook.attempts) attempts")
        #expect(ContinuousClock.now - start >= .milliseconds(250), "spaced by backoff")
    }

    /// A short, unique socket path straight in /tmp: scratch roots nest too deep for `sun_path`
    /// under a standard-length TMPDIR. Validates the address it will actually bind.
    private static func shortSocketPath(_ tag: String) throws -> String {
        let path = "/tmp/shk-\(tag)-\(UUID().uuidString.replacingOccurrences(of: "-", with: "")).sock"
        _ = try SessionServer.socketAddress(for: path)
        unlink(path)
        return path
    }

    /// Accepts one connection within `timeout`, or nil: bounded failure, never a stuck test thread.
    private static func acceptWithin(_ fd: Int32, timeout: TimeInterval) -> Int32? {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ms = Int32((timeout * 1000).rounded(.up))
        while true {
            let ready = poll(&p, 1, ms)
            if ready > 0 {
                let client = accept(fd, nil, nil)
                if client >= 0 { return client }
                if errno == EINTR { continue }
                return nil
            }
            if ready == 0 || errno != EINTR { return nil }
        }
    }

    /// Reads one line, giving up at `timeout`: bounded failure, never a stuck test thread.
    private static func readLine(_ fd: Int32, timeout: TimeInterval) -> Data? {
        var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        let end = Date().addingTimeInterval(timeout)
        while !data.contains(10) {
            let ms = Int32(max(0, end.timeIntervalSinceNow * 1000).rounded(.up))
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard ms > 0, poll(&p, 1, ms) > 0 else { return nil }
            let n = read(fd, &bytes, bytes.count)
            guard n > 0 else { return nil }
            data.append(contentsOf: bytes.prefix(n))
        }
        return data
    }

    /// Serves exactly one hook delivery on a fresh listener, then watches briefly for a forbidden
    /// second delivery. Reports (requests, redeliveries). Every wait is bounded; teardown always runs.
    private static func serveSingleDelivery(path: String, truncate: Bool, bound: Gate, result: Locked<(requests: Int, redeliveries: Int)>) {
        unlink(path)
        defer { unlink(path) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var address = try? SessionServer.socketAddress(for: path) else { bound.open(); return }
        defer { close(fd) }
        let ok = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 && listen(fd, 4) == 0
            }
        }
        guard ok else { bound.open(); return }
        bound.open()
        guard let client = acceptWithin(fd, timeout: 10) else { return }
        if readLine(client, timeout: 10) != nil {
            result.withValue { $0.requests += 1 }
            if truncate {
                let partial = Data("{trunc".utf8)
                _ = partial.withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
            }
        }
        close(client)
        if let second = acceptWithin(fd, timeout: 0.5) {
            defer { close(second) }
            if readLine(second, timeout: 1) != nil { result.withValue { $0.requests += 1 } }
            result.withValue { $0.redeliveries += 1 }
        }
    }

    /// Once the request was delivered, a lost or truncated reply fails closed: the hook never replays it.
    @Test(arguments: ["lost", "truncated"])
    func aHookNeverReplaysAfterItsRequestWasDelivered(_ behavior: String) async throws {
        let path = try Self.shortSocketPath("once")
        defer { unlink(path) }
        let bound = Gate()
        let result = Locked((requests: 0, redeliveries: 0))
        let server = Task {
            await blocking { Self.serveSingleDelivery(path: path, truncate: behavior == "truncated", bound: bound, result: result) }
        }
        try await bounded("the test listener to bind") { await bound.wait() }
        let answer = await blocking {
            ShepherdToolHook.ask(path, ["hook_event_name": "PreToolUse", "tool_name": "Bash"], trusted: { _ in true })
        }
        await server.value
        #expect(answer == nil, "a lost reply fails the hook closed")
        let final = result.withValue { $0 }
        #expect(final.requests == 1, "the request was delivered")
        #expect(final.redeliveries == 0, "and never replayed")
    }

    /// A hook that sends its frame, then reads nothing for `holdback` before draining slowly.
    private static func slowClient(path: String, holdback: TimeInterval) -> ToolHookAnswer? {
        guard var address = try? SessionServer.socketAddress(for: path) else { return nil }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        let socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard status == 0 else { return nil }
        guard (try? AdapterLines.write(["input": ["hook_event_name": "PreToolUse", "slow": true]], to: socket)) != nil else { return nil }
        usleep(useconds_t(holdback * 1_000_000))
        var reply = Data(), bytes = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &bytes, bytes.count)
            if n <= 0 { break }
            reply.append(contentsOf: bytes.prefix(n))
            usleep(20_000)
        }
        guard reply.contains(10) else { return nil }
        return try? JSONDecoder().decode(ToolHookAnswer.self, from: reply.prefix(while: { $0 != 10 }))
    }

    /// A slow reader's large answer never stalls an independent peer, and still arrives whole.
    @Test func aSlowReaderDoesNotStallOtherPeers() async throws {
        let channel = try ToolHookChannel(trusts: { _ in true })
        defer { channel.cleanup() }
        let ppid = getppid(), path = channel.path
        let big = String(repeating: "0123456789abcdef", count: 16384)
        let slowResult = Locked<ToolHookAnswer?>(nil), fastResult = Locked<(ToolHookAnswer?, Duration)?>(nil)
        let slowDone = Locked(false), fastDone = Locked(false)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await blocking {
                    slowResult.withValue { $0 = Self.slowClient(path: path, holdback: 2) }
                    slowDone.withValue { $0 = true }
                }
            }
            group.addTask {
                await blocking {
                    let start = ContinuousClock.now
                    let answer = Self.hookClient(path: path, index: 7)
                    fastResult.withValue { $0 = (answer, ContinuousClock.now - start) }
                    fastDone.withValue { $0 = true }
                }
            }
            var slowKey: String?, fastKey: String?
            var answeredSlow = false, answeredFast = false, closed = 0
            try await eventually("slow and fast hooks to finish") {
                var fds = channel.descriptors.map { pollfd(fd: $0, events: channel.events(for: $0), revents: 0) }
                _ = poll(&fds, nfds_t(fds.count), 100)
                for fd in fds where fd.revents != 0 {
                    try channel.service(fd.fd, parent: ppid, receive: { key, input in
                        if input["slow"] as? Bool == true { slowKey = key } else { fastKey = key }
                    }, closed: { _ in closed += 1 })
                }
                if let slowKey, !answeredSlow { channel.answer(slowKey, ToolHookAnswer(stdout: big)); answeredSlow = true }
                if let fastKey, !answeredFast { channel.answer(fastKey, ToolHookAnswer(stdout: "fast")); answeredFast = true }
                return slowDone.withValue { $0 } && fastDone.withValue { $0 }
            }
            try await group.waitForAll()
            #expect(closed == 0, "no hook left before its answer")
            let fast = fastResult.withValue { $0 }
            #expect(fast?.0 == ToolHookAnswer(stdout: "fast"), "the independent peer got its answer")
            #expect(fast.map { $0.1 < .seconds(1.5) } == true, "while the slow reader was still holding back")
            #expect(slowResult.withValue { $0 } == ToolHookAnswer(stdout: big), "the slow reader's answer arrived whole")
        }
    }
}
