import Foundation
import Observation
import SwiftUI
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension FixtureCatalog {
    static var clientState: [FixtureScreen] {
        [FixtureScreen(name: "client-state-regressions", hosts: ClientStateChecks.hosts(), prepare: { app in
            await ClientStateChecks.run(app)
        }), FixtureScreen(name: "keyboard-command-regression", hosts: FixtureData.hosts(), prepare: { app in
            await ClientStateChecks.keyboardCommands(app)
        }), FixtureScreen(name: "forgotten-design-regression", hosts: DesignsFixtures.hosts(updating: false), prepare: { app in
            await ClientStateChecks.forgottenDesign(app)
        }), FixtureScreen(name: "forgotten-automation-regression", hosts: AutomationsFixtureData.fleet(), prepare: { app in
            await ClientStateChecks.forgottenAutomation(app)
        })]
    }
}

/// Real app models with only the asynchronous request boundary substituted. The fixture host
/// still refuses mutations; none of these checks asks it to create an agent or change files.
@MainActor
enum ClientStateChecks {
    nonisolated static func hosts() -> [FixtureHostData] {
        var hosts = NewThreadFixtures.hosts()
        hosts[0].hostSettings = HostSettings(piVersion: "1", defaultModel: "provider/model-a", installedExtensions: ["a"])
        hosts[1].hostSettings = HostSettings(piVersion: "2", defaultModel: "provider/model-b", installedExtensions: ["b", "c"])
        return hosts
    }

    static func check(_ condition: Bool, _ name: String) {
        FixtureCheck.report("FIXTURE CHECK \(condition ? "ok" : "FAILED") client-state: \(name)")
    }

    static func run(_ app: MobileApp) async {
        navigation()
        let ref = FixtureData.ref(FixtureData.preview)
        check(MobileRoute.review(.diff(ref, path: "PRIVATE_PATH")).diagnosticScreen == "review"
              && MobileRoute.search(.search(query: "PRIVATE_QUERY")).diagnosticScreen == "search"
              && MobileRoute.thread(ref).diagnosticScreen == "thread",
              "diagnostic screen labels discard paths, queries and thread identifiers")
        sceneOwnershipAndForget(app)
        lookingBelongsToItsWindow(app)
        windowsInFront()
        reviewBelongsToItsWindow()
        await selectedHostSummaries(app)
        await sentImagesKeepTheNextAttachment()
        await commitAndQueueOwnership()
        await creation(app)
        await heldStartAcrossBackground(app)
        await review(app)
        await reviewColors(app)
        await reviewCancellation(app)
    }

    static func keyboardCommands(_ app: MobileApp) async {
        let nav = MobileNavigator()
        let ref = FixtureData.ref(FixtureData.preview)
        nav.adopt(.pad)
        nav.open(.thread(ref))
        let target = MobileCommandTarget(app: app, navigator: nav)
        let store = app.threads.store(for: ref)
        var snapshot = FixtureData.snapshot([])
        snapshot.supportedActions.append("setModel")
        let serving = Task { await store.run { _ in .snapshot(value: snapshot) } }
        defer { serving.cancel(); store.stop() }
        await FixtureWindows.wait(seconds: 5) { store.ready }

        func menu() -> MobileCommandFocus.MenuState? { target.menu(supportsMultipleWindows: true) }

        func observeMenu() -> ClientStateFlag {
            let changed = ClientStateFlag()
            withObservationTracking { _ = menu() } onChange: { changed.raised = true }
            return changed
        }

        check(menu()?.canStop == false && menu()?.canRename == true && menu()?.canChooseModel == true,
              "idle thread can rename and choose a model, but not stop")
        let started = observeMenu()
        snapshot.running = true
        await store.refresh()
        check(started.raised && menu()?.canStop == true, "a running thread invalidates and enables Stop")

        snapshot.running = false
        await store.refresh()
        await FixtureWindows.wait("Stop disabled after the run ends", seconds: 5) { menu()?.canStop == false }
        let asked = observeMenu()
        snapshot.dialogs = FixtureData.questionThread().dialogs
        await store.refresh()
        check(asked.raised && menu()?.canStop == true, "a pending question invalidates and enables Stop without a run")

        let presentation = nav.composerPresentation.state(for: ref)
        let presented = observeMenu()
        presentation.showingContext = true
        check(presented.raised && menu()?.canStart == false && menu()?.canRename == false
              && menu()?.canChooseModel == false, "context sheet invalidates and blocks other presentations")
        presentation.showingContext = false
        check(menu()?.canRename == true && menu()?.canChooseModel == true, "dismissing context restores commands")

        nav.hingeClosed = false
        check(menu()?.canOpenWindows == true, "Duo held upright offers New Window")
        await narrowWindowCommands(app, ref: ref)
        // An open pane leaves a wide Duo no room for a docked sidebar, but the window is no taller for it.
        nav.padWindow = CGSize(width: 951, height: 669)
        nav.sidePane.isOpen = true
        check(nav.padSidebarOverlays && menu()?.canOpenWindows == true, "Duo upright with a side pane still offers New Window")
        nav.sidePane.isOpen = false
        let rotated = observeMenu()
        nav.padWindow = CGSize(width: 669, height: 951)
        check(rotated.raised && menu()?.canOpenWindows == false, "turning Duo sideways invalidates and hides New Window")

        let disconnected = observeMenu()
        app.hosts.disconnect(ref.host)
        check(disconnected.raised && menu()?.canStop == false && menu()?.canRename == false
              && menu()?.canChooseModel == false, "disconnect invalidates and disables host actions")

        nav.open(.forge(.list))
        check(menu()?.canToggleSidebar == true, "Issues & PRs list allows toggling the sidebar")
        let wideForge = observeMenu()
        nav.padForgeDiff = true
        check(wideForge.raised && menu()?.canToggleSidebar == false,
              "a diff beside Issues & PRs invalidates and disables the sidebar command")
    }

    /// A compact-width window keeps the commands on iPad alone, on the current tab's thread; the sidebar and pane commands stay off.
    static func narrowWindowCommands(_ app: MobileApp, ref: AgentRef) async {
        let nav = MobileNavigator()
        nav.hingeClosed = nil
        nav.open(.thread(ref))
        let target = MobileCommandTarget(app: app, navigator: nav, idiom: .pad)
        let menu = target.menu(supportsMultipleWindows: true)
        check(target.visibleThread == ref && menu?.canFocusComposer == true && menu?.canRename == true,
              "a narrow iPad window has the thread's commands")
        check(menu?.canToggleSidebar == false && menu?.canToggleThreadPanes == false,
              "a narrow iPad window has no sidebar or pane commands")
        check(MobileCommandTarget(app: app, navigator: nav, idiom: .phone).menu(supportsMultipleWindows: true) == nil,
              "iPhone publishes no commands")
        nav.hingeClosed = true
        check(target.menu(supportsMultipleWindows: true)?.canOpenWindows == false, "a narrow window with a shut hinge offers no New Window")
        nav.hingeClosed = nil

        await HomeFeed.of(app.hosts).refresh()
        check(target.canWalk, "the narrow window has threads to walk")
        for _ in 0..<2 {
            let before = nav.selectedThread
            target.walkThreads(forward: true)
            check(nav[path: nav.tab].count == 1 && nav.selectedThread != before, "a walk swaps the thread on top of the stack")
        }
    }

    /// What dictation asks as a window goes to the background.
    static func windowsInFront() {
        // Hosts of its own: the last window leaving the foreground disconnects them.
        let hosts = MobileHosts(defaults: UserDefaults(suiteName: "shepherd-windows-check")!, tokens: .memory())
        let windows = MobileWindows()
        let first = MobileWindowSeed(), second = MobileWindowSeed()
        windows.register(first, navigator: MobileNavigator())
        windows.register(second, navigator: MobileNavigator())
        windows.setPhase(first.id, .active, hosts: hosts)
        windows.setPhase(second.id, .background, hosts: hosts)
        check(windows.anyInFront, "one window in the background leaves another in front")
        windows.setPhase(first.id, .background, hosts: hosts)
        check(!windows.anyInFront, "no window is in front once all are in the background")
        windows.setPhase(first.id, .active, hosts: hosts)
    }

