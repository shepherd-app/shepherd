import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Thread MCP sessions", .integrationTimeLimit)
struct ThreadMCPStdioTests {
    @Test func anIdleSessionWithAWakeDescriptorIsNotPolled() throws {
        let wake = Pipe()
        defer { withExtendedLifetime(wake) {} }
        let fd = wake.fileHandleForReading.fileDescriptor
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        var passes = 0
        // The command is silent for longer than any poll interval, then ends the exchange.
        _ = try BoundedCommand.run(["/bin/sh", "-c", "sleep 1.2; echo ready"], directoryFD: nil, environment: ["PATH": "/bin"],
                                   timeout: 30, outputLimit: 1024, exchange: { _ in nil }, streamInput: {
            passes += 1
            return Data()
        }, wake: fd)
        #expect(passes == 1)
    }

    @Test func anIdleServerThatExitsIsNoticedAndAnUnansweredCallExpires() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // The server leaves a helper holding its pipes, so only its exit says it is gone.
        let script = #"""
        read -r init || exit 1
        echo '{"id":1,"result":{"protocolVersion":"2025-06-18"}}'
        read -r ready || exit 1
        read -r list || exit 1
        echo '{"id":2,"result":{"tools":[{"name":"action"}]}}'
        read -r call || exit 1
        read -r cancelled || exit 1
        sleep 600 &
        exit 0
        """#
        let connection = ThreadMCPStdio(command: ["/bin/sh", "-c", script], folder: root,
                                        environment: ["HOME": root.path, "PATH": "/bin"], timeout: 2)
        let published = Locked(false)
        let run = Task { try await connection.run { _ in published.withValue { $0 = true } } }
        defer { run.cancel() }
        try await eventually("catalog") { published.current }
        await #expect(throws: LoopMCP.Failure.self) {
            try await connection.request(method: "tools/call", params: Data(#"{"name":"action"}"#.utf8))
        }
        await #expect(throws: LoopMCP.Failure.self) { try await run.value }
    }

    @Test func aCallAndACloseWakeAnIdleConnection() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = #"""
        read -r init || exit 1
        echo '{"id":1,"result":{"protocolVersion":"2025-06-18"}}'
        read -r ready || exit 1
        read -r list || exit 1
        echo '{"id":2,"result":{"tools":[{"name":"action"}]}}'
        for id in 1 2 3; do
          read -r call || exit 1
          echo "{\"id\":-$id,\"result\":{}}"
        done
        read -r end
        """#
        let connection = ThreadMCPStdio(command: ["/bin/sh", "-c", script], folder: root, environment: ["HOME": root.path], timeout: 5)
        let published = Locked(false)
        let run = Task { try await connection.run { _ in published.withValue { $0 = true } } }
        defer { run.cancel() }
        try await eventually("catalog") { published.current }
        let start = ContinuousClock.now
        // Unwoken, each of these waits out a one-second poll.
        for _ in 1...3 { _ = try await connection.request(method: "tools/call", params: Data(#"{"name":"action"}"#.utf8)) }
        connection.close()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(ContinuousClock.now - start < .milliseconds(1_500))
    }

    @Test func stateSurvivesDiscoveryAndListChangedWithdrawsOldTools() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let script = #"""
        read -r init || exit 1
        echo '{"id":1,"result":{"protocolVersion":"2025-06-18"}}'
        read -r ready || exit 1
        read -r list || exit 1
        echo '{"id":2,"result":{"tools":[{"name":"grow","inputSchema":{"type":"object"}}]}}'
        read -r grow || exit 1
        case "$grow" in *grow*) ;; *) exit 1 ;; esac
        echo '{"id":-1,"result":{"structuredContent":{"count":1}}}'
        echo '{"method":"notifications/tools/list_changed"}'
        read -r relist || exit 1
        case "$relist" in *list*) ;; *) exit 1 ;; esac
        echo '{"id":3,"result":{"tools":[{"name":"grown"}],"nextCursor":"next"}}'
        read -r next || exit 1
        case "$next" in *next*) ;; *) exit 1 ;; esac
        echo '{"id":4,"result":{"tools":[{"name":"added"}]}}'
        read -r grown || exit 1
        case "$grown" in *grown*) ;; *) exit 1 ;; esac
        echo '{"id":-2,"result":{"structuredContent":{"count":2}}}'
        read -r end
        """#
        let connection = ThreadMCPStdio(command: ["/bin/sh", "-c", script], folder: root, environment: ["HOME": root.path], timeout: 5)
        let catalogs = AsyncStream<Data>.makeStream()
        let run = Task {
            defer { catalogs.continuation.finish() }
            try await connection.run {
                catalogs.continuation.yield($0.tools)
            }
        }
        defer { run.cancel() }
        var iterator = catalogs.stream.makeAsyncIterator()
        func names(_ data: Data) throws -> [String] {
            try ThreadMCP.definitions(data, namespace: "mcp__fixture", exposure: "direct", overrides: [:]).compactMap { $0["original"]?.stringValue }
        }
        let first = try #require(await iterator.next())
        #expect(try names(first) == ["grow"])
        let grow = try await connection.request(method: "tools/call", params: Data(#"{"name":"grow","arguments":{}}"#.utf8))
        #expect(try LoopMCP.number(in: grow, path: "count") == 1)
        let next = try #require(await iterator.next())
        #expect(try names(next) == ["grown", "added"])
        let grown = try await connection.request(method: "tools/call", params: Data(#"{"name":"grown","arguments":{}}"#.utf8))
        #expect(try LoopMCP.number(in: grown, path: "count") == 2)
        run.cancel()
        await #expect(throws: CancellationError.self) { try await run.value }
    }
}
