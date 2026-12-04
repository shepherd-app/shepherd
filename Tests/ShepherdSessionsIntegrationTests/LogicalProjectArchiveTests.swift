import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Archive and Unarchive (`setArchived`): Archive is the person's Pause plus the archived flag, Unarchive clears the flag and resumes.
@Suite("Logical project archive", .integrationTimeLimit)
struct LogicalProjectArchiveTests {
    private func value(_ result: LogicalProjectsResult) throws -> Project {
        guard case .project(let project) = result else { throw WireError("Expected a project") }
        return project
    }

    private func refusal(_ code: String, _ action: () async throws -> LogicalProjectsResult) async {
        do { _ = try await action(); Issue.record("Expected \(code)") }
        catch let error as LogicalProjectsError { #expect(error.code == code) }
        catch let error as RemoteHostClientError {
            guard case .rejected(let actual, _) = error else { Issue.record("Unexpected \(error)"); return }
            #expect(actual == code)
        } catch { Issue.record("Unexpected \(error)") }
    }

    @Test func archivePausesAndHidesRefusesAStaleRevisionAndUnarchiveResumes() async throws {
        let host = try ScratchServer()
        host.server.setProjectsEnabled(true)
        defer { host.stop() }
        let id = ProjectID()
        let created = try value(await host.server.logicalProjects(.create(projectID: id, name: "Release", goal: "")))
        #expect(!created.archived && !created.paused)

        let archived = try value(await host.server.logicalProjects(.setArchived(projectID: id, expectedRevision: created.revision, archived: true)))
        #expect(archived.archived && archived.paused && archived.pausedByPerson)
        #expect(archived.revision == created.revision + 1)
        #expect(try host.persisted().projects == [archived])

        // The revision it was sent against is spent: nothing changes.
        let before = try Data(contentsOf: host.stateURL)
        await refusal("stale_project") { try await host.server.logicalProjects(.setArchived(projectID: id, expectedRevision: created.revision, archived: false)) }
        #expect(try Data(contentsOf: host.stateURL) == before)

        // Resume alone never brings an archived Project back, and its messages are refused.
        await refusal("project_archived") { try await host.server.logicalProjects(.setPaused(projectID: id, expectedRevision: archived.revision, paused: false)) }
        #expect(host.server.state.projects == [archived])

        let restored = try value(await host.server.logicalProjects(.setArchived(projectID: id, expectedRevision: archived.revision, archived: false)))
        #expect(!restored.archived && !restored.paused && !restored.pausedByPerson)
        #expect(restored.revision == archived.revision + 1)
        #expect(try host.persisted().projects == [restored])
        #expect(await host.server.listSessions().isEmpty)
    }

    @Test func archiveIsOfferedOnlyWhereTheHostServesIt() async throws {
        let remote = try RemoteHost()
        remote.server.setProjectsEnabled(true)
        defer { remote.stop() }
        let client = try await remote.typed()
        defer { client.disconnect() }
        #expect(client.capabilities.contains(RemoteProtocol.logicalProjectArchiveCapability))
        let id = ProjectID()
        let created = try value(await client.logicalProjects(.create(projectID: id, name: "Shared", goal: "")))
        let archived = try value(await client.logicalProjects(.setArchived(projectID: id, expectedRevision: created.revision, archived: true)))
        #expect(archived.archived && archived.paused)
        let pushed = remote.server.state.projects.first { $0.id == id }
        #expect(pushed == archived)
    }

    @Test func aHostWithoutTheCapabilityRefusesAndTheClientDoesNotSend() async throws {
        let remote = try RemoteHost()
        remote.server.setProjectsEnabled(true)
        defer { remote.stop() }
        remote.server.advertisedCapabilities.removeAll { $0 == RemoteProtocol.logicalProjectArchiveCapability }
        let client = try await remote.typed()
        defer { client.disconnect() }
        let request = LogicalProjectsRequest.setArchived(projectID: ProjectID(), expectedRevision: 1, archived: true)
        await refusal("update_required") { try await client.logicalProjects(request) }
        let raw = try await remote.raw()
        try raw.send(.logicalProjects(id: 12, request: request))
        guard case .error(_, let code, _) = try await raw.next() else { Issue.record("Expected a capability refusal"); return }
        #expect(code == "unsupported")
    }
}