    /// Two windows with one thread's Changes open: full screen and the base picker stay in the window that asked.
    static func reviewBelongsToItsWindow() {
        let ref = FixtureData.ref(FixtureData.preview)
        let first = MobileNavigator(), second = MobileNavigator()
        for nav in [first, second] {
            nav.adopt(.pad)
            nav.open(.thread(ref))
            nav.open(.review(.changes(ref, file: nil)))
        }
        check(first.sidePane.tab == .changes && second.sidePane.isOpen, "both windows show the thread's Changes")
        first.reviewPresentation.state(for: ref).padLayout = .full
        first.reviewPresentation.state(for: ref).pickingBase = true
        check(first.padShowsFullReview && !second.padShowsFullReview, "full screen stays in its window")
        check(!second.reviewPresentation.state(for: ref).pickingBase, "the base picker stays in its window")
    }

    static func sentImagesKeepTheNextAttachment() async {
        for outcome in ["accepted", "rejected", "unknown"] {
            let store = NativeThreadStore(pause: { _ in
                let (stream, continuation) = AsyncStream<Void>.makeStream()
                for await _ in stream {}
                continuation.finish()
                throw CancellationError()
            })
            var snapshot = FixtureData.snapshot([])
            snapshot.supportedActions.append("sendImages")
            let gate = ClientStateGate<NativeThreadResult>()
            var submitted: [NativeImage] = []
            var operation: UUID?
            let serving = Task {
                await store.run { request in
                    switch request {
                    case .snapshot: return .snapshot(value: snapshot)
                    case .send(_, _, let id, _, _, let images, _, _, _):
                        operation = id
                        submitted = images ?? []
                        return try await gate.wait()
                    default: return .failure(code: "fixture", message: "Unexpected request")
                    }
                }
            }
            await FixtureWindows.wait(seconds: 5) { store.isLive }
            guard store.isLive else { serving.cancel(); check(false, "send fixture became live"); return }
            let state = ComposerState()
            guard let first = NewThreadFixtures.image(.systemTeal, name: "first"),
                  let second = NewThreadFixtures.image(.systemOrange, name: "next") else {
                serving.cancel(); store.stop(); check(false, "send images prepared"); return
            }
            await state.attach([(first.image.data, "first.png")])
            guard let a = state.attachments.first else {
                serving.cancel(); store.stop(); check(false, "first attachment loaded"); return
            }
            store.draft = "Inspect this"
            let sending = ThreadComposer.send(.followUp, store: store, state: state)
            await FixtureWindows.wait(seconds: 5) { gate.isWaiting }
            guard gate.isWaiting, let operation else {
                serving.cancel(); store.stop(); check(false, "actual composer send reached gate"); return
            }
            // Image preparation is asynchronous too: B must finish while A's send is held.
            await state.attach([(second.image.data, "next.png")])
            guard let b = state.attachments.last, b.id != a.id else {
                gate.finish(.success(.failure(code: "fixture", message: "Image preparation failed")))
                await sending.value
                serving.cancel(); store.stop(); check(false, "next attachment loaded while awaiting send"); return
            }
            check(submitted == [a.image], "only captured image A went to the delayed send")
            // The store holds A with the send's record, so the composer lets go of it at capture, while the host has not answered.
            check(state.attachments.map(\.id) == [b.id], "image A is gone while the ack is held and newly attached B stays")
            switch outcome {
            case "accepted": gate.finish(.success(.accepted(operationID: operation)))
            case "rejected": gate.finish(.success(.failure(code: "refused", message: "Not accepted")))
            default: gate.finish(.failure(RemoteHostClientError.outcomeUnknown(message: "Connection lost")))
            }
            await sending.value
            check(state.attachments.map(\.id) == [b.id], "\(outcome) send removes only the images it captured")
            check(outcome == "accepted" || store.submissions.first?.images == [a.image],
                  "\(outcome) send keeps image A with its recovery record")
            check(store.sentCount == (outcome == "accepted" ? 1 : 0), "send count follows acceptance")
            serving.cancel()
            store.stop()
            await serving.value
        }
        await rejectedBeforeCaptureKeepsImages()
    }

    /// A send the store never captures (no words, and the host takes no images) leaves the composer's images where they were.
    private static func rejectedBeforeCaptureKeepsImages() async {
        let store = NativeThreadStore(pause: { _ in
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            for await _ in stream {}
            continuation.finish()
            throw CancellationError()
        })
        var requests = 0
        let serving = Task {
            await store.run { request in
                if case .snapshot = request { return .snapshot(value: FixtureData.snapshot([])) }
                requests += 1
                return .failure(code: "fixture", message: "Unexpected request")
            }
        }
        await FixtureWindows.wait(seconds: 5) { store.isLive }
        let state = ComposerState()
        guard store.isLive, let image = NewThreadFixtures.image(.systemTeal, name: "kept") else {
            serving.cancel(); store.stop(); check(false, "uncaptured send fixture prepared"); return
        }
        await state.attach([(image.image.data, "kept.png")])
        let kept = state.attachments.map(\.id)
        await ThreadComposer.send(.followUp, store: store, state: state).value
        check(kept.count == 1 && state.attachments.map(\.id) == kept && store.submissions.isEmpty && requests == 0,
              "a send rejected before capture keeps image A in the composer")
        store.draft = "Inspect this"
        await ThreadComposer.send(.followUp, store: store, state: state).value
        let refused = store.submissions.first
        let restored = refused.flatMap { store.restoreSubmission($0.id) }
        check(requests == 1 && refused?.state == .failed && refused?.images.isEmpty == true && restored != nil
              && store.draft == "Inspect this" && state.attachments.map(\.id) == kept,
              "a refused text send keeps the unsupported image in the composer and can restore the text")
        // A text-only send never reaches the image removal, but it still ends the error an earlier import left.
        let wordsOnly = ComposerState()
        await wordsOnly.attach(files: [URL(fileURLWithPath: "/tmp/design-notes.pdf")])
        check(wordsOnly.attachmentError != nil && wordsOnly.attachments.isEmpty, "a rejected import shows an error with no attachments")
        store.draft = "Words only"
        await ThreadComposer.send(.followUp, store: store, state: wordsOnly).value
        check(requests == 2 && wordsOnly.attachmentError == nil, "a text-only send clears the attachment error")
        serving.cancel()
        store.stop()
        await serving.value
    }

    static func selectedHostSummaries(_ app: MobileApp) async {
        let settings = SettingsStore.of(app.hosts)
        // Home's footer made the store before the hosts connected; it takes a connection a turn after the host shows it.
        await FixtureWindows.wait("Settings to take the hosts' connections", seconds: 5) {
            app.hosts.hosts.allSatisfy { host in settings.hosts.first { $0.id == host.id }?.isConnected == host.phase.isConnected }
        }
        await settings.refresh()
        guard let host = settings.settingsHost, host.isConnected, let value = settings.hostSettings.settings(of: host) else {
            check(false, "summary host loaded")
            return
        }
        check(settings.defaultsValue == HostSettingsPresentation.defaultsValue(value, names: ModelNames.shared.lookup)
              && settings.extensionsValue == HostSettingsPresentation.extensionsValue(value)
              && settings.agentVersion == (settings.showsHarnesses ? nil : HostSettingsPresentation.agentVersion(value))
              && settings.listFootVersion(page: .models) == settings.agentVersion
              && settings.listFootVersion(page: .pi) == HostSettingsPresentation.agentVersion(value, namingPi: true),
              "Settings and More summaries follow the host the phone reads")
    }

