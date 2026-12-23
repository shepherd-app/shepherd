import Foundation
import Testing
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Fleet write retries", .integrationTimeLimit)
struct FleetRetryTests {
    final class FailingSource: FleetUnitSource, @unchecked Sendable {
        static let unit = "setting:test.retry"
        private let lock = NSLock()
        private var failing = true
        private var attempts = 0
        private var value: Data?
        var units: [String] { [Self.unit] }
        func storesBlob(_ unit: String) -> Bool { false }
        func isSeedable(_ unit: String, _ value: Data) -> Bool { true }
        func read() -> [String: Data] { lock.withLock { value.map { [Self.unit: $0] } ?? [:] } }
        func write(_ unit: String, _ value: Data?, origin: String) throws {
            try lock.withLock {
                attempts += 1
                if failing { throw HookSettingsStore.Busy() }
                self.value = value
            }
        }
        var tries: Int { lock.withLock { attempts } }
        var current: String? { lock.withLock { value.map { String(decoding: $0, as: UTF8.self) } } }
        func recover() { lock.withLock { failing = false } }
    }

    /// A write that keeps failing (the settings lock is held) is retried on a timer a bounded number of times, then stays
    /// pending for the next scan. It is not dropped: once it can land, the next scan applies it.
    @Test func aWriteThatKeepsFailingStopsTheTimerButIsNeverDropped() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fr-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = DispatchQueue(label: "fleet-retry-test")
        let macA = UUID(), macB = UUID()
        let sync = try FleetSync(queue: queue, directory: dir.appendingPathComponent("a"), mac: macA, name: { "A" }, retryDelay: 0.01, retryLimit: 3)
        let other = try FleetStore(directory: dir.appendingPathComponent("b"), mac: macB)
        let source = FailingSource()
        let op = try #require(other.appendLocal(unit: FailingSource.unit, change: .value("\"b\""), seed: false, name: "B"))
        queue.sync {
            sync.add(source)
            _ = sync.store.receive(op)
            sync.start()
        }

        try await eventually("the first try and three timed retries") { source.tries == 4 }
        try await Task.sleep(for: .milliseconds(300)) // a negative check: no fifth try comes from a timer
        #expect(source.tries == 4)

        queue.sync { sync.localChanged() }
        #expect(source.tries == 5, "the next scan tries the pending write once")
        try await Task.sleep(for: .milliseconds(100))
        #expect(source.tries == 5, "and starts no timer")

        source.recover()
        queue.sync { sync.localChanged() }
        #expect(source.current == "\"b\"")
        queue.sync { sync.stop() }
    }
}

@Suite("Fleet link retries", .integrationTimeLimit)
struct FleetLinkRetryTests {
    /// What the scripted peer does with one push.
    enum Answer { case take, refuse, takeNothing, refuseAfterAskingForAPass }

    /// A sync with one scripted peer on a live link. Retries are held until a test runs them.
    final class Link: @unchecked Sendable {
        let queue = DispatchQueue(label: "fleet-link-retry-test")
        let peer = UUID()
        let sync: FleetSync
        let timers = Locked<[(delay: TimeInterval, run: @Sendable () -> Void)]>([])
        let pushes = Locked(0)
        let answer: Locked<Answer>
        private let dir: URL
        private let client = RemoteHostClient()
        private var server: LoopbackServer?

        init(_ first: Answer, retryLimit: Int = FleetSync.retryLimit) async throws {
            answer = Locked(first)
            dir = try makeScratchDirectory("retry")
            let timers = timers
            sync = try FleetSync(queue: queue, directory: dir, mac: UUID(), name: { "A" }, retryDelay: 1, retryLimit: retryLimit,
                                 linkRetryTimer: { delay, run in timers.withValue { $0.append((delay, run)) } })
            append("1")
            let (queue, sync, peer, pushes, answer) = (queue, sync, peer, pushes, answer)
            let server = try LoopbackServer { fd in
                func reply(_ reply: RemoteReply) { LoopbackServer.writeAll(fd, (try? NDJSON.encode(reply)) ?? Data()) }
                var held = FleetVersionVector()
                while let line = FleetPairingTests.readLine(fd) {
                    guard let request = try? NDJSON.decode(RemoteRequest.self, from: line) else { continue }
                    switch request {
                    case .hello(let id, _, _, _, _):
                        reply(.helloOk(id: id, protocolVersion: RemoteProtocol.version,
                                       capabilities: [RemoteProtocol.fleetSyncCapability, RemoteProtocol.fleetSyncCompactCapability]))
                    case .fleetSync(let id, .hello):
                        reply(.fleetSyncReply(id: id, reply: .state(vector: held)))
                    case .fleetSync(let id, let push):
                        pushes.withValue { $0 += 1 }
                        let ops: [FleetOp] = switch push {
                        case .op(let op): [op]
                        case .ops(let ops): ops
                        default: []
                        }
                        switch answer.current {
                        case .take:
                            for op in ops { held[op.mac] = max(held[op.mac], op.seq) }
                            reply(.fleetSyncReply(id: id, reply: .state(vector: held)))
                        case .takeNothing:
                            reply(.fleetSyncReply(id: id, reply: .state(vector: held)))
                        case .refuse:
                            reply(.error(id: id, code: "busy", message: "later"))
                        case .refuseAfterAskingForAPass:
                            answer.withValue { $0 = .take }
                            queue.sync { _ = sync.serve(.hello(vector: FleetVersionVector(), fresh: false), from: peer) }
                            reply(.error(id: id, code: "busy", message: "later"))
                        }
                    default: break
                    }
                }
            }
            self.server = server
            _ = try await client.connect(host: "127.0.0.1", port: server.port, token: "scripted", clientName: "A", fetchesState: false)
            queue.sync { sync.linkUp(peer: peer, client: client) }
        }

