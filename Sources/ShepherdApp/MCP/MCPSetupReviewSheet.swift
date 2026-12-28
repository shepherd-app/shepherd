import SwiftUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdUI

@MainActor
final class MCPSetupReviewResponse {
    private let answer: (AppRelayResult) -> Void
    private(set) var answered = false
    private(set) var waitingForOAuth = false

    init(answer: @escaping (AppRelayResult) -> Void) { self.answer = answer }

    func waitForOAuth() {
        guard !answered else { return }
        waitingForOAuth = true
    }

    func respond(_ outcome: MCPSetupOutcome, config: MCPSetupConfigReceipt? = nil) {
        guard !answered, !waitingForOAuth else { return }
        answered = true
        answer(.mcpSetup(outcome: outcome, config: config))
    }

    func failAfterOAuth(_ code: String, _ message: String) {
        guard !answered, waitingForOAuth else { return }
        waitingForOAuth = false
        answered = true
        answer(.failed(code: code, message: message))
    }

    func finishOAuth(_ outcome: MCPSetupOutcome, config: MCPSetupConfigReceipt?) {
        guard !answered, waitingForOAuth else { return }
        waitingForOAuth = false
        respond(outcome, config: config)
    }
}

@MainActor
final class MCPSetupReviewPresentation: Identifiable {
    nonisolated let id: UUID
    let proposal: MCPSetupProposal
    let client: RemoteHostClient
    private let response: MCPSetupReviewResponse
    private var savedEntry: MCPServerEntry?
    private var savedConfig: MCPSetupConfigReceipt?
    private var savedScopeNotice: String?

    init(proposal: MCPSetupProposal, client: RemoteHostClient, answer: @escaping (AppRelayResult) -> Void) {
        self.id = proposal.id
        self.proposal = proposal
        self.client = client
        self.response = MCPSetupReviewResponse(answer: answer)
    }

    var answered: Bool { response.answered }
    var waitingForOAuth: Bool { response.waitingForOAuth }

    func respond(_ outcome: MCPSetupOutcome) {
        response.respond(outcome, config: outcome == .saved ? savedConfig : nil)
    }

    func didSave(_ entry: MCPServerEntry) {
        savedEntry = entry
        savedConfig = .init(name: entry.name,
                            signature: MCPSetupConfigSignature.make(proposalID: proposal.id, scope: proposal.scope,
                                                                    name: entry.name, entry: entry.json))
    }

    func beginOAuth(vm: ShepherdViewModel, project: ProjectsModel?, entry: MCPServerEntry) {
        guard savedEntry == entry else { return }
        savedScopeNotice = scopeNotice(vm: vm, name: entry.name, project: project)
        response.waitForOAuth()
    }

    func finishOAuth(vm: ShepherdViewModel, project: ProjectsModel?, entry: MCPServerEntry, succeeded: Bool) async {
        guard waitingForOAuth else { return }
        guard succeeded else {
            response.finishOAuth(.needsSignIn, config: nil)
            return
        }
        guard entry == savedEntry, let savedConfig,
              await savedOAuthEntryIsCurrent(vm: vm, project: project, entry: entry) else {
            response.failAfterOAuth("stale_request", "Sign-in completed, but the approved MCP configuration or requesting thread changed. Review a new setup request.")
            return
        }
        response.finishOAuth(.saved, config: savedConfig)
    }

    func cancelOAuth() {
        response.finishOAuth(.cancelled, config: nil)
    }

