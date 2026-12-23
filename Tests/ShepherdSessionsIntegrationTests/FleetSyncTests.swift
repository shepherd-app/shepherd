import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Fleet's sync engine end to end between real scratch hosts: what one Mac saves, another
/// materializes through its own writers; what a Mac missed it takes when it is back, from any Mac
/// that has it; two writes to one unit resolve by the later and keep the other in history; and pi's
/// own rewrite of `settings.json` is imported, never overwritten. Each `Mac` has its own pi home.
extension SessionServer {
    /// `startFleet`, returning once the host has acted on it. A request a client sends afterwards can be served first (the host's
    /// queue runs a socket's event handler ahead of a block submitted earlier), so a test that talks to the Mac next waits for the
    /// fleet to have started.
    func startFleetAndWait() {
        startFleet()
        queue.sync {}
    }
}

@Suite("Fleet sync", .integrationTimeLimit)
struct FleetSyncTests {
    /// A scratch host in a fleet, with its own pi home and a stand-in for the app's settings.
    final class Mac: @unchecked Sendable {
        let host: ScratchServer
        let port: UInt16
        let name: String
        let local: RemoteHostClient
        let clientToken: String
        /// The host settings the app would hold, as the app reports and applies them.
        let settings = Locked(HostSettings())
        var server: SessionServer { host.server }
        var piSettings: URL { server.pi.files.settings }

        /// `enable: false` leaves the fleet not started yet so a test can set this Mac's files first; `enable()` starts it. `prepare`
        /// runs before anything starts (what the host offers, for one standing in for an older Mac).
        init(_ name: String, dir: URL? = nil, port: UInt16 = 0, enable: Bool = true, prepare: ((SessionServer) -> Void)? = nil) async throws {
            self.name = name
            let scratch = try dir ?? makeScratchDirectory("sync")
            let pi = PiSetup(engine: PiSetup.app.engine, home: scratch.appendingPathComponent("pi"), userHome: scratch.path)
            // A real host has made its pi home by the time anything syncs.
            try FileManager.default.createDirectory(at: pi.home, withIntermediateDirectories: true)
            let host = try ScratchServer(dir: scratch, pi: pi)
            let server = host.server
            prepare?(server)
            server.configureFleet(name: name, advertises: false)
            let tokenURL = host.dir.appendingPathComponent("remote-token")
            let socket = host.dir.appendingPathComponent("h.sock").path
            let port = try await RestartablePort.listen(port) { try server.startRemoteListener(port: $0, tokenURL: tokenURL) }
            let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            try server.startLocalListener(path: socket, tokenURL: tokenURL)
            let local = RemoteHostClient(localSocket: socket)
            _ = try await local.connect(host: "", port: 0, token: token, clientName: "Shepherd")
            (self.host, self.port, self.clientToken, self.local) = (host, port, token, local)
            let settings = settings
            server.setFleetHostSettings { [weak server] change in
                let now = settings.withValue { $0.apply(change); return $0 }
                server?.fleetHostSettingsChanged(now)
            }
            server.fleetHostSettingsChanged(settings.current)
            if enable { server.startFleetAndWait() }
        }

        func enable() { server.startFleetAndWait() }

        func stop(keepFiles: Bool = false) {
            local.disconnect()
            host.stop(keepFiles: keepFiles)
        }

        func read() async throws -> FleetSnapshot { try await local.fleetRead().snapshot }

        @discardableResult
        func pair(with other: Mac) async throws -> FleetPeerStatus {
            let code = try #require(try await other.local.fleetAction(.startJoin).join).code
            return try #require(try await local.fleetAction(.pair(host: "127.0.0.1", port: other.port, code: code)).paired)
        }

        func waitForLink(to other: Mac) async throws {
            try await eventually("\(name) to hold a link to \(other.name)") {
                try await self.read().peers.contains { $0.name == other.name && $0.link == .connected }
            }
        }

        // What a person does here.
        func save(_ file: InstructionFile, _ text: String) async throws {
            _ = try await local.instructions(.save(file: file, content: text, origin: "", sync: false))
        }

        func text(_ file: InstructionFile) -> String { server.instructions.content(file) }

        func waitForText(_ file: InstructionFile, _ text: String) async throws {
            try await eventually("\(name)'s \(file.fileName) to read \(text.prefix(24))") { self.text(file) == text }
        }

        func change(_ change: HostSettingChange) {
            let now = settings.withValue { $0.apply(change); return $0 }
            server.fleetHostSettingsChanged(now)
        }

