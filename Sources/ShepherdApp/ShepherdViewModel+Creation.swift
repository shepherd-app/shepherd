import Foundation
import AppKit
import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions

extension ShepherdViewModel {
    // MARK: Spaces

    /// Every "new space" affordance opens the app's own directory browser
    /// (RootView presents it); local and remote are the same UI.
    func addSpaceFromPanel() {
        spacePickerTarget = .local
    }

    func importExistingWorktreeFromPanel(in spaceID: SpaceID) {
        guard let space = state.spaces.first(where: { $0.id == spaceID }) else { return }
        spacePickerTarget = .importWorktree(WorktreeImportTarget(
            spaceID: spaceID,
            startPath: GitWorktree.importDirectory(repo: space.path)
        ))
    }

    @discardableResult
    func importExistingCheckout(at url: URL, into spaceID: SpaceID? = nil) async -> AgentID? {
        let identity: GitWorktree.Identity
        do {
            identity = try await Task.detached(priority: .userInitiated) {
                try GitWorktree.identity(at: url.path)
            }.value
        } catch {
            fail("Couldn’t import the worktree", error)
            return nil
        }

        let space: Space
        if let spaceID {
            guard let selected = state.spaces.first(where: { $0.id == spaceID }),
                  (try? GitWorktree.primaryCheckout(at: selected.path)) == identity.repo else {
                let name = state.spaces.first { $0.id == spaceID }?.name ?? "this space"
                fail("Couldn’t import the worktree", GitWorktree.Failure(message: "That worktree belongs to another repository than \(name)."))
                return nil
            }
            space = selected
        } else if let existing = state.spaces.first(where: {
            URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardized.path == identity.repo
        }) {
            space = existing
        } else {
            guard let id = await addSpace(at: URL(fileURLWithPath: identity.repo)), let added = state.spaces.first(where: { $0.id == id }) else { return nil }
            space = added
        }

        if let existing = state.agents.first(where: { $0.worktreePath == identity.path }) {
            selectAgent(existing.id)
            return existing.id
        }

        let config = NewAgentConfig(
            spaceID: space.id,
            workingDirectory: identity.path,
            model: settings.defaultModel(piHome: pi.home),
            thinking: settings.agentDefaults.thinking,
            initialPrompt: nil,
            initialName: (identity.branch as NSString).lastPathComponent,
            worktreeBranch: identity.branch,
            worktreeBase: identity.base,
            worktreePath: identity.path
        )
        do {
            let id = try await startAgent(config, selectAfter: false)
            selectAgent(id)
            return id
        } catch {
            fail("Couldn’t import the worktree", error)
            return nil
        }
    }

    /// Adds a project (a space) and opens the New thread page in it (`select: false` leaves the page where it is).
    @discardableResult
    func addSpace(at url: URL, select: Bool = true) async -> SpaceID? {
        let path = url.path
        guard let host = localHost else { fail("Couldn’t add the space", BackgroundHostClient.HostStarting()); return nil }
        // The background host adds it (on top of its tree), and it shows as its push lands.
        do {
            let id = try await remoteHosts.addSpace(hostID: host.id, path: path)
            for _ in 0..<100 where !state.spaces.contains(where: { $0.id == id }) { try await Task.sleep(for: .milliseconds(20)) }
            if select { selectSpace(id) }
            return id
        } catch {
            fail("Couldn’t add the space", error)
            return nil
        }
    }