    static func commitAndQueueOwnership() async {
        let info = CommitFixture.info(drafts: false)
        let readGate = ClientStateGate<RemoteAgentResult>()
        var reads = 0
        let commit = ReviewCommitStore { _ in
            reads += 1
            return try await readGate.wait()
        }
        let opening = Task { await commit.begin() }
        await FixtureWindows.wait(seconds: 5) { readGate.isWaiting }
        guard readGate.isWaiting else { check(false, "commit load reached gate"); return }
        await commit.begin()
        check(reads == 1, "a second commit viewer joins the in-flight load")
        readGate.finish(.success(.commitInfo(info)))
        await opening.value
        commit.title = "Window A's unsaved message"
        let selected = commit.selected
        await commit.begin()
        check(reads == 1 && commit.title == "Window A's unsaved message" && commit.selected == selected,
              "opening a second commit window preserves the shared form")
        for operation in [false, true] {
            let gate = ClientStateGate<RemoteAgentResult>()
            let store = ReviewCommitStore { _ in try await gate.wait() }
            let id = UUID()
            if operation { store.adopt(RemoteWorktreeOperation(id: id, finished: false)) }
            let waiting = Task { if operation { _ = await store.pollOnce() } else { await store.begin() } }
            await FixtureWindows.wait(seconds: 5) { gate.isWaiting }
            guard gate.isWaiting else { check(false, "forget commit reached gate"); return }
            store.invalidate()
            gate.finish(.success(operation ? .worktreeOperation(RemoteWorktreeOperation(id: id, finished: true)) : .commitInfo(info)))
            await waiting.value
            check(store.info == nil && store.operationID == nil && store.operation == nil && store.title.isEmpty,
                  "Forget invalidates late commit load/operation without rollback")
        }
        let state = ComposerState(), a = ComposerPresentation(), b = ComposerPresentation()
        guard let message = ThreadFixtures.queued().queue?.items.first else { check(false, "queue fixture has a message"); return }
        check(state.beginQueueEdit(message, presentation: a), "window A owns the queue editor")
        check(!state.beginQueueEdit(message, presentation: b) && b.editing == nil && a.editing?.id == message.id,
              "window B cannot steal the host's single queue hold")
        let thread = NativeThreadStore()
        let releaseGate = ClientStateGate<NativeThreadResult>()
        var releaseID: UUID?
        let serving = Task {
            await thread.run { request in
                switch request {
                case .snapshot: return .snapshot(value: ThreadFixtures.queued())
                case .queue(_, _, let id, _):
                    releaseID = id
                    return try await releaseGate.wait()
                default: return .failure(code: "fixture", message: "Unexpected request")
                }
            }
        }
        await FixtureWindows.wait(seconds: 5) { thread.isLive }
        await state.closeQueueEdit(presentation: b, store: thread, save: false)
        check(a.editing?.id == message.id && releaseID == nil, "closing a non-owner sends no hold release")
        let closing = Task { await state.closeQueueEdit(presentation: a, store: thread, save: false) }
        await FixtureWindows.wait(seconds: 5) { releaseGate.isWaiting }
        guard releaseGate.isWaiting, let releaseID else {
            serving.cancel(); thread.stop(); check(false, "queue release reached gate"); return
        }
        check(!state.beginQueueEdit(message, presentation: b), "new editor waits until the old hold release finishes")
        releaseGate.finish(.success(.accepted(operationID: releaseID)))
        await closing.value
        check(state.beginQueueEdit(message, presentation: b), "queue editor transfers after acknowledged release")
        serving.cancel()
        thread.stop()
        await serving.value
    }

    static func forgottenDesign(_ app: MobileApp) async {
        let ref = DesignsFixtures.ref(DesignsFixtures.checkout)
        let libraries = HostDesignLibraries.of(app.hosts)
        let phone = MobileDesigns.of(app.hosts)
        let pad = PadDesigns.of(app.hosts)
        await phone.refresh()
        _ = await phone.sync(ref)
        await phone.loadComments(ref)
        weak var canvas = pad.canvas(PadDesignRef(host: ref.host, design: ref.design))
        check(canvas != nil && phone.indexes[ref] != nil, "design data seeded before full host Forget")
        let kept = RemoteDesignCache.Key(host: FixtureData.buildBox, design: DesignID(rawValue: "kept"))
        let bytes = Data("other host".utf8), sha = FleetSyncProtocol.hash(bytes)
        libraries.cache.store(bytes, sha256: sha, in: kept)
        libraries.cache.setPaths(["kept": sha], for: kept)
        do { try await app.forget(host: ref.host) } catch { check(false, "fixture full host Forget succeeded"); return }
        check(canvas == nil, "full Forget releases the unmounted iPad canvas")
        check(phone.indexes[ref] == nil && phone.comments[ref] == nil && phone.source(ref) == nil,
              "full Forget evicts phone indexes/comments/source")
        check(libraries.cache.paths(.init(host: ref.host, design: ref.design)).isEmpty
              && libraries.cache.file(kept, path: "kept") == bytes, "full Forget purges only this host's design cache")
        weak var transient = pad.canvas(PadDesignRef(host: ref.host, design: ref.design))
        check(transient == nil && libraries.cache.isForgotten(host: ref.host), "stale design lookup cannot recreate the canvas cache")
    }

    static func forgottenAutomation(_ app: MobileApp) async {
        let gate = ClientStateGate<[AutomationRun]>()
        var reads = 0
        let store = AutomationsStore.of(app.hosts, readRuns: { _, _ in
            reads += 1
            if reads == 1 { return try await gate.wait() }
            return []
        })
        guard let gone = app.hosts.hosts.first(where: { !$0.state.automations.isEmpty }),
              let automation = gone.state.automations.first else { check(false, "automation fixture has a host"); return }
        let key = AutomationKey(host: gone.id, automation: automation.id)
        let window = app.navigator.loopWindow
        window.chosen = key
        window.confirming = .init(key: key, kind: .stop)
        let task = Task { await store.refreshRuns() }
        await FixtureWindows.wait(seconds: 5) { gate.isWaiting }
        guard gate.isWaiting else { check(false, "automation read reached gate"); return }
        AutomationsStore.forget(host: gone.id, in: app.hosts)
        gate.finish(.success([]))
        await task.value
        window.forget(host: gone.id)
        window.chosen = key
        window.confirming = .init(key: key, kind: .stop)
        check(window.chosen == nil && window.confirming == nil && store.details.keys.allSatisfy { $0.host != gone.id },
              "forgotten automation replies and selection cannot recreate host state")
        check(store.model.rows.allSatisfy { $0.key.host != gone.id } && !store.model.rows.isEmpty,
              "forget removes only one host's automations")
    }

    static func sceneOwnershipAndForget(_ app: MobileApp) {
        let a = MobileNavigator(), b = MobileNavigator()
        let ref = FixtureData.ref(FixtureData.preview)
        a.settingsSelection.page = .instructions
        a.composerPresentation.state(for: ref).choosingModel = true
        a.composerPresentation.state(for: ref).showingContext = true
        a.commitPopover = ref
        check(b.settingsSelection.page == .general, "Settings page belongs to its window")
        check(!b.composerPresentation.state(for: ref).choosingModel && !b.composerPresentation.state(for: ref).showingContext,
              "composer sheets open in one window only")
        b.commitPopover = nil
        check(a.commitPopover == ref, "closing another window's commit does not close this one")
        a.forget(host: ref.host)
        check(a.commitPopover == nil && !a.composerPresentation.state(for: ref).showingContext, "forget clears scene-local host state")

        let forgotten = AgentRef(host: UUID(), agent: AgentID(rawValue: "forgotten"))
        let kept = AgentRef(host: UUID(), agent: AgentID(rawValue: "kept"))
        weak var composer = ComposerStates.shared.state(for: forgotten)
        weak var review = ReviewStores.shared.store(for: forgotten)
        weak var commit = CommitStores.shared.store(for: forgotten, hosts: app.hosts)
        let keptComposer = ComposerStates.shared.state(for: kept)
        let keptReview = ReviewStores.shared.store(for: kept)
        ComposerStates.shared.forget(host: forgotten.host)
        ReviewStores.shared.forget(host: forgotten.host)
        CommitStores.shared.forget(host: forgotten.host)
        check(composer == nil && review == nil && commit == nil, "forget releases unmounted per-host stores")
        check(ComposerStates.shared.state(for: kept) === keptComposer && ReviewStores.shared.store(for: kept) === keptReview,
              "forget keeps other hosts' drafts and reviews")
        ComposerStates.shared.forget(host: kept.host)
        ReviewStores.shared.forget(host: kept.host)
    }

    /// Two windows over one set of hosts choose, open and ask on their own.
    static func lookingBelongsToItsWindow(_ app: MobileApp) {
        let a = MobileNavigator(), b = MobileNavigator()
        let store = ForgeStore(hosts: app.hosts)
        let item = ForgeItemKey(host: FixtureData.studio, ref: ForgeItemRef(kind: .pullRequest, repo: "acme/payments", number: 31))
        let loop = AutomationKey(host: FixtureData.studio, automation: AutomationID(rawValue: "acme-loop"))
        let board = DesignBoardKey(ref: DesignsFixtures.ref(DesignsFixtures.checkout), route: DesignsFixtures.phone)
        a.forgeWindow.choose(item, in: store)
        a.forgeWindow.sheet = ForgeSheet(key: item, kind: .merge)
        a.forgeWindow.mergeDraft.deleteBranch = false
        b.forgeWindow.sheet = ForgeSheet(key: item, kind: .merge)
        check(b.forgeWindow.mergeDraft == ForgeMergeDraft(), "merge choices are made in one window only")
        b.forgeWindow.sheet = nil
        check(a.forgeWindow.mergeDraft.deleteBranch == false, "closing another window's sheet keeps this one's choices")
        a.forgeWindow.padFile = "ledger/outbox.go"
        a.loopWindow.chosen = loop
        a.loopWindow.confirming = .init(key: loop, kind: .stop)
        let work = a.boardWindow.work(board)
        work.board = DesignsFixtures.trend
        work.text = "Label the drop-off"
        check(b.forgeWindow.chosen == nil && b.forgeWindow.sheet == nil && b.forgeWindow.padFile == nil,
              "an item, its sheet and its file open in one window only")
        check(b.loopWindow.chosen == nil && b.loopWindow.confirming == nil, "a loop is chosen and asked about in one window only")
        check(a.boardWindow.work(board) === work && b.boardWindow.work(board).board == nil && b.boardWindow.work(board).text.isEmpty,
              "a board is swiped to and commented on in one window only")
        a.forget(host: FixtureData.studio)
        check(a.forgeWindow.chosen == nil && a.forgeWindow.sheet == nil && a.forgeWindow.padFile == nil
              && a.loopWindow.chosen == nil && a.loopWindow.confirming == nil && a.boardWindow.work(board) !== work, "forget clears what the window was looking at")
    }

