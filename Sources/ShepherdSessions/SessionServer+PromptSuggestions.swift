import Foundation
import ShepherdCore
import ShepherdProtocol

/// Suggested prompts: which threads get one, and which model writes it (`RPCThreadState+Suggestion`).
extension SessionServer {
    /// Only a thread a person writes to: not an automation's run, a loop's step, a Project's or an Orchestrator's own threads,
    /// or a design's chat.
    static func suggestsPrompts(environment: [String: String]) -> Bool {
        ["SHEPHERD_AUTOMATION", "SHEPHERD_LOOP_STEP", "SHEPHERD_PROJECT_CONTEXT", "SHEPHERD_DESIGN_ID", OrchestratorExtension.environmentKey]
            .allSatisfy { (environment[$0] ?? "").isEmpty }
    }

    /// One reply from Short text's model; Automatic is the thread's own, so the conversation reaches no model the person
    /// didn't choose. Queue: the thread's session queue, as `done` is.
    func suggestPrompt(_ prompt: String, for thread: RPCThreadState, sessionQueue: DispatchQueue, done: @escaping (String?) -> Void) {
        let session = thread.session
        func answer(_ work: @escaping () async -> String?) {
            Task {
                let reply = await work()
                sessionQueue.async { done(reply) }
            }
        }
        if let promptSuggester { answer { await promptSuggester(prompt) }; return }
        guard let agentID = agentID(forSession: session.id), let agent = store.state.agents.first(where: { $0.id == agentID }) else { done(nil); return }
        let external: TextGeneration?
        if agent.runsOnPi {
            external = TextGeneration(promptSuggestions.model) ?? thread.model.flatMap { TextGeneration("pi:" + $0) }
        } else {
            let route = TextGeneration.route(promptSuggestions.model, threadModel: thread.model)
            guard route.external != nil else {
                KestrelFeatures.complete(session: session, prompt: prompt, systemPrompt: PromptSuggestion.systemPrompt, model: route.own) {
                    done($0?["text"]?.stringValue)
                }
                return
            }
            external = route.external
        }
        guard let external else { done(nil); return }
        answer { [pi, kestrelEngine, cwd = session.cwd] in
            await external.reply(prompt: prompt, system: PromptSuggestion.systemPrompt, pi: pi, kestrel: kestrelEngine, cwd: cwd)
        }
    }
}
