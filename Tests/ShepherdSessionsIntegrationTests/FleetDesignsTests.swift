import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdSidebar
import ShepherdTestKit
import ShepherdTestSupport

/// The fleet's designs and design systems, the same on every Mac of it (`fleet.designs.v2`), between real scratch hosts paired
/// over loopback: each Mac has its own support folder, and nothing is shared but the wire. A design made, changed or deleted on
/// either Mac is on the other, read there with the Mac that made it stopped, and an agent there changes it as its own.
@Suite("Fleet: the same designs on every Mac", .integrationTimeLimit)
struct FleetDesignsTests {
    typealias Mac = FleetSyncTests.Mac

    static let board = DesignPath("A.dc.html")!
    static let card = #"<div data-el="Checkout funnel" style="width: 390px; height: 844px; padding: var(--space-4)"><h2>Checkout funnel</h2><button style="background: var(--accent)">Pay now</button></div>"#
    static func tokens(_ namespace: String, accent: String = "#4f46e5") -> JSONValue {
        .object([
            "format": .string("shepherd-tokens/1"), "name": .string(namespace), "namespace": .string(namespace),
            "colors": .array([.object(["name": .string("--accent"), "value": .string(accent)])]),
            "spacing": .array([.object(["name": .string("--space-4"), "px": .number(16)])]),
        ])
    }

    /// A Mac in the fleet with the Design tool on and a space for its threads.
    static func mac(_ name: String, dir: URL? = nil, port: UInt16 = 0, enable: Bool = true,
                    prepare: ((SessionServer) -> Void)? = nil) async throws -> Mac {
        let mac = try await Mac(name, dir: dir, port: port, enable: false, prepare: prepare)
        mac.server.setDesignsServed(true)
        if mac.server.state.spaces.isEmpty {
            try await mac.server.addSpace(Space(name: "acme-web", path: try makeScratchDirectory("space").path))
        }
        if enable { mac.enable() }
        return mac
    }

    static func pair(_ a: Mac, _ b: Mac) async throws {
        try await a.pair(with: b)
        try await a.waitForLink(to: b)
        try await b.waitForLink(to: a)
    }

    /// A design with board A on its canvas, drawn in its own design system, on `mac`.
    static func design(on mac: Mac, name: String = "Checkout funnel", system: String = "acme-web") async throws -> DesignID {
        let id = DesignID()
        _ = try await mac.server.createDesign(Design(id: id, name: name, createdAt: 1_000))
        _ = try await mac.server.writeDesignBoard(id, path: board, source: DesignTests.board(root: card))
        _ = try await mac.server.updateDesignIndex(id, patch: .object(["boards": .object([board.rawValue: .object([
            "x": .number(0), "y": .number(0), "w": .number(390), "h": .number(844), "title": .string("A · Funnel first"),
        ])])]))
        _ = try await mac.server.writeDesignSystem(DesignSystemWrite(namespace: system, tokens: tokens(system), install: true), for: id)
        return id
    }

    static func source(_ mac: Mac, _ id: DesignID, _ path: DesignPath = board) async -> String? {
        try? await mac.server.designBoard(id, path: path).source
    }

    static func waitFor(_ mac: Mac, _ id: DesignID, holding text: String, _ path: DesignPath = board) async throws {
        try await eventually("\(mac.name) to hold \(path.rawValue) of the design", timeout: .seconds(30)) { await source(mac, id, path) == text }
    }

    /// An ordinary thread on `mac` and its extension connection, as the design tools speak over it.
    static func thread(on mac: Mac) async throws -> (agent: Agent, client: ExtensionClient) {
        let space = try #require(mac.server.state.spaces.first)
        let (agent, tab) = Fixture.agent(in: space, name: "Implement checkout")
        try await mac.server.addAgent(agent, withTab: tab)
        return (agent, try ExtensionClient(path: mac.host.socketPath))
    }

    static func call(_ client: ExtensionClient, _ message: ExtensionMessage, timeout: Duration = .seconds(30)) async throws -> ExtensionReply {
        try client.send(message)
        let reader = Unchecked(value: client)
        return try await blocking { try reader.value.readReply(timeout: timeout) }
    }