    static func navigation() {
        let a = FixtureData.ref(FixtureData.preview)
        let b = AgentRef(host: a.host, agent: AgentID(rawValue: "another-thread"))
        let routes: [MobileRoute] = [.review(.diff(b, path: "file.swift")), .subagents(.list(b)), .terminal(.panes(b))]
        for route in routes {
            let nav = MobileNavigator()
            nav.adopt(.pad)
            nav.open(.thread(a))
            nav.adopt(.phone)
            nav.homePath = [.thread(b), route]
            check(nav.selectedThread == b, "a compact child route belongs to its current thread")
            nav.adopt(.pad)
            check(nav.padSelection == b && nav.padPath.isEmpty && nav.sidePane.isOpen && nav.sidePane.tab == route.sidePaneTab,
                  "unfolding opens the thread's pushed screen as its side-pane tab, not stale thread A")
            let restored = MobileNavigator()
            restored.restore(nav.restoration, hosts: [a.host])
            check(restored.padSelection == b && restored.sidePane.isOpen && restored.sidePane.tab == route.sidePaneTab,
                  "restoration keeps the open pane and its tab")
            restored.adopt(.phone)
            check(restored.homePath == [.thread(b)], "folding keeps the thread; the pane waits for the next unfold")
            restored.adopt(.pad)
            check(restored.padSelection == b && restored.sidePane.isOpen, "unfolding again brings the pane back")
        }
        let fromNeedsYou = MobileNavigator()
        fromNeedsYou.homePath = [.home(.needsYou), .thread(b), .review(.diff(b, path: "file.swift"))]
        fromNeedsYou.adopt(.pad)
        check(fromNeedsYou.selectedThread == b && fromNeedsYou.padPath == [.home(.needsYou), .thread(b)]
              && fromNeedsYou.sidePane.tab == .changes, "a pushed thread after Home keeps its child screen, in its pane")
        fromNeedsYou.adopt(.phone)
        check(fromNeedsYou.homePath == [.home(.needsYou), .thread(b)], "a Home prefix and thread stack round trip without duplication")
        let opened = MobileNavigator()
        opened.adopt(.pad)
        opened.open(.thread(a))
        opened.open(.home(.automations))
        opened.open(.subagents(.run(b, runID: "run-1")))
        check(opened.padSelection == b && opened.padPath.isEmpty && opened.sidePane.tab == .subagents
              && SubagentInspection.of(opened).selected(in: b) == "run-1", "a run opened on iPad shows in the pane beside its thread")
        let nav = MobileNavigator()
        nav.padSelection = a
        nav.tab = .settings
        nav.settingsPath = [.settings(.instructions)]
        nav.adopt(.pad)
        check(nav.padSelection == nil && nav.padPath.last == .settings(.instructions), "Settings never revives an old thread")
        nav.adopt(.phone)
        check(nav.tab == .settings && nav.settingsPath == [.settings(.instructions)], "Settings stays in its own tab")
        nav.settingsPath = []
        nav.adopt(.pad)
        check(nav.padPath == [.settings(.root)], "the empty Settings stack is Settings, not Home")
        nav.adopt(.phone)
        check(nav.tab == .settings && nav.settingsPath.isEmpty, "Settings root round trips")
        nav.adopt(.pad)
        nav.settingsSelection.page = .instructions
        nav.listDrawn(.settings(.root), beside: true)
        nav.adopt(.phone)
        check(nav.settingsPath == [.settings(.instructions)], "a page chosen beside the Settings list stays as the window narrows")
        nav.settingsPath = []
        nav.tab = .home
        nav.homePath = [.home(.needsYou)]
        nav.adopt(.pad)
        nav.adopt(.phone)
        check(nav.tab == .home && nav.homePath == [.home(.needsYou)], "a non-thread destination round trips")
        tabs()
        poses()
    }

    /// Where a thread's tools go in each of the windows that draw them.
    private enum Pose: String, CaseIterable {
        case closed, flat, book, bookBesidePane, laptop, laptopOnAnother
    }

    /// Every row of the thread menu (and a changed file's diff) shows something in every pose.
    static func poses() {
        let a = FixtureData.ref(FixtureData.preview)
        let tools = PadSidePaneTab.allCases.map { (MobileRoute.paneScreen($0, thread: a), $0) }
            + [(MobileRoute.review(.diff(a, path: "file.swift")), PadSidePaneTab.changes)]
        for pose in Pose.allCases {
            for (route, tool) in tools {
                let nav = posed(pose, on: a)
                nav.open(route)
                let pushed = nav.padPath == [route] && !nav.sidePane.isOpen && nav.presented == nil
                let sheet = nav.presented?.route == route && !nav.sidePane.isOpen && nav.padPath.isEmpty
                let visible: Bool = switch pose {
                case .closed: tool == .sideChat ? nav.presented?.route == route : nav.homePath == [.thread(a), route]
                case .flat: nav.sidePane.isOpen && nav.sidePane.tab == tool && nav.padPath.isEmpty && nav.presented == nil
                case .book: tool == .sideChat ? sheet : pushed
                case .bookBesidePane:
                    tool == .sideChat ? nav.presented?.route == route && nav.padPath.isEmpty
                        : nav.sidePane.isOpen && nav.sidePane.tab == tool && nav.padPath.isEmpty && nav.presented == nil
                case .laptop, .laptopOnAnother:
                    switch tool {
                    case .sideChat: sheet
                    case .terminal, .changes:
                        nav.sidePane.arrangedTab == (tool == .terminal ? .terminal : .changes)
                            && nav.padPath.isEmpty && !nav.sidePane.isOpen && nav.presented == nil
                    default: pushed
                    }
                }
                let arranged = (pose != .laptop && pose != .laptopOnAnother) || nav.sidePane.arranged == a
                check(visible && arranged && nav.selectedThread == a, "\(pose.rawValue): \(tool.title) is on screen")
            }
        }
        let terminal = posed(.laptop, on: a)
        terminal.open(.paneScreen(.changes, thread: a))
        terminal.open(.paneScreen(.terminal, thread: a))
        check(terminal.padPath.isEmpty && terminal.sidePane.arrangedTab == .terminal, "laptop: Terminal returns to the arrangement's own")
        let folded = posed(.flat, on: a)
        folded.open(.paneScreen(.terminal, thread: a))
        folded.poseLaptop(true)
        check(folded.sidePane.arrangedTab == .terminal, "folding with the pane on Terminal keeps the terminal")
        let comparing = posed(.flat, on: a)
        comparing.open(.paneScreen(.changes, thread: a))
        comparing.poseLaptop(true)
        check(comparing.sidePane.arrangedTab == .changes, "folding with the pane on Changes keeps the changes")
        let reading = posed(.flat, on: a)
        reading.open(.paneScreen(.files, thread: a))
        reading.poseLaptop(true)
        check(reading.sidePane.arrangedTab == .transcript, "folding with the pane elsewhere shows the transcript")
        folded.poseLaptop(false)
        folded.sidePane.arranged = nil
        folded.sidePane.isOpen = false
        folded.poseLaptop(true)
        check(folded.sidePane.arrangedTab == .transcript && folded.sidePane.arranged == a,
              "folding again with the pane closed shows the transcript")
        let b = FixtureData.ref(FixtureData.deletion)
        let chose = posed(.flat, on: a)
        chose.open(.paneScreen(.terminal, thread: a))
        chose.poseLaptop(true)
        chose.sidePane.arrangedTab = .transcript
        chose.open(.thread(b))
        chose.arrangeLaptop()
        check(chose.sidePane.arrangedTab == .transcript && chose.sidePane.arranged == b, "laptop: another thread keeps the Transcript chosen")
        let shut = posed(.laptop, on: a)
        let files = MobileRoute.paneScreen(.files, thread: a)
        shut.open(files)
        shut.adopt(.phone)
        check(shut.homePath == [.thread(a), files], "laptop: closing keeps the pushed screen")
        shut.adopt(.pad)
        check(shut.padPath == [files] && !shut.sidePane.isOpen, "laptop: opening again keeps it over the arrangement")
        shut.sidePane.arranged = nil
        check(shut.padPath.isEmpty && shut.sidePane.isOpen && shut.sidePane.tab == .files,
              "the arrangement's end moves the pushed screen into the pane")
        changesAboveTheFold(a, b)
        bookTurns(a, b)
    }

