import Foundation
import ShepherdCore
import ShepherdProtocol

/// A design launch the host verified before creating the design: the pinned route plus the
/// admission that verified it and the agent ID it was verified for. `startAgent` consumes
/// the admission directly instead of re-probing, so a changed account can never authorize
/// a launch the preflight verified under another. Host-only: the admission never crosses
/// the wire. Unprepared (reopen, import) resolves once, at start, through the same path.
public struct PreparedDesignLaunch: Sendable {
    public var options: RemoteDesignCreate.Options
    var admission: SessionServer.Admission?
    var reservedID: AgentID?

    public init(options: RemoteDesignCreate.Options = .init()) {
        self.options = options
    }

    init(options: RemoteDesignCreate.Options, admission: SessionServer.Admission, reservedID: AgentID) {
        self.options = options
        self.admission = admission
        self.reservedID = reservedID
    }
}

/// How a design's agent starts for another device's design request (`serveDesigns`): the app's
/// view model starts it as its own Open does, the host with no app as a client's new thread.
public struct DesignHosting {
    /// Starts `design`'s agent with `brief` as its first message, consuming `prepared`'s
    /// admission when preflight verified one.
    public var startAgent: @MainActor (Design, String?, PreparedDesignLaunch) async throws -> AgentID
    /// Verify the route and explicit effort before creating the design, not inside its retryable start.
    fileprivate var prepare: @MainActor (Design, String?, RemoteDesignCreate.Options) async throws -> PreparedDesignLaunch = { _, _, options in
        PreparedDesignLaunch(options: options)
    }
    /// A design was made or imported here, before its agent starts.
    public var changed: @MainActor () async -> Void

    public init(startAgent: @escaping @MainActor (Design, String?, PreparedDesignLaunch) async throws -> AgentID,
                changed: @escaping @MainActor () async -> Void = {}) {
        self.startAgent = startAgent
        self.changed = changed
    }
}

/// The words a design's agent starts from.
public enum DesignBrief {
    /// A system build's.
    public static let systemBuild = "Build a design system from this space: read its tokens file, its component templates and a "
        + "few pages (read only), write the system with system_write, and tell me what doesn't match."

    /// An imported design's (ImportDone: it reads everything and changes nothing until asked).
    public static func imported(file: String) -> String {
        "This design was imported from Claude Design (\(file)), with its pages, notes and layout as they were. Read its boards, "
            + "notes and design system, run design_check, and tell me in a few sentences what you found (anything off-system "
            + "included). Change nothing until I ask, and end by asking what to work on first."
    }
}

/// Another device's New design, Open, Import and "Build one from a repo", answered as this Mac's
/// own are, with nothing selected or opened here.
extension SessionServer {
    /// Serves design requests from here on. Once per server, by the app or the host.
    @MainActor
    public func serveDesigns(_ hosting: DesignHosting) {
        onRemoteCreateDesign = { [weak self] request, completion in
            let task = Task { @MainActor in
                guard let self else { return completion(.failure(RemoteCreateAgentError("host is shutting down"))) }
                do { completion(.success(try await self.createRequestedDesign(request, hosting: hosting))) }
                catch let problem as LaunchInventory.Problem { completion(.failure(RemoteCreateAgentError(problem.localizedDescription))) }
                catch { completion(.failure(RemoteCreateAgentError(String(describing: error)))) }
            }
            self?.designServeTaskForTests = task
        }
        onRemoteEnsureDesignAgent = { [weak self] id, completion in
            Task { @MainActor in
                guard let self else { return completion(.failure(RemoteCreateAgentError("host is shutting down"))) }
                do { completion(.success(try await self.ensureRequestedDesignAgent(id, hosting: hosting))) }
                catch { completion(.failure(RemoteCreateAgentError(String(describing: error)))) }
            }
        }
        onRemoteImportDesign = { [weak self] url, completion in
            Task { @MainActor in
                guard let self else { return completion(.failure(RemoteDesignImportFailure("import_failed", "host is shutting down"))) }
                do { completion(.success(try await self.importRequestedDesign(from: url, hosting: hosting))) }
                catch { completion(.failure(error as? RemoteDesignImportFailure ?? RemoteDesignImportFailure("import_failed", "\(error)"))) }
            }
        }
        onLocalFinishImport = { [weak self] preview, name, skipping, completion in
            Task { @MainActor in
                guard let self else { return completion(.failure(RemoteCreateAgentError("host is shutting down"))) }
                do {
                    let design = try await self.finishDesignImport(preview, name: name, skippingUnreadable: skipping)
                    await hosting.changed()
                    let agent = try? await hosting.startAgent(design, DesignBrief.imported(file: preview.file), .init())
                    completion(.success(RemoteDesignCreated(designID: design.id, agentID: agent)))
                } catch {
                    await self.cancelDesignImport(preview.id)
                    completion(.failure(error))
                }
            }
        }
        onRemoteBuildDesignSystem = { [weak self] spaceID, completion in
            Task { @MainActor in
                guard let self else { return completion(.failure(RemoteCreateAgentError("host is shutting down"))) }
                do { completion(.success(try await self.buildRequestedDesignSystem(spaceID, hosting: hosting))) }
                catch { completion(.failure(RemoteCreateAgentError(String(describing: error)))) }
            }
        }
    }

