import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What a Project's conversation or one of its worker threads changes in the thread's own composer (`ThreadComposer`), as the Mac's
/// `ProjectComposerSend` does for its `Composer`. The field, "/" commands, "$" skills, attachments, dictation and questions are the
/// thread's; only where the store lives, the placeholder and, for the conversation, its send and model differ.
struct ProjectComposerTarget {
    /// The Project's thread on this device: its store and composer state live in `MobileProjects`, not `ThreadStores`.
    let thread: MobileProjectThread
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

    struct Conversation {
        /// The words (skill chips spelled `/skill:name`) and the images on the card, through the Project runtime, which queues,
        /// orders and (while paused) holds them; true once it accepted both, so the composer clears only then. This is the
        /// attachment entry point: whatever images sit in the conversation's `ComposerState` go with the message.
        var send: (String, [NativeImage]) async -> Bool
        /// The owner carries a message's images (`logicalProjectRuntime.images.v1`).
        var carriesImages: Bool
        /// The Project's saved conversation model; nil shows the coordinator's own.
        var model: String?
        /// Saves a pick as the Project's conversation model; true once the owner accepted it.
        var chooseModel: (String) async -> Bool
    }
}

extension MobileProjects {
    /// The composer for `ref`'s conversation (`task` nil) or one of its worker threads.
    func composer(_ ref: LogicalProjectRef, task: ProjectTaskID? = nil) -> ProjectComposerTarget {
        let thread = thread(ref, task: task)
        let failure = model.failure?.message
        if let task {
            let worker = model.project(ref)?.tasks.first { $0.id == task && $0.destination == .local }
            let helpers: AgentRef? = if case .host(let owner) = ref.home, let worker { AgentRef(host: owner, agent: worker.workerAgentID) } else { nil }
            return ProjectComposerTarget(thread: thread, placeholder: "Steer this thread…", enabled: canRun(ref), failure: failure,
                                         helpersThread: helpers)
        }
        let project = model.project(ref)
        let archived = project?.archived == true
        let paused = project.map { $0.paused && $0.pausedByPerson } == true
        return ProjectComposerTarget(
            thread: thread,
            placeholder: archived ? "Unarchive to send a message…" : paused ? "Paused. Your message waits until you resume…"
                : "Message the project owner…",
            enabled: canRun(ref) && !archived,
            failure: failure,
            conversation: .init(
                send: { [model] text, images in await model.sendMessage(ref, text: text, images: images) },
                carriesImages: host(ref)?.supports(RemoteProtocol.projectMessageImagesCapability) == true,
                model: project?.settings.conversationModel,
                chooseModel: { [model] id in await model.saveSettings(ref) { $0.conversationModel = id } }))
    }
}