    /// Changes in the laptop pose's switch (DuoLaptopChanges): its list, a file's diff over it, and the outer display.
    private static func changesAboveTheFold(_ a: AgentRef, _ b: AgentRef) {
        let diff = MobileRoute.review(.diff(a, path: "file.swift"))
        let nav = posed(.laptop, on: a)
        nav.open(diff)
        check(nav.sidePane.arrangedTab == .changes && nav.sidePane.arrangedDiff == "file.swift" && nav.padPath.isEmpty,
              "laptop: a file's diff opens above the fold")
        nav.arrangedBack()
        check(nav.sidePane.arranged == a && nav.sidePane.arrangedTab == .changes && nav.sidePane.arrangedDiff == nil,
              "laptop: Back from a diff returns to the list")
        ReviewHooks.open(thread: a, file: "file.swift", navigator: nav)
        check(nav.showsArrangedChanges(a) && nav.sidePane.arrangedDiff == "file.swift" && nav.padPath.isEmpty,
              "laptop: a changes card's file opens its diff over the list")
        nav.open(.thread(b))
        nav.arrangeLaptop()
        check(nav.sidePane.arrangedTab == .changes && nav.sidePane.arrangedDiff == nil,
              "laptop: another thread shows its own list")
        nav.queuedReview = b
        nav.sidePane.arrangedTab = .transcript
        check(nav.queuedReview == nil, "laptop: leaving Changes in the switch leaves the review queue")
        nav.open(.paneScreen(.changes, thread: b))
        nav.queuedReview = b
        nav.arrangedBack()
        check(nav.queuedReview == nil && nav.sidePane.arranged == nil, "laptop: Back from the list leaves the arrangement and the queue")
        let beside = posed(.flat, on: a)
        beside.open(.paneScreen(.changes, thread: a))
        beside.poseLaptop(true)
        beside.queuedReview = a
        beside.arrangedBack()
        check(beside.queuedReview == a && beside.sidePane.isOpen && beside.sidePane.tab == .changes,
              "laptop: Back to a pane on Changes keeps the review queue")
        let shown = posed(.laptop, on: a)
        shown.open(.paneScreen(.changes, thread: a))
        shown.queuedReview = a
        shown.leaveArrangement(showingPane: true)
        check(shown.queuedReview == a, "laptop: showing the side pane on Changes keeps the review queue")

        let shut = posed(.laptop, on: a)
        shut.open(.paneScreen(.changes, thread: a))
        shut.adopt(.phone)
        check(shut.homePath == [.thread(a)] && shut.sidePane.arranged == a && shut.sidePane.arrangedTab == .changes,
              "laptop: closing keeps Changes above the composer")
        shut.open(.paneScreen(.changes, thread: a))
        check(shut.homePath == [.thread(a)], "laptop: closed, the menu's Changes pushes no second screen of them")
        let reading = posed(.laptop, on: a)
        reading.open(diff)
        reading.adopt(.phone)
        check(reading.homePath == [.thread(a), diff], "laptop: closing pushes the open diff over the thread")
        reading.adopt(.pad)
        check(reading.padPath.isEmpty && reading.sidePane.arrangedDiff == "file.swift", "laptop: opening again puts the diff back above the fold")
        let covered = posed(.laptop, on: a)
        let runs = MobileRoute.paneScreen(.subagents, thread: a)
        covered.open(diff)
        covered.open(runs)
        covered.adopt(.phone)
        check(covered.homePath == [.thread(a), diff, runs] && covered.sidePane.arrangedDiff == nil,
              "laptop: closing puts the open diff under the tool over the thread")
        covered.adopt(.pad)
        check(covered.padPath == [runs] && covered.sidePane.arrangedDiff == "file.swift",
              "laptop: opening again keeps the tool over the diff above the fold")
    }

    /// Laptop, book and laptop again brings back what was above the fold, whichever of `PadShell`'s handlers runs first.
    private static func bookTurns(_ a: AgentRef, _ b: AgentRef) {
        func toBook(_ nav: MobileNavigator, endsFirst: Bool) {
            nav.poseLaptop(false)
            if endsFirst { nav.endArrangementForBook() }
            nav.padFolded = true
            nav.padFoldChanged(true)
            if !endsFirst { nav.endArrangementForBook() }
        }
        func toLaptop(_ nav: MobileNavigator, posesFirst: Bool) {
            if posesFirst { nav.poseLaptop(true) }
            nav.padFolded = false
            nav.padFoldChanged(false)
            nav.takePaneScreens()
            if !posesFirst { nav.poseLaptop(true) }
        }
        for endsFirst in [true, false] {
            for posesFirst in [true, false] {
                let order = "\(endsFirst ? "ends" : "folds") first, \(posesFirst ? "poses" : "folds") first back"
                let changed = posed(.laptop, on: a)
                changed.open(.review(.diff(a, path: "file.swift")))
                toBook(changed, endsFirst: endsFirst)
                toLaptop(changed, posesFirst: posesFirst)
                check(changed.sidePane.arranged == a && changed.sidePane.arrangedTab == .changes && changed.sidePane.arrangedDiff == "file.swift"
                      && changed.padPath.isEmpty, "\(order): the diff is above the fold again")
                let later = posed(.laptop, on: a)
                toBook(later, endsFirst: endsFirst)
                later.open(.review(.diff(a, path: "file.swift")))
                toLaptop(later, posesFirst: posesFirst)
                check(later.showsArrangedChanges(a) && later.sidePane.arrangedDiff == "file.swift" && later.padPath.isEmpty,
                      "\(order): a diff opened in the book pose is above the fold")
                for tool in [PadSidePaneTab.files, .subagents, .browser] {
                    let route = MobileRoute.paneScreen(tool, thread: a)
                    let nav = posed(.laptop, on: a)
                    nav.open(route)
                    toBook(nav, endsFirst: endsFirst)
                    check(nav.sidePane.arranged == nil, "\(order): the book pose ends the arrangement")
                    toLaptop(nav, posesFirst: posesFirst)
                    check(nav.sidePane.arranged == a && nav.padPath == [route], "\(order): \(tool.title) is over the thread again")
                }
                let terminal = posed(.laptop, on: a)
                terminal.open(.paneScreen(.terminal, thread: a))
                toBook(terminal, endsFirst: endsFirst)
                toLaptop(terminal, posesFirst: posesFirst)
                check(terminal.sidePane.arranged == a && terminal.sidePane.arrangedTab == .terminal, "\(order): the terminal is above the fold again")
                let reading = posed(.flat, on: a)
                reading.open(.paneScreen(.terminal, thread: a))
                reading.poseLaptop(true)
                reading.sidePane.arrangedTab = .transcript
                toBook(reading, endsFirst: endsFirst)
                toLaptop(reading, posesFirst: posesFirst)
                check(reading.sidePane.arranged == a && reading.sidePane.arrangedTab == .transcript, "\(order): the transcript chosen stays")
                // Changes chosen in the switch, or carried from the pane it was folded with.
                for start in [Pose.laptop, .flat] {
                    let switched = posed(start, on: a)
                    switched.open(.paneScreen(.changes, thread: a))
                    switched.poseLaptop(true)
                    toBook(switched, endsFirst: endsFirst)
                    switched.open(.paneScreen(.terminal, thread: a))
                    toLaptop(switched, posesFirst: posesFirst)
                    check(switched.sidePane.arranged == a && switched.sidePane.arrangedTab == .terminal && switched.padPath.isEmpty,
                          "\(order), from \(start.rawValue): a Terminal opened in the book pose is above the fold")
                }
            }
        }
        let closed = posed(.laptop, on: a)
        closed.open(.paneScreen(.files, thread: a))
        toBook(closed, endsFirst: true)
        closed.sidePane.isOpen = false
        toLaptop(closed, posesFirst: true)
        check(closed.sidePane.arranged == a && closed.padPath.isEmpty, "a tool closed in the book pose stays closed")
        let other = posed(.laptop, on: a)
        other.open(.paneScreen(.terminal, thread: a))
        toBook(other, endsFirst: true)
        other.open(.thread(b))
        other.open(.thread(a))
        toLaptop(other, posesFirst: true)
        check(other.sidePane.arrangedTab != .terminal, "another thread chosen in the book pose forgets the arrangement")
        let flat = posed(.laptop, on: a)
        flat.open(.paneScreen(.terminal, thread: a))
        toBook(flat, endsFirst: true)
        flat.forgetBookReturn()
        toLaptop(flat, posesFirst: true)
        check(flat.sidePane.arrangedTab != .terminal, "laid flat, the next fold reads the pane")
    }