    static func canonicalSpacePath(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).resolvingSymlinksInPath().standardized.path
    }

    /// The Space a Project links for a folder the person chose: the one already registered at that path, else a new one. Neither opens a
    /// thread, so New project and Project settings stay where they are.
    func spaceForProject(at url: URL) async -> SpaceID? {
        let wanted = Self.canonicalSpacePath(url.path)
        if let existing = state.spaces.first(where: { !$0.hidden && Self.canonicalSpacePath($0.path) == wanted }) { return existing.id }
        return await addSpace(at: url, select: false)
    }

    func selectAppearance(_ mode: AppearanceMode, systemColorScheme: ColorScheme) {
        let theme = themeManager.target(for: mode, systemColorScheme: systemColorScheme)
        guard mode != themeManager.mode || theme.id != themeManager.current.id else { return }
        if theme.id == themeManager.current.id {
            themeManager.select(mode, systemColorScheme: systemColorScheme)
            themeManager.applyApplicationAppearance()
            return
        }
        applyAppearance(theme) {
            themeManager.select(mode, systemColorScheme: systemColorScheme)
            themeManager.applyApplicationAppearance()
        }
    }

    func systemAppearanceChanged(_ colorScheme: ColorScheme) {
        guard themeManager.mode == .system else { return }
        let theme = themeManager.target(for: .system, systemColorScheme: colorScheme)
        guard theme.id != themeManager.current.id else { return }
        applyAppearance(theme) {
            _ = themeManager.updateSystemColorScheme(colorScheme)
        }
    }

    private func applyAppearance(_ theme: ShepherdTheme, update: () -> Void) {
        do {
            // Keep external editors in step with app chrome and terminal surfaces.
            try installThemeMarker(theme)
        } catch {
            NSLog("Shepherd: theme update failed: \(error)")
            NSSound.beep()
            return
        }
        update()
        remoteHosts.updateAppearance(theme.terminal)
    }

    /// Surface-config changes (terminal font, custom keybinds) apply to
    /// every live ghostty surface in place, exactly like theme changes —
    /// no surface replacement, no replay, no blank panes.
    func rebuildSurfaces() {
        remoteHosts.updateSurfaceConfiguration()
    }

    /// Reset all user-facing preferences in one place. Workspace state is
    /// intentionally untouched. Update the external editor marker before changing preferences.
    func resetSettings() {
        let theme = themeManager.resetTarget
        do {
            // Write first so a failed marker update leaves preferences untouched.
            try installThemeMarker(theme)
        } catch {
            NSLog("Shepherd: default theme update failed: \(error)")
            NSSound.beep()
            return
        }
        settings.resetToDefaults()
        // Pi's retries, response timeout and cache warming have their only copy in Shepherd's pi settings.json.
        let home = pi.files
        PiLimits.queue.async {
            for option in PiLimits.values(in: home).keys {
                do { try PiLimits.set(option, to: nil, in: home) } catch { NSLog("Shepherd: Pi setting not reset: \(error)") }
            }
        }
        keybindings.resetAll()
        _ = themeManager.resetToDefault()
        themeManager.applyApplicationAppearance()
        rebuildSurfaces()
    }

    // MARK: New agent

    /// Create and spawn an agent. `selectAfter: false` (remote requests)
    /// leaves the host GUI's selection and window focus alone — an agent
    /// created from another Mac must not yank the host user's keyboard.
    /// `focusWindow: false` selects it without making the window key: the New thread page sends
    /// from the key window already.
    @discardableResult
    func startAgent(_ config: NewAgentConfig, selectAfter: Bool = true, focusWindow: Bool = true,
                    shown: (@MainActor () -> Void)? = nil) async throws -> AgentID {
        guard let host = localHost else { throw BackgroundHostClient.HostStarting() }
        return try await startHostedAgent(config, host: host, selectAfter: selectAfter, focusWindow: focusWindow, shown: shown)
    }

    /// `startAgent` as the background host's client: the host makes the thread (its worktree, when
    /// `config` names a branch without a checkout; its own folder, for a standalone thread whose
    /// space doesn't exist yet), and it shows and selects here as the host's push lands, before its
    /// checkout and pi are ready. `shown` runs then (or not at all, when it fails first).
    private func startHostedAgent(_ config: NewAgentConfig, host: RemoteHostStore.Connection,
                                  selectAfter: Bool, focusWindow: Bool, shown: (@MainActor () -> Void)?) async throws -> AgentID {
        let space = state.spaces.first { $0.id == config.spaceID }
        guard config.designID == nil, config.coordinatorFor == nil, space != nil || config.reservedAgentID != nil else {
            throw AgentStartFailure(message: space == nil ? "space no longer exists" : "Shepherd's background service can't start this kind of thread yet.")
        }
        // Its id is chosen here, so its opening turn and prompt show from the host's first push.
        let id = config.reservedAgentID ?? AgentID()
        let proof = CreationProof(existing: state.agents.first { $0.id == id })
        let opening = OpeningPrompt(config.initialPrompt, images: config.initialImages, agentID: id)
        if opening != nil || config.openingReferencesPending {
            sidebarPreparingOpeningTurns.insert(id)
            sidebarOpeningTurns.insert(id)
        }
        // The prompt shows while the host's pi starts, as the row the host's first snapshot carries.
        let empty = PiSessionPreview.empty(sessionID: "", model: config.model ?? PiConfig.defaultModel(in: pi.home),
                                           thinking: config.thinking?.rawValue)
        if proof.awaitsNewRow { threadStores.store(for: id).preview(opening.map { $0.preview(empty) } ?? empty) }
        let start = RemoteThreadStart(
            spaceID: space?.id, cwd: space == nil ? nil : config.workingDirectory, model: config.model, thinking: config.thinking,
            serviceTier: config.serviceTier, initialPrompt: config.initialPrompt, initialImages: config.initialImages,
            name: config.initialName, piSessionID: config.piSessionID, agentID: id,
            worktreeBranch: config.worktreeBranch, worktreeBase: config.worktreeBase, worktreePath: config.worktreePath,
            worktreeBranchExists: config.worktreeBranchExists ? true : nil, thinkingPicked: config.requestedThinking == nil ? nil : true)
        let show = { @MainActor [weak self] in
            guard let self else { return }
            if selectAfter {
                selectAgent(id)
                if focusWindow {
                    NSApp?.activate(ignoringOtherApps: false)
                    window?.makeKeyAndOrderFront(nil)
                }
            }
            shown?()
        }
        // The host adds the thread, and pushes it, before it makes its checkout and starts its pi: it
        // shows then, not at the reply. ponytail: polls for the push; a push waiter if this shows.
        let onPush = Task { @MainActor [weak self] in
            guard proof.awaitsNewRow else { return false }
            while !Task.isCancelled, let self {
                if state.agents.contains(where: { $0.id == id && proof.matches($0) }) { show(); return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
        let sent = remoteHosts.allConnections.first(where: { $0.id == host.id })?.transportID
        do {
            if config.orchestrator {
                guard let space else { throw AgentStartFailure(message: "An Orchestrator needs a space to send work to.") }
                guard let client = try remoteHosts.thisMacHost() else { throw RemoteHostClientError.disconnected }
                try await client.orchestrators(.start(OrchestratorStart(
                    spaceID: space.id, prompt: config.initialPrompt, images: config.initialImages, model: config.model,
                    thinking: config.thinking, agentID: id)), proof: proof)
            } else {
                do {
                    _ = try await remoteHosts.startThread(hostID: host.id, start, proof: proof)
                } catch let error as RemoteHostClientError where error.leavesOutcomeUnknown {
                    // The local host goes on with the start: wait for its state to settle before
                    // reporting failure, so a lost reply never duplicates the thread.
                    guard await UnansweredCreation.landed(look: { [weak self] in
                        guard let connection = self?.remoteHosts.allConnections.first(where: { $0.id == host.id }) else { return .hostGone }
                        if let failure = connection.phase.failure, !failure.retries { return .hostGone }
                        guard connection.phase == .connected, !error.endedConnection || connection.transportID != sent else {
                            return .away(counts: true)
                        }
                        return UnansweredCreation.Sight(id, in: connection.state, proof: proof)
                    }) else { throw error }
                }
            }
        } catch {
            onPush.cancel()
            sidebarPreparingOpeningTurns.remove(id)
            sidebarOpeningTurns.remove(id)
            throw error
        }
        onPush.cancel()
        if await !onPush.value {
            // The reply came first: the push follows it.
            for _ in 0..<100 where !state.agents.contains(where: { $0.id == id }) { try await Task.sleep(for: .milliseconds(20)) }
            show()
        }
        // Its revisions could not be asked for before the host had it.
        if sidebarOpeningTurns.contains(id) { watchThreadRevisions(of: threadStores.live.union(sidebarOpeningTurns)) }
        if !config.openingReferencesPending {
            sidebarPreparingOpeningTurns.remove(id)
            reconcileSidebarOpeningTurn(id)
        }
        return id
    }

    /// The app's main window, for focus handling.
    private var window: NSWindow? {
        NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeKey }
    }

}