    func validate(vm: ShepherdViewModel, name: String, project: ProjectsModel?, visibleScopeNotice: String?) async throws {
        guard !answered, Date().timeIntervalSince1970 * 1000 < proposal.expiresAt else {
            throw ProjectFileError("expired", "This MCP setup request expired. Ask again to review a new draft.")
        }
        guard vm.remoteHosts.localHost?.phase == .connected, vm.remoteHosts.isLocalHostClient(client) else {
            throw ProjectFileError("disconnected", "The requesting thread's host disconnected. No server was saved.")
        }
        guard let ownerSpaceID = proposal.ownerSpaceID,
              let agent = vm.state.agents.first(where: { $0.id == proposal.agentID }), agent.spaceID == ownerSpaceID,
              Self.sessionID(for: agent, in: vm.state) == proposal.sessionID,
              !vm.state.isDesignAgent(agent), agent.designID == nil, agent.coordinatorFor == nil,
              agent.startedBy == nil, agent.dispatchedFrom == nil, agent.automationOrigin == nil,
              !vm.state.automations.contains(where: { $0.agentID == agent.id }) else {
            throw ProjectFileError("stale_request", "The requesting thread is no longer allowed to set up MCP servers.")
        }
        guard MCPServerName.isValid(name) else {
            throw ProjectFileError("name", "Use letters, digits, - and _ in the server name.")
        }
        vm.mcp.reload()
        switch proposal.scope.kind {
        case .global:
            guard vm.mcp.isEditable else { throw ProjectFileError("unavailable", "Global MCP settings cannot be edited right now.") }
            let key = name.replacingOccurrences(of: "-", with: "_")
            guard !vm.mcp.document.servers.contains(where: { $0.name.replacingOccurrences(of: "-", with: "_") == key }) else {
                throw ProjectFileError("name", "\(name) already uses a name in Global MCP servers.")
            }
            if !ownerSpaceID.rawValue.isEmpty {
                guard let project, project.selected?.project.projectID == ownerSpaceID, project.mcpEditable else {
                    throw ProjectFileError("scope_check", "The owning space’s MCP settings must load before this server can be saved safely.")
                }
                await project.navigate(.reload)
                guard project.mcpEditable else { throw ProjectFileError("unavailable", "The owning space MCP file cannot be checked right now.") }
                guard await project.loadParentMCP() else {
                    throw ProjectFileError("scope_check", "The owning space’s inherited MCP settings could not be checked. Nothing was saved.")
                }
                guard vm.remoteHosts.localHost?.phase == .connected, vm.remoteHosts.isLocalHostClient(client),
                      let currentAgent = vm.state.agents.first(where: { $0.id == proposal.agentID }),
                      currentAgent.spaceID == ownerSpaceID, !vm.state.isDesignAgent(currentAgent), currentAgent.designID == nil,
                      Self.sessionID(for: currentAgent, in: vm.state) == proposal.sessionID,
                      currentAgent.coordinatorFor == nil, currentAgent.startedBy == nil, currentAgent.dispatchedFrom == nil,
                      currentAgent.automationOrigin == nil,
                      !vm.state.automations.contains(where: { $0.agentID == currentAgent.id }),
                      vm.state.spaces.contains(where: { $0.id == ownerSpaceID && !$0.hidden }),
                      project.selected?.project.projectID == ownerSpaceID else {
                    throw ProjectFileError("stale_scope", "The requesting thread or owning space changed. Review a new proposal.")
                }
            }
        case .space:
            guard let targetID = proposal.scope.spaceID, agent.spaceID == targetID,
                  targetID == ownerSpaceID,
                  vm.state.spaces.contains(where: { $0.id == targetID && !$0.hidden && $0.name == proposal.scope.name }),
                  let project, project.selected?.project.projectID == targetID, project.mcpEditable else {
                throw ProjectFileError("stale_scope", "The requesting thread's owning space changed or is unavailable.")
            }
            await project.navigate(.reload)
            guard project.mcpEditable else { throw ProjectFileError("unavailable", "The space MCP file cannot be edited right now.") }
            guard await project.loadParentMCP() else {
                throw ProjectFileError("scope_check", "The space’s inherited MCP settings could not be checked. Nothing was saved.")
            }
            guard vm.remoteHosts.localHost?.phase == .connected, vm.remoteHosts.isLocalHostClient(client),
                  let currentAgent = vm.state.agents.first(where: { $0.id == proposal.agentID }),
                  currentAgent.spaceID == targetID, !vm.state.isDesignAgent(currentAgent), currentAgent.designID == nil,
                  Self.sessionID(for: currentAgent, in: vm.state) == proposal.sessionID,
                  currentAgent.coordinatorFor == nil, currentAgent.startedBy == nil, currentAgent.dispatchedFrom == nil,
                  currentAgent.automationOrigin == nil,
                  !vm.state.automations.contains(where: { $0.agentID == currentAgent.id }),
                  vm.state.spaces.contains(where: { $0.id == targetID && !$0.hidden && $0.name == proposal.scope.name }),
                  project.selected?.project.projectID == targetID else {
                throw ProjectFileError("stale_scope", "The requesting thread or its owning space changed. Review a new proposal.")
            }
            let key = name.replacingOccurrences(of: "-", with: "_")
            guard !project.mcp.entries.contains(where: { $0.name.replacingOccurrences(of: "-", with: "_") == key }) else {
                throw ProjectFileError("name", "\(name) is already in this space.")
            }
        }
        guard scopeNotice(vm: vm, name: name, project: project) == visibleScopeNotice else {
            throw ProjectFileError("scope_changed", "The MCP name now has a different effect across scopes. Review the notice and save again.")
        }
    }