    private static func posed(_ pose: Pose, on thread: AgentRef) -> MobileNavigator {
        let nav = MobileNavigator()
        if pose != .closed { nav.adopt(.pad) }
        nav.open(.thread(pose == .laptopOnAnother ? FixtureData.ref(FixtureData.deletion) : thread))
        if pose == .book { nav.padFolded = true }
        if pose == .bookBesidePane {
            nav.open(.paneScreen(.changes, thread: thread))
            nav.padFolded = true
        }
        if pose == .laptop || pose == .laptopOnAnother { nav.poseLaptop(true) }
        return nav
    }

    /// Which tab a route lands in on iPhone (DuoClosedHome's five tabs).
    static func tabs() {
        typealias Tab = MobileNavigator.Tab
        let a = FixtureData.ref(FixtureData.preview)
        let landings: [(MobileRoute, Tab, Tab, String)] = [
            (.settings(.fleet), .home, .settings, "a Settings page"),
            (.home(.more), .home, .settings, "More is Settings now"),
            (.home(.automations), .home, .automations, "Automations is its tab"),
            (.automations(.detail(host: a.host, automation: AutomationID(rawValue: "x"))), .home, .automations, "an automation"),
            (.designs(.list), .home, .designs, "Designs is its tab"),
            (.designs(.design(HostDesignRef(host: a.host, design: DesignID(rawValue: "d")))), .settings, .designs, "a design"),
            (.designs(.systems), .settings, .settings, "design systems stay in Settings"),
            (.designs(.systems), .designs, .designs, "design systems stay in Designs"),
            (.projects(.list), .home, .projects, "Projects is its tab"),
            (.home(.needsYou), .projects, .home, "Needs you is Home's"),
            (.thread(a), .projects, .projects, "a thread opens over the tab that opened it"),
            (.thread(a), .settings, .home, "a thread never opens in Settings"),
            (.search(.search(query: "")), .designs, .designs, "search opens where it was asked"),
        ]
        for (route, from, to, name) in landings {
            check(Tab.landing(of: route, from: from) == to, "tab: \(name)")
        }
        let nav = MobileNavigator()
        nav.tab = .projects
        nav.projectsPath = [.projects(.tasks(LogicalProjectRef(home: .host(a.host), id: ProjectID(rawValue: "p"))))]
        nav.open(.projects(.list))
        check(nav.tab == .projects && nav.projectsPath.isEmpty, "a tab's root empties its stack")
        nav.open(.thread(a))
        check(nav.tab == .projects && nav.projectsPath == [.thread(a)], "a thread pushes on the tab on show")
        nav.tab = .settings
        nav.reveal(.thread(a))
        check(nav.tab == .home && nav.homePath == [.thread(a)], "a notification's thread lands in Home")
        nav.open(.home(.more))
        check(nav.tab == .settings && nav.settingsPath.isEmpty, "More opens Settings' root")
        nav.tab = .automations
        nav.automationsPath = [.automations(.detail(host: a.host, automation: AutomationID(rawValue: "x")))]
        nav.adopt(.pad)
        check(nav.padPath.first == .home(.automations) && nav.padPath.count == 2, "widening puts the tab's root under its stack")
        nav.adopt(.phone)
        check(nav.tab == .automations && nav.automationsPath.count == 1, "narrowing returns to the tab without its root")
        let old = #"{"pad":false,"tab":{"settings":{}},"homePath":[],"settingsPath":[],"padPath":[]}"#
        let decoded = try? JSONDecoder().decode(MobileNavigator.Restoration.self, from: Data(old.utf8))
        check(decoded?.tab == .settings && decoded?.designsPath == [], "a window saved with two tabs restores")
        let removed = #"{"pad":false,"tab":{"settings":{}},"homePath":[],"settingsPath":[{"settings":{"_0":{"defaults":{}}}},{"settings":{"_0":{"fleet":{}}}}],"padPath":[]}"#
        let kept = try? JSONDecoder().decode(MobileNavigator.Restoration.self, from: Data(removed.utf8))
        check(kept?.settingsPath == [.settings(.fleet)], "a saved screen a later version removed is dropped, the rest restore")
        let restored = MobileNavigator()
        restored.restore(MobileNavigator.Restoration(pad: false, tab: .home, homePath: [.home(.more), .thread(a)], settingsPath: [],
                                                     padSelection: nil, padPath: []), hosts: [a.host])
        check(restored.homePath == [.thread(a)], "a saved More on Home's stack is dropped")
    }

    /// The phone locks while a new thread's start is held: the answer is lost, and the host's state after it is back decides.
    static func heldStartAcrossBackground(_ app: MobileApp) async {
        let route = MobileRoute.newThread(.compose(host: nil))
        let original = FixtureData.ref(FixtureData.preview)
        guard app.hosts.host(original.host)?.supports(RemoteProtocol.createAgentIDCapability) == true,
              let fixture = FixtureHost.running(original.host) else { check(false, "held start fixture prepared"); return }
        await FixtureWindows.wait(seconds: 5) { app.hosts.host(original.host)?.phase == .connected }
        for started in [true, false] {
            let nav = MobileNavigator()
            nav.open(.thread(original))
            nav.present(route)
            let gate = ClientStateGate<AgentID>()
            var chosen: AgentID?
            var receipt: Agent.CreationReceipt?
            let model = NewThreadModel(hosts: app.hosts, threads: app.threads, navigator: nav, preferredHost: original.host,
                                       context: original, create: { _, draft, _, id, proof in
                let wire = RemoteRequest.createAgent(id: 1, spaceID: draft.spaceID, cwd: draft.cwd, model: draft.model,
                                                      thinking: draft.thinking, initialPrompt: draft.initialPrompt, agentID: id)
                try proof.record(wire)
                receipt = CreationProof.digest(wire).map { Agent.CreationReceipt(caller: "fixture", digest: $0, spaceID: draft.spaceID) }
                chosen = id
                return try await gate.wait()
            })
            model.begin()
            model.setWorktree(false)
            model.prompt = "Start across a lock"
            await FixtureWindows.wait(seconds: 5) { model.blocker == nil }
            let starting = model.start()
            await FixtureWindows.wait(seconds: 5) { gate.isWaiting }
            guard gate.isWaiting, let chosen, let spaceID = model.spaceID else { check(false, "held start reached the gate"); return }
            app.hosts.setForeground(false)
            gate.finish(.failure(RemoteHostClientError.disconnected))
            try? await Task.sleep(for: .milliseconds(500))
            check(model.starting && model.errorText == nil, "a start whose answer is lost in the background is not yet a failure")
            if started {
                var state = fixture.data.state
                let tabID = TabID(rawValue: "tab-held")
                let pane = LeafPane(sessionID: SessionID(), cwd: "/tmp", agentID: chosen)
                state.tabs.append(ShepherdCore.Tab(id: tabID, spaceID: spaceID, order: 99, layout: .leaf(pane)))
                var created = Agent(id: chosen, name: "Held start", spaceID: spaceID, tabID: tabID, paneID: pane.id, nameIsFinal: true)
                created.creationReceipt = receipt
                state.agents.append(created)
                fixture.serveState(state)
            }
            app.hosts.setForeground(true)
            await starting?.value
            if started {
                check(model.errorText == nil && !model.starting && nav.presented == nil && nav.selectedThread?.agent == chosen,
                      "a thread the host started opens with no error")
            } else {
                check(model.errorText != nil && !model.starting && model.prompt == "Start across a lock" && nav.selectedThread == original,
                      "a thread the host never started keeps the draft and says why")
            }
            fixture.serveState(nil)
            app.hosts.retry(original.host)
            // The next round, and the checks after this one, use this host.
            await FixtureWindows.wait("the held start's host to be back", seconds: 5) { app.hosts.host(original.host)?.phase == .connected }
        }
    }