    // MARK: Made, changed and deleted on either Mac

    @Test func aDesignMadeOnOneMacIsOnTheOtherAndChangesAndDeletionsGoBothWays() async throws {
        let a = try await Self.mac("MacBook Pro"), b = try await Self.mac("Mac mini")
        defer { a.stop(); b.stop() }
        try await Self.pair(a, b)
        let id = try await Self.design(on: a)

        // The Mac mini holds it whole: its record, its board on its canvas, and its design system.
        try await Self.waitFor(b, id, holding: DesignTests.board(root: Self.card))
        try await eventually("the mini's canvas to list the board") { (try? await b.server.designSnapshot(id))?.index.boards[Self.board]?.title == "A · Funnel first" }
        #expect(b.server.state.designs.first { $0.id == id }?.name == "Checkout funnel")
        try await eventually("the mini to hold acme-web") { (try? await b.server.designSystem("acme-web"))?.tokens?.colors.map(\.name) == ["--accent"] }

        // An agent there lists it and changes it as its own: a board it draws is on the MacBook Pro.
        let (agent, client) = try await Self.thread(on: b)
        guard case .designList(_, let listed, let notes) = try await Self.call(client, .designList(id: 1, agentID: agent.id)) else {
            Issue.record("the mini listed no designs"); return
        }
        #expect(listed.map(\.id) == [id] && notes.isEmpty)
        let revision = try await b.server.designSnapshot(id).revision
        let second = DesignPath("B.dc.html")!
        guard case .designWritten(2, _) = try await Self.call(client, .designWriteBoard(id: 2, agentID: agent.id, designID: id, path: second.rawValue,
                                                                                       source: DesignTests.board(root: "<p>Pay on phone</p>"), baseRevision: revision)) else {
            Issue.record("the mini's agent couldn't draw on the design"); return
        }
        try await Self.waitFor(a, id, holding: DesignTests.board(root: "<p>Pay on phone</p>"), second)
        // And a design system it makes.
        guard case .designSystemWritten(3, _) = try await Self.call(client, .designSystemCreate(id: 3, agentID: agent.id,
                                                                    system: DesignSystemWrite(namespace: "acme-ios", tokens: Self.tokens("acme-ios", accent: "#0a84ff")))) else {
            Issue.record("the mini's agent couldn't make a system"); return
        }
        try await eventually("the MacBook Pro to hold acme-ios", timeout: .seconds(30)) {
            (try? await a.server.designSystem("acme-ios"))?.tokens?.colors.first?.value == "#0a84ff"
        }

        // A rename on the MacBook Pro is the mini's too, and so is its deletion.
        _ = try await a.server.updateDesignIndex(id, patch: .object(["title": .string("Checkout, second pass")]))
        try await eventually("the mini to read the new name", timeout: .seconds(30)) {
            b.server.state.designs.first { $0.id == id }?.name == "Checkout, second pass"
        }
        _ = try await a.server.deleteDesign(id)
        try await eventually("the design to go from the mini", timeout: .seconds(30)) {
            !b.server.state.designs.contains { $0.id == id } && b.server.designs.folder(for: id).map { !FileManager.default.fileExists(atPath: $0.path) } == true
        }
        // The board the mini drew didn't bring it back.
        try await Task.sleep(for: .seconds(1))
        #expect(!a.server.state.designs.contains { $0.id == id } && !b.server.state.designs.contains { $0.id == id })
    }

    /// A design over the sync limit stays as it is on the other Mac: leaving it out is not deleting it.
    @Test func aDesignThatOutgrowsTheSyncLimitKeepsItsFilesOnTheOtherMac() async throws {
        let a = try await Self.mac("MacBook Pro"), b = try await Self.mac("Mac mini")
        defer { a.stop(); b.stop() }
        try await Self.pair(a, b)
        let id = try await Self.design(on: a)
        try await Self.waitFor(b, id, holding: DesignTests.board(root: Self.card))

        // A sparse file: over the limit by size, with nothing written.
        let assets = try #require(a.server.designs.folder(for: id)).appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        let photos = assets.appendingPathComponent("photos.bin")
        #expect(FileManager.default.createFile(atPath: photos.path, contents: nil))
        let handle = try FileHandle(forWritingTo: photos)
        try handle.truncate(atOffset: UInt64(FleetFileTree.designLimits.bytes) + 1)
        try handle.close()

        // Whatever the Mac says after this comes from a look that saw the file.
        try await a.save(.agents, "after the photos")
        try await b.waitForText(.agents, "after the photos")
        let canvas = FleetDesignsSource.fileUnit(id, "project/canvas.json")
        #expect(a.server.fleetSyncWinner(canvas)?.change != .deletion)
        #expect(b.server.fleetSyncWinner(canvas)?.change != .deletion)
        #expect(await Self.source(b, id) == DesignTests.board(root: Self.card))
    }