    private func savedOAuthEntryIsCurrent(vm: ShepherdViewModel, project: ProjectsModel?, entry: MCPServerEntry) async -> Bool {
        guard Date().timeIntervalSince1970 * 1000 < proposal.expiresAt else { return false }
        func authorityIsCurrent() -> Bool {
            guard vm.remoteHosts.localHost?.phase == .connected, vm.remoteHosts.isLocalHostClient(client),
                  let ownerSpaceID = proposal.ownerSpaceID,
                  let agent = vm.state.agents.first(where: { $0.id == proposal.agentID }), agent.spaceID == ownerSpaceID,
                  Self.sessionID(for: agent, in: vm.state) == proposal.sessionID,
                  !vm.state.isDesignAgent(agent), agent.designID == nil, agent.coordinatorFor == nil,
                  agent.startedBy == nil, agent.dispatchedFrom == nil, agent.automationOrigin == nil,
                  !vm.state.automations.contains(where: { $0.agentID == agent.id }),
                  vm.state.spaces.contains(where: { $0.id == ownerSpaceID && !$0.hidden }) else { return false }
            if proposal.scope.kind == .space {
                return proposal.scope.spaceID == ownerSpaceID && project?.selected?.project.projectID == ownerSpaceID
            }
            return true
        }
        guard authorityIsCurrent() else { return false }
        vm.mcp.reload()
        var spaceEntries: [MCPServerEntry] = []
        var inheritedEntries: [MCPServerEntry] = []
        var parentName: String?
        switch proposal.scope.kind {
        case .global:
            guard vm.mcp.isEditable, vm.mcp.document.server(entry.name) == entry else { return false }
            if let ownerSpaceID = proposal.ownerSpaceID, !ownerSpaceID.rawValue.isEmpty {
                guard let project, project.selected?.project.projectID == ownerSpaceID else { return false }
                await project.navigate(.reload)
                guard project.mcpEditable, await project.loadParentMCP() else { return false }
                spaceEntries = project.mcp.entries
                inheritedEntries = project.parentMCP?.entries ?? []
                parentName = project.inheritanceParentName
            }
            let key = entry.name.replacingOccurrences(of: "-", with: "_")
            guard vm.mcp.document.servers.filter({ $0.name.replacingOccurrences(of: "-", with: "_") == key }).count == 1 else { return false }
        case .space:
            guard let ownerSpaceID = proposal.ownerSpaceID, proposal.scope.spaceID == ownerSpaceID,
                  let project, project.selected?.project.projectID == ownerSpaceID else { return false }
            await project.navigate(.reload)
            guard project.mcpEditable, await project.loadParentMCP(),
                  project.mcp.entries.first(where: { $0.name == entry.name }) == entry else { return false }
            let key = entry.name.replacingOccurrences(of: "-", with: "_")
            guard project.mcp.entries.filter({ $0.name.replacingOccurrences(of: "-", with: "_") == key }).count == 1 else { return false }
            spaceEntries = project.mcp.entries
            inheritedEntries = project.parentMCP?.entries ?? []
            parentName = project.inheritanceParentName
        }
        guard authorityIsCurrent() else { return false }
        let currentNotice = Self.scopeNotice(scope: proposal.scope, name: entry.name,
                                             globalEntries: vm.mcp.document.servers, spaceEntries: spaceEntries,
                                             inheritedEntries: inheritedEntries, parentName: parentName)
        return currentNotice == savedScopeNotice
    }

    func scopeNotice(vm: ShepherdViewModel, name: String, project: ProjectsModel?) -> String? {
        Self.scopeNotice(scope: proposal.scope, name: name, globalEntries: vm.mcp.document.servers,
                         spaceEntries: project?.mcp.entries ?? [], inheritedEntries: project?.parentMCP?.entries ?? [],
                         parentName: project?.inheritanceParentName)
    }