    static func creation(_ app: MobileApp) async {
        let route = MobileRoute.newThread(.compose(host: nil))
        let original = FixtureData.ref(FixtureData.preview)
        for replacement in [nil, route, .settings(.host(nil))] as [MobileRoute?] {
            let nav = MobileNavigator()
            nav.open(.thread(original))
            nav.present(route)
            let gate = ClientStateGate<AgentID>()
            var received: (NewThreadCreation, [NativeImage])?
            var chosen: AgentID?
            let model = NewThreadModel(hosts: app.hosts, threads: app.threads, navigator: nav, preferredHost: original.host,
                                       context: original, create: { _, request, images, id, _ in
                received = (request, images)
                chosen = id
                return try await gate.wait()
            })
            model.begin()
            model.setWorktree(false)
            model.prompt = "Inspect this image"
            guard let attachment = NewThreadFixtures.image(.systemTeal, name: "reference") else {
                check(false, "image fixture prepared"); return
            }
            model.add(attachment)
            await FixtureWindows.wait(seconds: 5) { model.blocker == nil }
            guard model.blocker == nil else { check(false, "creation became ready"); return }
            let starting = model.start()
            await FixtureWindows.wait(seconds: 5) { gate.isWaiting }
            guard gate.isWaiting else { check(false, "creation reached the gate"); return }
            check(received?.0.initialPrompt == "Inspect this image" && received?.1 == [attachment.image],
                  "prompt and images are captured by one creation request")
            let namesIt = app.hosts.host(original.host)?.supports(RemoteProtocol.createAgentIDCapability) == true
            check((chosen != nil) == namesIt, "the phone names the new thread exactly when its host takes the name")
            if let replacement { nav.dismissPresented(); nav.present(replacement) }
            let owner = nav.presented?.id
            let created = AgentID(rawValue: "fixture-created")
            gate.finish(.success(created))
            await starting?.value
            if replacement != nil {
                check(nav.presented?.id == owner && nav.selectedThread == original, "an old creation cannot dismiss a replacement sheet")
            } else {
                await FixtureWindows.wait(seconds: 5) { nav.selectedThread?.agent == created }
                check(nav.presented == nil && nav.selectedThread?.agent == created, "the owning sheet opens the created thread")
            }
        }
        // The actual client's frame preflight rejects before any create reaches FixtureHost.
        if let client = app.hosts.host(original.host)?.connectedClient,
           let space = app.hosts.host(original.host)?.state.spaces.first,
           client.capabilities.contains(RemoteProtocol.createAgentImagesCapability) {
            do {
                _ = try await client.createAgent(spaceID: space.id, cwd: nil, model: nil, thinking: nil,
                                                 initialPrompt: "Inspect", initialImages: [NativeImage(mimeType: "image/png", data: Data(count: 1_000_000))])
                check(false, "oversized encoded image was refused before creation")
            } catch RemoteHostClientError.rejected(let code, _) {
                check(code == "too_large", "an image under maxBytes but over the encoded frame cap is refused")
            } catch { check(false, "frame preflight returned the wrong failure") }
        } else { check(false, "fixture host supports atomic image creation") }
        // A rejected create retains the form's attachments; there is no one-shot first-send task.
        let nav = MobileNavigator()
        nav.present(route)
        let model = NewThreadModel(hosts: app.hosts, threads: app.threads, navigator: nav, preferredHost: original.host,
                                   context: original, create: { _, _, _, _, _ in
            throw RemoteHostClientError.rejected(code: "too_large", message: "Image exceeds the frame limit.")
        })
        model.begin()
        model.setWorktree(false)
        model.prompt = "Inspect this image"
        if let image = NewThreadFixtures.image(.systemTeal, name: "retained") { model.add(image) }
        let attachments = model.attachments.map(\.id)
        await FixtureWindows.wait(seconds: 5) { model.blocker == nil }
        await model.start()?.value
        check(!model.starting && model.errorText != nil && model.attachments.map(\.id) == attachments && nav.presented != nil,
              "creation rejection preserves images and the form")
    }

    static func review(_ app: MobileApp) async {
        let path = "file.swift"
        let revision = ChangesRevision(old: "aaaa", new: "bbbb")
        let entry = ChangesFile(path: path, status: .modified, added: 1, removed: 1)
        let oldGate = ClientStateGate<RemoteAgentResult>()
        let newGate = ClientStateGate<RemoteAgentResult>()
        var requests: [ChangesOptions] = []
        func diff(_ word: String) -> ChangesFileDiff {
            ChangesFileDiff(file: DiffFile(oldPath: path, newPath: path, displayPath: path,
                                          isNew: false, isDeleted: false, isRenamed: false, isBinary: false,
                                          hunks: [DiffHunk(header: "@@ -1 +1 @@", lines: [DiffLine(kind: .added, text: word, oldLine: nil, newLine: 1, id: 1)])]))
        }
        let store = ReviewStore(ref: FixtureData.ref(FixtureData.preview)) { _, _, query in
            switch query {
            case .changesList(let scope, _, _):
                return .changesList(ChangesList(scope: scope, revision: revision,
                                               comparison: ChangesComparison(head: "working", base: "HEAD"), files: [entry]))
            case .changesFile(_, _, _, let options, _):
                requests.append(options)
                if requests.count == 1 { return try await oldGate.wait() }
                if requests.count == 2 { return try await newGate.wait() }
                return .changesFile(diff(options.fullFiles ? "whole" : "ignore whitespace"))
            default: throw RemoteHostClientError.rejected(code: "fixture", message: "No overview needed")
            }
        }
        await store.load(hosts: app.hosts)
        let originalLoad = store.ensure(path)
        await FixtureWindows.wait(seconds: 5) { oldGate.isWaiting }
        guard oldGate.isWaiting else { check(false, "review reached the file gate"); return }
        store.setIgnoreWhitespace(true)
        await FixtureWindows.wait(seconds: 5) { newGate.isWaiting }
        guard newGate.isWaiting else {
            oldGate.finish(.success(.changesFile(diff("stale"))))
            await originalLoad?.value
            check(false, "new options reached the file gate"); return
        }
        check(requests.count == 2 && requests.last?.ignoreWhitespace == true, "same-revision options fetch new hunks")
        oldGate.finish(.success(.changesFile(diff("stale"))))
        await originalLoad?.value
        check(store.diff(path) == nil, "an old-options response cannot replace current hunks")
        check(store.ensure(path) == nil, "an old completion cannot clear the newer request's in-flight marker")
        newGate.finish(.success(.changesFile(diff("ignore whitespace"))))
        await FixtureWindows.wait(seconds: 5) { store.diff(path)?.hunks.first?.lines.first?.text == "ignore whitespace" }
        check(store.diff(path)?.hunks.first?.lines.first?.text == "ignore whitespace", "new-options hunks are shown")
        store.setFullFiles(true)
        await FixtureWindows.wait(seconds: 5) { store.diff(path)?.hunks.first?.lines.first?.text == "whole" }
        check(requests.last?.fullFiles == true && !store.opensGaps, "Full files loads whole-file hunks at the same revision")
        await reviewOverviewRequests(app)
    }

