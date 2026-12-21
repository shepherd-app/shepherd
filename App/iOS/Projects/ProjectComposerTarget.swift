import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What a Project's conversation or one of its worker threads changes in the thread's own composer (`ThreadComposer`), as the Mac's
/// `ProjectComposerSend` does for its `Composer`. The field, "/" commands, "$" skills, attachments, dictation and questions are the
/// thread's; only where the store lives, the placeholder and, for the conversation, its send and model differ.
struct ProjectComposerTarget {
    /// The thread's store and composer state on this device, kept by the owner of the conversation (`MobileProjects`,
    /// `MobileOrchestrators`), not `ThreadStores`.
    let store: NativeThreadStore
    let composer: ComposerState
    var placeholder: String
    /// The owner takes a message from this device now (connected, with the Project runtime; the conversation of an archived Project
    /// takes none until Unarchive).
    var enabled: Bool
    /// Why the owner refused the last Project action, over the field.
    var failure: String?
    /// The conversation's own send and model; nil for a worker thread, which sends, queues and sets its model as any thread does.
    var conversation: Conversation?
    /// A worker thread's own thread on the owner, where its helpers' rows open (as the Mac opens them in that thread's
    /// inspector); nil for the conversation, and for a worker the owner placed on another Mac (no route from here).
    var helpersThread: AgentRef? = nil
    var engine: AgentEngine = .pi

    struct Conversation {
        /// The words (skill chips spelled `/skill:name`) and the images on the card, through the Project runtime, which queues,
        /// orders and (while paused) holds them; true once it accepted both, so the composer clears only then. This is the
        /// attachment entry point: whatever images sit in the conversation's `ComposerState` go with the message.
        var send: (String, [NativeImage]) async -> Bool
        /// The owner carries a message's images (`logicalProjectRuntime.images.v1`).
        var carriesImages: Bool
        /// nil where the owner does not offer a model picker.
        var model: ProjectConversationModel?
        /// Stop for the corner Send leaves while the conversation works with nothing to send; nil where the thread's store aborts.
        var stop: Stop?
        /// A message that is sent even while another is still on its way (a typed "stop"); never one with images.
        var bypassesSending: (String) -> Bool = { _ in false }
    }

    struct Stop {
        var running: Bool
        var perform: () async -> Void
    }
}

extension MobileProjects {
    /// The composer for `ref`'s conversation (`task` nil) or one of its worker threads.
    func composer(_ ref: LogicalProjectRef, task: ProjectTaskID? = nil) -> ProjectComposerTarget {
        let thread = thread(ref, task: task)
        let failure = model.failure?.message
        let project = model.project(ref)
        if let task {
            let worker = project?.tasks.first { $0.id == task }
            let helpers: AgentRef? = if case .host(let owner) = ref.home, let worker, worker.destination == .local {
                AgentRef(host: owner, agent: worker.workerAgentID)
            } else { nil }
            let agent = helpers.flatMap { host(ref)?.agent($0.agent) }
            return ProjectComposerTarget(store: thread.store, composer: thread.composer, placeholder: "Steer this thread…", enabled: canRun(ref), failure: failure,
                                         helpersThread: helpers, engine: ProjectConversationModel.engine(agent: agent, saved: worker?.model ?? project?.settings.threadModel))
        }
        let coordinator = project?.coordinatorAgentID.flatMap { host(ref)?.agent($0) }
        let archived = project?.archived == true
        let paused = project.map { $0.paused && $0.pausedByPerson } == true
        return ProjectComposerTarget(
            store: thread.store, composer: thread.composer,
            placeholder: archived ? "Unarchive to send a message…" : paused ? "Paused. Your message waits until you resume…"
                : "Message the project owner…",
            enabled: canRun(ref) && !archived,
            failure: failure,
            conversation: .init(
                send: { [model] text, images in await model.sendMessage(ref, text: text, images: images) },
                carriesImages: host(ref)?.supports(RemoteProtocol.projectMessageImagesCapability) == true,
                model: ProjectConversationModel(
                    current: project?.settings.conversationModel, thinking: project?.settings.conversationThinking,
                    choose: { [model] id, level in await model.saveSettings(ref) {
                        $0.conversationModel = id
                        if let level { $0.conversationThinking = level }
                    } },
                    chooseThinking: host(ref)?.supports(RemoteProtocol.projectConversationThinkingCapability) == true
                        ? { [model] level in await model.saveSettings(ref) { $0.conversationThinking = level } } : nil)),
            engine: ProjectConversationModel.engine(agent: coordinator, saved: project?.settings.conversationModel))
    }
}
