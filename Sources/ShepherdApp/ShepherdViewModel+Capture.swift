import AppKit
import Foundation
import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdUI

// Screen capture into a thread (CaptureReview, CaptureDestination, CaptureDraft): the threads the
// review offers, and its two ways in. Add to draft fills the thread's composer and brings Shepherd
// forward to it; Send now goes through the thread's ordinary send, queued while the agent works.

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

    /// Add to draft: the capture's text and note lead the thread's draft (anything already typed
    /// stays after them), its contact sheet goes first among the composer's images (the card reads
    /// the first image as the sheet), and Shepherd comes forward
    /// to that thread. A new thread starts empty and gets the draft. Returns the thread.
    func addCaptureToDraft(_ result: CaptureResult, note: String, to destination: CaptureReviewModel.Destination) async throws -> AgentID {
        let id: AgentID
        switch destination {
        case .thread(let thread):
            guard state.agents.contains(where: { $0.id == thread }) else { throw AgentStartFailure(message: "That thread is gone.") }
            id = thread
        case .newThread(let space):
            id = try await startCaptureThread(in: space, prompt: nil, images: [])
        }
        let store = threadStores.store(for: id)
        let input = threadStores.input(for: id)
        // Checked before the draft changes: the capture's images must fit beside what it holds, by count and bytes.
        let held = input.attachments.items
        guard let images = CaptureResult.fitting(result.images, existingCount: held.count,
                                                 existingBytes: held.reduce(0) { $0 + $1.image.data.count }) else {
            throw AgentStartFailure(message: "That thread's draft has no room for the capture's contact sheet. Send or remove an image first.")
        }
        let typed = store.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = result.text(note: note)
        store.draft = typed.isEmpty ? text : text + "\n\n" + typed
        // The sheet first, then the marked frames that fit; inserted last-first.
        for (index, image) in images.enumerated().reversed() {
            let picture = index == 0 ? result.sheetImage : NSBitmapImageRep(data: image.data)?.cgImage ?? result.sheetImage
            let file = index == 0 ? "contact-sheet.png" : "frames/" + (image.name ?? "")
            input.attachments.insertFirst(ImageAttachment(name: index == 0 ? "Capture" : (image.name ?? "Frame"), image: image,
                                                          thumbnail: Image(decorative: picture, scale: 1),
                                                          source: result.folder.appendingPathComponent(file),
                                                          pixels: CGSize(width: picture.width, height: picture.height)))
        }
        bringForward(to: id)
        input.focus()
        return id
    }

    /// Send now: the capture's text, note and contact sheet as the thread's next message, through
    /// the same send as the composer's: delivered now when the agent is idle, else waiting in Up next.
    func sendCapture(_ result: CaptureResult, note: String, to destination: CaptureReviewModel.Destination) async throws -> AgentID {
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
        NSApp.unhide(nil)
        NSApp.activate()
        if let window = MainWindow.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            MainWindow.open?()
        }
        selectAgent(id)
    }
}
