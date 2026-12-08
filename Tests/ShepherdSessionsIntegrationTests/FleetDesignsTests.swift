import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestKit
import ShepherdTestSupport

/// A design made on one Mac, seen by an agent on another Mac of the same fleet (`fleet.designs.v1`), between two
/// real scratch hosts paired over loopback: the agent lists it, reads its canvas, boards and design system, and a
/// piece of it sent to a thread there is copied from the Mac that holds it. Every request goes over the fleet's
/// link, in whichever direction the two Macs opened it.
@Suite("Fleet: another Mac's designs", .mainActorExclusive)
@MainActor
struct FleetDesignsTests {
    typealias D = FleetDispatchTests

    static let board = DesignPath("A.dc.html")!
    static let card = #"<div data-el="Checkout funnel" style="width: 390px; height: 844px; padding: var(--space-4)"><h2>Checkout funnel</h2><button style="background: var(--accent); border-radius: 8px">Pay now</button></div>"#
    static let tokens: JSONValue = .object([
        "format": .string("shepherd-tokens/1"), "name": .string("acme-web"), "namespace": .string("acme-web"),
        "colors": .array([.object(["name": .string("--accent"), "value": .string("#4f46e5")])]),
        "spacing": .array([.object(["name": .string("--space-4"), "px": .number(16)])]),
    ])

    /// A design with board A on its canvas, drawn in its own acme-web system, on `mac`.
    static func design(on mac: D.Mac, name: String = "Checkout funnel") async throws -> DesignID {
        let id = DesignID()
        _ = try await mac.server.createDesign(Design(id: id, name: name, createdAt: 1_000))
        _ = try await mac.server.writeDesignBoard(id, path: board, source: DesignTests.board(root: card))
        _ = try await mac.server.updateDesignIndex(id, patch: .object(["boards": .object([board.rawValue: .object([
            "x": .number(0), "y": .number(0), "w": .number(390), "h": .number(844), "title": .string("A · Funnel first"),
        ])])]))
        _ = try await mac.server.writeDesignSystem(DesignSystemWrite(namespace: "acme-web", tokens: tokens, install: true), for: id)
        return id
    }

    /// Two paired Macs with the Design tool on, and an ordinary thread on the second.
    static func macs(owner prepare: (@Sendable (SessionServer) async -> Void)? = nil) async throws -> (owner: D.Mac, other: D.Mac) {
        try StubPi.installAsEngine()
        let origin = try D.makeOrigin()
        let owner = try await D.Mac("MacBook Pro", origin: origin, prepare: prepare)
        let other = try await D.Mac("Mac mini", origin: origin)
        try await owner.pair(with: other)
        try await D.waitForReports(owner, other)
        owner.server.setDesignsServed(true)
        other.server.setDesignsServed(true)
        return (owner, other)
    }

    /// An ordinary thread on `mac` and its extension connection, as the design tools speak over it.
    static func thread(on mac: D.Mac) async throws -> (agent: Agent, client: ExtensionClient) {
        let (agent, tab) = Fixture.agent(in: mac.space, name: "Implement checkout")
        try await mac.server.addAgent(agent, withTab: tab)
        return (agent, try ExtensionClient(path: mac.host.socketPath))
    }

    static func call(_ client: ExtensionClient, _ message: ExtensionMessage, timeout: Duration = .seconds(30)) async throws -> ExtensionReply {
        try client.send(message)
        let reader = Unchecked(value: client)
        return try await blocking { try reader.value.readReply(timeout: timeout) }
    }

    // MARK: The design tools

