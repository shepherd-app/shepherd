import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// The app's link to the host on its own Mac (`host.sock`) ends only when the host does: a busy
/// host, a large workspace or an app that reads slowly fails or waits, and the link stays. A
/// paired host over TCP keeps stricter rules for requests and state, checked beside those.
@Suite("Local connection", .integrationTimeLimit)
struct LocalConnectionTests {
    struct Host {
        let scratch: ScratchServer
        let path: String
        let token: String
        let port: UInt16

        init() throws {
            scratch = try ScratchServer.fresh()
            path = scratch.dir.appendingPathComponent("h.sock").path
            let tokenURL = scratch.dir.appendingPathComponent("remote-token")
            try scratch.server.startLocalListener(path: path, tokenURL: tokenURL)
            port = try scratch.server.startRemoteListener(port: 0, tokenURL: tokenURL)
            token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// A connected client and the reasons it was told it lost the connection.
        func client(local: Bool, capabilities: [String] = RemoteProtocol.clientCapabilities) async throws -> (RemoteHostClient, Locked<[String]>) {
            let client = local ? RemoteHostClient(localSocket: path) : RemoteHostClient()
            let drops = Locked<[String]>([])
            client.onDisconnected = { reason in drops.withValue { $0.append(reason) } }
            _ = try await client.connect(host: "127.0.0.1", port: port, token: token, clientName: local ? "Shepherd" : "iPhone",
                                         capabilities: capabilities)
            return (client, drops)
        }

        /// Holds the host's queue, as a loaded Mac does, until the returned gate opens.
        func stall() -> DispatchSemaphore {
            let gate = DispatchSemaphore(value: 0)
            scratch.server.queue.async { gate.wait() }
            return gate
        }
    }

    private static func fetchState(_ client: RemoteHostClient) async throws -> ShepherdState? {
        guard case .state(_, let state) = try await client.request(timeout: 30, { .stateFetch(id: $0) }) else { return nil }
        return state
    }

    // MARK: Terminal replay

    /// A paired device is replayed the newest lines; this Mac's app, all the host keeps.
    @Test func theLocalAppIsReplayedAllTheScrollbackTheHostKeeps() async throws {
        let host = try Host()
        defer { host.scratch.stop() }
        let info = try await host.scratch.shell("awk 'BEGIN{for(i=1;i<=1500;i++)print \"line \" i}'; echo END; sleep 30")
        try await host.scratch.waitForScreen(info.id, toContain: "END")
        let (client, _) = try await host.client(local: true)
        defer { client.disconnect() }
        let received = Locked(Data())
        client.onOutput = { _, data in received.withValue { $0.append(data) } }
        _ = try await client.attach(sessionID: info.id, cols: 80, rows: 24)

        let whole = try await host.scratch.server.attachSnapshot(sessionID: info.id, replay: true).replay
        try await eventually("the whole scrollback") { received.current.count >= whole.count }
        #expect(received.current == whole)
    }

    // MARK: Request timeouts

    @Test func aSlowHostFailsOneRequestAndKeepsTheLocalConnection() async throws {
        let host = try Host()
        defer { host.scratch.stop() }
        let (client, drops) = try await host.client(local: true)
        defer { client.disconnect() }

        let gate = host.stall()
        do {
            _ = try await client.request(timeout: 0.2) { .stateFetch(id: $0) }
            Issue.record("expected the request to time out")
        } catch RemoteHostClientError.timeout {}
        gate.signal()

        // The same connection answers once the host is free; its late reply went nowhere.
        #expect(try await Self.fetchState(client) != nil)
        #expect(drops.current.isEmpty)
    }

    @Test func aPairedHostThatDoesNotAnswerInTimeIsDropped() async throws {
        let host = try Host()
        defer { host.scratch.stop() }
        let (client, drops) = try await host.client(local: false)
        defer { client.disconnect() }

        let gate = host.stall()
        defer { gate.signal() }
        await #expect(throws: RemoteHostClientError.self) { _ = try await client.request(timeout: 0.2) { .stateFetch(id: $0) } }
        try await eventually("the paired client to drop") { drops.current.contains { $0.contains("timed out") } }
    }

    // MARK: Client write queue

    @Test func aFullWriteQueueRefusesARequestAndKeepsTheLocalConnection() async throws {
        let host = try Host()
        defer { host.scratch.stop() }
        let (client, drops) = try await host.client(local: true)
        defer { client.disconnect() }

        // 12 requests of 900 KB while the host reads nothing: more than the 8 MiB queue holds.
        let gate = host.stall()
        let text = String(repeating: "a", count: 900_000)
        let codes = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    do {
                        _ = try await client.request(timeout: 60) { id in
                            .nativeThread(id: id, agentID: AgentID(), request: .send(
                                expectedSessionID: "acme", generation: "0", operationID: UUID(), text: text, delivery: .followUp, images: nil))
                        }
                        return "answered"
                    } catch RemoteHostClientError.rejected(let code, _) where code == "not_sent" {
                        gate.signal() // the first refusal lets the host read the rest
                        return code
                    } catch {
                        return "\(error)"
                    }
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        gate.signal()
        #expect(codes.contains("not_sent"))
        #expect(codes.allSatisfy { $0 == "answered" || $0 == "not_sent" }, "\(codes)")
        #expect(try await Self.fetchState(client) != nil)
        #expect(drops.current.isEmpty)
    }