    /// The Mac that made a design is asleep: the other reads it, its boards and its system from its own copy.
    @Test func aDesignIsReadWhileTheMacThatMadeItIsStopped() async throws {
        let a = try await Self.mac("MacBook Pro"), b = try await Self.mac("Mac mini")
        defer { b.stop() }
        try await Self.pair(a, b)
        let id = try await Self.design(on: a)
        try await Self.waitFor(b, id, holding: DesignTests.board(root: Self.card))
        try await eventually("the mini to hold acme-web") { (try? await b.server.designSystem("acme-web")) != nil }
        a.stop()
        try await eventually("the mini to see the MacBook Pro go") { try await b.read().peers.first?.link != .connected }

        let (agent, client) = try await Self.thread(on: b)
        guard case .designBoard(1, let read) = try await Self.call(client, .designRead(id: 1, agentID: agent.id, designID: id, path: Self.board.rawValue),
                                                                     timeout: .seconds(5)) else {
            Issue.record("the mini read no board with the MacBook Pro stopped"); return
        }
        #expect(read.source == DesignTests.board(root: Self.card))
        guard case .designSystem(2, let system) = try await Self.call(client, .designSystemRead(id: 2, agentID: agent.id, designID: id, namespace: "acme-web"),
                                                                       timeout: .seconds(5)) else {
            Issue.record("the mini read no system"); return
        }
        #expect(system.tokens?.colors.map(\.name) == ["--accent"])
    }

    // MARK: Two writes to one board

    /// Both Macs change the same board while apart: the later write wins on both, and the earlier one is kept (the board's version on
    /// the Mac it was replaced on, and the fleet's history).
    @Test func concurrentEditsOfOneBoardEndTheSameOnBothMacs() async throws {
        let a = try await Self.mac("MacBook Pro"), b = try await Self.mac("Mac mini")
        defer { a.stop() }
        try await Self.pair(a, b)
        let id = try await Self.design(on: a)
        try await Self.waitFor(b, id, holding: DesignTests.board(root: Self.card))
        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        try await eventually("the MacBook Pro to see the mini go") { try await a.read().peers.first?.link != .connected }

        // The MacBook Pro's agent edits it first; then the mini's file is changed by hand while it is off.
        let mine = DesignTests.board(root: "<p>MacBook Pro's edit</p>")
        _ = try await a.server.writeDesignBoard(id, path: Self.board, source: mine)
        try await Task.sleep(for: .milliseconds(20))
        let theirs = DesignTests.board(root: "<p>Mac mini's edit</p>")
        try Data(theirs.utf8).write(to: dir.appendingPathComponent("designs/\(id.rawValue)/project/A.dc.html"))
        let back = try await Self.mac("Mac mini", dir: dir, port: port)
        defer { back.stop() }
        try await a.waitForLink(to: back)

        try await Self.waitFor(a, id, holding: theirs)
        try await Self.waitFor(back, id, holding: theirs)
        let unit = FleetDesignsSource.fileUnit(id, "project/A.dc.html")
        #expect(a.server.fleetSyncWinner(unit) == back.server.fleetSyncWinner(unit), "both Macs agree on what decides the board")
        #expect(a.server.fleetSyncWinner(unit)?.macName == "Mac mini")
        // The MacBook Pro's edit isn't lost: it is that board's last version there.
        let versions = try await a.server.designs.versions(id, path: Self.board)
        #expect(versions.last?.sha256 == FleetSyncProtocol.hash(Data(mine.utf8)))
    }

