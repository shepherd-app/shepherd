import ShepherdSessions
import AppKit
import Foundation
import ShepherdCore
import ShepherdUI
import ShepherdRemote

/// The actions on one of this Mac's threads, listed once: the Agent menu, ⌘K's "This thread"
/// section and the sidebar row's menu all offer this list, so nothing is reachable from one
/// surface alone.
enum ThreadCommand: String, CaseIterable, Identifiable {
    case fork, copyTranscript, reviewChanges, openInFinder, delete

    var id: String { rawValue }

    /// Menu casing ("Copy Transcript").
    var title: String {
        switch self {
        case .fork: "Fork Thread"
        case .copyTranscript: "Copy Transcript"
        case .reviewChanges: "Review Changes"
        case .openInFinder: "Open in Finder"
        case .delete: "Delete Agent…"
        }
    }

    /// Palette casing ("Copy transcript").
    var paletteTitle: String {
        switch self {
        case .fork: "Fork thread"
        case .copyTranscript: "Copy transcript"
        case .reviewChanges: "Review changes"
        case .openInFinder: "Open in Finder"
        case .delete: "Delete agent…"
        }
    }

    var symbol: String {
        switch self {
        case .fork: "arrow.branch"
        case .copyTranscript: "doc.on.doc"
        case .reviewChanges: "plus.forwardslash.minus"
        case .openInFinder: "folder"
        case .delete: "trash"
        }
    }

    var isDestructive: Bool { self == .delete }

    var shortcut: ShortcutAction? { self == .delete ? .deleteAgent : nil }
}

/// The agent menu's actions beyond rename, review and delete (SHComposer › Menus): Fork
/// Here, Copy Transcript and Open in Finder, for This Mac's agents, read from their harness's session files.
@MainActor
extension ShepherdViewModel {
    func perform(_ command: ThreadCommand, on id: AgentID) {
        switch command {
        case .fork: forkAgent(id)
        case .copyTranscript: copyAgentTranscript(id)
        case .reviewChanges: selectAgent(id); openUserReview()
        case .openInFinder: openAgentInFinder(id)
        case .delete: requestDeleteAgent(id)
        }
    }

    /// The agent's session file and the directory pi runs in; nil for an agent no longer listed.
    private func sessionSource(_ id: AgentID) -> (sessionID: String, cwd: String, agent: Agent)? {
        guard let agent = state.agents.first(where: { $0.id == id }) else { return nil }
        return (agent.effectivePiSessionID, AgentLaunch.resolvedCwd(agentCwd(agent)), agent)
    }

