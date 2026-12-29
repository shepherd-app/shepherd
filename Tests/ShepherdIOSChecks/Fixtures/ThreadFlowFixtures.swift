import Foundation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

// Screens for the thread's interaction flows (UIFlows/ThreadInteractionFlows.swift). Unlike the still screens, whose hosts refuse every
// change, these hosts take the changes a person makes in a thread (a send, a queued message's edit, an answer, a model, a steer) and
// answer as pi's host does: the snapshot changes, a revision hint goes to the app, and a reply streams in.
extension FixtureCatalog {
    static var threadFlows: [FixtureScreen] {
        let preview = FixtureData.ref(FixtureData.preview)
        let running = FixtureData.ref(FixtureData.extensions)
        let dock = FixtureData.ref(FixtureData.dock)
        let live = SubagentFixtures.ref(SubagentFixtures.restyle)
        return [
            // An idle thread with a finished turn: a send is taken and its reply streams (thinking, a tool row, then words).
            FixtureScreen(name: "flow-send", hosts: ThreadFlowHost.hosts(agent: FixtureData.preview, base: ThreadFixtures.skills(), streams: true),
                          routes: [.thread(preview)]),
            // The same thread with a long history: the reader scrolls up, comes back, and a reply streams while they are away.
            FixtureScreen(name: "flow-long", hosts: ThreadFlowHost.hosts(agent: FixtureData.preview, base: NewTurnFixture.thread(), streams: true,
                                                   replyText: String(TailFixture.longReply(cycles: 24).prefix(9_000)), pace: 18),
                          routes: [.thread(preview)]),
            // A working agent with Up next holding three messages: queue, edit and delete.
            FixtureScreen(name: "flow-queue", hosts: ThreadFlowHost.hosts(agent: FixtureData.extensions, base: ThreadFixtures.queued(), streams: false),
                          routes: [.thread(running)]),
            // A question the agent asked: answering it lets the turn go on.
            FixtureScreen(name: "flow-question", hosts: ThreadFlowHost.hosts(agent: FixtureData.dock, base: ThreadFixtures.select(), streams: true),
                          routes: [.thread(dock)]),
            // Three subagent runs under a working turn: the tray, a run's screen and its steer field.
            FixtureScreen(name: "flow-subagents", hosts: ThreadFlowHost.hosts(agent: SubagentFixtures.restyle, base: SubagentFixtures.liveThread(),
                                                                              streams: false, extra: SubagentFixtures.hosts()),
                          routes: [.thread(live)]),
        ]
    }
}

/// The host side of a thread that changes: one agent's snapshot, kept by the host, changed by the app's requests.
final class ThreadFlowHost: @unchecked Sendable {
    private let agent: AgentID
    private let streams: Bool
    /// What streams in as the reply, and how many characters it gains every 50 ms.
    private let replyText: String
    private let pace: Int
    private let lock = NSLock()
    private var snapshot: NativeThreadSnapshot
    private var generation = 0
    /// The pictures a send carried, by the id the saved message names them with (`images(for:)`): what the host serves back.
    private var held: [String: Data] = [:]
    /// What a delete took out, kept for its Undo (`restore`).
    private var deleted: [UUID: (message: NativeQueuedMessage, index: Int)] = [:]

    static let shortReply = "Done. The outbox keeps each row until the broker acknowledges it, so a restart never sends one twice.\n\n- Rows are leased for thirty seconds and renewed every ten.\n- A parked row is retried by the nightly sweep.\n- The ceiling for the backoff is thirty seconds.\n\nI also added a test for the lease and ran the suite: everything passes."

    init(agent: AgentID, base: NativeThreadSnapshot, streams: Bool, replyText: String = ThreadFlowHost.shortReply, pace: Int = 14) {
        self.agent = agent
        self.streams = streams
        self.replyText = replyText
        self.pace = pace
        snapshot = base
        snapshot.supportedActions = Array(Set(base.supportedActions + ["send", "abort", "answer", "queue", "setModel", "setThinking", "sendImages"]))
    }