    // MARK: Comments on both Macs

    /// Each Mac pins a comment and answers a shared one while apart. The mini writes last, so the MacBook Pro merges and
    /// sends the result back, after which both hold the same bytes and nothing more is sent. A mini on an older Shepherd,
    /// which takes a comments.json whole, ends the same way.
    @Test(arguments: [true, false])
    func commentsMadeOnBothMacsWhileApartAreOnBoth(miniMerges: Bool) async throws {
        let a = try await Self.mac("MacBook Pro"), b = try await Self.mac("Mac mini")
        defer { a.stop() }
        try await Self.pair(a, b)
        let id = try await Self.design(on: a)
        let shared = try await a.server.addDesignComment(id, draft: DesignCommentIntegrationTests.draft(text: "Shared")).comment
        try await eventually("the mini to hold the first comment", timeout: .seconds(30)) {
            (try? await b.server.designComments(id))?.comments.map(\.id) == [shared.id]
        }
        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        try await eventually("the MacBook Pro to see the mini go") { try await a.read().peers.first?.link != .connected }

        _ = try await a.server.replyToDesignComment(id, commentID: shared.id, text: "Reply on the MacBook Pro")
        let mine = try await a.server.addDesignComment(id, draft: DesignCommentIntegrationTests.draft(text: "On the MacBook Pro")).comment
        let offline = DesignStore(directory: dir.appendingPathComponent("designs"))
        _ = try await offline.replyToComment(id, commentID: shared.id, author: .user, text: "Reply on the mini",
                                             baseRevision: nil, at: mine.createdAt + 1)
        let theirs = try await offline.addComment(id, draft: DesignCommentIntegrationTests.draft(text: "On the mini"),
                                                  baseRevision: nil, at: mine.createdAt + 2)
        #expect(mine.number == 2 && theirs.number == 2, "both Macs gave theirs the same number")
        let unit = FleetDesignsSource.fileUnit(id, "comments.json")
        func bytes(_ mac: Mac) -> Data? {
            mac.server.designs.folder(for: id).flatMap { try? Data(contentsOf: $0.appendingPathComponent("comments.json")) }
        }
        // The MacBook Pro's write is recorded before the mini comes back, so the mini's is the later one.
        try await eventually("the MacBook Pro to record its comments") {
            a.server.fleetSyncWinner(unit)?.blobHash == bytes(a).map(FleetSyncProtocol.hash)
        }
        let back = try await Self.mac("Mac mini", dir: dir, port: port) { $0.designs.mergesFleetComments = miniMerges }
        defer { back.stop() }
        try await a.waitForLink(to: back)

        func settled() -> Bool {
            guard let held = bytes(a), bytes(back) == held,
                  let winner = a.server.fleetSyncWinner(unit), back.server.fleetSyncWinner(unit) == winner else { return false }
            return winner.blobHash == FleetSyncProtocol.hash(held)
        }
        try await eventually("both Macs to hold one comments.json", timeout: .seconds(30)) {
            guard settled() else { return false }
            return (try? await a.server.designComments(id))?.comments.count == 3
        }
        let comments = try await back.server.designComments(id).comments
        #expect(comments.map(\.id) == [shared.id, mine.id, theirs.id])
        #expect(comments.map(\.number) == [1, 2, 3])
        #expect(comments.first?.replies.map(\.text) == ["Reply on the MacBook Pro", "Reply on the mini"])
        let winner = a.server.fleetSyncWinner(unit)
        #expect(winner?.macName == "MacBook Pro", "the merge is what decides the file")

        // Something sent each way after it: by then a further write of the comments would have gone too.
        try await a.save(.agents, "from the MacBook Pro")
        try await back.waitForText(.agents, "from the MacBook Pro")
        try await back.save(.appendSystem, "from the mini")
        try await a.waitForText(.appendSystem, "from the mini")
        #expect(settled() && a.server.fleetSyncWinner(unit) == winner)
    }

    // MARK: A Mac paired later

