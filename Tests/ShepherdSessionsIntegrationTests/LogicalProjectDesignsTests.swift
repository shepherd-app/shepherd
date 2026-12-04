import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A Project's linked designs and design system (`designs`, `setDesigns`), and a design handed to a worker with `project_assign`.
@Suite("Logical project designs", .integrationTimeLimit)
struct LogicalProjectDesignsTests {
    private func project(_ result: LogicalProjectsResult) throws -> Project {
        guard case .project(let project) = result else { throw WireError("Expected a project") }
        return project
    }

    private func designs(_ result: LogicalProjectsResult) throws -> LogicalProjectDesigns {
        guard case .designs(let designs) = result else { throw WireError("Expected designs") }
        return designs
    }

    private func refusal(_ code: String, _ action: () async throws -> Any) async {
        do { _ = try await action(); Issue.record("Expected \(code)") }
        catch let error as LogicalProjectsError { #expect(error.code == code) }
        catch let error as RemoteHostClientError {
            guard case .rejected(let actual, _) = error else { Issue.record("Unexpected \(error)"); return }
            #expect(actual == code)
        } catch { Issue.record("Unexpected \(error)") }
    }

    @Test func linkingDesignsKeepsLinkTimesRefusesUnknownOnesAndDropsADeletedDesign() async throws {
        let host = try ScratchServer()
        host.server.setProjectsEnabled(true)
        defer { host.stop() }
        let widget = Design(name: "Checkout widget", createdAt: 1_000), storefront = Design(name: "Partner storefront", createdAt: 2_000)
        _ = try await host.server.createDesign(widget)
        _ = try await host.server.createDesign(storefront)
        let id = ProjectID()
        let created = try project(await host.server.logicalProjects(.create(projectID: id, name: "Acme Pay", goal: "")))
        #expect(created.linkedDesigns.isEmpty && created.designSystem == nil)

        let offered = try designs(await host.server.logicalProjects(.designs(projectID: id)))
        #expect(offered.linked.isEmpty)
        #expect(Set(offered.candidates.map(\.id)) == [widget.id, storefront.id])
        #expect(offered.revision == created.revision)

        let linked = try project(await host.server.logicalProjects(.setDesigns(projectID: id, expectedRevision: created.revision,
                                                                                 designIDs: [widget.id], designSystem: nil)))
        #expect(linked.linkedDesigns.map(\.designID) == [widget.id])
        #expect(try host.persisted().projects == [linked])
        let firstLink = try #require(linked.linkedDesigns.first?.linkedAt)

        // A second submit keeps the first design's link time and adds the other after it.
        let both = try project(await host.server.logicalProjects(.setDesigns(projectID: id, expectedRevision: linked.revision,
                                                                               designIDs: [widget.id, storefront.id], designSystem: nil)))
        #expect(both.linkedDesigns.map(\.designID) == [widget.id, storefront.id])
        #expect(both.linkedDesigns.first?.linkedAt == firstLink)

        // A stale revision, an unknown design, an unknown or malformed system: nothing changes.
        let before = try Data(contentsOf: host.stateURL)
        await refusal("stale_project") { try await host.server.logicalProjects(.setDesigns(projectID: id, expectedRevision: linked.revision, designIDs: [], designSystem: nil)) }
        await refusal("no_such_design") { try await host.server.logicalProjects(.setDesigns(projectID: id, expectedRevision: both.revision, designIDs: [DesignID()], designSystem: nil)) }
        await refusal("no_such_design_system") { try await host.server.logicalProjects(.setDesigns(projectID: id, expectedRevision: both.revision, designIDs: [], designSystem: "nowhere")) }
        await refusal("no_such_design_system") { try await host.server.logicalProjects(.setDesigns(projectID: id, expectedRevision: both.revision, designIDs: [], designSystem: "../etc")) }
        #expect(try Data(contentsOf: host.stateURL) == before)

        // A design deleted later stays listed as unavailable, so the person sees why it left.
        _ = try await host.server.deleteDesign(storefront.id, undoable: false)
        let after = try designs(await host.server.logicalProjects(.designs(projectID: id)))
        #expect(after.linked.map(\.available) == [true, false])
        #expect(!after.candidates.contains { $0.id == storefront.id })
    }

    @Test func aDesignSystemOnTheHostIsKeptAndCleared() async throws {
        let host = try ScratchServer()
        host.server.setProjectsEnabled(true)
        defer { host.stop() }
        host.server.designSystems.register(.init(info: DesignSystemInfo(namespace: "acme-web", title: "Acme web", createdAt: 0),
                                                 files: ["tokens.css": Data(":root{}".utf8)]))
        let system = "acme-web"
        #expect(await host.server.designSystemSummaries().contains { $0.namespace == system })
        let id = ProjectID()
        let created = try project(await host.server.logicalProjects(.create(projectID: id, name: "Acme Pay", goal: "")))
        let chosen = try project(await host.server.logicalProjects(.setDesigns(projectID: id, expectedRevision: created.revision, designIDs: [], designSystem: system)))
        #expect(chosen.designSystem == system)
        #expect(try designs(await host.server.logicalProjects(.designs(projectID: id))).designSystem == system)
        let cleared = try project(await host.server.logicalProjects(.setDesigns(projectID: id, expectedRevision: chosen.revision, designIDs: [], designSystem: nil)))
        #expect(cleared.designSystem == nil)
        #expect(try host.persisted().projects == [cleared])
    }

    @Test func aRemoteClientLinksOnlyWhereTheHostServesDesigns() async throws {
        let remote = try RemoteHost()
        remote.server.setProjectsEnabled(true)
        defer { remote.stop() }
        remote.server.setDesignsServed(true)
        let design = Design(name: "Checkout widget", createdAt: 1_000)
        _ = try await remote.server.createDesign(design)
        let client = try await remote.typed()
        defer { client.disconnect() }
        try await eventually("the host offers Project designs") { client.capabilities.contains(RemoteProtocol.logicalProjectDesignsCapability) }
        let id = ProjectID()
        let created = try project(await client.logicalProjects(.create(projectID: id, name: "Shared", goal: "")))
        let linked = try project(await client.logicalProjects(.setDesigns(projectID: id, expectedRevision: created.revision, designIDs: [design.id], designSystem: nil)))
        #expect(linked.linkedDesigns.map(\.designID) == [design.id])
        #expect(try designs(await client.logicalProjects(.designs(projectID: id))).linked.map(\.name) == ["Checkout widget"])

        // With the Design tool off the host stops offering it: the client refuses to send, and a raw send is refused.
        remote.server.setDesignsServed(false)
        try await eventually("the host withdraws Project designs") { !client.capabilities.contains(RemoteProtocol.logicalProjectDesignsCapability) }
        await refusal("update_required") { try await client.logicalProjects(.designs(projectID: id)) }
        let raw = try await remote.raw()
        try raw.send(.logicalProjects(id: 12, request: .designs(projectID: id)))
        guard case .error(_, let code, _) = try await raw.next() else { Issue.record("Expected a capability refusal"); return }
        #expect(code == "unsupported")
    }

    @Test func aWorkerHandedALinkedDesignIsToldItsIDAndNameAndOnlyLinkedOnesAreAccepted() async throws {
        let rig = try ProjectRuntimeTests.Rig(); defer { rig.stop() }
        let created = try await rig.create(), space = try #require(created.linkedSpaces.first?.spaceID)
        let widget = Design(name: "Checkout widget", createdAt: 1_000), other = Design(name: "Admin dashboard", createdAt: 2_000)
        _ = try await rig.host.server.createDesign(widget)
        _ = try await rig.host.server.createDesign(other)
        let current = try #require(rig.host.server.state.projects.first { $0.id == created.id })
        _ = try await rig.host.server.logicalProjects(.setDesigns(projectID: created.id, expectedRevision: current.revision, designIDs: [widget.id], designSystem: nil))

        await refusal("design_not_linked") {
            try await rig.perform(created.id, .assign(operationID: UUID(), spaceID: space, title: "Build", prompt: "hello", designIDs: [other.id]))
        }
        let assigned = try await rig.perform(created.id, .assign(operationID: UUID(), spaceID: space, title: "Build the widget", prompt: "hello", designIDs: [widget.id]))
        #expect(assigned.tasks.first?.designIDs == [widget.id])
        try await eventually("worker prompt") { rig.agents.current.values.contains { $0.agent.coordinatorFor == nil && $0.stdin("prompt").count == 1 } }
        let worker = try #require(rig.agents.current.values.first { $0.agent.coordinatorFor == nil })
        let sent = try #require(worker.stdin("prompt").first?["message"] as? String)
        #expect(sent.hasPrefix("hello"))
        #expect(sent.contains("[Designs from the Project]"))
        #expect(sent.contains("designID \(widget.id.rawValue): \"Checkout widget\""))
        #expect(!sent.contains(other.id.rawValue))
    }
}
