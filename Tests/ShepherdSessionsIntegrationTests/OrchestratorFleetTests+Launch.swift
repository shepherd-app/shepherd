import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import ShepherdTestKit
@testable import ShepherdSessions

extension OrchestratorFleetTests {
    @Test(arguments: ["beforeCreate", "beforeCallback", "restart", "terminalWrite", "wrongCallback", "markerWrite", "runningWrite"])
    func receiverLaunchFence(_ fault: String) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        let gate = FleetTestGate(), proof = FleetTestGate()
        await gate.close()
        await proof.close()
        defer { Task { await gate.open(); await proof.open() }; a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let createThread = try await b.server.queue.runThrowing { try #require(b.server.fleet?.dispatch.host.createThread) }
        let unrelated = try await createThread(.init(spaceID: b.space.id, cwd: b.folder.path, model: Self.model,
                                                      thinking: .off, initialPrompt: "stall")).get()
        let blocked = Locked(false)
        let launches = Locked<[AgentID]>([])
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            let create = engine.host.createThread
            engine.host.createThread = { request in
                if let id = request.agentID { launches.withValue { $0.append(id) } }
                if fault == "beforeCreate" { await gate.pass() }
                let result = await create(request)
                if fault != "beforeCreate" { await gate.pass() }
                return fault == "wrongCallback" ? .success(unrelated) : result
            }
            if fault == "beforeCallback" {
                let stop = engine.host.stopWorker
                engine.host.stopWorker = { launch in
                    let result = stop(launch)
                    return Task {
                        await proof.pass()
                        return await result.value
                    }
                }
            }
            if fault.hasSuffix("Write") {
                engine.writeLedger = { data, url in
                    if url.lastPathComponent == FleetDispatch.inboundFile,
                       let entries = try? JSONDecoder().decode([FleetDispatch.Inbound].self, from: data),
                       entries.contains(where: {
                           switch fault {
                           case "markerWrite": !blocked.current && $0.workerLaunch?.marker != nil
                           case "runningWrite": $0.record.state == .running && $0.workerStop == nil
                           default: $0.record.state == .cancelled
                           }
                       }) {
                        blocked.withValue { $0 = true }
                        return false
                    }
                    return FleetStore.write(data, to: url)
                }
            }
        }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Fence", brief: "stall", host: b.name)]), from: parent.agent.id)
        try await Fleet.wait("launch gate") { await gate.waiting == 1 }
        let reserved = try #require(launches.current.first)
        let record = try #require(b.taken().first)
        let id = record.id
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            let data = try Data(contentsOf: engine.directory.appendingPathComponent(FleetDispatch.inboundFile))
            let saved = try #require(JSONDecoder().decode([FleetDispatch.Inbound].self, from: data).first)
            #expect(saved.record.state == .preparing && saved.workerLaunch?.agent == reserved)
            if fault == "markerWrite" {
                #expect(blocked.current)
                #expect(b.server.rpcThread(forAgent: reserved)?.session.isAlive != true)
            } else {
                #expect((saved.workerLaunch?.marker == nil) == (fault == "beforeCreate"))
            }
            let expectedStop: FleetDispatch.WorkerStop? = fault == "markerWrite" ? .launchFailed : nil
            #expect(engine.inbound[id]?.workerStop == expectedStop)
            engine.control(id, .cancel, from: UUID()) { #expect((try? $0.get()) == nil) }
            #expect(engine.inbound[id]?.workerStop == expectedStop)
            if fault == "restart" {
                // Lose the in-memory callback registration. Reload only the private files;
                // the original process is still present so exit must actually be proved.
                engine.launchingWorkers.removeAll()
                engine.inbound.removeAll()
                engine.load()
                #expect(engine.inbound[id]?.workerStop == .interrupted)
                engine.drainWorkerStops()
            } else if ["beforeCreate", "beforeCallback", "terminalWrite"].contains(fault) {
                let refused = Locked(false)
                engine.control(id, .cancel, from: record.parentHostID) { result in
                    if case .failure = result { refused.withValue { $0 = true } }
                }
                #expect(refused.current && engine.inbound[id]?.workerStop == .cancel)
                #expect(engine.inbound[id]?.record.state == .preparing)
            }
        }
        await gate.open()
        if fault == "beforeCallback" {
            try await Fleet.wait("worker callback returned, proof outstanding") {
                let waiting = await proof.waiting
                guard waiting == 1 else { return false }
                return await b.server.queue.run { b.server.fleet?.dispatch.launchingWorkers.isEmpty == true }
            }
            try await b.server.queue.runThrowing {
                let engine = try #require(b.server.fleet?.dispatch)
                let data = try Data(contentsOf: engine.directory.appendingPathComponent(FleetDispatch.inboundFile))
                let pending = try #require(JSONDecoder().decode([FleetDispatch.Inbound].self, from: data).first)
                #expect(pending.workerStop == .cancel && pending.record.state == .preparing)
                engine.control(id, .cancel, from: record.parentHostID) { #expect((try? $0.get()) == nil) }
            }
            await proof.open()
        }
        if fault == "terminalWrite" {
            try await Fleet.wait("failed terminal replacement") { blocked.current }
            try await b.server.queue.runThrowing {
                let engine = try #require(b.server.fleet?.dispatch)
                #expect(engine.inbound[id]?.record.state != .cancelled)
                engine.control(id, .status, from: record.parentHostID) { #expect((try? $0.get()) == nil) }
                engine.writeLedger = FleetStore.write
                engine.drainWorkerStops()
            }
        }
        let expected: FleetDispatchState = ["beforeCreate", "beforeCallback", "terminalWrite"].contains(fault) ? .cancelled : .failed
        try await Fleet.wait("durable worker stop") { b.taken().first?.state == expected }
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            let data = try Data(contentsOf: engine.directory.appendingPathComponent(FleetDispatch.inboundFile))
            let saved = try #require(JSONDecoder().decode([FleetDispatch.Inbound].self, from: data).first)
            #expect(saved.workerStop == nil && saved.record.state == expected)
            #expect(b.server.rpcThread(forAgent: reserved)?.session.isAlive != true)
            #expect(b.server.rpcThread(forAgent: unrelated.agentID)?.session.isAlive == true)
            if fault == "beforeCreate" { #expect(saved.workerLaunch?.marker == nil) }
            if fault.hasSuffix("Write") { #expect(blocked.current) }
            #expect(launches.current == [reserved])
        }
    }
}