        func close() {
            queue.sync { sync.stop() }
            client.disconnect()
            server?.stop()
            try? FileManager.default.removeItem(at: dir)
        }

        func append(_ value: String) {
            queue.sync { _ = sync.store.appendLocal(unit: "setting:test.link", change: .value(value), seed: false, name: "A") }
        }

        /// The peer says it holds nothing new, which asks for a pass while this Mac holds something it lacks.
        func ask() { queue.sync { _ = sync.serve(.hello(vector: FleetVersionVector(), fresh: false), from: peer) } }

        func fire(_ index: Int) {
            let run = timers.current[index].run
            queue.sync { run() }
        }

        var delays: [TimeInterval] { timers.current.map(\.delay) }

        var inSync: Bool {
            queue.sync { sync.status(peers: [(hostID: peer, name: "B", connected: true)]).peers.first?.state == .inSync }
        }

        /// The pass that sent push number `count` is over.
        func settled(_ count: Int) async throws {
            try await eventually("push \(count) to be dealt with") {
                self.pushes.current == count && self.queue.sync { self.sync.sessionDiagnostics().contains("running false") }
            }
        }
    }

    @Test(arguments: [Answer.refuse, .takeNothing])
    func aPushThatDoesNotLandIsSentAgain(_ first: Answer) async throws {
        let link = try await Link(first)
        defer { link.close() }
        try await link.settled(1)
        #expect(link.delays == [1])
        #expect(!link.inSync)

        link.answer.withValue { $0 = .take }
        link.fire(0)
        try await eventually("the peer to be in sync") { link.inSync }
        #expect(link.pushes.current == 2)
    }

    @Test func retriesBackOffStopAtTheLimitAndStartOverAfterASuccess() async throws {
        let link = try await Link(.refuse, retryLimit: 8)
        defer { link.close() }
        for retry in 0..<8 {
            try await link.settled(retry + 1)
            link.fire(retry)
        }
        try await link.settled(9)
        #expect(link.delays == [1, 2, 4, 8, 16, 32, 64, 64])

        link.ask()
        try await link.settled(10)
        #expect(link.delays.count == 8, "given up: the next change tries once and times nothing")

        link.answer.withValue { $0 = .take }
        link.ask()
        try await link.settled(11)
        #expect(link.inSync)

        link.answer.withValue { $0 = .refuse }
        link.append("2")
        link.ask()
        try await link.settled(12)
        #expect(link.delays.last == 1)
    }

    @Test func aRetryStillTimedAfterASuccessDoesNothing() async throws {
        let link = try await Link(.refuse)
        defer { link.close() }
        try await link.settled(1)
        link.answer.withValue { $0 = .take }
        link.ask()
        try await link.settled(2)
        #expect(link.inSync)

        link.fire(0)
        #expect(link.inSync, "no pass was started")
    }

    @Test func aRetryAfterTheLinkDroppedDoesNothing() async throws {
        let link = try await Link(.refuse)
        defer { link.close() }
        try await link.settled(1)
        link.queue.sync { link.sync.linkDown(peer: link.peer) }
        link.fire(0)
        #expect(link.queue.sync { link.sync.sessionDiagnostics().contains("running") } == false)
        #expect(link.delays.count == 1)
    }

    @Test func aPassAskedForDuringAFailingOneStillRuns() async throws {
        let link = try await Link(.refuseAfterAskingForAPass)
        defer { link.close() }
        try await eventually("the peer to be in sync without a timed retry") { link.inSync }
        #expect(link.pushes.current == 2)
    }
}