    @MainActor
    func serveHostedDesigns(_ hosting: ThreadHosting) {
        var designs = DesignHosting(startAgent: { [weak self] design, brief, prepared in
            guard let self else { throw RemoteCreateAgentError("host is shutting down") }
            return try await self.startPreparedDesign(design, brief: brief, prepared: prepared, hosting: hosting)
        })
        designs.prepare = { [weak self] design, brief, options in
            guard let self else { throw RemoteCreateAgentError("host is shutting down") }
            return try await self.prepareDesign(design, brief: brief, options: options, hosting: hosting)
        }
        serveDesigns(designs)
    }

    /// The design's working folder, derived the same way before creation (preflight) and at
    /// start: preflight admits the launch the start commits.
    @MainActor
    private func designLaunchFolder(for design: Design) throws -> String {
        if design.buildsSystem {
            guard let space = design.sourceSpaceID.flatMap({ id in state.spaces.first { $0.id == id } }) else {
                throw AgentStartFailure(message: "That space is gone.")
            }
            return space.path
        }
        guard let own = designs.folder(for: design.id) else { throw AgentStartFailure(message: "That design has no folder.") }
        return own.path
    }

    /// Admits the design's launch before anything is created: the pinned route plus the
    /// verified admission and the reserved agent ID it was verified for. An unqualified ID
    /// is not a Pi selection. Design options carry no picked marker, so thinking stays a
    /// preference the resolver may clamp, never an explicit request.
    @MainActor
    private func prepareDesign(_ design: Design, brief: String?, options: RemoteDesignCreate.Options,
                               hosting: ThreadHosting) async throws -> PreparedDesignLaunch {
        let defaults = hosting.defaults()
        let folder = try designLaunchFolder(for: design)
        let requested = options.model ?? defaults.model
        var config = NewAgentConfig(spaceID: try await designsSpaceID(), workingDirectory: folder, model: requested,
                                    thinking: options.thinking, inheritedThinking: defaults.thinking, initialPrompt: brief)
        config.requestedThinking = options.thinking
        config.initialImages = options.images
        config.initialName = design.name
        config.designID = design.id
        let reservedID = AgentID()
        config.reservedAgentID = reservedID
        let admission = try await launchAdmission(config, id: reservedID)
        var pinned = options
        pinned.model = admission.config.model.map { admission.engine.qualified($0) }
        return PreparedDesignLaunch(options: pinned, admission: admission, reservedID: reservedID)
    }

    /// A design's agent started by the host with no app: in the reserved designs space, working
    /// in the design's own folder (a system build: in the project it reads), on the host's defaults.
    @MainActor
    public func startDesignAgent(_ design: Design, brief: String?, options: RemoteDesignCreate.Options = .init(),
                                 hosting: ThreadHosting) async throws -> AgentID {
        let prepared = try await prepareDesign(design, brief: brief, options: options, hosting: hosting)
        return try await startPreparedDesign(design, brief: brief, prepared: prepared, hosting: hosting)
    }

