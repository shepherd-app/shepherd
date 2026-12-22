import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Persistent native MCP over HTTP", .integrationTimeLimit)
struct ThreadMCPHTTPTests {
    private struct Request {
        let head: String
        let body: Data
        let message: [String: Any]
        var method: String { message["method"] as? String ?? "" }
        var id: Int { message["id"] as? Int ?? 0 }
        var tool: String? { (message["params"] as? [String: Any])?["name"] as? String }

        init?(_ fd: Int32) {
            guard let (head, rest) = LoopbackServer.readHead(fd) else { return nil }
            self.head = head.lowercased()
            let length = self.head.components(separatedBy: "\r\n").first { $0.hasPrefix("content-length: ") }
                .flatMap { Int($0.dropFirst(16)) } ?? 0
            guard let remaining = LoopbackServer.readExactly(fd, max(0, length - rest.count)) else { return nil }
            body = rest + remaining
            message = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
        }

        func respond(_ fd: Int32, _ status: String = "200 OK", headers: String = "", body: String = "", stream: Bool = false) {
            let type = stream ? "text/event-stream" : "application/json"
            let head = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Type: \(type)\r\n\(headers)\r\n"
            LoopbackServer.writeAll(fd, Data((head + body).utf8))
        }

        func reply(_ fd: Int32, _ result: String, headers: String = "") {
            respond(fd, headers: headers, body: #"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#)
        }
    }

    private func call(_ remote: ThreadMCPHTTP, _ name: String) async throws -> Data {
        try await remote.request(method: "tools/call", params: JSONSerialization.data(withJSONObject: ["name": name, "arguments": [:]]))
    }

