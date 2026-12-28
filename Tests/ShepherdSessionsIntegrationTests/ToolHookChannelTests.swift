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

    /// A listener that binds a moment after its first hook starts asking: the hook waits it out.
    private static func answerOnce(path: String, stdout: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0, var address = try? SessionServer.socketAddress(for: path) else { return false }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else { close(fd); return false }
        defer { close(fd); unlink(path) }
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return false }
        let peer = FileHandle(fileDescriptor: client, closeOnDealloc: true)
        var lines = AdapterLines(), bytes = [UInt8](repeating: 0, count: 4096), frames = 0
        while frames == 0 {
            let n = read(client, &bytes, bytes.count)
            guard n > 0 else { return false }
            try? lines.take(bytes.prefix(n)) { _ in frames += 1 }
        }
        guard var data = try? JSONEncoder().encode(ToolHookAnswer(stdout: stdout)) else { return false }
        data.append(10)
        return (try? peer.write(contentsOf: data)) != nil
    }

    @Test func aHookRetriesWhileItsListenerBinds() async throws {
        let dir = try makeScratchDirectory("hook-retry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("hook.sock").path
        let server = Task {
            try? await Task.sleep(for: .milliseconds(300))
            return await blocking { Self.answerOnce(path: path, stdout: "late") }
        }
        let answer = await blocking { ShepherdToolHook.ask(path, ["hook_event_name": "PreToolUse"], trusted: { _ in true }) }
        #expect(await server.value, "the listener served the retried hook")
        #expect(answer == ToolHookAnswer(stdout: "late"))
    }

    @Test func aHookThatCantReachItsHostFailsClosed() async throws {
        let dir = try makeScratchDirectory("hook-unreached")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("nobody.sock").path
        let start = ContinuousClock.now
        let answer = await blocking { ShepherdToolHook.ask(path, ["hook_event_name": "PreToolUse"], trusted: { _ in true }) }
        #expect(answer == nil, "an unreached hook blocks its call")
        #expect(ContinuousClock.now - start >= .milliseconds(250), "but only after retrying")
    }
}