    // MARK: Large state

    @Test func aWorkspaceOverTheRemoteFrameCapReachesTheLocalAppAndKeepsEveryLink() async throws {
        let host = try Host()
        defer { host.scratch.stop() }
        let (local, localDrops) = try await host.client(local: true)
        defer { local.disconnect() }
        let (paired, pairedDrops) = try await host.client(local: false)
        defer { paired.disconnect() }
        let pushed = Locked<[ShepherdState]>([])
        local.onStateChanged = { state in pushed.withValue { $0.append(state) } }

        // About 1.5 MB of workspace: over the 1 MiB a paired client reads in one frame.
        let spaces = (0..<300).map { Space(name: "acme-\($0)-" + String(repeating: "x", count: 5_000), path: "/tmp/acme-\($0)") }
        try await host.scratch.server.putState(ShepherdState(spaces: spaces))

        try await eventually("the local app to get the whole workspace") { pushed.current.last?.spaces.count == 300 }
        // A fresh local connection reads it in its handshake.
        let (again, _) = try await host.client(local: true)
        again.disconnect()
        #expect(try await Self.fetchState(local)?.spaces.count == 300)
        #expect(localDrops.current.isEmpty)
        // The paired client is skipped, as before, and keeps its link: the host still answers it.
        do {
            _ = try await paired.nativeThread(agentID: AgentID(), request: .snapshot())
            Issue.record("expected the host to refuse an unknown agent")
        } catch RemoteHostClientError.rejected(let code, _) {
            #expect(code == "native_unavailable")
        }
        #expect(pairedDrops.current.isEmpty)
    }

    // MARK: Slow reader

    /// A local app from before terminal pacing (it lists no `terminal.flow.v1`) leaves its socket
    /// unread while its parser is behind, so the host's own backlog hold keeps the terminal.
    @Test func aLocalAppWithoutPacingThatStopsReadingHoldsItsTerminalInsteadOfDropping() async throws {
        let host = try Host()
        defer { host.scratch.stop() }
        // About 16 MB of output, far past every queue between the PTY and the app.
        let shell = try await host.scratch.shell("yes acme-output | head -c 16000000; echo; echo FLOOD_DONE; cat")
        let unpaced = RemoteProtocol.clientCapabilities.filter { $0 != RemoteProtocol.terminalFlowCapability }
        let (client, drops) = try await host.client(local: true, capabilities: unpaced)
        defer { client.disconnect() }
        #expect(!client.supports(.terminalFlow))

        // The app's main thread is busy: nothing it was handed is finished.
        let held = Locked<[@Sendable () -> Void]>([])
        let reading = Locked(false)
        let tail = Locked(Data())
        client.onOutputConsumed = { _, data, done in
            if reading.current {
                tail.withValue { $0.append(data); if $0.count > 4096 { $0 = $0.suffix(4096) } }
                done()
            } else {
                held.withValue { $0.append(done) }
            }
        }
        _ = try await client.attach(sessionID: shell.id, cols: 80, rows: 24)

        try await eventually("the host to hold the terminal for the app", timeout: .seconds(60)) {
            host.scratch.server.localAppBacklog.heldTerminals == 1
        }
        #expect(host.scratch.server.localAppBacklog.bytes < SessionServer.maxQueuedLocalReplyBytes)

        // The app catches up: the terminal runs again and the rest of the flood arrives.
        reading.withValue { $0 = true }
        for done in held.current { done() }
        try await eventually("the flood to finish", timeout: .seconds(60)) {
            String(decoding: tail.current, as: UTF8.self).contains("FLOOD_DONE")
        }
        #expect(host.scratch.server.localAppBacklog.heldTerminals == 0)
        #expect(host.scratch.server.localAppPausedTerminals == 0, "an app that never asked for pacing never pauses a terminal")
        #expect(drops.current.isEmpty)
    }

    /// Numbered lines in order, from output that may begin with a screen replay. A line ends at a
    /// line feed; the carriage returns before it are dropped: macOS's tty driver writes `\r\r\n`
    /// where its output queue filled mid-translation (a few hundred times in this flood, with no
    /// reader on the PTY), which a terminal treats as the same line break. Every digit must still
    /// arrive, once and in order.
    private struct NumberedLines {
        private var partial: [UInt8] = []
        private(set) var next = 1
        private(set) var outOfOrder = 0
        private(set) var finished = false
        private(set) var inputReached = false

        mutating func feed(_ data: Data) {
            partial.append(contentsOf: data)
            var lineStart = 0
            for index in partial.indices where partial[index] == 10 {
                var end = index
                while end > lineStart, partial[end - 1] == 13 { end -= 1 }
                take(partial[lineStart..<end])
                lineStart = index + 1
            }
            partial.removeSubrange(0..<lineStart)
        }