    /// Each Mac reads the other's: one of the two reads goes over the connection the asking Mac opened, the other back
    /// over the connection the other Mac opened (`fleetPeerCall`).
    @Test func anAgentListsAndReadsAnotherMacsDesignAndItsSystemEitherWay() async throws {
        let (owner, other) = try await Self.macs()
        defer { owner.stop(); other.stop() }
        let ownerID = try await owner.hostID()
        for (holder, reader, holderID) in [(owner, other, ownerID), (other, owner, try await other.hostID())] {
            let designID = try await Self.design(on: holder, name: "Checkout on \(holder.name)")
            let (agent, client) = try await Self.thread(on: reader)

            guard case .designList(_, let here, let elsewhere?) = try await Self.call(client, .designList(id: 1, agentID: agent.id)) else {
                Issue.record("\(reader.name) listed no other Mac's designs"); return
            }
            #expect(!here.contains { $0.id == designID }, "the design stays on \(holder.name)")
            #expect(elsewhere.designs.map(\.id) == [designID])
            #expect(elsewhere.designs.first?.mac == holder.name && elsewhere.designs.first?.macID == holderID)
            #expect(elsewhere.designs.first?.name == "Checkout on \(holder.name)" && elsewhere.notes.isEmpty)

            guard case .design(2, let snapshot) = try await Self.call(client, .designRead(id: 2, agentID: agent.id, designID: designID, path: nil)) else {
                Issue.record("\(reader.name) read no canvas"); return
            }
            #expect(snapshot.index.boards[Self.board]?.title == "A · Funnel first")
            #expect(snapshot.revision == (try await holder.server.designSnapshot(designID)).revision)
            guard case .designBoard(3, let board) = try await Self.call(client, .designRead(id: 3, agentID: agent.id, designID: designID, path: "A.dc.html")) else {
                Issue.record("\(reader.name) read no board"); return
            }
            #expect(board.source == DesignTests.board(root: Self.card))

            guard case .designSystems(4, let listing) = try await Self.call(client, .designSystemRead(id: 4, agentID: agent.id, designID: designID, namespace: nil)) else {
                Issue.record("\(reader.name) read no systems"); return
            }
            #expect(listing.installed.map(\.namespace) == ["acme-web"])
            guard case .designSystem(5, let system) = try await Self.call(client, .designSystemRead(id: 5, agentID: agent.id, designID: designID, namespace: "acme-web")) else {
                Issue.record("\(reader.name) read no system"); return
            }
            #expect(system.tokens?.colors.map(\.name) == ["--accent"])

            // Read only from here: the design on the other Mac is never changed.
            let write = try await Self.call(client, .designWriteBoard(id: 6, agentID: agent.id, designID: designID, path: "B.dc.html",
                                                                      source: DesignTests.board(), baseRevision: snapshot.revision))
            guard case .error(6, "not_your_design", let message) = write else { Issue.record("a write reached another Mac: \(write)"); return }
            #expect(message.contains("read only"))
            #expect(try await holder.server.designSnapshot(designID).index.boards.count == 1)
        }
    }

    /// What a thread on one Mac makes with design_create and system_create, an agent on the other Mac lists with its
    /// system and reads.
    @Test func aDesignAndSystemAThreadMadeOnOneMacAreReadOnTheOther() async throws {
        let (owner, other) = try await Self.macs()
        defer { owner.stop(); other.stop() }
        let (maker, making) = try await Self.thread(on: owner)
        let tokens: JSONValue = .object([
            "format": .string("shepherd-tokens/1"), "name": .string("Acme iOS"), "namespace": .string("acme-ios"),
            "colors": .array([.object(["name": .string("--tint"), "value": .string("#0a84ff")])]),
        ])
        guard case .designSystemWritten(1, _) = try await Self.call(making, .designSystemCreate(id: 1, agentID: maker.id,
                                                                    system: DesignSystemWrite(namespace: "acme-ios", tokens: tokens))) else {
            Issue.record("no system made"); return
        }
        guard case .design(2, let made) = try await Self.call(making, .designCreate(id: 2, agentID: maker.id, name: "Onboarding", systemNamespace: "acme-ios")) else {
            Issue.record("no design made"); return
        }

        let (agent, client) = try await Self.thread(on: other)
        guard case .designList(_, _, let elsewhere?) = try await Self.call(client, .designList(id: 3, agentID: agent.id)) else {
            Issue.record("no listing"); return
        }
        let listed = try #require(elsewhere.designs.first { $0.id == made.designID })
        #expect(listed.name == "Onboarding" && listed.system == "acme-ios" && listed.mac == "MacBook Pro")
        guard case .designSystem(4, let system) = try await Self.call(client, .designSystemRead(id: 4, agentID: agent.id, designID: made.designID, namespace: "acme-ios")) else {
            Issue.record("no system read"); return
        }
        #expect(system.tokens?.colors.map(\.name) == ["--tint"])
    }

    /// A Mac on a Shepherd from before this is named in the listing at once, and a read of its design says to update it;
    /// nothing waits for an answer that will never come.
    @Test func anOlderMacIsNamedRatherThanWaitedOn() async throws {
        let (owner, other) = try await Self.macs(owner: { server in
            server.advertisedCapabilities = RemoteProtocol.capabilities.filter { $0 != RemoteProtocol.fleetDesignsCapability }
        })
        defer { owner.stop(); other.stop() }
        let designID = try await Self.design(on: owner)
        let (agent, client) = try await Self.thread(on: other)
        let started = ContinuousClock.now
        guard case .designList(_, _, let elsewhere?) = try await Self.call(client, .designList(id: 1, agentID: agent.id)) else {
            Issue.record("no listing"); return
        }
        #expect(ContinuousClock.now - started < .seconds(5), "never the request's timeout")
        #expect(elsewhere.designs.isEmpty)
        #expect(elsewhere.notes == ["MacBook Pro's designs aren't listed: Update Shepherd on that Mac to read its designs from here."])
        let read = try await Self.call(client, .designRead(id: 2, agentID: agent.id, designID: designID, path: nil))
        guard case .error(2, "not_your_design", _) = read else { Issue.record("read an older Mac's design: \(read)"); return }
    }

    // MARK: A piece sent with a message