    @MainActor
    private func startPreparedDesign(_ design: Design, brief: String?, prepared: PreparedDesignLaunch,
                                     hosting: ThreadHosting) async throws -> AgentID {
        // Reopen and import have no prepared admission. Admit their saved default here, once;
        // a prepared creation consumes its preflight admission without re-probing.
        let launch = prepared.admission != nil ? prepared
            : try await prepareDesign(design, brief: brief, options: prepared.options, hosting: hosting)
        guard let admission = launch.admission, let reservedID = launch.reservedID else {
            throw AgentStartFailure(message: "The design launch was not admitted.")
        }
        let defaults = hosting.defaults()
        let receipt = try await startAdmittedAgent(admission, id: reservedID, launch: hosting.launch(),
                                                   defaultServiceTier: defaults.serviceTier, mcp: hosting.mcp)
        try await setDesignAgent(design.id, agentID: receipt.agentID)
        return receipt.agentID
    }

    /// New design (`RemoteDesignRequest.create`): the launch is admitted before the design
    /// exists, and the design is created only for a verified route. An agent that fails to
    /// start is started when the design is next opened, so the design is answered either way.
    @MainActor
    func createRequestedDesign(_ request: RemoteDesignCreate, hosting: DesignHosting) async throws -> RemoteDesignCreated {
        let design = Design(name: NewAgentConfig.provisionalName(for: request.brief), createdAt: Self.nowMilliseconds())
        let prepared = try await hosting.prepare(design, request.brief, request.options ?? .init())
        // A cancel during preflight must not persist a design its requester left, or start its agent later.
        try Task.checkCancellation()
        _ = try await createDesign(design)
        if let system = request.systemNamespace { _ = try await installDesignSystem(design.id, namespace: system) }
        await hosting.changed()
        try Task.checkCancellation()
        let agent = try? await hosting.startAgent(design, request.brief, prepared)
        return RemoteDesignCreated(designID: design.id, agentID: agent)
    }

    /// Open on a design whose agent is gone (`RemoteDesignRequest.ensureAgent`): a fresh one. One
    /// start at a time.
    @MainActor
    func ensureRequestedDesignAgent(_ id: DesignID, hosting: DesignHosting) async throws -> AgentID {
        guard let design = state.designs.first(where: { $0.id == id }), !design.buildsSystem else { throw SessionServerError.noSuchDesign(id) }
        if let agent = state.agents.first(where: { $0.id == design.agentID }) ?? state.agents.first(where: { $0.designID == id }) {
            return agent.id
        }
        guard startingDesignAgents.insert(id).inserted else { throw AgentStartFailure(message: "Its agent is starting. Try again in a moment.") }
        defer { startingDesignAgents.remove(id) }
        return try await hosting.startAgent(design, nil, .init())
    }

    /// An uploaded ZIP (`RemoteDesignRequest.importFinish`), imported as Import does. Without
    /// anyone here to ask, it decides as conservatively as it can: boards that can't be read
    /// refuse it (nothing is imported), and a project already in Designs comes in as a copy under
    /// the next name.
    @MainActor
    func importRequestedDesign(from url: URL, hosting: DesignHosting) async throws -> RemoteDesignCreated {
        let preview: DesignImportPreview
        do {
            preview = try await prepareDesignImport(from: url)
        } catch let failure as DesignImportFailure {
            throw RemoteDesignImportFailure("import_failed", failure.message)
        }
        do {
            guard preview.unreadable.isEmpty else {
                let count = preview.unreadable.count
                throw RemoteDesignImportFailure("import_unreadable", "\(count == 1 ? "1 board" : "\(count) boards") of it can't be read, "
                    + "so nothing was imported. Import it on the host to choose what to do.")
            }
            let again = state.designs.contains { $0.importedFrom.map(preview.origin.isSameProject) == true }
            let name = again ? DesignNaming.importName(preview.title, taken: state.designs.map(\.name)) : nil
            let design = try await finishDesignImport(preview, name: name)
            await hosting.changed()
            let agent = try? await hosting.startAgent(design, DesignBrief.imported(file: preview.file), .init())
            return RemoteDesignCreated(designID: design.id, agentID: agent)
        } catch {
            await cancelDesignImport(preview.id)
            if let failure = error as? RemoteDesignImportFailure { throw failure }
            if let failure = error as? DesignImportFailure { throw RemoteDesignImportFailure("import_failed", failure.message) }
            let text = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            throw RemoteDesignImportFailure("import_failed", text.hasSuffix(".") ? String(text.dropLast()) : text)
        }
    }

