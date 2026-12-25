import ShepherdCore
import ShepherdProtocol
import ShepherdSessions

extension SessionServer {
    /// Serves threads and terminals with a stub model, default agent settings and `/bin/sh`.
    @MainActor
    public func serveStubThreads(threadsStartThreads: Bool = false, worktreeBaseMode: WorktreeBaseMode = .head,
                                 worktreeFetchBeforeCreate: Bool = false) {
        serveThreads(ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                   worktreeBaseMode: worktreeBaseMode, worktreeFetchBeforeCreate: worktreeFetchBeforeCreate,
                                   threadsStartThreads: threadsStartThreads)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
    }
}
