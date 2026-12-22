import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Thread MCP sessions", .integrationTimeLimit)
struct ThreadMCPStdioTests {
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
