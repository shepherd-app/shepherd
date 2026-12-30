import ShepherdCore

extension ExtensionMessage {
    /// The agent this message speaks for: the one whose pi wrote it (its actor, never a target such
    /// as `sendToAgent`'s `targetAgentID`). The server serves it only on a connection opened by
    /// that agent's own pi process (`SessionServer.extensionPeerCheck`; docs/rules.md ›
    /// A tool connection speaks only for its own live agent).
    ///
    /// `nil` for the messages that name no agent at all: the automation requests, which any pi
    /// session may send, and the answer to a child command, which is bound to the connection the
    /// command went to.
    ///
    /// Exhaustive on purpose: a new message has to say whose voice it is.
    public var speaksFor: AgentID? {
        switch self {
        case .peerMessageReceived(let agentID, _), .setAgentStatus(let agentID, _), .setAgentName(let agentID, _, _, _), .setAgentSession(let agentID, _),
             .setAgentChildren(let agentID, _, _), .notify(let agentID, _, _), .helloAgent(let agentID), .responseTiming(let agentID, _, _, _),
             .helloChildren(let agentID, _), .stopBashProcesses(let agentID, _), .resolveChildModel(_, let agentID, _, _), .cancelChildModel(_, let agentID), .childScope(_, let agentID, _, _), .childFast(_, let agentID, _, _, _, _), .nativeQueueBoundary(_, let agentID, _, _), .parkForUpdate(_, let agentID, _),
             .prepareProjectConfiguration(_, let agentID, _),
             .listPanes(_, let agentID), .openPane(_, let agentID, _, _, _, _), .closePane(_, let agentID, _),
             .focusPane(_, let agentID, _), .sendPaneInput(_, let agentID, _, _, _), .readPane(_, let agentID, _),
             .requestReview(_, let agentID, _, _), .app(_, let agentID, _, _, _, _),
             .suggestInstruction(_, let agentID, _, _, _),
             .mcpSetup(_, let agentID, _),
             .generateTitle(_, let agentID, _), .listAgents(_, let agentID, _), .sendToAgent(_, let agentID, _, _, _), .spawnAgent(_, let agentID, _, _, _, _, _, _, _),
             .fleetListHosts(_, let agentID), .fleetDispatch(_, let agentID, _, _, _, _, _, _), .fleetDispatchStatus(_, let agentID, _),
             .fleetDispatchMessage(_, let agentID, _, _, _), .fleetDispatchCancel(_, let agentID, _), .fleetDispatchClose(_, let agentID, _), .fleetDispatchRename(_, let agentID, _, _), .fleetListDispatches(_, let agentID),
             .moveAgent(_, let agentID, _, _), .renameAgent(_, let agentID, _, _), .groupAgents(_, let agentID, _, _), .coordinateAgent(_, let agentID, _, _), .agentResponse(let agentID, _, _), .cancelAgentRequest(_, let agentID),
             .designList(_, let agentID), .designCreate(_, let agentID, _, _), .designSystemList(_, let agentID),
             .designSystemCreate(_, let agentID, _), .designRead(_, let agentID, _, _), .designWriteBoard(_, let agentID, _, _, _, _, _),
             .designEditBoard(_, let agentID, _, _, _, _, _), .designUpdateIndex(_, let agentID, _, _, _, _), .designComments(_, let agentID, _),
             .designEditBoards(_, let agentID, _, _), .designSearch(_, let agentID, _, _),
             .designCheckpoint(_, let agentID, _, _), .designRender(_, let agentID, _, _), .designExport(_, let agentID, _, _), .designExtract(_, let agentID, _, _),
             .designCommentReply(_, let agentID, _, _, _), .designSystemRead(_, let agentID, _, _),
             .designSystemWrite(_, let agentID, _, _), .designProposeComments(_, let agentID, _, _, _),
             .designShow(_, let agentID, _, _, _, _), .designGet(_, let agentID, _, _), .designNote(_, let agentID, _, _), .designPropose(_, let agentID, _, _, _),
             .editProject(_, let agentID, _, _), .deleteProject(_, let agentID, _),
             .addChildProject(_, let agentID, _, _, _, _),
             .registerProject(_, let agentID, _, _), .refreshProjects(_, let agentID),
             .projectPublish(_, let agentID, _), .projectContext(_, let agentID, _, _), .orchestrator(_, let agentID, _), .projectRuntime(_, let agentID, _, _, _), .helloBrowser(let agentID), .browser(_, let agentID, _),
             .loopList(_, let agentID), .loopRead(_, let agentID, _), .loopSignal(_, let agentID, _, _, _), .createLoop(_, let agentID, _, _, _, _, _),
             .updateLoop(_, let agentID, _, _, _, _, _, _, _), .loopPick(_, let agentID, _, _, _, _, _), .loopSuggest(_, let agentID, _),
             .loopOptions(_, let agentID, _), .loopReflect(_, let agentID, _), .loopMetric(_, let agentID, _), .loopNote(_, let agentID, _):
            return agentID
        case .childCommandResult,
             .createAutomation, .listAutomations, .updateAutomation, .deleteAutomation, .startAutomation, .stopAutomation:
            return nil
        }
    }