    /// An ordinary thread's `design_create`: a design as New design makes one (in no space), drawn in
    /// `systemNamespace` when one is given, with no agent yet: the thread draws its boards, and
    /// opening it starts its own agent as any design whose agent is gone. A system that isn't
    /// there refuses it before anything is made. Answers its canvas.
    func createThreadDesign(name: String, systemNamespace: String?) async throws -> DesignSnapshot {
        if let systemNamespace { _ = try await designSystems.read(systemNamespace) }
        let design = Design(name: String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120)), createdAt: Self.nowMilliseconds())
        _ = try await createDesign(design)
        if let systemNamespace {
            do { try await installDesignSystem(design.id, namespace: systemNamespace) } catch {
                _ = try? await deleteDesign(design.id, undoable: false)
                throw error
            }
        }
        return try await designSnapshot(design.id)
    }

    /// An ordinary thread's `system_create`: the system written as a system build writes one, read
    /// from the thread's space (its `sources` are that space's stylesheets, which Re-sync reads
    /// again), owned by no design: Designs › Design systems shows it without a chat, as any system
    /// no build's agent made. Only a thread in the same space writes it again; a design's system
    /// and a built-in are never a thread's to write.
    func createThreadDesignSystem(_ write: DesignSystemWrite, spaceID: SpaceID) async throws -> DesignSystemWriteResult {
        var write = write
        write.install = nil
        guard write.writesFiles else { throw DesignSystemError.invalidTokens(["nothing to write: pass tokens, files, sources or title"]) }
        guard let space = state.spaces.first(where: { $0.id == spaceID }) else { throw SessionServerError.noSuchSpace(spaceID) }
        let written = try await designSystems.write(write, owner: nil, spaceID: space.id,
                                                    sourceRoot: URL(fileURLWithPath: space.path, isDirectory: true),
                                                    at: Self.nowMilliseconds())
        if written.changed { designSystemsDidChange() }
        return DesignSystemWriteResult(summary: written.summary, changed: written.changed, notes: written.notes)
    }

    /// "Build one from a repo" (`RemoteDesignRequest.buildSystem`). A space with a build already
    /// answers that one (and its agent, started if it is gone).
    @MainActor
    func buildRequestedDesignSystem(_ spaceID: SpaceID, hosting: DesignHosting) async throws -> RemoteDesignCreated {
        guard let space = state.spaces.first(where: { $0.id == spaceID }) else { throw AgentStartFailure(message: "That space is gone.") }
        if let existing = state.designs.first(where: { $0.buildsSystem && $0.sourceSpaceID == spaceID }) {
            let agent = state.agents.first { $0.id == existing.agentID } ?? state.agents.first { $0.designID == existing.id }
            if let agent { return RemoteDesignCreated(designID: existing.id, agentID: agent.id) }
            return RemoteDesignCreated(designID: existing.id, agentID: try? await hosting.startAgent(existing, nil, .init()))
        }
        guard startingSystemBuilds.insert(spaceID).inserted else { throw AgentStartFailure(message: "Its build is starting. Try again in a moment.") }
        defer { startingSystemBuilds.remove(spaceID) }
        let design = Design(name: space.name, createdAt: Self.nowMilliseconds(), buildsSystem: true, sourceSpaceID: space.id)
        let prepared = try await hosting.prepare(design, DesignBrief.systemBuild, .init())
        _ = try await createDesign(design)
        await hosting.changed()
        let agent = try? await hosting.startAgent(design, DesignBrief.systemBuild, prepared)
        return RemoteDesignCreated(designID: design.id, agentID: agent)
    }
}