    /// Stands in for the holder's app, which draws a copy: each board's picture and page name its source.
    static func drawing(_ server: SessionServer) {
        server.onDesignReferenceCapture = { request, respond in
            var captured = DesignReferenceCaptured(boards: [])
            do {
                for board in request.boards {
                    let picture = Data("PNG \(board.path.rawValue) \(board.source.utf8.count)".utf8)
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

    /// A client sends a thread on one Mac a board of a design on the other (named by that Mac's fleet id, or as `local`
    /// on a Mac that doesn't hold it): the thread's host copies it from the Mac that holds it, keeps it as its own copy,
    /// and the agent reads it with design_get.
    @Test func aPieceOfAnotherMacsDesignSentToAThreadIsCopiedFromThatMac() async throws {
        let (owner, other) = try await Self.macs()
        defer { owner.stop(); other.stop() }
        Self.drawing(owner.server)
        let ownerID = try await owner.hostID()
        let designID = try await Self.design(on: owner)
        let revision = try await owner.server.designSnapshot(designID).revision
        let pi = try await PiAgent.launch(on: other.host)
        let ready = try await pi.ready()

        for (index, named) in [DesignReferenceHost.remote(ownerID), .local].enumerated() {
            var reference = try #require(DesignReference(designID: designID, board: Self.board))
            reference.host = named
            // Pinned where it is, as a composer chip is before it goes: a pasted `local` reference as the app pins it in a
            // host's thread, over the host's socket.
            let pinned: PreparedDesignReference
            if named == .local {
                guard case .referencePinned(let pin) = try await other.local.design(.pinReference(reference)) else {
                    Issue.record("no pin"); return
                }
                pinned = PreparedDesignReference(pin: pin, host: nil)
            } else {
                pinned = try await other.server.pinDesignReference(reference)
            }
            #expect(pinned.design == "Checkout funnel" && pinned.boardTitle == "A · Funnel first" && pinned.reference.revision == revision)
            #expect(pinned.reference.host == named)
            let snapshot = try await pi.snapshot()
            let result = try await other.local.nativeThread(agentID: pi.agent.id, request: .send(
                expectedSessionID: ready.piSessionID, generation: snapshot.generation, operationID: UUID(),
                text: "Build the funnel.", delivery: .followUp, designReferences: [DesignReferenceRecord(pinned.reference)]))
            guard case .accepted = result else { Issue.record("the send was refused: \(result)"); return }

            try await D.wait("pi to read the message with its reference") {
                pi.stdin("prompt").compactMap { $0["message"] as? String }.compactMap(DesignReferenceFence.parse).count == index + 1
            }
            let prompt = try #require(pi.stdin("prompt").compactMap { $0["message"] as? String }.last)
            let record = try #require(DesignReferenceFence.parse(prompt)?.records.first)
            let sent = try #require(DesignReference(string: record.ref))
            #expect(sent.host == .remote(ownerID) && sent.designID == designID && sent.revision == revision, "named as the Mac that holds it")
            #expect(record.design == "Checkout funnel" && record.boardTitle == "A · Funnel first" && record.revision == revision)
            let grant = try #require(other.server.state.agents.first { $0.id == pi.agent.id }?.designGrants.last)
            #expect(grant.fleetHost == ownerID && grant.designID == designID)

            // The copy is this Mac's: its files are here, under this thread.
            let folder = other.host.dir.appendingPathComponent("design-refs/\(pi.agent.id.rawValue)/\(try #require(grant.payload).uuidString.lowercased())")
            let source = try String(contentsOf: folder.appendingPathComponent("A.source.dc.html"), encoding: .utf8)
            #expect(source == DesignTests.board(root: Self.card))
            let client = try ExtensionClient(path: other.host.socketPath)
            guard case .designReference(7, let answer) = try await Self.call(client, .designGet(id: 7, agentID: pi.agent.id, reference: record.ref, what: "image")) else {
                Issue.record("design_get read no copy"); return
            }
            let picture = try #require(answer.image)
            #expect(picture.hasPrefix(folder.path))
            #expect(try String(contentsOfFile: picture, encoding: .utf8) == "PNG A.dc.html \(DesignTests.board(root: Self.card).utf8.count)")
            guard case .designReference(8, let summary) = try await Self.call(client, .designGet(id: 8, agentID: pi.agent.id, reference: record.ref, what: "summary")) else {
                Issue.record("design_get read no summary"); return
            }
            #expect(summary.text.contains("Checkout funnel"))
        }
        // The Mac that made each copy lets it go once this one holds it.
        let kept = owner.host.dir.appendingPathComponent("design-refs/\(SessionServer.fleetCopyHolder(try await other.hostID()).rawValue)")
        try await D.wait("the holder to let its copies go") {
            ((try? FileManager.default.contentsOfDirectory(atPath: kept.path)) ?? []).isEmpty
        }
    }
}