    /// The `id` an `ExtensionReply` to this message carries, for the messages that are answered:
    /// what a refusal is addressed to. `nil` for the fire-and-forget ones (status, name, session,
    /// children, notify, the hellos, an agent's answer to a relayed request, and a cancellation).
    public var replyID: Int? {
        switch self {
        case .nativeQueueBoundary(let id, _, _, _), .parkForUpdate(let id, _, _), .resolveChildModel(let id, _, _, _), .childScope(let id, _, _, _), .childFast(let id, _, _, _, _, _), .listPanes(let id, _), .openPane(let id, _, _, _, _, _), .closePane(let id, _, _),
             .focusPane(let id, _, _), .sendPaneInput(let id, _, _, _, _), .readPane(let id, _, _),
             .requestReview(let id, _, _, _), .app(let id, _, _, _, _, _),
             .suggestInstruction(let id, _, _, _, _), .mcpSetup(let id, _, _), .prepareProjectConfiguration(let id, _, _),
             .generateTitle(let id, _, _), .listAgents(let id, _, _), .sendToAgent(let id, _, _, _, _), .spawnAgent(let id, _, _, _, _, _, _, _, _),
             .fleetListHosts(let id, _), .fleetDispatch(let id, _, _, _, _, _, _, _), .fleetDispatchStatus(let id, _, _),
             .fleetDispatchMessage(let id, _, _, _, _), .fleetDispatchCancel(let id, _, _), .fleetDispatchClose(let id, _, _), .fleetDispatchRename(let id, _, _, _), .fleetListDispatches(let id, _),
             .moveAgent(let id, _, _, _), .renameAgent(let id, _, _, _), .groupAgents(let id, _, _, _), .coordinateAgent(let id, _, _, _),
             .createAutomation(let id, _, _, _, _, _, _, _), .listAutomations(let id), .updateAutomation(let id, _, _, _, _, _, _),
             .deleteAutomation(let id, _), .startAutomation(let id, _), .stopAutomation(let id, _),
             .designList(let id, _), .designCreate(let id, _, _, _), .designSystemList(let id, _),
             .designSystemCreate(let id, _, _), .designRead(let id, _, _, _), .designWriteBoard(let id, _, _, _, _, _, _),
             .designEditBoard(let id, _, _, _, _, _, _), .designUpdateIndex(let id, _, _, _, _, _), .designComments(let id, _, _),
             .designEditBoards(let id, _, _, _), .designSearch(let id, _, _, _),
             .designCheckpoint(let id, _, _, _), .designRender(let id, _, _, _), .designExport(let id, _, _, _), .designExtract(let id, _, _, _),
             .designCommentReply(let id, _, _, _, _), .designSystemRead(let id, _, _, _),
             .designSystemWrite(let id, _, _, _), .designProposeComments(let id, _, _, _, _),
             .designShow(let id, _, _, _, _, _), .designGet(let id, _, _, _), .designNote(let id, _, _, _), .designPropose(let id, _, _, _, _),
             .editProject(let id, _, _, _), .deleteProject(let id, _, _),
             .addChildProject(let id, _, _, _, _, _),
             .registerProject(let id, _, _, _), .refreshProjects(let id, _),
             .projectPublish(let id, _, _), .projectContext(let id, _, _, _), .orchestrator(let id, _, _), .projectRuntime(let id, _, _, _, _), .browser(let id, _, _),
             .loopList(let id, _), .loopRead(let id, _, _), .loopSignal(let id, _, _, _, _), .createLoop(let id, _, _, _, _, _, _),
             .updateLoop(let id, _, _, _, _, _, _, _, _), .loopPick(let id, _, _, _, _, _, _), .loopSuggest(let id, _, _),
             .loopOptions(let id, _, _), .loopReflect(let id, _, _), .loopMetric(let id, _, _), .loopNote(let id, _, _):
            return id
        case .peerMessageReceived, .setAgentStatus, .setAgentName, .setAgentSession, .setAgentChildren, .notify, .helloAgent, .helloChildren, .responseTiming,
             .childCommandResult, .cancelChildModel, .stopBashProcesses, .agentResponse, .cancelAgentRequest, .helloBrowser:
            return nil
        }
    }
}