    /// Hide whitespace and Load full files change only the diff: the list loads again and a current overview stays. One still on
    /// its way is asked for again, as the toggle drops its reply.
    static func reviewOverviewRequests(_ app: MobileApp) async {
        var lists = 0
        var overviews = 0
        var gates: [ClientStateGate<RemoteAgentResult>] = []
        var gated = false
        func overview(_ branch: String) -> RemoteAgentResult {
            .changesOverview(ChangesOverview(repository: "/tmp", branch: branch, defaultScope: .uncommitted))
        }
        let store = ReviewStore(ref: FixtureData.ref(FixtureData.preview)) { _, _, query in
            switch query {
            case .changesList(let scope, _, _):
                lists += 1
                return .changesList(ChangesList(scope: scope, revision: ChangesRevision(old: "aaaa", new: "bbbb"),
                                               comparison: ChangesComparison(head: "working", base: "HEAD"), files: []))
            case .changesOverview:
                overviews += 1
                guard gated else { return overview("overview \(overviews)") }
                let gate = ClientStateGate<RemoteAgentResult>()
                gates.append(gate)
                return try await gate.wait()
            default: throw RemoteHostClientError.rejected(code: "fixture", message: "Only the list and overview are served")
            }
        }
        /// The list and overview requests `action` made, once its load is over.
        func requests(_ action: () -> Void) async -> [Int] {
            let before = (lists, overviews)
            action()
            await FixtureWindows.wait(seconds: 5) { lists > before.0 && !store.loading }
            return [lists - before.0, overviews - before.1]
        }
        await store.load(hosts: app.hosts)
        check(overviews == 1 && store.overview?.branch == "overview 1", "the first load asks for the overview once")
        let whitespace = await requests { store.setIgnoreWhitespace(true) }
        check(whitespace == [1, 0], "Hide whitespace asks for the list alone, asked \(whitespace)")
        let whole = await requests { store.setFullFiles(true) }
        check(whole == [1, 0], "Load full files asks for the list alone, asked \(whole)")
        let refreshed = await requests { store.refresh() }
        check(refreshed == [1, 1], "Refresh asks for the list and the overview, asked \(refreshed)")
        let picked = await requests { store.pick(.staged) }
        check(picked == [1, 1], "a scope change asks for the list and the overview, asked \(picked)")

        gated = true
        let refresh = store.refresh()
        await FixtureWindows.wait(seconds: 5) { gates.count == 1 && gates[0].isWaiting }
        store.setIgnoreWhitespace(false)
        await FixtureWindows.wait(seconds: 5) { gates.count == 2 && gates[1].isWaiting }
        guard gates.count == 2 else {
            gates.forEach { $0.finish(.success(overview("dropped"))) }
            check(false, "a toggle while the overview is on its way asks for it again"); return
        }
        gates[1].finish(.success(overview("newer")))
        await FixtureWindows.wait(seconds: 5) { !store.loading }
        gates[0].finish(.success(overview("dropped")))
        await refresh?.value
        check(store.overview?.branch == "newer", "a toggle while the overview is on its way ends with the newer overview")
        let settled = await requests { store.setFullFiles(false) }
        check(settled == [1, 0], "once the newer overview is in, a toggle asks for the list alone, asked \(settled)")
    }
}

extension ClientStateChecks {
    /// A file's rows served from the store's cache still watch its colors: a view that drew them
    /// before the colors arrived has to draw them again once they do.
    static func reviewColors(_ app: MobileApp) async {
        let path = "file.swift"
        let file = DiffFile(oldPath: path, newPath: path, displayPath: path, isNew: false, isDeleted: false, isRenamed: false, isBinary: false,
                            hunks: [DiffHunk(header: "@@ -1 +1 @@", lines: [DiffLine(kind: .added, text: "let x = 1", oldLine: nil, newLine: 1, id: 1)])])
        let store = ReviewStore(ref: FixtureData.ref(FixtureData.preview)) { _, _, query in
            switch query {
            case .changesList(let scope, _, _):
                return .changesList(ChangesList(scope: scope, revision: ChangesRevision(old: "aaaa", new: "bbbb"),
                                               comparison: ChangesComparison(head: "working", base: "HEAD"),
                                               files: [ChangesFile(path: path, status: .modified, added: 1, removed: 0)]))
            case .changesFile: return .changesFile(ChangesFileDiff(file: file))
            default: throw RemoteHostClientError.rejected(code: "fixture", message: "No overview needed")
            }
        }
        await store.load(hosts: app.hosts)
        store.ensure(path)
        for split in [false, true] {
            await FixtureWindows.wait(seconds: 5) { store.texts[path] != nil }
            let rows = {
                if split { _ = store.splitRows(path) } else { _ = store.unifiedRows(path, gaps: true) }
            }
            rows()
            let changed = ClientStateFlag()
            withObservationTracking(rows, onChange: { changed.raised = true })
            store.setWordDiffs(split)
            check(changed.raised, "cached \(split ? "split" : "unified") diff rows update when their colors change")
        }
    }
}

extension ClientStateChecks {
    /// A cancelled read (the screen left, or a newer load took over) is not a failure: no error
    /// text, the files already shown stay. With nothing to show and nothing taking over, the
    /// review is idle (Try again), never a spinner. A refusal still shows.
    static func reviewCancellation(_ app: MobileApp) async {
        let path = "file.swift"
        let file = DiffFile(oldPath: path, newPath: path, displayPath: path, isNew: false, isDeleted: false, isRenamed: false, isBinary: false,
                            hunks: [DiffHunk(header: "@@ -1 +1 @@", lines: [DiffLine(kind: .added, text: "let x = 1", oldLine: nil, newLine: 1, id: 1)])])
        let list = ChangesList(scope: .uncommitted, revision: ChangesRevision(old: "aaaa", new: "bbbb"),
                               comparison: ChangesComparison(head: "working", base: "HEAD"),
                               files: [ChangesFile(path: path, status: .modified, added: 1, removed: 0)])
        var failure: Error = CancellationError()
        var listed = false
        var served = false
        var asked = 0
        let store = ReviewStore(ref: FixtureData.ref(FixtureData.preview)) { _, _, query in
            asked += 1
            switch query {
            case .changesList:
                if listed { throw failure }
                return .changesList(list)
            case .changesBranches:
                if served { return .changesBranches(ChangesBranches(defaultBase: "main", branches: [])) }
                throw failure
            case .changesFile:
                if served { return .changesFile(ChangesFileDiff(file: file)) }
                throw failure
            default: throw RemoteHostClientError.rejected(code: "fixture", message: "No overview needed")
            }
        }
        listed = true
        await store.load(hosts: app.hosts)
        await Task.yield()
        let afterFirst = asked
        check(store.loadError == nil && !store.loaded && !store.loading, "a cancelled first load shows no error and stays unloaded")
        check(store.loadIdle, "a cancelled first load with nothing after it is idle, not loading")
        check(asked == afterFirst, "reading the idle state starts no request")
        listed = false
        await store.refresh()?.value
        listed = true
        check(store.loaded && !store.loadIdle && store.entries.map(\.id) == [path], "Try again from idle loads the review")
        await store.load(hosts: app.hosts)
        check(store.loadError == nil && store.loaded && store.entries.map(\.id) == [path], "a cancelled reload keeps the files on hand")
        await store.loadBranches()
        let afterBranches = asked
        check(store.branchesError == nil && store.branches == nil && store.branchesCancelled,
              "a cancelled branch list is idle: no error, none loaded")
        check(asked == afterBranches, "reading the idle branch list starts no request")
        let fetch = store.ensure(path)
        check(fetch != nil, "the review asks for the file's hunks")
        await fetch?.value
        let afterFile = asked
        check(store.fileErrors[path] == nil && store.state(of: path) == .idle, "a cancelled file fetch is idle, not loading and not failed")
        check(asked == afterFile, "reading the idle file starts no request")
        served = true
        await store.loadBranches()
        check(store.branches != nil && !store.branchesCancelled, "Try again from an idle branch list loads it")
        await store.ensure(path)?.value
        check(store.state(of: path) == .lines, "Try again from an idle file loads its hunks")
        failure = RemoteHostClientError.rejected(code: "fixture", message: "The host refused.")
        await store.load(hosts: app.hosts)
        check(store.loadError == "The host refused.", "a refused load still shows its message")


        // Branch request A is pending, B starts and is cancelled: the picker is still loading, not idle.
        var heldBranches: CheckedContinuation<Void, Never>?
        let second = ReviewStore(ref: FixtureData.ref(FixtureData.preview)) { _, _, query in
            switch query {
            case .changesList: return .changesList(list)
            case .changesBranches:
                if heldBranches != nil { throw CancellationError() }
                await withCheckedContinuation { heldBranches = $0 }
                return .changesBranches(ChangesBranches(defaultBase: "main", branches: []))
            default: throw RemoteHostClientError.rejected(code: "fixture", message: "No overview needed")
            }
        }
        await second.load(hosts: app.hosts)
        let requestA = Task { await second.loadBranches() }
        while heldBranches == nil { await Task.yield() }
        await second.loadBranches()
        check(!second.branchesCancelled && second.branches == nil, "a cancelled branch request with another still pending is loading, not idle")
        heldBranches?.resume()
        await requestA.value
        check(second.branches != nil && !second.branchesCancelled, "the pending branch request's reply fills the list")
    }
}

private final class ClientStateFlag: @unchecked Sendable {
    var raised = false
}

@MainActor
private final class ClientStateGate<Value> {
    private var continuation: CheckedContinuation<Value, Error>?
    var isWaiting: Bool { continuation != nil }
    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func finish(_ result: Result<Value, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}
