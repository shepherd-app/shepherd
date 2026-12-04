import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol

enum LogicalProjectsSamples {
    static let id = ProjectID(rawValue: "11111111-1111-4111-8111-111111111111")
    static let memory = ProjectMemoryID(rawValue: "22222222-2222-4222-8222-222222222222")
    static let space = SpaceID(rawValue: "33333333-3333-4333-8333-333333333333")
    private static let host = ProjectHostReference.remote(
        hostID: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!,
        bindingID: UUID(uuidString: "55555555-5555-4555-8555-555555555555")!)
    private static let requests: [LogicalProjectsRequest] = [
        .list, .get(projectID: id), .files(projectID: id, path: ""), .read(projectID: id, path: "reports/result.txt"), .create(projectID: id, name: "Project", goal: "Goal", linkedSpaceIDs: [space]),
        .edit(projectID: id, expectedRevision: 4, name: "Renamed", goal: "New goal"),
        .settings(projectID: id, expectedRevision: 4, settings: .init(conversationModel: "provider/a", threadModel: "provider/b", canRequestSpaceLinks: false)),
        .setPaused(projectID: id, expectedRevision: 4, paused: true),
        .setArchived(projectID: id, expectedRevision: 4, archived: true),
        .setArchived(projectID: id, expectedRevision: 4, archived: false),
        .addMemory(projectID: id, expectedRevision: 4, memoryID: memory, text: "Fact", source: "user"),
        .forgetMemory(projectID: id, expectedRevision: 4, memoryID: memory),
        .linkSpace(projectID: id, expectedRevision: 4, spaceID: space),
        .unlinkSpace(projectID: id, expectedRevision: 4, spaceID: space),
        .linkSpace(projectID: id, expectedRevision: 4, spaceID: space, host: host),
        .unlinkSpace(projectID: id, expectedRevision: 4, spaceID: space, host: host),
        .delete(projectID: id, expectedRevision: 4),
        .designs(projectID: id),
        .setDesigns(projectID: id, expectedRevision: 4, designIDs: [design], designSystem: "acme-web"),
        .setDesigns(projectID: id, expectedRevision: 4, designIDs: [], designSystem: nil),
    ]
    static let design = DesignID(rawValue: "66666666-6666-4666-8666-666666666666")

    private static let project: Project = {
        var project = Project(id: id, name: "Project")
        project.ownerID = Wire.projectKey.ownerID
        return project
    }()
    private static let results: [LogicalProjectsResult] = [
        .projects([project]),
        .project(project), .deleted(projectID: id),
        .files(.init(projectID: id, path: "reports", entries: [.init(name: "a.txt", relativePath: "reports/a.txt", kind: .file, size: 7, modifiedAt: 1000)], truncated: true)),
        .file(.init(projectID: id, relativePath: "a.txt", mimeType: "text/plain; charset=utf-8", data: Data("hello".utf8))),
        .designs(.init(projectID: id, revision: 4, designSystem: "acme-web",
                       linked: [.init(id: design, name: "Checkout widget", boardCount: 3, systemNamespace: "acme-web", lastActiveAt: 1000),
                                .init(id: DesignID(rawValue: "77777777-7777-4777-8777-777777777777"), name: "Deleted design", lastActiveAt: 900, available: false)],
                       candidates: [.init(id: design, name: "Checkout widget", lastActiveAt: 1000)],
                       systems: [.init(namespace: "acme-web", title: "Acme web", colors: 14, components: 9)])),
    ]

    static let wireRequests = requests.map { RemoteRequest.logicalProjects(id: 19, request: $0) }
        + ProjectAutomationWireTests.wireRequests
    static let wireReplies = results.map { RemoteReply.logicalProjects(id: 19, result: $0) }
}

@Suite("Logical projects wire")
struct LogicalProjectsWireTests {
    typealias S = LogicalProjectsSamples