    /// Fork Thread: the whole conversation so far, copied into a new session of the thread's harness (pi's, or Kestrel's by
    /// its own `--copy-session`), becomes a new agent beside this one on the same harness ("<name> (fork)", named again by the
    /// namer from its next turn). A failure says why and creates nothing.
    func forkAgent(_ id: AgentID) {
        guard let source = sessionSource(id) else { return }
        Task {
            do {
                let (sessionID, cwd, root) = (source.sessionID, source.cwd, pi.sessionsRoot)
                let engine = source.agent.engine
                let forked = try await Task.detached(priority: .userInitiated) {
                    if engine == .claude {
                        guard let child = try ClaudeHarness().fork(sessionID: sessionID, cwd: cwd, sessionsRoot: root) else {
                            throw PiSessionFile.ForkFailure(message: "This agent has nothing to fork yet.")
                        }
                        return child
                    }
                    if engine == .kestrel {
                        guard let forked = try KestrelSessionFile.fork(engine: .app, sessionID: sessionID, cwd: cwd) else {
                            throw PiSessionFile.ForkFailure(message: "This agent has nothing to fork yet.")
                        }
                        return forked
                    }
                    guard let file = PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root) else {
                        throw PiSessionFile.ForkFailure(message: "This agent has nothing to fork yet.")
                    }
                    return try PiSessionFile.fork(sessionFile: file.path, cwd: cwd, sessionsRoot: root)
                }.value
                var config = NewAgentConfig(spaceID: source.agent.spaceID, workingDirectory: cwd, model: source.agent.modelContinuing(fallback: nil),
                                            thinking: source.agent.thinkingLevel ?? settings.defaultThinking, initialPrompt: nil)
                config.initialName = Self.forkName(source.agent.name)
                config.piSessionID = forked
                try await startAgent(config)
            } catch {
                actionError = ActionError(title: "Couldn’t fork “\(source.agent.name)”", message: ActionError.describe(error))
            }
        }
    }

    /// "Restyle native UI (fork)".
    nonisolated static func forkName(_ name: String) -> String { "\(name) (fork)" }

    /// The side chat (`/btw`) a thread's side pane shows: its newest.
    func sideChat(of id: AgentID) -> AgentID? { state.agents.last { $0.sideChatOf == id }?.id }

    /// The side chat of a thread on this Mac or on another Mac, from what its host says.
    func sideChat(of owner: SidePaneOwner) -> SidePaneOwner? {
        switch owner {
        case .local(let id): return sideChat(of: id).map(SidePaneOwner.local)
        case .remote(let ref):
            let agents = remoteHosts.allConnections.first { $0.id == ref.hostID }?.state.agents ?? []
            return agents.last { $0.sideChatOf == ref.agentID }.map { .remote(RemoteAgentRef(hostID: ref.hostID, agentID: $0.id)) }
        }
    }

    /// `/btw <question>`: the host the thread runs on (this Mac's, or another Mac's) copies the conversation so far into a new pi
    /// session as Fork Thread copies it, and it becomes the thread's side chat, with `question` its first message. It runs
    /// read-only, in the thread's folder, on that host, and shows in the thread's side pane; the side chat it replaces goes. Nothing
    /// reaches the thread itself, which goes on with any turn it runs. A failure (an older host among them) says why and leaves the
    /// earlier side chat as it was.
    func startSideChat(from owner: SidePaneOwner, question: String) {
        let ref: RemoteAgentRef?, agent: Agent?
        switch owner {
        case .local(let id): (ref, agent) = (localRef(id), state.agents.first { $0.id == id })
        case .remote(let target): (ref, agent) = (target, remoteAgent(target))
        }
        guard agent?.sideChatOf == nil else { return }
        let earlier = sideChat(of: owner)
        Task {
            do {
                guard let ref else { throw BackgroundHostClient.HostStarting() }
                try await remoteHosts.agentAction(ref, action: .startSideChat(question: question))
                // The host pushes the side chat as it adds it, and answers once its pi starts: the push is usually here first.
                for _ in 0..<100 where sideChat(of: owner) == nil || sideChat(of: owner) == earlier {
                    try await Task.sleep(for: .milliseconds(20))
                }
                showSidePane(owner, tab: .sideChat)
            } catch {
                actionError = ActionError(title: "Couldn’t start a side chat", message: ActionError.describe(error))
            }
        }
    }

    /// The side chat's End, or its pane closed on it: it is deleted, as Delete Agent would, without asking (its conversation was a
    /// fork), and nothing brings it back.
    func endSideChat(of owner: SidePaneOwner) {
        guard let sideChat = sideChat(of: owner) else { return }
        switch sideChat {
        case .local(let id): deleteAgent(id)
        case .remote(let ref):
            Task {
                do { try await remoteHosts.agentAction(ref, action: .deleteKeepingWorktree) }
                catch { fail("Couldn’t end the side chat", error) }
            }
        }
        // The pane comes back on Changes, an open one at once: the tab it was on goes with the side chat.
        guard subagentInspector.tab(for: owner) == .sideChat else { return }
        if subagentInspector.open.contains(owner) { showSidePane(owner, tab: .changes) } else { subagentInspector.tabs[owner] = .changes }
    }

    /// Copy Transcript: what was said in the agent's session, the whole of it, on the pasteboard.
    func copyAgentTranscript(_ id: AgentID) {
        guard let source = sessionSource(id) else { return }
        Task {
            let (sessionID, cwd, root) = (source.sessionID, source.cwd, pi.sessionsRoot)
            let engine = source.agent.engine
            let text = await Task.detached(priority: .userInitiated) {
                if engine == .claude {
                    return KestrelSessionFile.transcriptText(file: ClaudeHarness().transcript(sessionID: sessionID, cwd: cwd))
                }
                return engine == .kestrel ? KestrelSessionFile.transcriptText(sessionID: sessionID, cwd: cwd, home: KestrelEngine.appHome)
                    : PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root).flatMap(PiSessionFile.transcript(file:))
            }.value
            guard let text else {
                remoteActionError = "“\(source.agent.name)” has no transcript yet. Nothing was copied."
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    /// Open in Finder: the folder the agent works in.
    func openAgentInFinder(_ id: AgentID) {
        guard let source = sessionSource(id) else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: source.cwd, isDirectory: true))
    }
}