    private static func sessionID(for agent: Agent, in state: ShepherdState) -> SessionID? {
        guard let paneID = agent.paneID,
              let tab = state.tabs.first(where: { $0.id == agent.tabID }) else { return nil }
        return tab.layout.leaf(withID: paneID)?.sessionID
    }

    static func scopeNotice(scope: MCPSetupScope, name: String, globalEntries: [MCPServerEntry],
                            spaceEntries: [MCPServerEntry], inheritedEntries: [MCPServerEntry], parentName: String?) -> String? {
        guard MCPServerName.isValid(name) else { return nil }
        let key = name.replacingOccurrences(of: "-", with: "_")
        func same(_ candidate: String) -> Bool { candidate.replacingOccurrences(of: "-", with: "_") == key }
        let global = globalEntries.first { same($0.name) }
        let own = spaceEntries.first { same($0.name) }
        let inherited = inheritedEntries.first { same($0.name) }
        switch scope.kind {
        case .global:
            if let own {
                return "The owning space’s \(own.name) server takes precedence over this global server in the requesting thread."
            }
            if let inherited {
                return "This global server takes precedence over inherited \(inherited.name) from \(parentName ?? "its parent space")."
            }
        case .space:
            var effects = [String]()
            if let global { effects.append("global \(global.name)") }
            if let inherited { effects.append("inherited \(inherited.name) from \(parentName ?? "its parent space")") }
            if !effects.isEmpty { return "Saving \(name) in this space overrides " + effects.joined(separator: " and ") + "." }
        }
        return nil
    }
}

struct MCPSetupReviewSheet: View {
    let vm: ShepherdViewModel
    let review: MCPSetupReviewPresentation
    @State private var project: ProjectsModel?
    @State private var loading = false
    @State private var loadError: String?

    private var proposal: MCPSetupProposal { review.proposal }
    private var kind: AddMCPServerSheet.Kind { proposal.draft.url == nil ? .local : .remote }
    private var draft: AddMCPServerSheet.Draft {
        AddMCPServerSheet.Draft(name: proposal.draft.name, url: proposal.draft.url ?? "", command: proposal.draft.command ?? "",
                                args: proposal.draft.args, deferInitialChecks: true)
    }

    var body: some View {
        Group {
            switch proposal.scope.kind {
            case .global:
                AddMCPServerSheet(store: vm.mcp, initialKind: kind, editing: nil, draft: draft, scopeLabel: proposal.scope.label,
                                  scopeNotice: { name in
                                      if let ownerSpaceID = proposal.ownerSpaceID, !ownerSpaceID.rawValue.isEmpty, project == nil {
                                          if loadError != nil {
                                              return "The owning space MCP settings could not be checked. Saving is blocked until they are available."
                                          }
                                          return "Checking the owning space’s MCP settings for a same-name server before saving."
                                      }
                                      return review.scopeNotice(vm: vm, name: name, project: project)
                                  },
                                  beforeSave: { name, notice in
                                      try await review.validate(vm: vm, name: name, project: project, visibleScopeNotice: notice)
                                  },
                                  onSaved: saved,
                                  onSavedEntry: { review.didSave($0) },
                                  onOAuthStarted: { review.beginOAuth(vm: vm, project: project, entry: $0) },
                                  onOAuthCompleted: { entry, succeeded in oauthCompleted(entry, succeeded: succeeded) }) { close(.dismissed) }
            case .space:
                if let project {
                    AddMCPServerSheet(project: project, initialKind: kind, editing: nil, draft: draft, scopeLabel: proposal.scope.label,
                                      scopeNotice: { name in review.scopeNotice(vm: vm, name: name, project: project) },
                                      beforeSave: { name, notice in
                                          try await review.validate(vm: vm, name: name, project: project, visibleScopeNotice: notice)
                                      },
                                      onSaved: saved,
                                      onSavedEntry: { review.didSave($0) },
                                      onOAuthStarted: { review.beginOAuth(vm: vm, project: project, entry: $0) },
                                      onOAuthCompleted: { entry, succeeded in oauthCompleted(entry, succeeded: succeeded) }) { close(.dismissed) }
                } else if let loadError {
                    unavailable(loadError)
                } else {
                    VStack(spacing: SH.Space.l) {
                        ProgressView()
                        Text("Opening the owning space’s MCP settings…").foregroundStyle(Color.sh.textSecondary)
                    }
                    .frame(width: AppLayout.mcpSheetWidth, height: AppLayout.mcpSheetMinHeight)
                }
            }
        }
        .task(id: proposal.id) { await loadProjectIfNeeded() }
        .onChange(of: vm.remoteHosts.localHost?.phase) { _, phase in
            guard phase != .connected, !review.answered else { return }
            close(.cancelled)
        }
        .task(id: proposal.expiresAt) {
            let delay = max(0, proposal.expiresAt / 1000 - Date().timeIntervalSince1970)
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !review.answered else { return }
            close(.timedOut)
        }
    }

