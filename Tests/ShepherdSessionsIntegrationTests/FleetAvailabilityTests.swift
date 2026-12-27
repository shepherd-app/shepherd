import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
@testable import ShepherdSessions

struct FleetAvailabilityTests {
    let peer = UUID(), witness = UUID()
    let start = Date(timeIntervalSince1970: 100_000)
    func at(_ seconds: Int) -> Date { start.addingTimeInterval(Double(seconds)) }

    @Test func pairedInboundReplacementAndDisconnectUseTheEffectiveLink() throws {
        let dir = try makeScratchDirectory("availability")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FleetPeers(peers: [peer, witness].map {
            FleetPeerRecord(hostID: $0, name: "Scratch", addresses: [.init(host: "127.0.0.1", port: 1)],
                            myToken: "fixture", pairedAt: 0)
        }).save(to: dir)
        let queue = DispatchQueue(label: "scratch.availability")
        let service = try FleetService(queue: queue, directory: dir, name: "Sender", build: nil,
                                       advertises: false, network: .silent)
        queue.sync {
            service.dialer = { _, _, _, _, _ in throw CancellationError() }
            service.start()
            let caps: Set<String> = [RemoteProtocol.fleetLinkCapability]
            service.peerConnected(UUID(), connection: 10, capabilities: caps)
            #expect(service.dispatch.workerHistory().observations.isEmpty)
            service.peerConnected(witness, connection: 11, capabilities: caps)
            service.peerConnected(peer, connection: 12, capabilities: caps)
            service.peerConnected(peer, connection: 13, capabilities: caps)
            service.connectionClosed(12)
            func kinds() -> [FleetReliability.Kind] {
                service.dispatch.workerHistory().observations.filter { $0.hostID == peer }.map(\.kind)
            }
            #expect(kinds() == [.reachable])
            service.connectionClosed(13)
            #expect(kinds() == [.reachable, .unreachable])
            service.connectionClosed(11)
            #expect(kinds() == [.reachable, .unreachable, .unobserved])
            let caller = FleetCaller(connection: 0, isLocal: true, authenticated: true)
            service.serve(.fleetAction(id: 1, action: .remove(hostID: witness)), from: caller) { _ in }
            #expect(!service.dispatch.workerHistory().observations.contains { $0.hostID == witness })
            service.peerConnected(peer, connection: 14, capabilities: caps)
            service.stop()
            #expect(kinds().suffix(2) == [.reachable, .unobserved])
            service.connectionClosed(14)
        }
    }

    @Test func ambiguousLossSleepAndSenderOutageAreNotPeerFailures() throws {
        let dir = try makeScratchDirectory("availability")
        defer { try? FileManager.default.removeItem(at: dir) }
        var watch = FleetAvailability(directory: dir, paired: [peer, witness], now: start)
        watch.path(true, at: start)
        watch.link(peer, up: true, at: start)
        watch.link(peer, up: false, at: at(5))
        watch.link(witness, up: true, at: at(500))
        watch.link(peer, up: false, at: at(510))
        watch.sleep(true, at: at(520))
        watch.link(peer, up: false, at: at(530))
        watch.sleep(false, at: at(3000))
        watch.link(witness, up: true, at: at(3001))
        watch.link(peer, up: false, at: at(3002))
        watch.path(false, at: at(3003))
        watch.link(witness, up: true, at: at(3004))
        watch.link(peer, up: false, at: at(3005))
        watch.path(true, at: at(6000))
        #expect(watch.history.standing(of: peer, now: at(6000)) == .init(reachable: 5))
        #expect(watch.history.observations.last?.kind == .unobserved)
    }

