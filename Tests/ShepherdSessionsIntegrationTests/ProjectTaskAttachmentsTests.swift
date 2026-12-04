import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// The coordinator forwards the person's conversation images to a worker by id (`project_assign`/`project_follow_up` attachments):
/// the owner validates them against this Project, keeps the references on the task, and sends the bytes with the worker's turn.
@Suite("Project task image attachments", .integrationTimeLimit)
struct ProjectTaskAttachmentsTests {
    typealias Rig = ProjectRuntimeTests.Rig
    static let png = ProjectMessageImagesTests.png
    static let image = ProjectMessageImagesTests.image

    private func worker(_ rig: Rig, _ task: ProjectTaskID) async throws -> PiAgent {
        try await eventually("worker launched") {
            guard let id = rig.host.server.state.projects.first?.tasks.first(where: { $0.id == task })?.workerAgentID else { return false }
            return rig.agents.current[id] != nil
        }
        let id = try #require(rig.host.server.state.projects.first?.tasks.first(where: { $0.id == task })?.workerAgentID)
        return try #require(rig.agents.current[id])
    }

    private func assertImage(_ prompt: [String: Any], text: String) throws {
        #expect(prompt["message"] as? String == text)
        let images = try #require(prompt["images"] as? [[String: Any]])
        #expect(images.count == 1)
        #expect(images.first?["mimeType"] as? String == "image/png")
        #expect(images.first?["data"] as? String == Self.png.base64EncodedString())
    }

    /// A paused Project with one person's image: nothing launches, so admission alone is under test.
    private func pausedWithImage(_ rig: Rig) async throws -> (Project, SpaceID, UUID) {
        let p = try await rig.create(), space = try #require(p.linkedSpaces.first?.spaceID), message = UUID()
        try await pauseByPerson(rig, p.id)
        _ = try await rig.perform(p.id, .message(operationID: message, text: "Make it look like this", images: [Self.image]))
        return (p, space, LogicalProjectDirectory.inputID(operation: message, index: 0))
    }

    /// The person's Pause: their messages wait for Resume instead of restarting the Project.
    private func pauseByPerson(_ rig: Rig, _ id: ProjectID) async throws {
        let revision = try #require(rig.host.server.state.projects.first { $0.id == id }?.revision)
        _ = try await rig.host.server.projectRuntime(id, expectedRevision: revision, request: .pause, byPerson: true)
        try await eventually("pause acknowledged") { rig.host.server.state.projects.first { $0.id == id }?.interruptPending == false }
    }

    private func refusal(_ code: String, _ body: () async throws -> Void) async {
        do { try await body(); Issue.record("Expected \(code)") }
        catch let error as LogicalProjectsError { #expect(error.code == code, "\(error)") }
        catch { Issue.record("Unexpected \(error)") }
    }

    @Test func coordinatorReadsImageIDsAndTheWorkerTurnCarriesTheirBytesExactlyOnce() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let p = try await rig.create(), space = try #require(p.linkedSpaces.first?.spaceID), message = UUID()
        _ = try await rig.perform(p.id, .message(operationID: message, text: "Polish to match", images: [Self.image]))
        try await eventually("person's image delivered") { rig.host.server.state.projects.first?.messages.first?.phase == .delivered }
        let coordinator = try #require(rig.host.server.state.projects.first?.coordinatorAgentID)

        let read = try await rig.host.server.projectTool(agentID: coordinator, projectID: p.id, expectedRevision: 0, request: .read)
        let attachment = try #require(read.attachments?.first)
        #expect(read.attachments?.count == 1)
        #expect(attachment.id == LogicalProjectDirectory.inputID(operation: message, index: 0) && attachment.messageID == message)
        #expect(attachment.byteCount == Self.png.count && attachment.mimeType == "image/png")
        #expect(!String(decoding: try JSONEncoder().encode(read), as: UTF8.self).contains("tiny.png"), "file names stay out of tool output")

        let assign = ProjectRuntimeRequest.assign(operationID: UUID(), spaceID: space, title: "Polish", prompt: "Match the screenshot",
                                                  attachments: [attachment.id])
        let assigned = try await rig.host.server.projectTool(agentID: coordinator, projectID: p.id, expectedRevision: read.revision, request: assign)
        let task = try #require(assigned.tasks.first { $0.operationID == assign.operationID })
        #expect(task.attachments?.map(\.id) == [attachment.id] && task.attachments?.first?.name == nil)
        let pi = try await worker(rig, task.id)
        try assertImage(await pi.waitForStdin("prompt"), text: "Match the screenshot")
        try await eventually("worker turn settled") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }

        // The owner keeps the reference (with its name), never the bytes.
        #expect(rig.host.server.state.projects.first?.tasks.first?.attachments?.first?.name == "tiny.png")
        #expect(!String(decoding: try Data(contentsOf: rig.host.stateURL), as: UTF8.self).contains(Self.png.base64EncodedString()))
        // A retry of the same call is a receipt, not a second send; the same identity cannot change its images.
        _ = try await rig.host.server.projectTool(agentID: coordinator, projectID: p.id, expectedRevision: read.revision, request: assign)
        #expect(pi.stdin("prompt").count == 1 && rig.host.server.state.projects.first?.tasks.count == 1)
        do {
            _ = try await rig.host.server.projectTool(agentID: coordinator, projectID: p.id, expectedRevision: read.revision,
                request: .assign(operationID: assign.operationID!, spaceID: space, title: "Polish", prompt: "Match the screenshot"))
            Issue.record("Expected a payload conflict")
        } catch let error as LogicalProjectsError { #expect(["execution_conflict", "operation_conflict"].contains(error.code)) }
        #expect(pi.stdin("prompt").count == 1)

        // A worker reads no attachments: the list is the coordinator's.
        let workerRead = try await rig.host.server.projectTool(agentID: task.workerAgentID, projectID: p.id, expectedRevision: 0, request: .read)
        #expect(workerRead.attachments == nil)
    }