    @Test func aMacPairedLaterGetsEveryDesignAndGivesItsOwn() async throws {
        let a = try await Self.mac("MacBook Pro"), b = try await Self.mac("Mac mini")
        defer { a.stop(); b.stop() }
        let older = try await Self.design(on: a, name: "Checkout funnel", system: "acme-web")
        let theirs = try await Self.design(on: b, name: "Onboarding", system: "acme-ios")
        try await Self.pair(a, b)
        try await Self.waitFor(b, older, holding: DesignTests.board(root: Self.card))
        try await Self.waitFor(a, theirs, holding: DesignTests.board(root: Self.card))
        #expect(Set(a.server.state.designs.map(\.name)) == ["Checkout funnel", "Onboarding"])
        #expect(Set(b.server.state.designs.map(\.name)) == ["Checkout funnel", "Onboarding"])
        try await eventually("each Mac to hold both systems") {
            for mac in [a, b] { for system in ["acme-web", "acme-ios"] where (try? await mac.server.designSystem(system)) == nil { return false } }
            return true
        }
    }

    /// Both Macs had designs before they shared them, and each Mac's app lists the other as a connected host. Once the backfill
    /// gives each Mac every design, under the one ID, each app's sidebar lists every design once, from its own copy with its
    /// boards, not again under the other Mac's name.
    @Test func designsBothMacsHadAreListedOnceOnEachAfterTheyShareThem() async throws {
        let a = try await Self.mac("MacBook Pro"), b = try await Self.mac("horizon")
        defer { a.stop(); b.stop() }
        let ours = try await Self.design(on: a, name: "Rain admin panel", system: "rain-admin")
        let theirs = try await Self.design(on: b, name: "Homebase", system: "homeshelf")
        let second = DesignPath("B.dc.html")!, library = DesignTests.board(root: "<p>Library</p>")
        _ = try await b.server.writeDesignBoard(theirs, path: second, source: library)
        _ = try await b.server.updateDesignIndex(theirs, patch: .object(["boards": .object([second.rawValue: .object([
            "x": .number(500), "y": .number(0), "w": .number(390), "h": .number(844), "title": .string("B · Library"),
        ])])]))

        try await Self.pair(a, b)
        for mac in [a, b] {
            try await Self.waitFor(mac, ours, holding: DesignTests.board(root: Self.card))
            try await Self.waitFor(mac, theirs, holding: DesignTests.board(root: Self.card))
            try await Self.waitFor(mac, theirs, holding: library, second)
        }

        // Each Mac's sidebar, as its app derives it: its own state, and the other Mac as a connected host.
        for (mac, other) in [(a, b), (b, a)] {
            try await eventually("\(mac.name) to count each design's boards", timeout: .seconds(30)) {
                Dictionary(uniqueKeysWithValues: mac.server.state.designs.map { ($0.id, $0.boardCount) }) == [ours: 1, theirs: 2]
            }
            let source = SidebarSource(local: mac.server.state, hosts: [.init(id: UUID(), name: other.name, state: other.server.state)],
                                       designs: true)
            let rows = await MainActor.run { SidebarDerivation.lists(source).designs.map { ($0.id, $0.accessibilityLabel) } }
            #expect(rows.map(\.1).sorted() == ["Homebase, design, 2 boards", "Rain admin panel, design, 1 board"],
                    "\(mac.name) lists each design once")
            #expect(Set(rows.map(\.0)) == [.design(ours), .design(theirs)], "\(mac.name) lists its own copy of each")
        }
    }

    // MARK: An older Mac

    /// A Mac on a Shepherd from before this keeps its designs to itself: the other names it at once and never waits on it.
    @Test func aMacOnAnOlderShepherdIsNamedNeverWaitedOn() async throws {
        let a = try await Self.mac("MacBook Pro") { server in
            server.advertisedCapabilities = RemoteProtocol.capabilities.filter { $0 != RemoteProtocol.fleetDesignsCapability }
        }
        let b = try await Self.mac("Mac mini")
        defer { a.stop(); b.stop() }
        try await Self.pair(a, b)
        let aID = try #require(try await a.read().hostID)
        b.server.queue.sync {
            b.server.fleet?.dispatch.capabilityOverride = { $0 == aID ? Set(RemoteProtocol.fleetLinkClientCapabilities).subtracting([RemoteProtocol.fleetDesignsCapability]) : nil }
        }
        let id = try await Self.design(on: a)
        let (agent, client) = try await Self.thread(on: b)
        let started = ContinuousClock.now
        guard case .designList(_, let listed, let notes) = try await Self.call(client, .designList(id: 1, agentID: agent.id)) else {
            Issue.record("no listing"); return
        }
        #expect(ContinuousClock.now - started < .seconds(5), "never a timeout")
        #expect(!listed.contains { $0.id == id })
        #expect(notes == ["MacBook Pro runs an older Shepherd, so its designs aren't shared with this Mac. Update Shepherd on MacBook Pro."])
    }
}