    @Test func answeringWitnessDoesNotExtendASilentPeersCredit() throws {
        let dir = try makeScratchDirectory("availability")
        defer { try? FileManager.default.removeItem(at: dir) }
        var watch = FleetAvailability(directory: dir, paired: [peer, witness], now: start)
        watch.path(true, at: start)
        watch.link(peer, up: true, at: start)
        watch.link(peer, up: true, at: at(30))
        for second in stride(from: 30, through: 86_400, by: 30) {
            watch.link(witness, up: true, at: at(second))
        }
        #expect(watch.history.standing(of: peer, now: at(86_400)) == .init(reachable: 30))
        #expect(watch.history.standing(of: witness, now: at(86_400)) == .init(reachable: 86_370))
        #expect(watch.history.observations.last { $0.hostID == peer }?.kind == .unobserved)
        let restored = FleetAvailability(directory: dir, paired: [peer, witness], now: at(86_401))
        #expect(restored.history.standing(of: peer, now: at(86_401)) == .init(reachable: 30))
    }

    @Test func steadyCheckpointsDropExpiredOutagesWithoutAnotherTransition() throws {
        let dir = try makeScratchDirectory("availability")
        defer { try? FileManager.default.removeItem(at: dir) }
        var watch = FleetAvailability(directory: dir, paired: [peer, witness], now: start)
        watch.path(true, at: start)
        watch.link(witness, up: true, at: start)
        watch.link(peer, up: false, at: start)
        for second in stride(from: 60, through: 300, by: 60) {
            watch.link(witness, up: true, at: at(second))
        }
        watch.link(peer, up: true, at: at(300))
        #expect(watch.history.standing(of: peer, now: at(300)).unreachable == 300)
        let end = 300 + 9 * 86_400
        for second in stride(from: 360, through: end, by: 60) {
            watch.link(peer, up: true, at: at(second))
            watch.link(witness, up: true, at: at(second))
        }
        let boundary = FleetReliability.Observation(hostID: peer, kind: .reachable, at: at(300))
        #expect(watch.history.observations.filter { $0.hostID == peer } == [boundary])
        #expect(watch.history.standing(of: peer, now: at(end)) == .init(reachable: FleetReliability.window))
        struct Saved: Decodable { let history: FleetReliability.History }
        let bytes = try Data(contentsOf: dir.appendingPathComponent("availability.json"))
        let saved = try JSONDecoder().decode(Saved.self, from: bytes)
        #expect(saved.history.observations.filter { $0.hostID == peer } == [boundary])
    }

    @Test func crashFencesAtCheckpointAndUnpairPersists() throws {
        let dir = try makeScratchDirectory("availability")
        defer { try? FileManager.default.removeItem(at: dir) }
        func load(_ seconds: Int) -> FleetAvailability {
            .init(directory: dir, paired: [peer, witness], now: at(seconds))
        }
        var watch = load(0)
        watch.path(true, at: start)
        watch.link(witness, up: true, at: start)
        watch.link(peer, up: false, at: start)
        for second in stride(from: 30, through: 360, by: 30) {
            watch.link(witness, up: true, at: at(second))
            watch.link(peer, up: false, at: at(second))
        }
        var restarted = load(9000)
        #expect(restarted.history.standing(of: peer, now: at(9000)).unreachable == 360)
        #expect(restarted.history.standing(of: witness, now: at(9000)).reachable == 360)
        restarted.forget(peer, at: at(9001))
        #expect(!load(9100).history.observations.contains { $0.hostID == peer })
    }

    @Test func flappingIsCoalescedAndBoundedOnDisk() throws {
        let dir = try makeScratchDirectory("availability")
        defer { try? FileManager.default.removeItem(at: dir) }
        var watch = FleetAvailability(directory: dir, paired: [peer, witness], now: start)
        watch.path(true, at: start)
        watch.link(witness, up: true, at: start)
        let file = dir.appendingPathComponent("availability.json")
        let initial = try Data(contentsOf: file)
        for index in 0...FleetReliability.historyLimit {
            watch.link(peer, up: index.isMultiple(of: 2), at: at(1))
        }
        #expect(try Data(contentsOf: file) == initial)
        watch.stopWatching(at: at(2))
        watch.save(at: at(2), force: true)
        let loaded = FleetAvailability(directory: dir, paired: [peer, witness], now: at(3))
        #expect(loaded.history.observations.count == FleetReliability.historyLimit)
        #expect(try Data(contentsOf: file).count < 256 * 1024)
    }
}