        private mutating func take(_ line: ArraySlice<UInt8>) {
            if line.suffix(10).elementsEqual("FLOOD_DONE".utf8) { finished = true; return }
            if line.suffix(5).elementsEqual("GOT:x".utf8) { inputReached = true; return }
            var digits = line.endIndex
            while digits > line.startIndex, (48...57).contains(line[digits - 1]) { digits -= 1 }
            guard digits < line.endIndex, let number = Int(String(decoding: line[digits...], as: UTF8.self)) else { return }
            if number == next { next += 1 } else if next > 1 { outOfOrder += 1 }
        }
    }

    @Test func aCommandIsAnsweredWhileTheAppsTerminalParserIsBehindAndNoOutputIsLost() async throws {
        let host = try Host()
        defer { host.scratch.stop() }
        // About 7 MB of numbered lines, well past the app's 4 MB backlog limit; nothing starts until the
        // app has attached, so every line is live output rather than part of a replay. The tty does
        // not echo, so the input sent mid-flood is not part of the output stream; the shell reads
        // it after the flood and reports it.
        let lines = 1_000_000
        // `-f %.0f`: macOS's own seq prints 1000000 as "1e+06", and twice.
        let shell = try await host.scratch.shell("stty -echo; read go; seq -f %.0f 1 \(lines); echo FLOOD_DONE; read got; echo GOT:$got")
        let (client, drops) = try await host.client(local: true)
        defer { client.disconnect() }
        #expect(client.supports(.terminalFlow), "this Mac's host paces the terminals of its own app")

        // The app's parser is behind: it finishes nothing it was handed.
        let held = Locked<[@Sendable () -> Void]>([])
        let reading = Locked(false)
        let seen = Locked(NumberedLines())
        client.onOutputConsumed = { _, data, done in
            seen.withValue { $0.feed(data) }
            if reading.current { done() } else { held.withValue { $0.append(done) } }
        }
        _ = try await client.attach(sessionID: shell.id, cols: 80, rows: 24)
        client.write(sessionID: shell.id, data: Data("\n".utf8))

        try await eventually("the app to ask the host to hold the terminal back", timeout: .seconds(60)) {
            host.scratch.server.localAppPausedTerminals == 1
        }
        // What was in flight when the host was asked to stop arrives; then nothing more does.
        let steady = Locked((bytes: -1, polls: 0))
        try await eventually("the app's backlog to stop growing", timeout: .seconds(60)) {
            let bytes = client.undeliveredEventBytes
            let polls = steady.withValue { state -> Int in
                state = (bytes, state.bytes == bytes ? state.polls + 1 : 0)
                return state.polls
            }
            return bytes >= RemoteHostClient.pauseReadsAtBytes && polls >= 20
        }
        #expect(client.undeliveredEventBytes < RemoteHostClient.hardPauseReadsAtBytes, "what the app holds stays bounded")
        #expect(!seen.current.finished)

        // A command and its reply go through a full terminal: the app still reads its socket.
        // The request's own 30 s bound fails this if the reply waited for the terminal, which stays held until the end of the test.
        let state = try await Self.fetchState(client)
        #expect(state != nil)
        // Input reaches the terminal's PTY while its output is held.
        client.write(sessionID: shell.id, data: Data("x\n".utf8))
        #expect(host.scratch.server.localAppBacklog.bytes < SessionServer.maxQueuedLocalReplyBytes)

        // The parser catches up: the host reads the terminal again and every line arrives in order.
        reading.withValue { $0 = true }
        for done in held.current { done() }
        try await eventually("the flood to finish", timeout: .seconds(120)) { seen.current.finished && seen.current.inputReached }
        #expect(seen.current.next == lines + 1, "no line is lost or repeated (next: \(seen.current.next))")
        #expect(seen.current.outOfOrder == 0)
        #expect(host.scratch.server.localAppPausedTerminals == 0)
        #expect(drops.current.isEmpty)
    }

    @Test func aTerminalTheAppPausedIsReadAgainWhenTheAppIsGone() async throws {
        let host = try Host()
        defer { host.scratch.stop() }
        let shell = try await host.scratch.shell("read go; seq 1 1500000; echo FLOOD_DONE; cat")
        let (client, _) = try await host.client(local: true)
        client.onOutputConsumed = { _, _, _ in }
        _ = try await client.attach(sessionID: shell.id, cols: 80, rows: 24)
        client.write(sessionID: shell.id, data: Data("\n".utf8))
        try await eventually("the host to hold the terminal back", timeout: .seconds(60)) {
            host.scratch.server.localAppPausedTerminals == 1
        }
        client.disconnect()
        // The terminal runs to its end with no app to show it: the host reads it again.
        try await host.scratch.waitForScreen(shell.id, toContain: "FLOOD_DONE", timeout: .seconds(60))
    }
}