    static func hosts(agent: AgentID, base: NativeThreadSnapshot, streams: Bool, extra: [FixtureHostData]? = nil, replyText: String = shortReply,
                      pace: Int = 14) -> [FixtureHostData] {
        let host = ThreadFlowHost(agent: agent, base: base, streams: streams, replyText: replyText, pace: pace)
        var hosts = extra ?? ThreadFixtures.hosts()
        if extra == nil, agent == FixtureData.preview {
            // The list keyboard flow opens the first Done row after Working.
            hosts[0].threads[FixtureData.deletion] = FixtureData.snapshot([
                FixtureData.user("remove", "Fix remote subagent deletion."),
                FixtureData.assistant("fixed", "The deleted subagent no longer appears.", at: 1_000),
            ])
        }
        let earlier = hosts[0].reply
        hosts[0].threads[agent] = host.current()
        hosts[0].models = ["anthropic/claude-opus", "anthropic/claude-sonnet", "anthropic/claude-haiku", "openai/gpt-5", "openai/o3",
                           "google/gemini-2.5-pro"]
        hosts[0].accepts = { request in host.accept(request) }
        hosts[0].reply = { request in
            // A picture this host kept from a send is served from here; the others are the base host's.
            if case .nativeThread(_, let target, .image(_, let imageID, _)) = request, target == agent, host.picture(imageID) != nil {
                return ImageFixture.serve(request, held: { host.picture($0) })
            }
            guard case .nativeThread(let id, let target, .snapshot(_, _, let after)) = request, target == agent else { return earlier?(request) }
            let value = host.current()
            if after == value.revision {
                return .nativeThread(id: id, result: .unchanged(piSessionID: value.piSessionID, generation: value.generation, revision: value.revision))
            }
            return .nativeThread(id: id, result: .snapshot(value: value))
        }
        return hosts
    }

    func current() -> NativeThreadSnapshot { lock.withLock { snapshot } }

    func picture(_ id: String) -> Data? { lock.withLock { held[id] } }

    private func accepted(_ id: Int, _ operation: UUID) -> RemoteReply { .nativeThread(id: id, result: .accepted(operationID: operation)) }

    func accept(_ request: RemoteRequest) -> RemoteReply? {
        guard case .nativeThread(let id, let target, let command) = request, target == agent else { return nil }
        switch command {
        case .send(_, _, let operation, let text, let delivery, let images, _, _, _):
            send(operation, text, delivery, images ?? [])
            return accepted(id, operation)
        case .goal(_, _, let operation, .resume, _, _, _) where current().goal?.isResting == true:
            change {
                $0.goal?.restingUntil = nil
                $0.goal?.waitingFor = nil
                $0.goal?.revision += 1
                $0.running = true
            }
            return accepted(id, operation)
        case .abort(_, _, let operation):
            change { $0.running = false; $0.provisional = [] }
            lock.withLock { generation += 1 }
            return accepted(id, operation)
        case .answer(_, _, let operation, let dialogID, let answer):
            answered(dialogID, answer)
            return accepted(id, operation)
        case .setModel(_, _, let operation, let model):
            change { $0.model = model }
            return accepted(id, operation)
        case .setThinking(_, _, let operation, let level):
            change { $0.thinking = level }
            return accepted(id, operation)
        case .queue(_, _, let operation, let action):
            queue(action)
            return accepted(id, operation)
        case .subagentCommand(_, _, let operation, _, _, _, _):
            return accepted(id, operation)
        default:
            return nil
        }
    }

    /// Changes the snapshot under the lock, bumps its revision and tells the app, as a pushing host does.
    private func change(_ edit: (inout NativeThreadSnapshot) -> Void) {
        lock.withLock {
            edit(&snapshot)
            snapshot.revision += 1
        }
        FixtureHost.running(FixtureData.studio)?.pushThreadChanged(agent)
    }

    private func now() -> Double { Date().timeIntervalSince1970 * 1000 - FixtureData.start }

    private func send(_ operation: UUID, _ text: String, _ delivery: NativeThreadDelivery, _ images: [NativeImage]) {
        let working = lock.withLock { snapshot.running }
        if working {
            // pi is busy: the message waits in Up next (a steer goes in as steering).
            change { snapshot in
                var queue = snapshot.queue ?? NativeQueue()
                queue.items.append(NativeQueuedMessage(id: operation, text: text,
                                                       images: images.map { NativeQueuedImage(mimeType: $0.mimeType, name: $0.name) },
                                                       sentAt: Date().timeIntervalSince1970 * 1000,
                                                       state: delivery == .followUp ? .queued : .steering))
                snapshot.queue = queue
            }
            return
        }
        var message = FixtureData.user("u-\(operation.uuidString.prefix(8))", text, at: now())
        // The host saves a message's pictures and names them (id, type, size), as pi's does; they are served back by id.
        for (index, image) in images.enumerated() {
            let id = "u-\(operation.uuidString.prefix(8))|\(index)|0123456789abcdef"
            let size = UIImage(data: image.data)?.size ?? .zero
            lock.withLock { held[id] = image.data }
            message.blocks.insert(NativeThreadBlock(kind: .unsupportedImage, text: "[Image]", imageID: id, mimeType: image.mimeType,
                                                    width: Int(size.width), height: Int(size.height), byteCount: image.data.count), at: index)
        }
        change { $0.messages.append(message) }
        if streams { stream(after: 0.4) }
    }