    @Test func oneSessionUpdatesOverBothSSEChannelsAndCancelsOnlyTheRequestedCall() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let initialized = Locked(0), lists = Locked<[Int]>([]), blocked = Locked<Int?>(nil)
        let cancelled = Locked<Int?>(nil), closed = Locked(false), pong = Locked(false)
        let server = try LoopbackServer { fd in
            guard let req = Request(fd), req.head.contains("authorization: bearer fixture") else { return }
            if req.method == "initialize" {
                initialized.withValue { $0 += 1 }
                req.reply(fd, #"{"protocolVersion":"2025-03-26","instructions":"fixture","capabilities":{"tools":{"listChanged":true},"resources":{}}}"#,
                          headers: "Mcp-Session-Id: fixture\r\n")
                return
            }
            guard req.head.contains("mcp-session-id: fixture"), req.head.contains("mcp-protocol-version: 2025-03-26") else { return }
            let changed = #"data: {"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"# + "\r\n\r\n"
            if req.head.hasPrefix("get ") {
                let ping = #"data: {"jsonrpc":"2.0","method":"ping","id":700}"# + "\n\n"
                req.respond(fd, body: ping + changed, stream: true)
                _ = LoopbackServer.readExactly(fd, 1)
            } else if req.head.hasPrefix("delete ") {
                closed.withValue { $0 = true }
                req.respond(fd, "204 No Content")
            } else if req.method == "tools/list" {
                lists.withValue { $0.append(req.id) }
                if req.id == 2 { req.reply(fd, #"{"tools":[{"name":"first"}],"nextCursor":"next"}"#) }
                else { req.reply(fd, #"{"tools":[{"name":"page-\#(req.id)"}]}"#) }
            } else if req.method == "resources/read", (req.message["params"] as? [String: String])?["uri"] == "file:///sample" {
                req.reply(fd, #"{"contents":[{"text":"example"}]}"#)
            } else if req.tool == "hold" {
                blocked.withValue { $0 = req.id }
                req.respond(fd, body: ": waiting\n\n", stream: true)
                _ = LoopbackServer.readExactly(fd, 1)
            } else if req.tool == "other" {
                let result = #"data: {"jsonrpc":"2.0","id":\#(req.id),"result":{"structuredContent":{"ok":true}}}"# + "\n\n"
                req.respond(fd, body: changed + result, stream: true)
            } else {
                if req.id == 700, req.message["result"] != nil { pong.withValue { $0 = true } }
                if req.method == "notifications/cancelled" {
                    cancelled.withValue { $0 = (req.message["params"] as? [String: Any])?["requestId"] as? Int }
                }
                req.respond(fd, "202 Accepted")
            }
        }
        defer { server.stop() }
        let home = PiSetup(engine: .missing(app: root), home: root, userHome: root.path).files
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/mcp"))
        let remote = ThreadMCPHTTP(url: url, headers: [:], signIn: nil, home: home, timeout: 10) { "fixture" }
        let catalogs = Locked<[ThreadMCPCatalog]>([])
        let run = Task { try await remote.run { data in catalogs.withValue { $0.append(data) } } }
        defer { run.cancel() }
        try await eventually("GET notification and ping") { catalogs.current.count == 2 && pong.current }
        let first = try JSONDecoder().decode([[String: String]].self, from: catalogs.current[0].tools)
        #expect(catalogs.current.allSatisfy { $0.hasResources && $0.instructions == "fixture" })
        let data = try await remote.request(method: "resources/read", params: Data(#"{"uri":"file:///sample"}"#.utf8))
        #expect(try JSONDecoder().decode([String: [[String: String]]].self, from: data)["contents"]?.first?["text"] == "example")
        #expect(first == [["name": "first"], ["name": "page-3"]])
        let hold = Task { try await call(remote, "hold") }
        defer { hold.cancel() }
        try await eventually("pending call") { blocked.current != nil }
        let result = try await call(remote, "other")
        #expect(try JSONDecoder().decode([String: [String: Bool]].self, from: result)["structuredContent"]?["ok"] == true)
        hold.cancel()
        await #expect(throws: CancellationError.self) { try await hold.value }
        try await eventually("POST notification and matching cancellation") { catalogs.current.count == 3 && cancelled.current == blocked.current }
        #expect(lists.current == [2, 3, 4, 5])
        #expect(initialized.current == 1)
        remote.close()
        _ = await run.result
        try await eventually("session DELETE") { closed.current }
        await #expect(throws: CancellationError.self) { try await call(remote, "other") }
    }

    @Test func anExpiredSessionReinitializesWithoutReplayingTheCall() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let initialized = Locked(0), calls = Locked(0), published = Locked(0)
        let server = try LoopbackServer { fd in
            guard let req = Request(fd) else { return }
            if req.method == "initialize" {
                let id = initialized.withValue { $0 += 1; return $0 }
                req.reply(fd, #"{"protocolVersion":"2025-06-18"}"#, headers: "Mcp-Session-Id: test-\(id)\r\n")
            } else if req.method == "tools/list" {
                req.reply(fd, #"{"tools":[{"name":"action"}]}"#)
            } else if req.method == "tools/call" {
                calls.withValue { $0 += 1 }
                if req.head.contains("mcp-session-id: test-1") { req.respond(fd, "404 Not Found") }
                else if req.head.contains("mcp-session-id: test-2") { req.reply(fd, #"{"content":[]}"#) }
            } else { req.respond(fd, "202 Accepted") }
        }
        defer { server.stop() }
        let home = PiSetup(engine: .missing(app: root), home: root, userHome: root.path).files
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/mcp"))
        let remote = ThreadMCPHTTP(url: url, headers: [:], signIn: nil, home: home, timeout: 10)
        let run = Task { try await remote.run { _ in published.withValue { $0 += 1 } } }
        defer { run.cancel() }
        try await eventually("first catalog") { published.current == 1 }
        await #expect(throws: LoopMCP.Failure.self) { try await call(remote, "action") }
        try await eventually("replacement catalog") { published.current == 2 }
        #expect(calls.current == 1)
        _ = try await call(remote, "action")
        #expect(calls.current == 2)
        #expect(initialized.current == 2)
        run.cancel()
        _ = await run.result
    }

    @Test func closingDuringProviderLookupNeverDispatchesARequest() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try LoopbackServer { _ in }
        defer { server.stop() }
        let home = PiSetup(engine: .missing(app: root), home: root, userHome: root.path).files
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/mcp"))
        let pending = AsyncStream<String>.makeStream()
        defer { pending.continuation.finish() }
        let waiting = Locked(false)
        let remote = ThreadMCPHTTP(url: url, headers: [:], signIn: nil, home: home, timeout: 10) {
            waiting.withValue { $0 = true }
            var iterator = pending.stream.makeAsyncIterator()
            return await iterator.next() ?? "late"
        }
        let run = Task { try await remote.run { _ in Issue.record("Published after cancellation") } }
        defer { run.cancel() }
        try await eventually("credential request") { waiting.current }
        remote.close()
        await #expect(throws: CancellationError.self) { try await run.value }
        #expect(server.connections.current == 0)
    }

    @Test func redirectsNeverForwardConfiguredCredentials() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = try LoopbackServer { _ in }
        defer { target.stop() }
        let server = try LoopbackServer { fd in
            guard let req = Request(fd), req.head.contains("authorization: bearer sample") else { return }
            req.respond(fd, "307 Temporary Redirect", headers: "Location: http://127.0.0.1:\(target.port)/other\r\n")
        }
        defer { server.stop() }
        let home = PiSetup(engine: .missing(app: root), home: root, userHome: root.path).files
        let url = try #require(URL(string: "http://127.0.0.1:\(server.port)/mcp"))
        let remote = ThreadMCPHTTP(url: url, headers: ["Authorization": "Bearer sample"], signIn: nil, home: home, timeout: 10)
        await #expect(throws: LoopMCP.Failure("MCP server returned HTTP 307.")) { try await remote.run { _ in } }
        #expect(target.connections.current == 0)
    }

    @Test func rejectedOAuthGrantRotatesOnceAndScopeChallengeNeverReplays() async throws {
        let root = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let refreshes = Locked(0), denied = Locked(0)
        let server = try LoopbackServer { fd in
            guard let req = Request(fd) else { return }
            if req.head.hasPrefix("post /token ") {
                guard String(decoding: req.body, as: UTF8.self).contains("refresh_token=seed") else { return }
                refreshes.withValue { $0 += 1 }
                req.respond(fd, body: #"{"access_token":"new","refresh_token":"rotated"}"#)
            } else if req.method == "initialize" {
                req.reply(fd, #"{"protocolVersion":"2025-06-18"}"#, headers: "Mcp-Session-Id: test\r\n")
            } else if !req.head.contains("mcp-session-id: test") { return }
            else if req.method == "tools/list" { req.reply(fd, #"{"tools":[]}"#) }
            else if req.tool == "scope" {
                denied.withValue { $0 += 1 }
                req.respond(fd, "403 Forbidden", headers: "WWW-Authenticate: Bearer error=\"insufficient_scope\"\r\n")
            } else if req.method == "tools/call" {
                if req.head.contains("authorization: bearer old") { req.respond(fd, "401 Unauthorized") }
                else if req.head.contains("authorization: bearer new") { req.reply(fd, #"{"content":[]}"#) }
            } else { req.respond(fd, "202 Accepted") }
        }
        defer { server.stop() }
        let issuer = "http://127.0.0.1:\(server.port)"
        let url = try #require(URL(string: issuer + "/mcp"))
        let signIn = KestrelMCP.SignIn(name: "sample", url: url.absoluteString)
        let store = MCPOAuth.Store(signIn, piHome: root)
        try store.save(["tokens": ["access_token": "old", "refresh_token": "seed"], "clientInformation": ["client_id": "local"],
                        "discovery": ["authorizationServerUrl": issuer,
                                      "authorizationServerMetadata": ["issuer": issuer, "token_endpoint": issuer + "/token"]] as [String: Any]])
        let home = PiSetup(engine: .missing(app: root), home: root, userHome: root.path).files
        let remote = ThreadMCPHTTP(url: url, headers: [:], signIn: signIn, home: home, timeout: 10)
        let ready = Locked(false)
        let run = Task { try await remote.run { _ in ready.withValue { $0 = true } } }
        defer { run.cancel() }
        try await eventually("authenticated catalog") { ready.current }
        async let a = call(remote, "read")
        async let b = call(remote, "read")
        _ = try await [a, b]
        await #expect(throws: NativeMCP.needsSignIn) { try await call(remote, "scope") }
        #expect(denied.current == 1)
        #expect(refreshes.current == 1)
        #expect((try store.load()["tokens"] as? [String: String])?["refresh_token"] == "rotated")
        run.cancel()
        _ = await run.result
    }
}
