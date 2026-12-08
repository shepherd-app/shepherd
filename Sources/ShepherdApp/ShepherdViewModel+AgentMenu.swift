import ShepherdSessions
import AppKit
import Foundation
import ShepherdCore
import ShepherdUI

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
/// Here, Copy Transcript and Open in Finder, for This Mac's agents, read from pi's session file.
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

    /// Fork Thread: the whole conversation so far, copied into a new pi session, becomes a new
    /// agent beside this one ("<name> (fork)", named again by the namer from its next turn). A
    /// failure says why and creates nothing.
    func forkAgent(_ id: AgentID) {
        guard let source = sessionSource(id) else { return }
        Task {
            do {
                let (sessionID, cwd, root) = (source.sessionID, source.cwd, pi.sessionsRoot)
                let forked = try await Task.detached(priority: .userInitiated) {
                    guard let file = PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root) else {
                        throw PiSessionFile.ForkFailure(message: "This agent has nothing to fork yet.")
                    }
                    return try PiSessionFile.fork(sessionFile: file.path, cwd: cwd, sessionsRoot: root)
                }.value
                var config = NewAgentConfig(spaceID: source.agent.spaceID, workingDirectory: cwd, model: source.agent.model,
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

    /// `/btw <question>`: the conversation so far, copied into a new pi session as Fork Thread copies it, becomes the thread's
    /// side chat, and `question` its first message. It runs read-only, in the thread's folder, and shows in the thread's side
    /// pane; the side chat it replaces goes. Nothing reaches the thread itself, which goes on with any turn it runs. A failure
    /// says why and leaves the earlier side chat as it was.
    func startSideChat(from id: AgentID, question: String) {
        guard let source = sessionSource(id), source.agent.sideChatOf == nil else { return }
        let earlier = state.agents.filter { $0.sideChatOf == id }.map(\.id)
        Task {
            do {
                let (sessionID, cwd, root) = (source.sessionID, source.cwd, pi.sessionsRoot)
                // A thread that has written nothing yet has nothing to hand on: its side chat starts a conversation of its own.
                let forked = try await Task.detached(priority: .userInitiated) {
                    try PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root)
                        .map { try PiSessionFile.fork(sessionFile: $0.path, cwd: cwd, sessionsRoot: root) }
                }.value
                var config = NewAgentConfig(spaceID: source.agent.spaceID, workingDirectory: cwd, model: source.agent.model,
                                            thinking: source.agent.thinkingLevel ?? settings.defaultThinking, initialPrompt: question)
                config.initialName = "Side chat"
                config.piSessionID = forked
                config.sideChatOf = id
                _ = try await startAgent(config, selectAfter: false, focusWindow: false)
                for old in earlier { deleteAgent(old) }
                showSidePane(.local(id), tab: .sideChat)
            } catch {
                actionError = ActionError(title: "Couldn’t start a side chat", message: ActionError.describe(error))
            }
        }
    }

    /// The side chat's End: it is deleted, as Delete Agent would, without asking (its conversation was a fork).
    func endSideChat(of id: AgentID) {
        guard let sideChat = sideChat(of: id) else { return }
        deleteAgent(sideChat)
        // The pane stays open, on Changes: the tab it was on goes with the side chat.
        if subagentInspector.tab(for: .local(id)) == .sideChat { showSidePane(.local(id), tab: .changes) }
    }

    /// Copy Transcript: what was said in the agent's session, the whole of it, on the pasteboard.
    func copyAgentTranscript(_ id: AgentID) {
        guard let source = sessionSource(id) else { return }
        Task {
            let (sessionID, cwd, root) = (source.sessionID, source.cwd, pi.sessionsRoot)
            let text = await Task.detached(priority: .userInitiated) {
                PiSessionFile.file(sessionID: sessionID, cwd: cwd, sessionsRoot: root).flatMap(PiSessionFile.transcript(file:))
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