    @Test func followUpsCarryOnlyTheirOwnAttachmentsAndEarlierActivationsKeepTheirs() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let (p, space, image) = try await pausedWithImage(rig)
        let first = UUID()
        _ = try await rig.perform(p.id, .assign(operationID: first, spaceID: space, title: "Polish", prompt: "Round one"))
        _ = try await rig.perform(p.id, .resume)
        let task = try #require(rig.host.server.state.projects.first?.tasks.first)
        let pi = try await worker(rig, task.id)
        #expect((try await pi.waitForStdin("prompt")["images"] as? [Any] ?? []).isEmpty, "no attachments, a text-only turn")
        try await eventually("first turn settled") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }

        let second = UUID()
        _ = try await rig.perform(p.id, .followUp(taskID: task.id, operationID: second, text: "Round two", attachments: [image]))
        try assertImage(await pi.waitForStdin("prompt", count: 2), text: "Round two")
        try await eventually("second turn settled") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        #expect(rig.host.server.state.projects.first?.tasks.first?.attachments?.map(\.id) == [image])

        _ = try await rig.perform(p.id, .followUp(taskID: task.id, operationID: UUID(), text: "Round three"))
        let third = try await pi.waitForStdin("prompt", count: 3)
        #expect(third["message"] as? String == "Round three" && (third["images"] as? [Any] ?? []).isEmpty)
        #expect(rig.host.server.state.projects.first?.tasks.first?.attachments == nil)
        let project = try #require(rig.host.server.state.projects.first)
        let archived = try await rig.host.server.projectHistoryRead { try $0.task(project, operation: second) }
        #expect(archived?.attachments?.map(\.id) == [image], "the earlier activation stays inspectable with its images")
    }

    @Test func refusalsNameTheProblemAndAdmitNothing() async throws {
        let rig = try Rig(modelCatalog: { ModelListing(models: ["stub/model-a", "stub/text-only"], defaultModel: "stub/model-a",
                                                         withoutImages: ["stub/text-only"]) })
        defer { rig.stop() }
        let (p, space, image) = try await pausedWithImage(rig)
        guard case .project(let other) = try await rig.host.server.logicalProjects(.create(projectID: .init(), name: "Other", goal: "")) else {
            throw WireError("other project")
        }
        let foreign = UUID()
        try await pauseByPerson(rig, other.id)
        _ = try await rig.perform(other.id, .message(operationID: foreign, text: "Another project's picture", images: [Self.image]))
        func assign(_ attachments: [UUID], model: String? = nil) async throws {
            _ = try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "T", prompt: "P", model: model, attachments: attachments))
        }
        await refusal("no_such_attachment") { try await assign([UUID()]) }
        await refusal("no_such_attachment") { try await assign([LogicalProjectDirectory.inputID(operation: foreign, index: 0)]) }
        await refusal("invalid_attachment") { try await assign([image, image]) }
        await refusal("invalid_attachment") { try await assign([image] + (0..<4).map { _ in UUID() }) }
        await refusal("project_model_images") { try await assign([image], model: "stub/text-only") }
        let current = try #require(rig.host.server.state.projects.first { $0.id == p.id })
        #expect(throws: LogicalProjectsError.self) {
            try rig.host.server.projectAttachments(current, ids: [image], host: .remote(hostID: UUID(), bindingID: UUID()), model: nil)
        }
        #expect(rig.host.server.state.projects.first { $0.id == p.id }?.tasks.isEmpty == true)

        // The person's own image in this Project, to the default image-capable model, is admitted.
        try await assign([image])
        #expect(rig.host.server.state.projects.first { $0.id == p.id }?.tasks.first?.attachments?.map(\.id) == [image])
        #expect(await rig.host.server.listSessions().isEmpty)
    }

    /// A task queued behind Threads at once keeps its references in saved state across a restart, and its turn carries the images
    /// once a slot frees.
    @Test func queuedAttachmentsSurviveARestartAndReachTheWorkerWhenASlotFrees() async throws {
        let initial = try Rig()
        let (p, space, image) = try await pausedWithImage(initial)
        var settings = try #require(initial.host.server.state.projects.first?.settings)
        settings.maxConcurrentWorkers = 1
        let revision = try #require(initial.host.server.state.projects.first?.revision)
        _ = try await initial.host.server.logicalProjects(.settings(projectID: p.id, expectedRevision: revision, settings: settings))
        _ = try await initial.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "Holds the slot", prompt: "tools:1"))
        let queued = UUID()
        _ = try await initial.perform(p.id, .assign(operationID: queued, spaceID: space, title: "Polish", prompt: "Match it", attachments: [image]))
        initial.host.server.onProjectRuntimeLaunch = nil; initial.host.stop(keepFiles: true)

        let rig = try Rig(dir: initial.host.dir); defer { rig.stop() }
        let saved = try #require(rig.host.server.state.projects.first?.tasks.first { $0.operationID == queued })
        #expect(saved.phase == .queued && saved.attachments?.map(\.id) == [image] && saved.attachments?.first?.name == "tiny.png")
        _ = try await rig.perform(p.id, .resume)
        let holder = try #require(rig.host.server.state.projects.first?.tasks.first { $0.operationID != queued })
        let first = try await worker(rig, holder.id)
        _ = try await first.waitForStdin("prompt")
        #expect(rig.host.server.state.projects.first?.tasks.first { $0.operationID == queued }?.phase == .queued, "behind Threads at once")
        first.finishTool(1)
        let pi = try await worker(rig, saved.id)
        try assertImage(await pi.waitForStdin("prompt"), text: "Match it")
        #expect(pi.stdin("prompt").count == 1)
    }

    @Test func anUnreadableAttachmentFailsTheTurnInsteadOfSendingTextAlone() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let (p, space, image) = try await pausedWithImage(rig)
        let message = try #require(rig.host.server.state.projects.first?.messages.first?.id)
        _ = try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "Polish", prompt: "Match it", attachments: [image]))
        try FileManager.default.removeItem(at: rig.host.dir.appendingPathComponent(
            "logical-projects/\(p.id)/.inputs/\(message.uuidString.lowercased())/\(image.uuidString.lowercased())"))
        _ = try await rig.perform(p.id, .resume)
        try await eventually("task failed without a send") { rig.host.server.state.projects.first?.tasks.first?.phase == .failed }
        let task = try #require(rig.host.server.state.projects.first?.tasks.first)
        #expect(task.error?.contains("Attached images are unavailable") == true)
        #expect(rig.agents.current[task.workerAgentID]?.stdin("prompt").isEmpty != false)
    }
}
