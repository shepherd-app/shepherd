import AppKit
import Foundation
import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdUI

// Screen capture into a thread or a Project (CaptureReview, CaptureDestination, CaptureDraft): the
// threads and Projects the review offers, and its two ways in. Add to draft fills the composer and
// brings Shepherd forward to it; Send now goes through that composer's own send (the thread's, queued
// while the agent works, or the Project's, which its owner queues and holds while paused).

@MainActor
extension ShepherdViewModel {
    /// This Mac's threads a capture can go to: every thread that draws no design, in a space the
    /// sidebar shows, most recently active first, with its space and "running" or how long ago.
    func captureThreads(now: Date = Date()) -> [CaptureReviewModel.Thread] {
        let names = Dictionary(state.spaces.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        return designAttachTargets.compactMap { target in
            guard let agent = state.agents.first(where: { $0.id == target.id }) else { return nil }
            let when = agent.status == .working ? "running" : agent.lastActiveAt.map { Self.implementAge($0, now: now) }
            let detail = [names[agent.spaceID], when].compactMap { $0 }.joined(separator: ", ")
            return CaptureReviewModel.Thread(id: agent.id, name: agent.name, detail: detail, spaceID: agent.spaceID)
        }
    }

    /// The spaces a new thread can start in.
    func captureSpaces() -> [CaptureReviewModel.Space] {
        visibleSpaces.filter { !$0.holdsDesigns }.map { CaptureReviewModel.Space(id: $0.id, name: $0.name) }
    }

    /// This Mac's Projects a capture can go to: each one not archived (an archived Project takes no message), in the sidebar's order.
    /// Another host's Projects are left out, as its threads are: the capture's folder and its `capture` command are on this Mac.
    func captureProjects() -> [CaptureReviewModel.Project] {
        allLogicalProjects.filter { $0.home == .local && !$0.project.archived }.map { owner in
            let paused = ProjectPagePresentation.memoized(owner.project).paused
            return CaptureReviewModel.Project(id: LogicalProjectRef(home: owner.home, id: owner.project.id), name: owner.project.name,
                                              detail: paused ? "Paused, the capture waits until you resume" : "Project conversation")
        }
    }

    /// Add to draft: the capture waits above that thread's composer as one chip (CaptureDraft), the
    /// note leads the words (anything already typed stays after it), and Shepherd comes forward to
    /// that thread. A new thread starts empty and gets the draft. A Project's composer gets it as its
    /// page opens. Returns the thread, nil for a Project.
    func addCaptureToDraft(_ result: CaptureResult, note: String, to destination: CaptureReviewModel.Destination) async throws -> AgentID? {
        let id: AgentID?
        switch destination {
        case .thread(let thread):
            guard state.agents.contains(where: { $0.id == thread }) else { throw AgentStartFailure(message: "That thread is gone.") }
            id = thread
        case .newThread(let space):
            id = try await startCaptureThread(in: space, prompt: nil, images: [])
        case .project:
            id = nil
        }
        let store: NativeThreadStore, input: ThreadInput
        if let id {
            store = threadStores.store(for: id)
            input = threadStores.input(for: id)
        } else {
            guard case .project(let ref) = destination, logicalProjects.project(ref)?.archived == false,
                  let composer = projectComposer(ref) else { throw AgentStartFailure(message: "That Project is gone.") }
            (store, input) = composer
        }
        guard !ThreadSubmissions.holdsCapture(store: store, input: input) else {
            throw AgentStartFailure(message: "That thread's draft already has a capture. Send or remove it first.")
        }
        // Checked before the draft changes: at least the capture's contact sheet must fit beside the
        // draft's images, by count and bytes (the send takes the frames that still fit).
        let held = input.attachments.items
        guard CaptureResult.fitting(result.images, existingCount: held.count,
                                    existingBytes: held.reduce(0) { $0 + $1.image.data.count }) != nil else {
            throw AgentStartFailure(message: "That thread's draft has no room for the capture. Send or remove an image first.")
        }
        // One chip above the words; the note leads what is typed. The agent's text and images join at send.
        input.capture = CaptureDraft(result)
        let typed = store.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        store.draft = [note, typed].filter { !$0.isEmpty }.joined(separator: "\n\n")
        if let id {
            bringForward(to: id)
        } else if case .project(let ref) = destination {
            raiseMainWindow()
            openLogicalProject(ref)
        }
        input.focus()
        return id
    }

    /// Send now: the capture's text, note and contact sheet as the thread's next message, through
    /// the same send as the composer's: delivered now when the agent is idle, else waiting in Up next. A Project's goes through its
    /// composer's send (`sendProjectMessage`), as the person's own message to the coordinator. Returns the thread, nil for a Project.
    func sendCapture(_ result: CaptureResult, note: String, to destination: CaptureReviewModel.Destination) async throws -> AgentID? {
        let text = result.text(note: note)
        switch destination {
        case .thread(let id):
            guard state.agents.contains(where: { $0.id == id }) else { throw AgentStartFailure(message: "That thread is gone.") }
            guard case .snapshot(let snapshot) = try await nativeThread(id, request: .snapshot()), !snapshot.piSessionID.isEmpty else {
                throw AgentStartFailure(message: "The agent is not ready yet. Try again in a moment.")
            }
            let images = snapshot.supportedActions.contains("sendImages") ? result.images : nil
            let reply = try await nativeThread(id, request: .send(
                expectedSessionID: snapshot.piSessionID, generation: snapshot.generation,
                operationID: UUID(), text: text, delivery: .followUp, images: images))
            if case .failure(_, let message) = reply { throw AgentStartFailure(message: message) }
            return id
        case .newThread(let space):
            return try await startCaptureThread(in: space, prompt: text, images: result.images)
        case .project(let ref):
            guard let project = logicalProjects.project(ref), !project.archived else { throw AgentStartFailure(message: "That Project is gone.") }
            guard await sendProjectMessage(ref, text: text, images: projectCarriesImages(ref.home) ? result.images : []) else {
                throw AgentStartFailure(message: logicalProjects.failure?.message ?? "The Project didn't take the capture. Try again.")
            }
            return nil
        }
    }

    /// A new thread in `space`, its first message the capture when `prompt` is given. Selected and
    /// brought forward only for a draft; a sent capture leaves the person where they were.
    private func startCaptureThread(in spaceID: SpaceID, prompt: String?, images: [NativeImage]) async throws -> AgentID {
        guard let space = state.spaces.first(where: { $0.id == spaceID }) else { throw AgentStartFailure(message: "That space is gone.") }
        var config = NewAgentConfig(spaceID: space.id, workingDirectory: space.path, model: settings.defaultModel(piHome: pi.home),
                                    thinking: settings.defaultThinking, initialPrompt: prompt)
        config.initialImages = prompt == nil ? [] : images
        return try await startAgent(config, selectAfter: prompt == nil, focusWindow: prompt == nil)
    }

    /// Shepherd in front, its window up, on `id`'s thread.
    func bringForward(to id: AgentID) {
        raiseMainWindow()
        selectAgent(id)
    }

    /// Shepherd in front, its window up.
    private func raiseMainWindow() {
        NSApp.unhide(nil)
        NSApp.activate()
        if let window = MainWindow.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            MainWindow.open?()
        }
    }
}