    private func saved(_ outcome: MCPSetupOutcome) {
        if outcome == .needsSignIn {
            guard review.waitingForOAuth else {
                review.respond(.needsSignIn)
                vm.mcpSetupReview = nil
                vm.mcpSetupGlobalSignIn = false
                if vm.mcpSetupSpaceModel?.mcpSignIn == nil { vm.mcpSetupSpaceModel = nil }
                return
            }
            vm.mcpSetupPendingSignIn = review
            vm.mcpSetupGlobalSignIn = proposal.scope.kind == .global
            if let project { vm.mcpSetupSpaceModel = project }
            vm.mcpSetupReview = nil
            return
        }
        review.respond(outcome)
        vm.mcpSetupReview = nil
        if vm.mcpSetupPendingSignIn?.id == proposal.id { vm.mcpSetupPendingSignIn = nil }
        vm.mcpSetupGlobalSignIn = false
        if vm.mcpSetupSpaceModel?.mcpSignIn == nil { vm.mcpSetupSpaceModel = nil }
    }

    private func oauthCompleted(_ entry: MCPServerEntry, succeeded: Bool) {
        Task { @MainActor in
            await review.finishOAuth(vm: vm, project: project ?? vm.mcpSetupSpaceModel, entry: entry, succeeded: succeeded)
            if vm.mcpSetupPendingSignIn?.id == proposal.id { vm.mcpSetupPendingSignIn = nil }
        }
    }

    private func close(_ outcome: MCPSetupOutcome) {
        review.respond(outcome)
        if vm.mcpSetupReview?.id == proposal.id { vm.mcpSetupReview = nil }
        if project?.mcpSignIn == nil { vm.mcpSetupSpaceModel = nil }
    }

    private func loadProjectIfNeeded() async {
        guard !review.answered, !loading, project == nil else { return }
        guard let targetID = proposal.ownerSpaceID, !targetID.rawValue.isEmpty else { return }
        loading = true
        defer { loading = false }
        let model = ProjectsModel(request: vm.projects.request)
        guard await model.load(vm.projectsSources, force: true),
              !review.answered,
              let row = model.rows.first(where: { $0.host.id == "local" && $0.project.projectID == targetID }) else {
            if !review.answered { loadError = "The owning space MCP settings are unavailable. Nothing was saved." }
            return
        }
        await model.open(row)
        guard !review.answered else { return }
        await model.navigate(.category(.mcp))
        guard !review.answered else { return }
        guard await model.loadParentMCP() else {
            loadError = "The owning space’s inherited MCP settings could not be checked. Nothing was saved."
            return
        }
        guard model.selected?.project.projectID == targetID, model.mcpEditable else {
            loadError = model.fileError ?? "The owning space MCP file cannot be edited. Nothing was saved."
            return
        }
        project = model
        vm.mcpSetupSpaceModel = model
    }

    private func unavailable(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: SH.Space.xl) {
            Text("Add an MCP server").font(.shSans(20, .semibold)).foregroundStyle(Color.sh.textPrimary)
            Text("Scope: \(proposal.scope.label)").font(.shSans(13)).foregroundStyle(Color.sh.textSecondary)
            SHInlineProblem(message)
            HStack {
                Spacer()
                Button("Cancel") { close(.dismissed) }.buttonStyle(.sh(.ghost))
            }
        }
        .padding(SH.Space.xl)
        .frame(width: AppLayout.mcpSheetWidth)
        .frame(minHeight: AppLayout.mcpSheetMinHeight)
        .background(Color.sh.bgRaised)
    }
}