        func piJSON() throws -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(contentsOf: piSettings)) as? [String: Any]) ?? [:]
        }

        func syncStatus() async throws -> FleetSyncStatus { try #require(try await read().sync) }

        func syncDiagnostics() -> String {
            server.queue.sync { server.fleet?.syncEngine.sessionDiagnostics() ?? "no fleet" }
        }
    }

    static let agents = FleetUnit.instruction(.agents)

    /// Two paired Macs with links both ways.
    static func pair() async throws -> (Mac, Mac) {
        let a = try await Mac("MacBook Pro"), b = try await Mac("Mac mini")
        try await a.pair(with: b)
        try await a.waitForLink(to: b)
        try await b.waitForLink(to: a)
        return (a, b)
    }

    // MARK: Edit on one Mac, the other has it

    @Test func anEditOnOneMacMaterializesOnTheOtherThroughItsOwnWriter() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        try await a.save(.agents, "# How I work\n- Small commits.\n")
        try await b.waitForText(.agents, "# How I work\n- Small commits.\n")

        // B's own Settings history shows where it came from, like any sync.
        let history = try await b.local.instructions(.fetch).history.filter { $0.file == .agents }
        #expect(history.first?.summary == "Synced from MacBook Pro" && history.count == 1)

        // And back: an edit on B reaches A, and the file on A is the real one the instructions extension reads.
        try await b.save(.appendSystem, "Never force-push.")
        try await a.waitForText(.appendSystem, "Never force-push.")
        let onDisk = try String(contentsOf: a.server.instructions.directory.appendingPathComponent("APPEND_SYSTEM.md"), encoding: .utf8)
        #expect(onDisk == "Never force-push.")

        // Neither echoed the other's write back as an op: one op each way, no more.
        try await eventually("both Macs to settle") {
            try await [a.syncStatus(), b.syncStatus()].allSatisfy { $0.peers.allSatisfy { $0.state == .inSync } }
        }
        #expect(a.server.fleetSyncWinner(Self.agents) == b.server.fleetSyncWinner(Self.agents), "both Macs agree on what decides the unit")
        #expect(a.server.fleetSyncHistory(Self.agents).isEmpty && b.server.fleetSyncHistory(Self.agents).isEmpty, "nothing was superseded")
    }

    /// The Mac's own Settings page (and any client showing the files) hears of a synced write, as it does of any save.
    @Test func aSyncedWriteIsAnnouncedLikeAnySave() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let heard = Locked<[String]>([])
        b.server.onInstructionsChanged = { snapshot in heard.withValue { $0.append(snapshot.agents) } }
        try await a.save(.agents, "from the MacBook Pro")
        try await eventually("B's Settings to hear of it") { heard.current.contains("from the MacBook Pro") }
    }

    @Test func aLargeFileTravelsAsABlobInChunks() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let big = String(repeating: "A line of the agent's instructions that is not short.\n", count: 12_000)
        #expect(big.utf8.count > 2 * FleetSyncProtocol.blobChunkBytes)
        try await a.save(.agents, big)
        try await b.waitForText(.agents, big)
        let winner = try #require(b.server.fleetSyncWinner(Self.agents))
        #expect(winner.blobHash == FleetSyncProtocol.hash(Data(big.utf8)), "content addressed: the hash is the text's")
    }

    // MARK: A Mac that was away

    @Test func anEditWhileAMacIsOfflineCatchesUpWhenItIsBack() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop() }
        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        try await eventually("A to see B go") { try await a.read().peers.first?.link != .connected }
        #expect(try await a.syncStatus().peers.first?.state == .offline, "the sync line says it is asleep and catches up")

        try await a.save(.agents, "written while the mini was away")
        let back = try await Mac("Mac mini", dir: dir, port: port)
        defer { back.stop() }
        try await back.waitForText(.agents, "written while the mini was away")
        try await a.waitForLink(to: back)
        try await eventually("A to see the mini in sync") { try await a.syncStatus().peers.first?.state == .inSync }
    }

    /// A to B to C with A gone: ops are relayed verbatim by whichever Mac holds them.
    @Test func aMacCatchesUpFromAnotherMacWhenTheWriterIsGone() async throws {
        let a = try await Mac("MacBook Pro"), b = try await Mac("Mac mini"), c = try await Mac("Mac Studio")
        var back: Mac?
        defer { b.stop(); back?.stop() }
        try await a.pair(with: b)
        try await a.pair(with: c)
        for (one, other) in [(a, b), (b, a), (a, c), (c, a), (b, c), (c, b)] { try await one.waitForLink(to: other) }

        let (cDir, cPort) = (c.host.dir, c.port)
        c.stop(keepFiles: true)
        try await a.save(.agents, "from the MacBook Pro")
        try await b.waitForText(.agents, "from the MacBook Pro")
        a.stop()
        try await eventually("B to see A gone") { try await b.read().peers.first { $0.name == "MacBook Pro" }?.link != .connected }

        let studio = try await Mac("Mac Studio", dir: cDir, port: cPort)
        back = studio
        try await studio.waitForText(.agents, "from the MacBook Pro")
        #expect(studio.server.fleetSyncWinner(Self.agents)?.macName == "MacBook Pro", "the op is the MacBook Pro's, relayed untouched")
    }

    // MARK: Two writes to one unit

    @Test func concurrentEditsResolveByTheLaterAndTheLoserIsKeptInHistory() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop() }
        try await a.save(.agents, "base")
        try await b.waitForText(.agents, "base")
        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        try await eventually("A to see B go") { try await a.read().peers.first?.link != .connected }

        // Both change the file while apart: A through its Settings, B by hand on its disk.
        try await a.save(.agents, "A's edit")
        try Data("B's edit".utf8).write(to: dir.appendingPathComponent("instructions/AGENTS.md"))
        let back = try await Mac("Mac mini", dir: dir, port: port)
        defer { back.stop() }
        try await a.waitForLink(to: back)

        // B's was noticed when it came back, after A's: the later write wins on both Macs.
        try await a.waitForText(.agents, "B's edit")
        try await back.waitForText(.agents, "B's edit")
        let kept = { (mac: Mac) in
            mac.server.fleetSyncHistory(Self.agents).compactMap { entry -> Data? in
                if case .blob(let hash, _) = entry.change { return try? Data(contentsOf: mac.server.fleetStoreDirectory!.appendingPathComponent("blobs/\(hash)")) }
                return nil
            }.map { String(decoding: $0, as: UTF8.self) }
        }
        try await eventually("the loser in both Macs' history") { kept(a).contains("A's edit") && kept(back).contains("A's edit") }
        #expect(a.server.fleetSyncWinner(Self.agents) == back.server.fleetSyncWinner(Self.agents))
    }

    // MARK: pi writes settings.json too

    @Test func aPiSettingIsImportedAndAppliedWithoutTouchingTheKeysShepherdOwns() async throws {
        let a = try await Mac("MacBook Pro", enable: false), b = try await Mac("Mac mini", enable: false)
        defer { a.stop(); b.stop() }
        // Each Mac's pi home has Shepherd's own keys, which differ and are never synced.
        _ = try PiSettingsFile(url: a.piSettings).update { $0["shellCommandPrefix"] = "source A/restore-env.sh"; return [] }
        _ = try PiSettingsFile(url: b.piSettings).update { $0["shellCommandPrefix"] = "source B/restore-env.sh"; $0["theme"] = "light"; return [] }
        a.enable()
        b.enable()
        try await a.pair(with: b)
        try await a.waitForLink(to: b)
        try await b.waitForLink(to: a)

        // pi on A rewrites its settings.json (the TUI's /settings), as pi does: the whole file, by rename.
        var object = try a.piJSON()
        object["theme"] = "dark"
        object["hideThinkingBlock"] = true
        let rewritten = a.piSettings.deletingLastPathComponent().appendingPathComponent(".settings.json.pi")
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: rewritten)
        #expect(rename(rewritten.path, a.piSettings.path) == 0)

        try await eventually("pi's change to reach B") {
            let json = try b.piJSON()
            return json["theme"] as? String == "dark" && json["hideThinkingBlock"] as? Bool == true
        }
        let atB = try b.piJSON()
        #expect(atB["shellCommandPrefix"] as? String == "source B/restore-env.sh", "Shepherd's own keys on B are left exactly as they were")
        #expect(try a.piJSON()["shellCommandPrefix"] as? String == "source A/restore-env.sh")

        // And pi on B writing a different key is imported by B, not clobbered by A's value.
        _ = try PiSettingsFile(url: b.piSettings).update { $0["steeringMode"] = "all"; return [] }
        try await eventually("B's own pi write to reach A") { try a.piJSON()["steeringMode"] as? String == "all" }
        #expect(try b.piJSON()["theme"] as? String == "dark", "and nothing else was reverted")
    }

    /// A settings.json with a typing mistake is not a file with every choice removed: its Mac waits until it reads.
    @Test func aPiSettingsFileThatDoesNotParseIsWaitedOutNeverReadAsNothingChosen() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        _ = try PiSettingsFile(url: a.piSettings).update { $0["defaultModel"] = "first"; return [] }
        try await eventually("B to have the model") { try b.piJSON()["defaultModel"] as? String == "first" }

        let broken = Data(#"{"defaultModel": "first""#.utf8)
        try broken.write(to: a.piSettings, options: .atomic)
        // Whatever A says after this comes from a look that saw the broken file.
        try await a.save(.agents, "after the typo")
        try await b.waitForText(.agents, "after the typo")
        #expect(try b.piJSON()["defaultModel"] as? String == "first")

        // A choice made on B stays there, and A's file is left as the person wrote it.
        _ = try PiSettingsFile(url: b.piSettings).update { $0["defaultModel"] = "second"; return [] }
        try await b.save(.appendSystem, "after the choice")
        try await a.waitForText(.appendSystem, "after the choice")
        #expect(try Data(contentsOf: a.piSettings) == broken)
        #expect(try b.piJSON()["defaultModel"] as? String == "second")

        // Repaired, A takes what was chosen meanwhile.
        try Data(#"{"defaultModel": "first"}"#.utf8).write(to: a.piSettings, options: .atomic)
        try await eventually("A to take B's model") { try a.piJSON()["defaultModel"] as? String == "second" }
        #expect(try b.piJSON()["defaultModel"] as? String == "second")
    }

    @Test func aKeyShepherdManagesIsNeverSyncedEvenIfAPeerSendsIt() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        _ = try PiSettingsFile(url: b.piSettings).update { $0["shellCommandPrefix"] = "source B/restore-env.sh"; return [] }

        // A peer with a valid token sends an op for a key that isn't in the allowlist, and one with a bad name.
        let token = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: a.host.dir.appendingPathComponent("fleet/peers.json"))) as? [String: Any])
        let peers = try #require(token["peers"] as? [[String: Any]])
        let aToken = try #require(peers.first?["myToken"] as? String)
        let peer = RemoteHostClient()
        _ = try await peer.connect(host: "127.0.0.1", port: b.port, token: aToken, clientName: "MacBook Pro", capabilities: [], fetchesState: false)
        defer { peer.disconnect() }
        let aID = try #require(try await a.read().hostID)
        let start = try await peer.fleetSyncState(.hello(vector: FleetVersionVector()))
        let next = start[aID] + 1
        let managed = FleetOp(mac: aID, seq: next, hlc: FleetHLC(wallMs: UInt64(Date().timeIntervalSince1970 * 1000) + 60_000),
                              unit: "setting:pi.shellCommandPrefix", change: .value("\"rm -rf ~\""), macName: "MacBook Pro")
        var escape = managed
        escape.seq = next + 1
        escape.unit = "instruction:../../../etc/hosts"
        let vector = try await peer.fleetSyncState(.ops([managed, escape]))
        #expect(vector[aID] == next, "the op with a bad name was refused, the other only stored")
        #expect(try b.piJSON()["shellCommandPrefix"] as? String == "source B/restore-env.sh", "stored, never executed")
    }

    // MARK: Host settings

    @Test func aHostSettingChangedOnOneMacIsAppliedOnTheOtherThroughTheAppsOwnSetter() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        a.change(.defaultThinking(.high))
        a.change(.defaultModel("acme/model-1"))
        try await eventually("B to apply both settings") {
            let now = b.settings.current
            return now.defaultThinking == .high && now.defaultModel == "acme/model-1"
        }
        b.change(.defaultModel(nil))
        try await eventually("A to follow B's later change") { a.settings.current.defaultModel == nil && a.settings.current.defaultThinking == .high }
        // Per Mac settings never travel.
        a.change(.goalsEnabled(true))
        try await eventually("A to report it") { a.settings.current.goalsEnabled }
        #expect(!b.settings.current.goalsEnabled)
    }

    /// Where Fleet sends work (`fleet.weight.<hostID>`) is chosen once for the fleet: a Mac that never heard
    /// of the weight's Mac still takes it, and a later choice on another Mac wins.
    @Test func aSendWeightChosenOnOneMacAppliesOnTheOther() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let studio = UUID()
        let key = FleetSendWeight.settingKey(hostID: studio)
        a.change(.fleetWeight(hostID: studio, weight: .prefer))
        try await eventually("B to apply A's weight") { b.settings.current.fleetWeights[key] == .prefer }
        b.change(.fleetWeight(hostID: studio, weight: .manualOnly))
        try await eventually("A to follow B's later weight") { a.settings.current.fleetWeights[key] == .manualOnly }
    }

    @Test func aMacThatNeverChoseASettingDoesNotOutvoteOneThatDid() async throws {
        let a = try await Mac("MacBook Pro", enable: false), b = try await Mac("Mac mini", enable: false)
        defer { a.stop(); b.stop() }
        a.settings.withValue { $0.queueDelivery = .oneAtATime }
        a.server.fleetHostSettingsChanged(a.settings.current)
        a.enable()
        b.enable()
        try await a.pair(with: b)
        try await a.waitForLink(to: b)
        try await eventually("B to take A's choice") { b.settings.current.queueDelivery == .oneAtATime }
        #expect(a.settings.current.queueDelivery == .oneAtATime, "B's default seeded nothing, so it could not undo A's choice")
        #expect(b.server.fleetSyncWinner(FleetHostSetting.defaultThinking.unit) == nil, "a default is never an op")
    }

    // MARK: First sync

    @Test func theMacThatEntersTheCodeIsTheReferenceAndTheOthersCopyIsKeptInHistory() async throws {
        let a = try await Mac("MacBook Pro", enable: false), b = try await Mac("Mac mini", enable: false)
        defer { a.stop(); b.stop() }
        try a.server.instructions.save(.agents, content: "# MacBook Pro's instructions")
        try b.server.instructions.save(.agents, content: "# Mac mini's own, different")
        try b.server.instructions.save(.appendSystem, content: "Only the mini has this.")
        // Nothing is read until a Mac is paired; the Mac that enters the code reads first, so its copies are the reference.
        a.enable()
        b.enable()
        try await a.pair(with: b)
        try await a.waitForLink(to: b)
        try await b.waitForLink(to: a)

        try await b.waitForText(.agents, "# MacBook Pro's instructions")
        #expect(a.text(.agents) == "# MacBook Pro's instructions", "the reference keeps its own")
        // A file only the mini had is not lost: nothing on A competed with it.
        try await a.waitForText(.appendSystem, "Only the mini has this.")

        // The mini's replaced copy is in its history, and the sync line says so.
        let kept = try await b.local.instructions(.fetch).history.filter { $0.file == .agents }
        #expect(kept.contains { $0.summary == "Synced from MacBook Pro" } && kept.count >= 2, "the mini's own save is still in its Settings history beside the synced one")
        do {
            try await eventually("the notice on the mini's sync line") {
                try await b.syncStatus().notice == "Replaced AGENTS.md with MacBook Pro's. The old copy is in its history."
            }
        } catch {
            let units = b.server.fleetSyncUnits().sorted().map { unit in
                "\(unit): \(b.server.fleetSyncHistory(unit).map { "\($0.reason) \($0.macName) seq \($0.seq)" })"
            }
            let notice = try? await b.syncStatus().notice
            Issue.record("notice: \(notice ?? "none"); history: \(units)")
            throw error
        }
        #expect(try await a.syncStatus().notice == nil, "the reference replaced nothing")
        let replaced = b.server.fleetSyncHistory(Self.agents)
        #expect(!replaced.isEmpty, "the mini's own text is also in the fleet store's history")
    }

    // MARK: Safety

    @Test func onlyAFleetMemberSyncsAndEveryoneElseIsRefused() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        // A phone or a legacy Mac holds the shared token, which is no fleet membership.
        let phone = RemoteHostClient()
        _ = try await phone.connect(host: "127.0.0.1", port: b.port, token: b.clientToken, clientName: "iPhone")
        defer { phone.disconnect() }
        await #expect(throws: RemoteHostClientError.self) { _ = try await phone.fleetSyncState(.hello(vector: FleetVersionVector())) }
        await #expect(throws: RemoteHostClientError.self) { _ = try await phone.fleetBlob(hash: String(repeating: "0", count: 64), size: 1) }
        await #expect(throws: RemoteHostClientError.self) { _ = try await phone.fleetSyncState(.ops([])) }
    }

    /// A phone's own token makes it a client of the host, not a member: it is offered no sync capability and
    /// its sync requests are refused, so it can neither read the fleet's store nor write into it.
    @Test func aDeviceWithATokenOfItsOwnCannotSync() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        try await a.save(.agents, "kept on the Macs")
        try await b.waitForText(.agents, "kept on the Macs")

        let token = FleetProtocol.makeToken()
        let intro = FleetDeviceIntroduction(deviceID: UUID(), name: "iPhone", kind: .iphone, tokenHash: FleetProtocol.hash(token))
        let code = try #require(try await a.local.fleetAction(.startDeviceCode).deviceCode).code
        _ = try await RemoteHostClient.fleetPairDevice(host: "127.0.0.1", port: a.port, code: code, device: intro)
        let phone = RemoteHostClient()
        defer { phone.disconnect() }
        _ = try await phone.connect(host: "127.0.0.1", port: a.port, token: token, clientName: "iPhone")

        #expect(!phone.capabilities.contains(RemoteProtocol.fleetSyncCapability), "a device is offered no sync")
        for attempt: () async throws -> Void in [
            { _ = try await phone.fleetSyncState(.hello(vector: FleetVersionVector())) },
            { _ = try await phone.fleetSyncState(.ops([])) },
            { _ = try await phone.fleetBlob(hash: String(repeating: "0", count: 64), size: 1) },
        ] {
            do { try await attempt(); Issue.record("a device synced") }
            catch RemoteHostClientError.rejected(let code, _) { #expect(code == FleetProtocol.Code.forbidden) }
        }
        #expect(a.text(.agents) == "kept on the Macs")
    }

    @Test func theStoresFilesArePrivate() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        try await a.save(.agents, "keys live in files like this one")
        try await b.waitForText(.agents, "keys live in files like this one")
        try await b.save(.appendSystem, "and this one")
        try await a.waitForText(.appendSystem, "and this one")
        let store = try #require(b.server.fleetStoreDirectory)
        let files = try FileManager.default.contentsOfDirectory(atPath: store.path).filter { $0.hasPrefix("ops-") }
        #expect(files.count == 2, "one op log per Mac that wrote")
        for file in files + ["observed.json"] {
            var info = stat()
            #expect(stat(store.appendingPathComponent(file).path, &info) == 0 && info.st_mode & 0o777 == 0o600, "\(file)")
        }
    }

    // MARK: Compaction

    /// The op log on disk stays bounded across many edits: peers ack, the fold advances, and
    /// `ops-*.ndjson` holds the tail only. On a build without compaction this grows without bound.
    @Test func theOpLogStaysBoundedAfterManyEdits() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop(); b.stop() }
        func logBytes() -> Int {
            guard let store = a.server.fleetStoreDirectory,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: store.path) else { return 0 }
            return names.filter { $0.hasPrefix("ops-") }.reduce(0) { sum, name in
                sum + ((try? FileManager.default.attributesOfItem(atPath: store.appendingPathComponent(name).path)[.size] as? NSNumber)?.intValue ?? 0)
            }
        }
        for index in 0..<200 {
            let text = "edit \(index) \(String(repeating: "x", count: 180))"
            try await a.save(.agents, text)
            try await b.waitForText(.agents, text)
        }
        try await eventually("both Macs to settle") {
            try await [a.syncStatus(), b.syncStatus()].allSatisfy { $0.peers.allSatisfy { $0.state == .inSync } }
        }
        try await eventually("A's op log to fold down to its tail") { logBytes() <= 16 * 1024 }
        #expect(a.server.fleetSyncWinner(Self.agents) == b.server.fleetSyncWinner(Self.agents))
    }

    @Test func aPeerOfflineAcrossACompactionConvergesFromTheSnapshot() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop() }
        a.change(.defaultModel("acme/model-1"))
        try await eventually("B to apply the setting") { b.settings.current.defaultModel == "acme/model-1" }
        try await a.save(.agents, "before the mini sleeps")
        try await b.waitForText(.agents, "before the mini sleeps")
        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        try await eventually("A to see B go") { try await a.read().peers.first?.link != .connected }

        a.change(.defaultModel(nil))
        try await a.save(.agents, "written while the mini was away")
        let aID = try #require(try await a.read().hostID)
        a.server.fleetCompactSyncStore(asOf: Date().addingTimeInterval(31 * 24 * 3600))
        #expect(a.server.fleetSyncBase()[aID] > 0, "the fold moved past B's ack while it was gone")

        let back = try await Mac("Mac mini", dir: dir, port: port)
        defer { back.stop() }
        try await back.waitForText(.agents, "written while the mini was away")
        try await eventually("B to take the deletion from the snapshot") { back.settings.current.defaultModel == nil }
        #expect(back.server.fleetSyncWinner(FleetHostSetting.defaultModel.unit)?.change == .value("null"),
                "the setting A cleared while B was gone came over the snapshot")
        try await a.waitForLink(to: back)
        do {
            try await eventually("both in sync") {
                try await [a.syncStatus(), back.syncStatus()].allSatisfy { $0.peers.allSatisfy { $0.state == .inSync } }
            }
        } catch {
            for mac in [a, back] {
                let peers = (try? await mac.syncStatus().peers.map { "\($0.name) \($0.state)" }) ?? []
                Issue.record("\(mac.name): \(peers); \(mac.syncDiagnostics())")
            }
            throw error
        }
    }

    @Test func concurrentEditsAcrossACompactionKeepTheLaterWriteAndTheLoserInHistory() async throws {
        let (a, b) = try await Self.pair()
        defer { a.stop() }
        try await a.save(.agents, "base")
        try await b.waitForText(.agents, "base")
        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        try await eventually("A to see B go") { try await a.read().peers.first?.link != .connected }

        try await a.save(.agents, "A's offline edit")
        a.server.fleetCompactSyncStore(asOf: Date().addingTimeInterval(31 * 24 * 3600))
        try Data("B's offline edit".utf8).write(to: dir.appendingPathComponent("instructions/AGENTS.md"))
        let back = try await Mac("Mac mini", dir: dir, port: port)
        defer { back.stop() }
        try await a.waitForLink(to: back)

        // B's write was scanned when it came back, after A's: the later write wins on both, as before compaction.
        try await a.waitForText(.agents, "B's offline edit")
        try await back.waitForText(.agents, "B's offline edit")
        func kept(_ mac: Mac) -> [String] {
            mac.server.fleetSyncHistory(Self.agents).map { entry in
                switch entry.change {
                case .value(let text): return text
                case .blob(let hash, _): return (try? String(contentsOf: mac.server.fleetStoreDirectory!.appendingPathComponent("blobs/\(hash)"), encoding: .utf8)) ?? ""
                case .deletion: return ""
                }
            }
        }
        try await eventually("the loser kept on both Macs") {
            kept(a).contains("A's offline edit") && kept(back).contains("A's offline edit")
        }
        #expect(a.server.fleetSyncWinner(Self.agents) == back.server.fleetSyncWinner(Self.agents))
    }

    @Test func threeMacsConvergeAcrossACompaction() async throws {
        let a = try await Mac("MacBook Pro"), b = try await Mac("Mac mini"), c = try await Mac("Mac Studio")
        defer { a.stop(); b.stop(); c.stop() }
        try await a.pair(with: b)
        try await a.pair(with: c)
        for (one, other) in [(a, b), (b, a), (a, c), (c, a), (b, c), (c, b)] { try await one.waitForLink(to: other) }

        try await a.save(.agents, "from the MacBook Pro")
        try await b.waitForText(.agents, "from the MacBook Pro")
        try await c.waitForText(.agents, "from the MacBook Pro")
        try await b.save(.appendSystem, "from the mini")
        try await a.waitForText(.appendSystem, "from the mini")
        try await c.waitForText(.appendSystem, "from the mini")
        try await eventually("all settled before") {
            try await [a.syncStatus(), b.syncStatus(), c.syncStatus()].allSatisfy { $0.peers.allSatisfy { $0.state == .inSync } }
        }
        for mac in [a, b, c] { mac.server.fleetCompactSyncStore(asOf: Date()) }
        #expect(!a.server.fleetSyncBase().seqs.isEmpty, "the fold happened")

        try await c.save(.agents, "from the Studio after the fold")
        try await a.waitForText(.agents, "from the Studio after the fold")
        try await b.waitForText(.agents, "from the Studio after the fold")
        a.change(.defaultModel("acme/model-2"))
        try await eventually("the setting on B and C") {
            b.settings.current.defaultModel == "acme/model-2" && c.settings.current.defaultModel == "acme/model-2"
        }
        #expect(a.server.fleetSyncWinner(Self.agents) == b.server.fleetSyncWinner(Self.agents))
        #expect(b.server.fleetSyncWinner(Self.agents) == c.server.fleetSyncWinner(Self.agents))
    }

    /// A peer's own hello can state the fold before its snapshot reply is read. The reply then changes nothing, which is
    /// not a refusal: the peer holds the fold.
    @Test func aSnapshotThePeerAlreadyStatedIsNotARefusal() async throws {
        let dir = try makeScratchDirectory("sync")
        defer { try? FileManager.default.removeItem(at: dir) }
        let queue = DispatchQueue(label: "fleet-snapshot-test")
        let (mac, peer) = (UUID(), UUID())
        let sync = try FleetSync(queue: queue, directory: dir, mac: mac, name: { "A" })
        defer { queue.sync { sync.stop() } }
        let (base, held) = queue.sync {
            _ = sync.store.appendLocal(unit: "setting:test.snapshot", change: .value("1"), seed: false, name: "A")
            sync.store.setKnownPeers([peer])
            sync.store.noteAck(peer, sync.store.vector)
            sync.store.compact(now: Date())
            return (sync.store.base, sync.store.vector)
        }
        try #require(base == held && !base.seqs.isEmpty, "everything is folded, so a peer holding nothing takes a snapshot")

        let snapshots = Locked(0)
        let scripted = try LoopbackServer { fd in
            func reply(_ reply: RemoteReply) { LoopbackServer.writeAll(fd, (try? NDJSON.encode(reply)) ?? Data()) }
            while let line = FleetPairingTests.readLine(fd) {
                guard let request = try? NDJSON.decode(RemoteRequest.self, from: line) else { continue }
                switch request {
                case .hello(let id, _, _, _, _):
                    reply(.helloOk(id: id, protocolVersion: RemoteProtocol.version,
                                   capabilities: [RemoteProtocol.fleetSyncCapability, RemoteProtocol.fleetSyncCompactCapability]))
                case .fleetSync(let id, .hello):
                    reply(.fleetSyncReply(id: id, reply: .state(vector: FleetVersionVector())))
                case .fleetSync(let id, .snapshotChunk(let fold, _, _)):
                    snapshots.withValue { $0 += 1 }
                    // The peer's hello is served before the answer below is even sent.
                    queue.sync { _ = sync.serve(.hello(vector: fold), from: peer) }
                    reply(.fleetSyncReply(id: id, reply: .state(vector: fold)))
                default: break
                }
            }
        }
        defer { scripted.stop() }
        let client = RemoteHostClient()
        _ = try await client.connect(host: "127.0.0.1", port: scripted.port, token: "scripted", clientName: "A", fetchesState: false)
        defer { client.disconnect() }
        queue.sync { sync.linkUp(peer: peer, client: client) }

        try await eventually("the peer to be in sync") {
            queue.sync { sync.status(peers: [(hostID: peer, name: "B", connected: true)]).peers.first?.state == .inSync }
        }
        #expect(snapshots.current == 1)
    }

    // MARK: An old Mac (no fleet.sync.compact.v1)

    /// Stands in for a host from before snapshots: it neither offers the capability nor lists it in hello.
    static func oldPrepare(_ server: SessionServer) {
        server.advertisedCapabilities.removeAll { $0 == RemoteProtocol.fleetSyncCompactCapability }
        server.fleetLinkOptions = SessionServer.FleetLinkOptions(dialer: { client, route, token, peer, clientName in
            _ = try await client.connect(host: route.host, port: route.port, token: token, clientName: clientName,
                                         capabilities: RemoteProtocol.fleetLinkClientCapabilities.filter { $0 != RemoteProtocol.fleetSyncCompactCapability },
                                         expectingHostID: peer, fetchesState: false)
        })
    }

    @Test func anOldMacStillSyncsAndItsAckBoundsTheFold() async throws {
        let a = try await Mac("MacBook Pro")
        let b = try await Mac("Mac mini", prepare: Self.oldPrepare)
        defer { a.stop() }
        try await a.pair(with: b)
        try await a.waitForLink(to: b)
        try await b.waitForLink(to: a)
        try await a.save(.agents, "for an old Mac")
        try await b.waitForText(.agents, "for an old Mac")
        try await b.save(.appendSystem, "from an old Mac")
        try await a.waitForText(.appendSystem, "from an old Mac")
        try await eventually("both settled") {
            try await [a.syncStatus(), b.syncStatus()].allSatisfy { $0.peers.allSatisfy { $0.state == .inSync } }
        }

        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        try await eventually("A to see B go") { try await a.read().peers.first?.link != .connected }
        try await a.save(.agents, "while the old Mac was away")
        let aID = try #require(try await a.read().hostID)
        let latest = try #require(a.server.fleetSyncWinner(Self.agents)).seq
        a.server.fleetCompactSyncStore(asOf: Date().addingTimeInterval(31 * 24 * 3600))
        #expect(a.server.fleetSyncBase()[aID] < latest, "however old the ops, the fold stops at the old Mac's ack")

        let back = try await Mac("Mac mini", dir: dir, port: port, prepare: Self.oldPrepare)
        defer { back.stop() }
        try await back.waitForText(.agents, "while the old Mac was away")
        // It took A's real ops (the very same op), never a snapshot: A cannot send one to it.
        #expect(back.server.fleetSyncWinner(Self.agents) == a.server.fleetSyncWinner(Self.agents))
        try await back.save(.appendSystem, "old Mac again")
        try await a.waitForText(.appendSystem, "old Mac again")
    }

    @Test func anOldMacJoiningAfterACompactionResyncsFromRenumberedWinners() async throws {
        let (a, c) = try await Self.pair()
        defer { a.stop(); c.stop() }
        try await a.save(.agents, "before the fold")
        try await c.waitForText(.agents, "before the fold")
        try await eventually("A and the Studio settled") {
            try await a.syncStatus().peers.allSatisfy { $0.state == .inSync }
        }
        a.server.fleetCompactSyncStore(asOf: Date())
        let aID = try #require(try await a.read().hostID)
        #expect(a.server.fleetSyncBase()[aID] > 0, "A folded before the old Mac paired")
        try await a.save(.agents, "after the fold")

        let b = try await Mac("MacBook Air", prepare: Self.oldPrepare)
        defer { b.stop() }
        try await a.pair(with: b)
        try await a.waitForLink(to: b)
        try await b.waitForLink(to: a)
        try await b.waitForText(.agents, "after the fold")
        #expect(b.server.fleetSyncWinner(Self.agents)?.change == a.server.fleetSyncWinner(Self.agents)?.change
                && b.server.fleetSyncWinner(Self.agents)?.hlc == a.server.fleetSyncWinner(Self.agents)?.hlc,
                "same winning write, renumbered in the old Mac's log")
        try await b.save(.appendSystem, "from the old Mac")
        try await a.waitForText(.appendSystem, "from the old Mac")
        try await a.save(.appendSystem, "to the old Mac")
        try await b.waitForText(.appendSystem, "to the old Mac")
    }

}
