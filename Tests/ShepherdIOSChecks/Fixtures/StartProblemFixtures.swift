import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension FixtureCatalog {
    /// A stopped agent's Can't start banner above the composer: Retry for a pi that stopped or isn't signed in, Start new conversation
    /// beside it for a conversation pi couldn't find, only guidance for a folder that is gone, and no button on a host
    /// that can't restart pi. A Retry under way, and a host's refusal, are the store's `startRestart`.
    static var startProblems: [FixtureScreen] {
        let thread = FixtureData.ref(FixtureData.preview)
        func screen(_ name: String, _ problem: NativeStartProblem, restart: Bool = true,
                    prepare: (@MainActor (MobileApp, NativeThreadStore) -> Void)? = nil) -> FixtureScreen {
            var hosts = ThreadFixtures.hosts()
            // A stopped thread's snapshot is its conversation read from pi's session file, with the problem.
            hosts[0].threads[FixtureData.preview]?.preview = true
            hosts[0].threads[FixtureData.preview]?.startProblem = problem
            if !restart { hosts[0].capabilities = hosts[0].defaultCapabilities.filter { $0 != RemoteProtocol.agentRestartCapability } }
            var screen = FixtureScreen(name: name, hosts: hosts, routes: [.thread(thread)])
            if let prepare {
                screen.prepare = { app in
                    let store = app.threads.store(for: thread)
                    await FixtureWindows.wait("the stopped thread's problem", seconds: 10) { store.startProblem != nil }
                    prepare(app, store)
                }
            }
            return screen
        }
        /// A thread whose first start is under way or failed with a cause, as its host serves it (HarnessReadyTouch).
        func first(_ name: String, _ problem: NativeStartProblem?, routes: [MobileRoute] = [.thread(thread)]) -> FixtureScreen {
            var hosts = ThreadFixtures.hosts()
            let model = "openai/gpt-6"
            let prompt = "Plan the checkout, then fix the two failing tests."
            var snapshot = FixtureData.snapshot([FixtureData.user("s1", prompt)])
            snapshot.model = model
            if let problem {
                snapshot.preview = true
                snapshot.startProblem = problem
            } else {
                snapshot.piSessionID = ""
                snapshot.initializing = true
                // Unread yet, so its host serves it as a waiting row, never as history.
                snapshot.messages = []
                snapshot.provisional = [.pendingSend(operationID: UUID(), text: prompt, images: 0, timestamp: FixtureData.start)]
                snapshot.supportedActions = ["answer", "abort"]
            }
            hosts[0].threads[FixtureData.preview] = snapshot
            hosts[0].newThreadModels = ["claude:anthropic/claude-opus-5", "kestrel:openai/gpt-6-mini"]
            hosts[0].enabledHarnesses = ["claude", "kestrel"]
            hosts[0].harnessProblems = ["pi": "off"]
            if let index = hosts[0].state.agents.firstIndex(where: { $0.id == FixtureData.preview }) {
                hosts[0].state.agents[index].name = "Plan the checkout"
                hosts[0].state.agents[index].engine = .kestrel
                hosts[0].state.agents[index].model = model
                hosts[0].state.agents[index].startPhase = problem == nil ? .starting : .cantStart
            }
            var screen = FixtureScreen(name: name, hosts: hosts, routes: routes)
            guard !routes.isEmpty else { return screen }
            screen.prepare = { app in
                let store = app.threads.store(for: thread)
                await FixtureWindows.wait("the thread's first start", seconds: 10) { problem == nil ? store.stopsStart : store.startProblem?.cause != nil }
            }
            return screen
        }
        func cause(_ reason: NativeStartCause.Reason) -> NativeStartCause {
            NativeStartCause(reason: reason, harness: "kestrel", model: "openai/gpt-6")
        }
        return [
            first("start-first-starting", nil),
            first("start-first-timeout", NativeStartProblem(kind: .stopped, cause: cause(.timedOut), holdsMessage: true)),
            first("start-first-signin", NativeStartProblem(kind: .notSignedIn, cause: cause(.signedOut), holdsMessage: true)),
            first("start-first-exited", NativeStartProblem(kind: .stopped, exitCode: 1, lines: ["Error: config.toml is not readable"],
                                                           cause: cause(.exited), holdsMessage: true)),
            first("sidebar-starting", nil, routes: []),
            first("sidebar-cant-start", NativeStartProblem(kind: .notSignedIn, cause: cause(.signedOut), holdsMessage: true), routes: []),
            screen("start-problem-stopped", NativeStartProblem(kind: .stopped, signal: 9, lines: ["FATAL ERROR: Reached heap limit Allocation failed"])),
            screen("start-problem-new-conversation", NativeStartProblem(kind: .resumedAsNew)),
            screen("start-problem-folder-missing", NativeStartProblem(kind: .folderMissing)),
            screen("start-problem-no-harness", NativeStartProblem(kind: .harnessMissing,
                                                                  lines: ["Install Claude Code in Settings → Claude Code to resume this thread."])),
            screen("start-problem-old-host", NativeStartProblem(kind: .stopped, signal: 9), restart: false),
            screen("start-problem-not-signed-in", NativeStartProblem(kind: .notSignedIn)),
            screen("start-problem-restarting", NativeStartProblem(kind: .stopped, signal: 9)) { _, store in store.restartRequested() },
            screen("start-problem-refused", NativeStartProblem(kind: .stopped, signal: 9)) { _, store in
                store.restartRefused("Couldn’t start the agent: The host refused the restart.")
            },
        ]
    }
}