    /// A reply as pi streams one: thinking, then words at a few hundred characters a second, then the finished message.
    private func stream(after delay: Double) {
        let mine: Int = lock.withLock {
            generation += 1
            return generation
        }
        Thread.detachNewThread { [self] in
            Thread.sleep(forTimeInterval: delay)
            let text = replyText
            change { snapshot in
                snapshot.running = true
                snapshot.provisional = [FixtureData.assistant("p-reply", "", thinking: "Looking at how the outbox leases a row before it sends.", at: now(), status: "streaming")]
            }
            Thread.sleep(forTimeInterval: 1.2)
            var shown = 0
            while shown < text.count {
                Thread.sleep(forTimeInterval: 1 / 20)
                guard lock.withLock({ generation == mine && snapshot.running }) else { return }
                shown = min(text.count, shown + pace)
                let part = String(text.prefix(shown))
                change { $0.provisional = [FixtureData.assistant("p-reply", part, thinking: "Looking at how the outbox leases a row before it sends.", seconds: 1, at: now(), status: "streaming")] }
            }
            Thread.sleep(forTimeInterval: 0.3)
            guard lock.withLock({ generation == mine }) else { return }
            change { snapshot in
                snapshot.running = false
                snapshot.provisional = []
                snapshot.messages.append(FixtureData.assistant("a-\(mine)", text, thinking: "Looking at how the outbox leases a row before it sends.", seconds: 1, at: now()))
            }
        }
    }

    private func answered(_ dialogID: String, _ answer: NativeDialogAnswer) {
        let dialog = lock.withLock { snapshot.dialogs.first { $0.id == dialogID } }
        var chosen: String?
        if case .select(let value) = answer { chosen = value }
        if case .input(let value) = answer { chosen = value }
        change { snapshot in
            snapshot.dialogs.removeAll { $0.id == dialogID }
            snapshot.messages.append(NativeThreadMessage(
                entryID: "q:" + dialogID, role: "question", blocks: [], timestamp: FixtureData.start + now(),
                question: NativeQuestionRecord(kind: dialog?.kind, question: dialog?.title ?? "", answer: chosen, outcome: .answered,
                                               askedAt: FixtureData.start + now() - 5_000)))
        }
        if streams { stream(after: 0.4) } else { change { $0.running = false } }
    }

    private func queue(_ action: NativeQueueAction) {
        change { snapshot in
            var queue = snapshot.queue ?? NativeQueue()
            switch action {
            case .edit(let id, let text):
                if let index = queue.items.firstIndex(where: { $0.id == id }) { queue.items[index].text = text; queue.items[index].held = false }
            case .delete(let id):
                if let index = queue.items.firstIndex(where: { $0.id == id }) { deleted[id] = (queue.items.remove(at: index), index) }
            case .restore(let ids, let index):
                for (offset, id) in ids.enumerated() {
                    guard let kept = deleted.removeValue(forKey: id) else { continue }
                    queue.items.insert(kept.message, at: min(index + offset, queue.items.count))
                }
            case .move(let id, _):
                if let index = queue.items.firstIndex(where: { $0.id == id }) { queue.items.insert(queue.items.remove(at: index), at: 0) }
            case .steer(let ids), .interrupt(let ids):
                for id in ids { if let index = queue.items.firstIndex(where: { $0.id == id }) { queue.items[index].state = .steering } }
            case .unsteer(let id):
                if let index = queue.items.firstIndex(where: { $0.id == id }) { queue.items[index].state = .queued }
            case .clear:
                queue.items.removeAll { $0.state == .queued }
            case .hold(let id, let held):
                if let index = queue.items.firstIndex(where: { $0.id == id }) { queue.items[index].held = held }
            case .setMode(let mode):
                queue.mode = mode
            case .sendNow, .subagent, .retryReviewed:
                break
            }
            snapshot.queue = queue
        }
    }
}