    @Test func oldSpaceAndAssignmentRequestsRemainOwnerLocal() throws {
        let link = Data("{\"linkSpace\":{\"projectID\":\"\(S.id)\",\"expectedRevision\":4,\"spaceID\":\"\(S.space)\"}}".utf8)
        #expect(try JSONDecoder().decode(LogicalProjectsRequest.self, from: link) == .linkSpace(projectID: S.id, expectedRevision: 4, spaceID: S.space))
        let op = UUID()
        let assign = Data("{\"assign\":{\"operationID\":\"\(op)\",\"spaceID\":\"\(S.space)\",\"title\":\"Task\",\"prompt\":\"Work\"}}".utf8)
        #expect(try JSONDecoder().decode(ProjectRuntimeRequest.self, from: assign) == .assign(operationID: op, spaceID: S.space, title: "Task", prompt: "Work"))
        let remote = ProjectRuntimeRequest.assign(operationID: op, spaceID: S.space, title: "Task", prompt: "Work", host: .remote(hostID: UUID(), bindingID: UUID()))
        #expect(try Wire.roundTrip(remote) == remote)
        let designed = ProjectRuntimeRequest.assign(operationID: op, spaceID: S.space, title: "Task", prompt: "Work", designIDs: [S.design])
        #expect(try Wire.roundTrip(designed) == designed)
    }

    /// A worker's first message shows the coordinator's words; the owner's design block after them is drawn as cards.
    @Test func theHandoffBlockLeavesTheCoordinatorsWords() {
        let sent = "Build the widget.\n\n" + ProjectDesignHandoff.marker + "\n- designID x: \"Checkout widget\""
        #expect(ProjectDesignHandoff.prose(sent) == "Build the widget.")
        #expect(ProjectDesignHandoff.prose("Mention " + ProjectDesignHandoff.marker + " inline") == "Mention " + ProjectDesignHandoff.marker + " inline")
    }

    /// A Project without designs writes exactly as before the keys existed; one with them reads back whole, and older state reads none.
    @Test func linkedDesignsAndTheDesignSystemAreSavedOnlyWhenSet() throws {
        var project = Project(id: S.id, name: "Project")
        let plain = String(decoding: try JSONEncoder().encode(project), as: UTF8.self)
        #expect(!plain.contains("linkedDesigns") && !plain.contains("designSystem"))
        project.linkedDesigns = [ProjectDesignLink(designID: S.design, linkedAt: 1000)]
        project.designSystem = "acme-web"
        let decoded = try Wire.roundTrip(project)
        #expect(decoded.linkedDesigns == project.linkedDesigns && decoded.designSystem == "acme-web")
        try decoded.validate()
        project.designSystem = "../etc"
        #expect(throws: ProjectValidationError.self) { try project.validate() }
        project.designSystem = nil
        project.linkedDesigns += project.linkedDesigns
        #expect(throws: ProjectValidationError.self) { try project.validate() }
    }

    @Test(arguments: S.wireRequests)
    func everyRequestRoundTripsAndPreservesItsFence(_ wire: RemoteRequest) throws {
        #expect(try Wire.roundTrip(wire) == wire)
        #expect(try Wire.object(wire)["type"] as? String == "logicalProjects")
        guard case .logicalProjects(_, let request) = wire else {
            Issue.record("Expected a logicalProjects request")
            return
        }
        switch request {
        case .list: #expect(request.projectID == nil)
        case .get, .create, .files, .read, .designs: #expect(request.projectID == S.id && request.expectedRevision == nil)
        case .automation: #expect(request.projectID == S.id && request.expectedRevision == 7)
        default: #expect(request.projectID == S.id && request.expectedRevision == 4)
        }
    }

    @Test func oldArtifactEntryWithoutProvenanceDefaultsToNil() throws {
        let entry = try JSONDecoder().decode(LogicalProjectFileEntry.self, from: Data(#"{"name":"a","relativePath":"a","kind":"file","size":1,"modifiedAt":1000}"#.utf8))
        #expect(entry.taskID == nil)
    }

    @Test(arguments: S.wireReplies)
    func everyReplyRoundTrips(_ reply: RemoteReply) throws {
        #expect(try Wire.roundTrip(reply) == reply)
    }
}
