import Foundation
import ShepherdCore
import ShepherdProtocol

/// Auto Rename (`RemoteAgentAction.autoRename`): a thread named again from its conversation, whether or not it is running.
extension SessionServer {
    /// Short text's model names the thread; Automatic is the thread's own, so the conversation reaches no model the person didn't
    /// choose. The name is final, as a typed one is. One typed while the model answers stays.
    @MainActor
    func autoRename(_ agentID: AgentID, hosting: ThreadHosting) async throws {
        guard let agent = state.agents.first(where: { $0.id == agentID }),
              let tab = state.tabs.first(where: { $0.id == agent.tabID }) else { throw SessionServerError.noSuchAgent(agentID) }
        let leaf = agent.paneID.flatMap { tab.layout.leaf(withID: $0) } ?? tab.layout.firstLeaf
        // The recorded folder, gone or not: the conversation is kept under its name.
        let folder = (leaf.cwd as NSString).expandingTildeInPath
        let said = await conversation(of: agent, cwd: folder)
        guard let task = AutoRename.task(said) else {
            throw RemoteCreateAgentError("“\(agent.name)” has no messages to name it from yet.")
        }
        let siblings = Array(state.agents.lazy.filter { $0.id != agentID }.map(\.name).prefix(KestrelNamer.maxSiblings))
        let prompt = AutoRename.prompt(task: task, said: said, siblings: siblings)
        let setting = hosting.launch().textGenerationModel
        let title: String?
        if let choice = TextGeneration(setting) ?? AutoRename.ownModel(of: agent, fallback: hosting.defaults().model) {
            title = await choice.title(prompt: prompt, pi: pi, kestrel: kestrelEngine, cwd: AgentLaunch.resolvedCwd(leaf.cwd))
        } else {
            title = await titleFromRunningThread(agentID, prompt: prompt)
        }
        guard let title else {
            throw RemoteCreateAgentError("The model gave no name for “\(agent.name)”. Check Short text in Settings ▸ Models, then try again.")
        }
        let name = KestrelNamer.distinguish(title, prompt: task, siblings: siblings)
        let assignmentCheck = Self.remoteAssignmentCheck
        try await mutateStateOffQueue { state in
            try assignmentCheck?()
            guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else { throw SessionServerError.noSuchAgent(agentID) }
            // Named by hand meanwhile.
            guard state.agents[index].name == agent.name || !state.agents[index].nameIsFinal else { return }
            state.agents[index].name = name
            state.agents[index].nameIsFinal = true
        }
    }

    /// What was said in the thread, oldest first, from its harness's files.
    @MainActor
    private func conversation(of agent: Agent, cwd: String) async -> [(role: String, text: String)] {
        let sessionID = agent.effectivePiSessionID, root = pi.sessionsRoot
        let harness = agent.engine.flatMap { harnesses[$0] }
        return await Task.detached(priority: .userInitiated) {
            if let file = harness?.transcript(sessionID: sessionID, cwd: cwd), let data = FileManager.default.contents(atPath: file.path) {
                let said = KestrelSessionFile.said(KestrelSessionFile.messages(data))
                if !said.isEmpty { return said }
            }
            // A pi thread's, or one that moved to another harness and has not started there yet.
            return PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
                .flatMap { FileManager.default.contents(atPath: $0.path) }.map(PiSessionFile.transcriptMessages) ?? []
        }.value
    }

    /// Automatic on a harness Shepherd can't ask outside a thread: its running thread answers, outside the conversation.
    private func titleFromRunningThread(_ agentID: AgentID, prompt: String) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async {
                KestrelFeatures.complete(session: self.rpcThread(forAgent: agentID)?.session, prompt: prompt,
                                         systemPrompt: KestrelNamer.systemPrompt(tool: true), model: nil, tools: [KestrelNamer.titleTool]) {
                    continuation.resume(returning: KestrelNamer.title(from: $0))
                }
            }
        }
    }
}

/// What Auto Rename asks the model, from a conversation's text.
enum AutoRename {
    static let recentMessages = 3
    static let recentBudget = 1000

    /// The opening message; one that is only a command names nothing while another was sent.
    static func task(_ said: [(role: String, text: String)]) -> String? {
        let asked = said.filter { $0.role == "user" }.map(\.text)
        return asked.first { !$0.hasPrefix("/") } ?? asked.first
    }

    /// The task, what was asked last (a long thread has often moved on from its opening) and the latest reply.
    static func prompt(task: String, said: [(role: String, text: String)], siblings: [String]) -> String {
        let asked = said.filter { $0.role == "user" }.map(\.text)
        let later = asked.drop { $0 != task }.dropFirst().suffix(recentMessages).map { String($0.prefix(recentBudget)) }
        return KestrelNamer.prompt(task: task, later: later, work: [], reply: said.last { $0.role == "assistant" }?.text, siblings: siblings)
    }

    /// The thread's own model as a one-reply choice, on the harnesses that give one outside a thread; nil for any other.
    static func ownModel(of agent: Agent, fallback: String?) -> TextGeneration? {
        let engine = agent.engine ?? .pi
        guard HarnessSupport.does(.shortText, harness: engine.rawValue) else { return nil }
        let own = agent.model.map { AgentEngine.parse($0).model }
        let usual = fallback.map(AgentEngine.parse).flatMap { $0.engine == engine ? $0.model : nil }
        guard let model = own ?? usual, !model.isEmpty else { return nil }
        // Said in full: a bare model that holds a colon must not read as another harness's.
        return TextGeneration(engine.rawValue + ":" + model)
    }
}