/// A thread the person starts in New thread with design pieces, which Fleet runs on another Mac: that Mac sends them with the task
/// from its own copy of the design (`FleetDispatchCreate.designReferences`).
@Suite("Fleet: a thread started elsewhere with design pieces", .serialized)
struct FleetDesignDispatchTests {
    typealias D = FleetDispatchTests

    /// Stands in for the app, which draws a piece's copy: each board's picture and page name its source.
    static func drawing(_ server: SessionServer) {
        server.onDesignReferenceCapture = { request, respond in
            var captured = DesignReferenceCaptured(boards: [])
            do {
                for board in request.boards {
                    let picture = Data("PNG \(board.path.rawValue)".utf8)
                    let page = Data("<html>\(board.path.rawValue)</html>".utf8)
                    try picture.write(to: request.folder.appendingPathComponent(board.picture))
                    try page.write(to: request.folder.appendingPathComponent(board.html))
                    captured.boards.append(.init(picture: .init(name: board.picture, bytes: picture.count, pixelWidth: 780, pixelHeight: 1688),
                                                 html: .init(name: board.html, bytes: page.count)))
                }
                respond(.success(captured))
            } catch {
                respond(.failure(DesignReferenceError("render_failed", "\(error)")))
            }
        }
    }

    @Test func aThreadStartedOnAnotherMacWithABoardReadsItFromThatMacsCopy() async throws {
        let (a, b, _) = try await D.pair(busyA: 90, busyB: 10)
        defer { a.stop(); b.stop() }
        a.server.setDesignsServed(true)
        b.server.setDesignsServed(true)
        Self.drawing(b.server)
        // The disk floor isn't what this is about (a shared test Mac may be under it).
        b.server.queue.sync { b.server.fleet?.dispatch.freeWorktreeBytes = { _ in .max } }
        let id = DesignID()
        _ = try await a.server.createDesign(Design(id: id, name: "Checkout funnel", createdAt: 1_000))
        let board = FleetDesignsTests.board
        _ = try await a.server.writeDesignBoard(id, path: board, source: DesignTests.board(root: FleetDesignsTests.card))
        _ = try await a.server.updateDesignIndex(id, patch: .object(["boards": .object([board.rawValue: .object([
            "x": .number(0), "y": .number(0), "w": .number(390), "h": .number(844), "title": .string("A · Funnel first"),
        ])])]))
        // Pinned on this Mac at its own revision, as the composer's chip is: the other Mac takes it as it is there.
        let pinned = try await a.server.pinDesignReference(try #require(DesignReference(designID: id, board: board)))
        #expect(pinned.reference.revision != nil)

        let thread = FleetUserThread(spaceID: a.space.id, task: "Build the funnel.", host: "Mac mini", designReferences: [pinned.reference.string])
        let record = try #require(try await a.local.fleetAction(.sendThread(thread)).dispatch)
        #expect(record.targetHostName == "Mac mini")
        let running = try await b.runningThread(dispatch: thread.dispatchID, timeout: .seconds(90))
        let grant = try #require(b.server.state.agents.first { $0.id == running.id }?.designGrants.first)
        #expect(grant.designID == id && grant.board == board.rawValue)
        let folder = b.host.dir.appendingPathComponent("design-refs/\(running.id.rawValue)/\(try #require(grant.payload).uuidString.lowercased())")
        #expect(try String(contentsOf: folder.appendingPathComponent("A.source.dc.html"), encoding: .utf8) == DesignTests.board(root: FleetDesignsTests.card))
        #expect(a.sent().first?.state != .failed)
    }
}
