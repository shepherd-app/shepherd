import Darwin
import Foundation
import os
import ShepherdCore
import ShepherdProtocol

extension HostChildren {
    static let startFields = ["task", "delivery", "agent", "name", "context", "cwd", "model", "thinking", "speed"]
    static let thinkingSuffix = #/:(off|minimal|low|medium|high|xhigh|max)$/#

    // MARK: - What is kept

    /// Past `keptRuns`, the oldest finished helper whose result the parent has taken makes room. Never a live, asking or unread one,
    /// however many there are: this bounds what a thread keeps, not how many helpers it runs.
    func makeRoom() {
        lock.withLock {
            while runs.count >= Self.keptRuns {
                let finished = runs.values.filter { ["complete", "failed", "stopped"].contains($0.state) && $0.process == nil && $0.starting?.isOpen != false && $0.stopping?.isOpen != false && !$0.needsReply && pending[$0.id] == nil }
                guard let victim = finished.min(by: { ($0.endedAt ?? $0.startedAt) < ($1.endedAt ?? $1.startedAt) }) else { return }
                dropRun(victim)
            }
        }
    }

    func dropRun(_ run: Run) {
        lock.withLock {
            runs.removeValue(forKey: run.id)
            order.removeAll { $0 == run.id }
            noteDropped(run.id, sessionFile: run.sessionFile)
            watchers.removeValue(forKey: run.id)?.cancel()
            appendIndex(["kind": "dropped", "owner": configuration.owner, "id": run.id, "sessionFile": run.sessionFile])
        }
        publish()
    }

    func droppedNote(_ id: String) -> String {
        "Child \(id) finished and was dropped from this thread to make room for newer helpers. Its full conversation is in \(dropped[id] ?? "")."
    }

    func get(_ id: String) throws -> Run {
        try lock.withLock {
            guard let run = runs[id] else {
                throw Failure(dropped[id] != nil ? droppedNote(id) : "Unknown child id in this parent session")
            }
            return run
        }
    }

    // MARK: - Models

    static let noAntigravityHelpers = "Helpers can't run on Antigravity yet. Antigravity is thread-only. Use agent_spawn only for authorized separate visible work, not as a fallback. \(modelRoutes)"

    /// The harnesses a helper can run on. A thread-only one (Antigravity, a custom harness) is never asked about a helper's
    /// model, so neither its catalog nor an unanswered question of it can decide or block where a helper starts.
    static let helperEngines: [AgentEngine] = [.pi, .claude, .codex, .kestrel, .muse]

    /// The effort a harness actually runs for a call's asking level. Claude has no minimal
    /// effort: Shepherd launches it as low, so admission and launch verification check low.
    static func launchedEffort(_ asked: String, on engine: AgentEngine) -> String {
        engine == .claude && asked == "minimal" ? "low" : asked
    }

    static func harnessName(_ engine: AgentEngine) -> String {
        switch engine {
        case .claude: "Claude Code"
        case .muse: "Muse Code"
        case .codex: "Codex"
        case .kestrel: "Kestrel"
        case .pi: "Pi"
        default: engine.rawValue
        }
    }

    /// The harness, model and thinking level a helper runs with: the call's, else its profile's, else Settings', else the
    /// parent's. Nothing here picks a harness by default. The parent's own harness and model are inherited as they are; a
    /// named model must be offered now by an enabled, installed, signed-in harness (`Host.resolveLaunch`), and one that is
    /// not is refused here, saying who named it. A bare `provider/id` in a call is whichever ready helper harness has it
    /// (the parent's among several); in a profile or Settings it is a picker's Pi row, as those have always been written.
    ///
    /// `effort` is the call's own thinking level (its `thinking`, else a level on its `model`). The harness is chosen
    /// first and never by level; the level is then refused unless that harness reports the model supports it. A level
    /// nobody passed is left out, for the harness to apply as it does.
    func resolveModel(profile: ChildProfiles.Profile?, explicit: String?, effort: String? = nil,
                      cancellation: ToolCallCancellation? = nil) throws -> (engine: AgentEngine, model: String, thinking: String?) {
        let requested = explicit ?? profile?.model ?? configuration.defaults.model ?? "inherit"
        let inherits = requested == "inherit"
        var name = requested, suffix: String?
        if !inherits, let match = requested.firstMatch(of: Self.thinkingSuffix) {
            suffix = String(match.output.1)
            name = String(requested[..<match.range.lowerBound])
        }
        let asked = effort ?? (explicit != nil ? suffix : nil)
        let origin = explicit != nil ? "The model argument" : profile?.model != nil ? "Agent profile \(profile!.name)" : "Shepherd's native-subagent model default"
        let source = explicit != nil ? "call" : profile?.model != nil ? "profile" : "default"
        let named: AgentEngine?, model: String
        if inherits {
            guard let parent = host.parentModel().model, !parent.isEmpty else {
                throw Failure("No model is selected in this thread, so the helper has none to inherit. \(Self.modelRoutes)")
            }
            // The thread's stored identity, where no prefix is Pi's: not a default, the harness the parent runs on.
            let (engine, own) = AgentEngine.parse(parent)
            guard Self.helperEngines.contains(engine) else {
                throw Failure(engine == .antigravity ? Self.noAntigravityHelpers
                    : "This thread runs on \(engine.rawValue), where helpers can't run. Pass model as harness:provider/id on a harness that can.")
            }
            // Its own start checks the model. Only a level the call asked for needs the harness's word first.
            guard asked != nil else { return (engine, own, nil) }
            named = engine; model = own; name = parent
        } else {
            let parsed = AgentEngine.parseLaunch(name)
            (named, model) = (parsed.engine ?? (explicit == nil ? .pi : nil), parsed.model)
            if let named { try checkHelper(named, model, name: name, origin: origin) }
        }
        // Before anything is asked: only the harnesses a helper can run on that could take this model at all.
        let candidates = named.map { [$0] } ?? Self.helperEngines.filter {
            (try? checkHelper($0, model, name: name, origin: origin)) != nil
        }
        guard !candidates.isEmpty else { throw Failure(Self.notReady(name, .unavailable, origin: origin, source: source)) }
        try cancellation?.check()
        let answers = askInventory(model, engines: candidates, cancellation: cancellation)
        try cancellation?.check()
        let choice: LaunchInventory.Choice
        do throws(LaunchInventory.Problem) {
            choice = try route(model, named: named, candidates: candidates, answers: answers)
        } catch {
            if inherits, let asked {
                throw Failure("The thinking argument asks for \(asked), but Shepherd couldn't confirm this thread's model supports it. \(error.errorDescription ?? "") Omit thinking to let \(Self.harnessName(named ?? .pi)) apply its own level.")
            }
            var reason = Self.notReady(named.map { "\($0.rawValue):\(model)" } ?? name, error, origin: origin, source: source)
            // Only live discovery decides admission. Picker rows can add context to a
            // missing-model diagnosis, never veto a fresh route or authorize a fallback.
            if named == .pi, error == .noModels || error == .unavailable {
                let cached = host.piModels()
                if !cached.contains(model) {
                    reason += " " + Self.modelNotFound(requested, models: cached, where: "the cached Pi picker")
                }
            }
            throw Failure(reason)
        }
        if let asked {
            let harness = Self.harnessName(choice.engine)
            // The harness is already chosen; check the effort it actually runs.
            let want = Self.launchedEffort(asked, on: choice.engine)
            guard let level = ThinkingLevel(rawValue: want), let levels = choice.levels else {
                throw Failure("The call asks for thinking \(asked), but \(harness) hasn't reported which levels \(choice.model) supports, so Shepherd can't confirm it and won't start a helper that might ignore it. Omit thinking to let \(harness) apply its own level.")
            }
            guard levels.contains(level) else {
                throw Failure("The call asks for thinking \(asked), which \(choice.model) on \(harness) doesn't support. It supports: \(levels.map(\.rawValue).joined(separator: ", ")). Pass one of those, or omit thinking.")
            }
        }
        return (choice.engine, choice.model, inherits ? nil : suffix)
    }

    /// The launch inventory's own order (`LaunchInventory.route`) over the helper harnesses that were asked: the named
    /// one, else the parent's among those that offer the model, else the only one. An unverified candidate is not
    /// evidence that another is the only match.
    private func route(_ model: String, named: AgentEngine?, candidates: [AgentEngine],
                       answers: [Result<LaunchInventory.Resolution, LaunchInventory.Problem>]) throws(LaunchInventory.Problem) -> LaunchInventory.Choice {
        if let named {
            switch answers[0] {
            case .success(let resolution): return resolution.choice
            case .failure(let problem):
                // A provider Kestrel reaches through an endpoint this host configured has no sign-in to ask about and no
                // place in Kestrel's list. With Kestrel itself on and installed, the helper's own start checks the model.
                if named == .kestrel, problem == .unavailable || problem == .noModels,
                   configuration.launcher.kestrel?.endpointProviders.contains(String(model.prefix { $0 != "/" })) == true {
                    return .init(engine: .kestrel, model: model, levels: nil)
                }
                throw problem
            }
        }
        let matches = answers.compactMap { try? $0.get().choice }
        if let match = matches.first(where: { $0.engine == configuration.parentEngine }) { return match }
        guard matches.count <= 1 else { throw .ambiguous }
        if answers.contains(where: { $0 == .failure(.checking) }) { throw .checking }
        guard let match = matches.first else { throw .unavailable }
        return match
    }

    /// What a helper on `engine` needs of this host before anything is asked of the harness itself.
    private func checkHelper(_ engine: AgentEngine, _ model: String, name: String, origin: String) throws {
        switch engine {
        case .claude:
            guard let claude = configuration.launcher.claude else { throw Failure("Install and enable Claude Code for this helper.") }
            try claude.check(model: model)
        case .antigravity:
            throw Failure(Self.noAntigravityHelpers)
        case .kestrel:
            guard let kestrel = configuration.launcher.kestrel else {
                throw Failure("Model \(name) runs on Kestrel, which this Shepherd doesn't have on. Check Settings ▸ Kestrel.")
            }
            do { _ = try KestrelLaunch.model(model, endpointProviders: kestrel.endpointProviders) }
            catch { throw Failure("\(origin) names \(name), but \(error) \(Self.modelRoutes)") }
        case .muse:
            guard let muse = configuration.launcher.muse else { throw Failure("Enable Muse Code to run a Muse helper.") }
            try muse.check(model: model)
        case .codex:
            guard let codex = configuration.launcher.codex else { throw Failure("Enable Codex to run a Codex helper.") }
            try codex.check(model: model)
        case .pi:
            break // The live probe checks Pi, even for explicitly pinned and saved choices.
        default:
            throw Failure("\(origin) names \(name), which runs on \(engine.rawValue): this Shepherd can't start helpers on that harness. \(Self.modelRoutes)")
        }
    }

    /// Each harness's answer, asked at once.
    func askInventory(_ model: String, engines: [AgentEngine], cancellation: ToolCallCancellation?) -> [Result<LaunchInventory.Resolution, LaunchInventory.Problem>] {
        if engines.count == 1 { return [askInventory(model, engine: engines[0], cancellation: cancellation)] }
        let answers = OSAllocatedUnfairLock(initialState: [Result<LaunchInventory.Resolution, LaunchInventory.Problem>](repeating: .failure(.checking), count: engines.count))
        let group = DispatchGroup()
        for (index, engine) in engines.enumerated() {
            group.enter()
            Thread.detachNewThread { [self] in
                let answer = askInventory(model, engine: engine, cancellation: cancellation)
                answers.withLock { $0[index] = answer }
                group.leave()
            }
        }
        group.wait()
        return answers.withLock { $0 }
    }

    /// One in-flight lookup per harness and model. A timeout or cancellation detaches
    /// only that waiter. The last one cancels discovery so a retry starts a fresh flight.
    func askInventory(_ model: String, engine: AgentEngine, cancellation: ToolCallCancellation?) -> Result<LaunchInventory.Resolution, LaunchInventory.Problem> {
        let key = engine.rawValue + "\u{0}" + model
        let waiter = UUID()
        let answer: LaunchAnswer? = lock.withLock {
            guard active, cancellation?.isCancelled != true else { return nil }
            lookupWaiters += 1
            let answer = resolving[key] ?? LaunchAnswer()
            answer.waiters.insert(waiter)
            guard resolving[key] == nil else { return answer }
            resolving[key] = answer
            let ask = host.resolveLaunch
            answer.task = Task.detached { [weak self, weak answer] in
                guard !Task.isCancelled else { return }
                var result = await ask(model, engine)
                // Pi's first catalog read can change its files. Ask once more only
                // for a live flight; a cancelled probe can itself return checking.
                guard let self, let answer else { return }
                if case .failure(.checking) = result {
                    guard self.lock.withLock({ self.resolving[key] === answer }), !Task.isCancelled else { return }
                    result = await ask(model, engine)
                }
                self.lock.withLock {
                    guard self.resolving[key] === answer else { return }
                    self.resolving[key] = nil
                    answer.task = nil
                    answer.result = result
                    answer.gate.open()
                }
            }
            return answer
        }
        guard let answer else { return .failure(.checking) }
        func leave() {
            let task: Task<Void, Never>? = lock.withLock {
                guard answer.waiters.remove(waiter) != nil, answer.waiters.isEmpty,
                      resolving[key] === answer else { return nil }
                resolving[key] = nil
                defer { answer.task = nil }
                return answer.task
            }
            // Cancellation may synchronously run the inventory's termination handlers.
            task?.cancel()
        }
        let token = cancellation?.onCancel(leave)
        let arrived = answer.gate.wait(timeout: configuration.resolveBound, cancellation: cancellation)
        if let token { cancellation?.remove(token) }
        leave()
        return lock.withLock {
            lookupWaiters -= 1
            guard arrived, cancellation?.isCancelled != true, let result = answer.result else { return .failure(.checking) }
            return result
        }
    }

    /// Why no helper starts on a named model, and that nothing else was started in its place.
    static func notReady(_ name: String, _ problem: LaunchInventory.Problem, origin: String, source: String) -> String {
        let fix = switch source {
        case "call": "Check the requested route."
        case "profile": "Fix model: in the profile, or pass model."
        default: "Change the model in Settings ▸ Agents ▸ Subagents, or pass model."
        }
        return "\(origin) names \(name), which cannot start as requested. For this route: \(problem.errorDescription ?? "It is unavailable.") Shepherd starts a helper only on the harness and model named, never on another in its place. \(fix) \(modelRoutes)"
    }

    /// A model the harness that would run it can't see: which providers it does have, and where the same id is.
    static func modelNotFound(_ requested: String, models: [String], origin: String? = nil, where place: String = "this Pi") -> String {
        let named = AgentEngine.parseLaunch(requested.replacing(thinkingSuffix, with: "")).model
        let providers = Array(Set(models.compactMap { $0.split(separator: "/", maxSplits: 1).first.map(String.init) })).sorted()
        let slash = named.firstIndex(of: "/")
        let provider = slash.map { String(named[..<$0]) }, id = slash.map { String(named[named.index(after: $0)...]) } ?? named
        let shown = providers.count > 24 ? "\(providers.prefix(24).joined(separator: ", ")) and \(providers.count - 24) more" : providers.joined(separator: ", ")
        func said(_ problem: String) -> String { origin.map { "\($0) names \(requested), but \(problem)." } ?? "\(problem.prefix(1).uppercased())\(problem.dropFirst())." }
        var parts: [String] = []
        if let provider, !providers.contains(provider) {
            parts.append(said("provider \"\(provider)\" isn't loaded in \(place)"))
            let elsewhere = models.filter { $0.hasSuffix("/" + id) }.prefix(3)
            if !elsewhere.isEmpty { parts.append("Did you mean \(elsewhere.joined(separator: " or "))?") }
        } else if let provider {
            let first = id.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first.map(String.init) ?? ""
            let similar = models.filter { $0.hasPrefix(provider + "/") && !first.isEmpty && $0.lowercased().dropFirst(provider.count + 1).contains(first) }
                .map { String($0.dropFirst(provider.count + 1)) }.prefix(5)
            parts.append(said("provider \"\(provider)\" has no model \"\(id)\" in \(place)"))
            if !similar.isEmpty { parts.append("Its models that look like it: \(similar.joined(separator: ", ")).") }
        } else {
            parts.append(said("no provider of \(place) lists \"\(requested)\"; name a model as provider/id"))
        }
        parts.append(providers.isEmpty ? "No providers listed in \(place). Other harnesses have separate catalogs." : "Providers \(place) has: \(shown).")
        return parts.joined(separator: " ")
    }

    // MARK: - Arguments

    /// The start parameters as the pi runtime's schema checks them.
    func checkStart(_ params: [String: Any]) throws -> [String: Any] {
        let stray = params.keys.filter { !(Self.startFields + ["role"]).contains($0) }.sorted()
        if !stray.isEmpty {
            throw Failure("Unknown parameter\(stray.count > 1 ? "s" : "") \(stray.map { "\"\($0)\"" }.joined(separator: ", ")) for shepherd_child_start. Its parameters are \(Self.startFields.joined(separator: ", ")); name labels the helper and agent picks its profile.")
        }
        func text(_ key: String, _ range: ClosedRange<Int>, bytes: Bool = false) throws {
            guard let value = params[key] else { return }
            guard let string = value as? String else { throw Failure("Validation failed for tool \"shepherd\":\n  - \(key): must be string") }
            let length = bytes ? string.utf8.count : string.count
            if length < range.lowerBound { throw Failure("Validation failed for tool \"shepherd\":\n  - \(key): must NOT have fewer than \(range.lowerBound) characters") }
            if length > range.upperBound { throw Failure("Validation failed for tool \"shepherd\":\n  - \(key): must NOT have more than \(range.upperBound) characters") }
        }
        func one(_ key: String, _ values: [String]) throws {
            guard let value = params[key] else { return }
            guard let string = value as? String, values.contains(string) else {
                throw Failure("Validation failed for tool \"shepherd\":\n  - \(key): must be equal to one of the allowed values (\(values.joined(separator: ", ")))")
            }
        }
        guard params["task"] != nil else { throw Failure("Validation failed for tool \"shepherd\":\n  - task: must have required property 'task'") }
        try text("task", 1...Self.maxText)
        try one("delivery", ["report", "continue"])
        try text("agent", 1...80); try text("name", 1...80); try text("role", 1...80)
        try one("context", ["fresh", "fork"])
        try text("cwd", 0...4096); try text("model", 0...256)
        try one("thinking", ChildProfiles.thinkingLevels)
        try one("speed", ["standard", "fast"])
        return params
    }

    // MARK: - Starting a helper

    /// A resume is new work. Persist only the request, never an approval. Only Codex routes carry account binding
    /// the host can verify (`SpawnSpeed`): every Kestrel Fast route is excluded fail-closed before the host is asked.
    func authorizeSpeed(_ speed: ServiceTier?, engine: AgentEngine, model: String, cwd: String, message: String,
                        cancellation: ToolCallCancellation?) throws {
        guard speed == .fast else { return }
        guard engine == .codex, AgentEngine.parse(model).engine == engine else {
            throw Failure("Fast requires a listed Codex model offering Fast. Do not retry.")
        }
        try host.authorizeFast(model, cwd, message, cancellation)
        try cancellation?.check()
    }

    /// `shepherd_child_start`, a workflow's `runs.run`, and the app's Run in subagent. Returns the record (`brief`).
    func start(_ raw: [String: Any], cancellation: ToolCallCancellation?, workflowID: String? = nil, toolCallID: String? = nil,
               stepIndex: Int? = nil, queueInput: (text: String, images: [[String: Any]], requestID: String)? = nil) throws -> [String: Any] {
        let params = try checkStart(raw)
        guard lock.withLock({ active }) else { throw Failure("No active parent session") }
        // A workflow's helpers share its activation; a helper of its own is authorized for the parent's current one.
        let projectScope = try workflowID.map { id in lock.withLock { workflows[id]?.projectScope } } ?? authorizeScope()
        try checkScope(projectScope)
        try cancellation?.check()
        let asked = URL(fileURLWithPath: params["cwd"] as? String ?? ".", relativeTo: URL(fileURLWithPath: configuration.cwd, isDirectory: true)).standardizedFileURL.path
        guard let resolved = realpath(asked, nil) else {
            throw Failure("cwd \(asked) doesn't exist. Pass cwd as an existing directory, or omit it to use this thread's.")
        }
        let cwd = String(cString: resolved)
        free(resolved)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure("cwd \(asked) is a file, not a directory. Pass its folder as cwd, or omit cwd.")
        }
        let catalog = ChildProfiles.discover(shared: configuration.subagents, cwd: cwd, userHome: configuration.userHome)
        func find(_ wanted: String) -> [ChildProfiles.Profile] {
            let exact = catalog.agents.filter { $0.name == wanted }
            return exact.isEmpty ? catalog.agents.filter { $0.aliases.contains(wanted) } : exact
        }
        let agent = params["agent"] as? String, role = params["role"] as? String
        var wanted = agent ?? role ?? "worker"
        var label = (params["name"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var startNote: String?
        if let agent, let role, agent != role {
            let byAgent = find(agent), byRole = find(role)
            if label != nil || byAgent.count + byRole.count != 1 {
                throw Failure("agent \"\(agent)\" and role \"\(role)\" disagree. Pass only agent, set to the profile to run (role is an alias of agent), and put a label in name.")
            }
            (wanted, label) = byAgent.isEmpty ? (role, agent) : (agent, role)
        }
        var matches = find(wanted)
        let fallback = find("worker")
        if matches.isEmpty, label == nil, ChildProfiles.close(wanted, among: catalog.agents).isEmpty, fallback.count == 1 {
            label = wanted; wanted = "worker"; matches = fallback
            startNote = "No agent profile \"\(label!)\"; started a worker named \(label!). agent picks a profile (shepherd_child_agents lists them); name is the label."
        }
        guard matches.count == 1 else { throw Failure(ChildProfiles.unknownAgentMessage(wanted, agents: catalog.agents, matches: matches)) }
        let profile = matches[0], roleName = profile.name
        if let error = profile.error {
            throw Failure("Agent profile \(roleName) can't run. Its file is invalid: \(error). Fix \(profile.filePath ?? "it"), or pass another agent.")
        }
        if profile.disabled { throw Failure("Agent profile \(roleName) is disabled. Remove disabled: true from \(profile.filePath ?? "its file"), or pass another agent.") }
        let requestedTools = profile.tools ?? ["read", "bash", "edit", "write"]
        // A design agent's helpers get its design tools through it (`HostChildren+DesignRelay`); a profile's `extensions` can't
        // supply them.
        let design = requestedTools.filter(ChildProfiles.designTools.contains)
        if !design.isEmpty, let problem = designToolsProblem(design) {
            throw Failure("Agent profile \(roleName) lists design tools it can't use here. \(problem)")
        }
        if requestedTools.contains(where: { $0.hasPrefix("shepherd_child_") || $0.hasPrefix("shepherd_workflow") || $0 == "subagent" }) {
            throw Failure("Agent profile \(roleName) lists delegation tools, and helpers can't delegate. Remove shepherd_child_*, shepherd_workflow and subagent from tools: in \(profile.filePath ?? "its file").")
        }
        let unknown = requestedTools.filter { !ChildProfiles.workerTools.contains($0) && $0 != "shepherd_parent_message" && !ChildProfiles.designTools.contains($0) }
        if !unknown.isEmpty, profile.extensions.isEmpty {
            throw Failure("Agent profile \(roleName) lists tools no helper can load: \(unknown.joined(separator: ", ")). Remove them from tools: in \(profile.filePath ?? "its file"), or add extensions: files that provide them.")
        }
        let model = try resolveModel(profile: profile, explicit: params["model"] as? String, effort: params["thinking"] as? String, cancellation: cancellation)
        if model.engine == .kestrel, !profile.extensions.isEmpty {
            throw Failure("Agent profile \(roleName) loads pi extensions (\(profile.extensions.joined(separator: ", "))), which a helper on Kestrel can't run. Pass a Pi model, or remove extensions: from \(profile.filePath ?? "its file").")
        }
        if model.engine == .claude, !profile.extensions.isEmpty {
            throw Failure("Claude Code helpers cannot load Pi extensions. Choose a Pi model or a different profile.")
        }
        let skills = try childSkills(profile, cwd: cwd)
        try cancellation?.check()

        let task = params["task"] as? String ?? ""
        let speed = (params["speed"] as? String).flatMap(ServiceTier.init(rawValue:))
        try authorizeSpeed(speed, engine: model.engine, model: model.engine.qualified(model.model), cwd: cwd,
                           message: queueInput?.text ?? task, cancellation: cancellation)
        let id = "native-\(UUID().uuidString.lowercased())"
        let dir = configuration.root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("control/steer-requests"), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let parent = host.parentModel()
        let thinking = (params["thinking"] as? String) ?? model.thinking ?? profile.thinking ?? configuration.defaults.thinking ?? parent.thinking
        let run = Run(id: id, dir: dir, owner: configuration.owner, role: roleName, name: label, model: model.engine.qualified(model.model),
                      engine: model.engine, cwd: cwd, thinking: model.engine == .claude ? thinking : (thinking ?? "off"), task: task,
                      context: params["context"] as? String ?? profile.context ?? configuration.defaults.context,
                      delivery: params["delivery"] as? String ?? "continue",
                      tools: requestedTools.filter { ChildProfiles.parentAllows($0, configuration.parentTools) },
                      sessionFile: ChildLauncher.sessionFile(dir: dir, engine: model.engine).path)
        // Only the call's intent is a requirement. The profile, Settings and parent provide defaults.
        // Launch verification checks the effort the harness actually runs, like admission.
        let requested = (params["thinking"] as? String) ?? (params["model"] != nil ? model.thinking : nil)
        run.requestedThinking = requested.map { Self.launchedEffort($0, on: model.engine) }
        run.speed = speed
        run.profileSource = profile.source; run.systemPromptMode = profile.systemPromptMode; run.inheritProjectContext = profile.inheritProjectContext
        run.extensions = profile.extensions; run.skills = skills; run.workflowID = workflowID; run.queueRequestID = queueInput?.requestID
        run.toolCallID = toolCallID; run.stepIndex = stepIndex; run.projectScope = projectScope
        let starting = try lock.withLock {
            try cancellation?.check()
            guard active else { throw Failure("No active parent session") }
            try checkScope(projectScope)
            makeRoom()
            let starting = try reserve(run)
            runs[id] = run
            order.append(id)
            return starting
        }
        defer { starting.open() }
        do {
            var seed: URL?
            if run.context == "fork" {
                let (kept, omitted) = ChildFork.complete(ChildFork.context(host.parentMessages()))
                lock.withLock { run.omittedInFlight = omitted }
                if run.engine == .claude {
                    let file = dir.appendingPathComponent("fork.json")
                    try PiHome.write(JSONSerialization.data(withJSONObject: ["messages": kept.map(HarnessHistory.readable)]), to: file, mode: 0o600)
                    // The helper reads it with --seed-history; without this a forked helper started blank.
                    seed = file
                } else if run.engine.helperUsesAdapter {
                    let file = dir.appendingPathComponent("fork.json")
                    try PiHome.write(JSONSerialization.data(withJSONObject: ["messages": kept]), to: file, mode: 0o600)
                    seed = file
                } else if run.engine == .kestrel {
                    seed = dir.appendingPathComponent("fork.jsonl")
                    try ChildFork.writeSeed(kept, to: seed!)
                } else {
                    try ChildFork.writePiSession(kept, cwd: cwd, parentSession: nil, to: URL(fileURLWithPath: run.sessionFile))
                }
            } else if run.engine == .pi {
                try ChildFork.writePiSession([], cwd: cwd, parentSession: nil, to: URL(fileURLWithPath: run.sessionFile))
            }
            let adapter = run.engine.helperUsesAdapter
            let wait = !adapter && run.engine != .claude && run.tools.contains("bash") ? " \(Self.waitRule)" : ""
            let ask = adapter ? "Never ask the user. If blocked, explain what you need in your final answer to your parent." : Self.askRule
            let prompt = "You are a Shepherd child, not the parent. \(profile.prompt ?? "")\nWork only on the delegated task. No nested helpers, workflows, schedules, or worktree management. Routine progress stays in your child record; do not send a separate completion message, your final answer is delivered automatically.\n\(Self.paceRule)\(wait)\n\(ask)\n"
            try PiHome.write(Data(prompt.utf8), to: dir.appendingPathComponent("prompt.md"), mode: 0o600)
            appendIndex(["kind": "child", "child": lock.withLock { descriptor(run) }])
            var receipt = try launch(run, message: queueInput?.text ?? run.task, cancellation: cancellation, seed: seed,
                                     images: queueInput?.images ?? [])
            if let startNote { receipt["note"] = startNote }
            return receipt
        } catch {
            failPreparation(run, error, cancellation: cancellation)
            throw error
        }
    }

    /// Called under the admission lock. Publish a cancellable attempt, its own gates and the writer
    /// together; no other attempt can reserve this run before both launch and shutdown finish.
    func reserve(_ run: Run) throws -> ChildGate {
        try takeWriter(run)
        let starting = ChildGate()
        run.starting = starting; run.closed = ChildGate(); run.stopping = nil
        run.cancelled = false; run.preparing = true; run.settled = false
        run.state = "queued"; run.startedAt = Self.now(); run.endedAt = nil
        // The last launch's counts must not stop this one while it is still being prepared.
        run.launchCounts = (run.toolCalls, run.turns); run.launchTokens = 0
        return starting
    }

    private func failPreparation(_ run: Run, _ error: Error, cancellation: ToolCallCancellation?) {
        lock.withLock {
            guard run.preparing else { return }
            if !run.cancelled, cancellation?.isCancelled == true || !active {
                run.cancelled = true; run.error = "Parent session ended or dispatch cancelled"
            }
            run.preparing = false; run.exited = true; run.process = nil
            run.state = run.cancelled ? "stopped" : "failed"
            run.endedAt = Self.now()
            if !run.cancelled { run.error = Self.clip(String(describing: error)) }
            save(run)
            releaseWriter(run)
            run.closed.open()
        }
    }

    /// The skills a profile names, from the folders a thread here reads and its own paths.
    func childSkills(_ profile: ChildProfiles.Profile, cwd: String) throws -> [String] {
        guard profile.inheritSkills || !profile.skills.isEmpty || !profile.skillPaths.isEmpty else { return [] }
        var found: [(name: String, file: String)] = []
        func scan(_ folder: URL) {
            let manifest = folder.appendingPathComponent("SKILL.md")
            if FileManager.default.fileExists(atPath: manifest.path) {
                found.append((Self.skillName(manifest) ?? folder.lastPathComponent, manifest.path))
                return
            }
            for entry in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] {
                let file = entry.appendingPathComponent("SKILL.md")
                if FileManager.default.fileExists(atPath: file.path) { found.append((Self.skillName(file) ?? entry.lastPathComponent, file.path)) }
            }
        }
        let explicit = profile.skillPaths.map { URL(fileURLWithPath: $0) }
        let space = URL(fileURLWithPath: cwd, isDirectory: true)
        for folder in explicit + [space.appendingPathComponent(".shepherd/skills"), space.appendingPathComponent(".agents/skills")] + configuration.skillDirectories {
            scan(folder)
        }
        var seen = Set<String>()
        let unique = found.filter { seen.insert($0.name).inserted }
        let explicitFiles = Set(explicit.flatMap { folder -> [String] in
            let before = found.count; scan(folder); defer { found.removeLast(found.count - before) }
            return found[before...].map(\.file)
        })
        let chosen = profile.inheritSkills ? unique : unique.filter { profile.skills.contains($0.name) || explicitFiles.contains($0.file) }
        for name in profile.skills where !chosen.contains(where: { $0.name == name }) { throw Failure("Unknown or unavailable skill: \(name)") }
        return chosen.map(\.file)
    }

    private static func skillName(_ manifest: URL) -> String? {
        guard let text = try? String(contentsOf: manifest, encoding: .utf8), let (fields, _) = try? Frontmatter.split(text) else { return nil }
        return fields["name"]?.string
    }

    /// Starts (or resumes) the helper's process and hands it `message`. Returns its record once it took the prompt.
    func launch(_ run: Run, message: String, cancellation: ToolCallCancellation?, seed: URL? = nil, images: [[String: Any]] = []) throws -> [String: Any] {
        let (closed, question) = lock.withLock { (run.closed, run.questionID) }
        let watch = cancellation?.onCancel { [weak self] in
            Thread.detachNewThread { self?.stop(run, expected: closed) }
        }
        defer { if let watch { cancellation?.remove(watch) } }
        // A design agent's helper gets a proxy for each design tool its profile listed (the parent's tools already narrowed
        // run.tools), run by the parent (`HostChildren+DesignRelay`).
        let relayTools = lock.withLock { run.tools }.filter(ChildProfiles.designRelayedTools.contains)
        if !relayTools.isEmpty, let problem = designToolsProblem(relayTools) { throw Failure(problem) }
        let relaySpecs = relayTools.isEmpty ? [] : self.relaySpecs(relayTools)
        let line: ChildLauncher.Command = try lock.withLock {
            try cancellation?.check()
            guard current(run), runs[run.id] === run, !run.cancelled else { throw Failure("Parent session ended or dispatch cancelled") }
            try checkScope(run.projectScope)
            run.waiting = [:]; run.paused = false
            run.resumeRejection = nil; run.uncertainty = nil; run.promptMayHaveBeenConsumed = false
            run.launchSteerOutcomes.removeAll(); run.launchUntaggedEvidenceCandidates.removeAll()
            run.output = ""; run.error = nil; run.lastStop = nil; run.availableTools = nil
            if !run.needsReply { dropNotice(run.id) }
            run.attempt = UUID().uuidString.lowercased()
            run.exitCode = nil; run.endedAt = nil; run.startedAt = Self.now(); run.state = "running"
            run.stalled = false; run.lastOutputAt = configuration.awakeClock()
            run.runningTools = []; run.currentTool = nil; run.launchCounts = (run.toolCalls, run.turns); run.launchTokens = 0
            run.relayTools = relayTools; run.relays = [:]
            var plan = ChildLauncher.Run(id: run.id, dir: run.dir, cwd: run.cwd, engine: run.engine,
                                         model: AgentEngine.parse(run.model).model, thinking: run.thinking, tools: run.tools,
                                         systemPromptMode: run.systemPromptMode, inheritProjectContext: run.inheritProjectContext,
                                         skills: run.skills, extensions: run.extensions, attempt: run.attempt, seed: seed,
                                         ownedThread: configuration.ownedThread)
            plan.speed = run.speed
            if run.engine == .pi, !relaySpecs.isEmpty {
                plan.relay = (try? JSONSerialization.data(withJSONObject: relaySpecs, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) }
            }
            return try configuration.launcher.command(plan)
        }
        let process = ChildProcess(argv: line.argv, environment: line.environment, cwd: run.cwd)
        wire(process, run, closed: closed)
        try lock.withLock {
            try cancellation?.check()
            try checkScope(run.projectScope)
            guard current(run), !run.cancelled, run.closed === closed else { throw Failure("Parent session ended or dispatch cancelled") }
            try process.start()
            run.process = process; run.preparing = false; run.exited = false
        }
        let harness = Self.harnessName(run.engine)
        // The helper's own start: its process opening its session and model, then taking the prompt. Each step has its own
        // bound, so one that fails here failed to start, whatever stopped it. Until the prompt is sent no model request
        // exists; after it, only the helper's own signals say whether it took the task (`unacknowledged`).
        var opening = false, unacknowledged = false, interruptedAnswer = false
        func starting<T>(_ step: () throws -> T) throws -> T {
            opening = true
            let value = try step()
            opening = false
            return value
        }
        do {
            try lock.withLock {
                guard run.process === process, !run.cancelled else { throw Failure("Child exited or dispatch cancelled") }
                try writeLease(run, pid: process.pid)
                save(run)
            }
            // A Kestrel helper is offered its relayed design tools as host tools, which the parent answers.
            var registered: [String] = []
            if run.engine != .pi, !relayTools.isEmpty {
                _ = try starting { try command(run, "register_tools", ["tools": relayDefinitions(relayTools)]) }
                registered = relayTools
            }
            let state = try starting { try command(run, "get_state", timeout: configuration.startBound) }
            // An adapter opens the selected model before answering get_state. Its tool modes are enforced at launch.
            let adapter = run.engine.helperUsesAdapter
            let catalog = adapter ? nil : try starting { try command(run, "get_available_models") }
            let (missing, expected): ([String], String) = lock.withLock {
                (adapter ? [] : run.tools.filter { !(run.availableTools ?? []).contains($0) && !registered.contains($0) }, AgentEngine.parse(run.model).model)
            }
            opening = true
            if !missing.isEmpty, run.engine == .claude { throw Failure("Claude Code helper cannot use: \(missing.joined(separator: ", ")).") }
            if !missing.isEmpty {
                throw Failure("Tools unavailable in child \(harness): \(missing.joined(separator: ", ")). Supply their explicit local extension providers.")
            }
            let stateModel = state?["model"] as? [String: Any]
            let listed = (catalog?["models"] as? [[String: Any]] ?? []).compactMap { model -> String? in
                guard let provider = model["provider"] as? String, let id = model["id"] as? String else { return nil }
                return "\(provider)/\(id)"
            }
            let reported = stateModel.flatMap { model in (model["provider"] as? String).flatMap { p in (model["id"] as? String).map { "\(p)/\($0)" } } }
            if adapter {
                guard state?["sessionFile"] as? String == run.sessionFile else { throw Failure("\(harness) did not open the helper's isolated session.") }
                guard reported == expected else { throw Failure("\(harness) did not open the requested helper model \(expected).") }
            } else if reported != expected || !listed.contains(expected) {
                if run.engine == .claude { throw Failure("Choose an available Claude Code model and sign in again.") }
                let place = "the helper's \(harness)"
                let hint = run.engine == .pi ? "Check the model id and enabled Pi user extensions; project or CLI-only providers require an explicit profile extension." : "Check the model and provider in Settings ▸ Kestrel."
                throw Failure("Model \(expected) is unavailable in isolated \(harness). \(Self.modelNotFound(expected, models: listed, where: place)) \(hint) \(Self.modelRoutes)")
            }
            if let requested = run.requestedThinking {
                // A default can still match get_state after the adapter dropped an unsupported request.
                let offered = try command(run, "get_available_thinking_levels", expected: closed)?["levels"] as? [String]
                guard offered?.contains(requested) == true, state?["thinkingLevel"] as? String == requested else {
                    throw Failure("\(harness) did not confirm support and selection of thinking \(requested) for \(expected). The task was not sent.")
                }
            }
            opening = false
            try lock.withLock {
                try cancellation?.check()
                try checkScope(run.projectScope)
                guard current(run), !run.cancelled else { throw Failure("Parent session ended or dispatch cancelled") }
            }
            if let speed = run.speed {
                let actual = state?["serviceTier"] as? String ?? ServiceTier.standard.rawValue
                guard actual == speed.rawValue else { throw Failure("Helper did not open at the requested speed. Do not retry.") }
            }
            var fields: [String: Any] = ["message": message]
            if !images.isEmpty { fields["images"] = images }
            opening = true
            do { try command(run, "prompt", fields, timeout: configuration.promptBound, expected: closed, resuming: question) }
            catch let failure as Failure where failure.code == Self.unanswered {
                // A stopped initial prompt reports the stop. A resumed answer keeps its possible-consumption
                // warning even on Stop, since asking the parent to send it again could duplicate the answer.
                if lock.withLock({ run.cancelled || !current(run) }) || cancellation?.isCancelled == true {
                    let stopped = lock.withLock({ run.error }).flatMap { $0.isEmpty ? nil : $0 }
                    throw Failure(stopped ?? "Parent session ended or dispatch cancelled")
                }
                if question == nil { unacknowledged = true }
                else { interruptedAnswer = true }
                throw failure
            }
            opening = false
            try lock.withLock {
                try cancellation?.check()
                guard current(run), !run.cancelled else { throw Failure("Parent session ended or dispatch cancelled") }
            }
        } catch {
            var failure = Self.clip(String(describing: error))
            if failure.contains("not found"), failure.contains("Model \""), run.engine == .pi {
                failure += " \(run.model) resolves in this Pi, so its provider is one the helper doesn't load: a helper loads the user's enabled extensions and a profile's own extensions, not a project's or another CLI-only one."
            }
            if unacknowledged {
                failure = lock.withLock { run.error }
                    ?? Self.promptTimeoutMessage(harness: harness, sessionFile: run.sessionFile)
            } else if interruptedAnswer {
                failure = lock.withLock { run.error }
                    ?? Self.interruptedAnswerMessage(harness: harness, sessionFile: run.sessionFile)
            } else if opening, (error as? Failure)?.code == Self.unanswered {
                failure = "\(harness) didn't finish starting the helper in time (\(failure)), so Shepherd stopped it before it was given its task. Check that \(harness) is installed and signed in, or pass another model. Nothing was started in its place."
            }
            // Cancellation takes precedence over every startup diagnosis: a stop while the helper was
            // still opening, or a parent that went away first, reports that instead of a timeout.
            if lock.withLock({ run.cancelled || !current(run) }) || cancellation?.isCancelled == true {
                failure = lock.withLock({ run.error }).flatMap { $0.isEmpty ? nil : $0 } ?? "Parent session ended or dispatch cancelled"
            }
            // Not a stop anyone asked for: the helper never started, so its row and notice say failed and why.
            lock.withLock {
                if opening, run.closed === closed, !run.cancelled, current(run), cancellation?.isCancelled != true { run.stalled = true }
            }
            stop(run, reason: failure, expected: closed)
            throw Failure(failure)
        }
        return lock.withLock { brief(run) }
    }

    // MARK: - Messages, answers and resumes

    func clearQuestion(_ run: Run, matching question: String) {
        guard run.questionID == question else { return }
        run.needsReply = false; run.questionID = nil; run.questionText = nil; run.questionShort = nil; run.questionOptions = nil
        run.pendingAnswer = nil; run.questionNotified = false
        dropNotice(run.id)
        save(run)
    }

    func send(_ run: Run, _ message: String, mode: String = "steer", question: String? = nil, expected: ChildGate? = nil) throws -> [String: Any] {
        let closed = try lock.withLock {
            if let question { try checkQuestion(run, question) }
            guard expected == nil || run.closed === expected, run.process != nil, !run.exited, !run.cancelled, !run.settled else {
                throw Failure("Child is not accepting messages; use shepherd_child_resume after it exits")
            }
            if let question {
                guard run.pendingAnswer == nil else { throw Failure("Child answer already queued") }
                run.pendingAnswer = (question, message)
            }
            return run.closed
        }
        do { try command(run, "prompt", ["message": message, "streamingBehavior": mode], expected: closed) }
        catch {
            lock.withLock {
                if run.closed === closed, let question, run.pendingAnswer?.question == question { run.pendingAnswer = nil }
            }
            throw error
        }
        return ["id": run.id, "delivery": "accepted or queued", "mode": mode]
    }

    func resume(_ run: Run, _ message: String, cancellation: ToolCallCancellation?, question: String? = nil, expected: ChildGate? = nil) throws -> [String: Any] {
        let (previous, draining) = lock.withLock { (expected ?? run.closed, run.settled && run.process != nil) }
        if draining { previous.wait(cancellation: cancellation) }
        try cancellation?.check()
        let projectScope = try authorizeScope()
        try checkScope(projectScope)
        try cancellation?.check()
        try authorizeSpeed(run.speed, engine: run.engine, model: run.model, cwd: run.cwd, message: message, cancellation: cancellation)
        let transcript = run.engine == .kestrel ? run.dir.appendingPathComponent("session.harness-session").path : run.sessionFile
        guard FileManager.default.fileExists(atPath: transcript) else { throw Failure("Child transcript is missing") }
        if run.engine == .muse, !FileManager.default.fileExists(atPath: run.dir.appendingPathComponent("sessions/session.msp.json").path) {
            throw Failure("The Muse Code helper's session binding is missing. Start a new helper.")
        }
        if run.engine == .codex, !FileManager.default.fileExists(atPath: run.dir.appendingPathComponent("sessions/session.codex.json").path) {
            throw Failure("The Codex helper's session binding is missing. Start a new helper.")
        }
        let starting = try lock.withLock {
            try cancellation?.check()
            guard current(run), runs[run.id] === run else { throw Failure("No active parent session") }
            if let workflow = run.workflowID.flatMap({ workflows[$0] }), !workflow.cleaned { throw Failure("Child is still owned by an active workflow") }
            if let question { try checkQuestion(run, question) }
            guard run.closed === previous, run.process == nil, !run.live, run.starting?.isOpen != false, run.stopping?.isOpen != false else {
                throw Failure("Child already active")
            }
            try checkScope(projectScope)
            let starting = try reserve(run)
            run.workflowID = nil
            run.projectScope = projectScope
            run.tools = run.tools.filter { ChildProfiles.parentAllows($0, configuration.parentTools) }
            return starting
        }
        defer { starting.open() }
        do { return try launch(run, message: message, cancellation: cancellation) }
        catch {
            failPreparation(run, error, cancellation: cancellation)
            throw error
        }
    }

    /// The parent's answer to a helper's question: it waits for the helper to finish the turn it asked in, then resumes
    /// it with the answer; one still working after the wait is steered.
    func answer(_ run: Run, _ message: String, question: String, mode: String?, cancellation: ToolCallCancellation?) throws -> [String: Any] {
        let closed = try lock.withLock {
            try checkQuestion(run, question)
            return run.closed
        }
        closed.wait(timeout: Self.answerWait, cancellation: cancellation)
        try cancellation?.check()
        let working = try lock.withLock {
            try checkQuestion(run, question)
            guard run.closed === closed else { throw Failure("Child attempt changed") }
            return run.process != nil && !run.exited && !run.settled && !run.cancelled
        }
        if working { return try send(run, message, mode: mode ?? "steer", question: question, expected: closed) }
        let stopped = run.engine == .pi && run.tools.contains("bash")
        return try resume(run, stopped ? "\(message)\n\n\(Self.askedJobsNote)" : message, cancellation: cancellation, question: question,
                          expected: closed)
    }

    /// A person's message from the app's card or inspector: recorded beside the session first, so the inspector captions
    /// only the parent's messages "from parent"; a settled helper is resumed with it.
    func messageChild(_ run: Run, _ message: String, mode: String) throws -> [String: Any] {
        let record = (try? JSONSerialization.data(withJSONObject: ["text": message, "at": Self.now()])) ?? Data()
        let fd = open(run.dir.appendingPathComponent("user-messages.jsonl").path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        if fd >= 0 { let line = record + Data([10]); _ = line.withUnsafeBytes { write(fd, $0.baseAddress, line.count) }; close(fd) }
        let (closed, question, finished) = lock.withLock { (run.closed, run.questionID, run.settled || run.process == nil || run.exited) }
        if finished {
            _ = try resume(run, message, cancellation: nil, question: question, expected: closed)
            return ["id": run.id, "delivery": "accepted or queued", "mode": "reply"]
        }
        return try send(run, message, mode: mode, question: question, expected: closed)
    }

    // MARK: - The app's controls

    /// The thread's subagent card: stop, resume, pause, continue or a message, never through the parent's model.
    func appCommand(runID: String, action: NativeSubagentAction, text: String?, mode: NativeThreadDelivery?) throws {
        let run = try get(runID)
        switch action {
        case .cancel:
            cancel(run)
            dismissQuestion(run)
        case .resume:
            _ = try resume(run, run.task, cancellation: nil)
        case .pause, .continue:
            // Pause is a command of pi's child extension; another harness would take it as words for its model.
            guard run.engine == .pi else { throw Failure("This helper’s harness can’t pause.") }
            let closed = try lock.withLock {
                guard run.process != nil, !run.exited, !run.settled, !run.cancelled else { throw Failure("Child is not running") }
                return run.closed
            }
            try command(run, "prompt", ["message": "/shepherd-child-\(action == .pause ? "pause" : "continue")", "streamingBehavior": "steer"], expected: closed)
            lock.withLock {
                if run.closed === closed, !run.exited, !run.settled, !run.cancelled { run.paused = action == .pause; save(run) }
            }
        case .message:
            let text = text ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.count <= Self.maxText else { throw Failure("Invalid child message") }
            _ = try messageChild(run, text, mode: mode == .followUp ? "followUp" : "steer")
        }
    }

    /// The app's Run in subagent: a queued message becomes a helper forked from the thread, reporting back.
    func queueStart(requestID: String, text: String, images: [NativeImage]) throws {
        guard text.utf8.count <= 64 * 1024, images.count <= 4 else { throw Failure("Invalid queued subagent request") }
        let reservation = QueueStart()
        let launch: QueueStart? = try lock.withLock {
            if let pending = queueStarts[requestID] { return pending }
            if let existing = runs.values.first(where: { $0.queueRequestID == requestID && $0.owner == configuration.owner }) {
                if existing.state == "failed" || existing.state == "stopped" {
                    throw Failure(existing.error ?? "Previous queued launch stopped; inspect its subagent before retrying.")
                }
                return nil
            }
            queueStarts[requestID] = reservation
            return reservation
        }
        guard let launch else { return }
        guard launch === reservation else {
            launch.done.wait()
            if let failure = lock.withLock({ launch.failure }) { throw failure }
            return
        }
        defer {
            lock.withLock { queueStarts[requestID] = nil }
            launch.done.open()
        }
        do {
            let pictures = images.map { ["type": "image", "mimeType": $0.mimeType, "data": $0.data] as [String: Any] }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !pictures.isEmpty else { throw Failure("Invalid queued message") }
            let task = text.isEmpty ? "Inspect the attached images." : Self.clip(text)
            _ = try start(["task": task, "context": "fork", "delivery": "report", "model": "inherit"], cancellation: nil,
                          queueInput: (text, pictures, requestID))
        } catch {
            lock.withLock { launch.failure = error }
            throw error
        }
    }

    // MARK: - The inspector's requests

    func watchControls(_ run: Run) {
        let folder = run.dir.appendingPathComponent("control", isDirectory: true)
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .rename], queue: ticks)
        source.setEventHandler { [weak self] in self?.controls(run) }
        source.setCancelHandler { close(fd) }
        source.resume()
        watchers[run.id] = source
        // The steer inbox inside it raises no event of its own on the folder.
        let inbox = folder.appendingPathComponent("steer-requests").path
        let inner = open(inbox, O_EVTONLY)
        if inner >= 0 {
            let nested = DispatchSource.makeFileSystemObjectSource(fileDescriptor: inner, eventMask: [.write, .extend, .rename], queue: ticks)
            nested.setEventHandler { [weak self] in self?.controls(run) }
            nested.setCancelHandler { close(inner) }
            nested.resume()
            watchers[run.id + "/steer"] = nested
        }
        ticks.async { [weak self] in self?.controls(run) }
    }

    /// The inspector's Stop (`control/stop.json`) and messages (`control/steer-requests/*.json`).
    func controls(_ run: Run) {
        let proceed: Bool = lock.withLock {
            guard current(run) else { return false }
            if run.controlBusy { run.controlsPending = true; return false }
            run.controlBusy = true
            return true
        }
        guard proceed else { return }
        Thread.detachNewThread { [weak self] in
            guard let self else { return }
            defer {
                let again = self.lock.withLock { () -> Bool in
                    run.controlBusy = false
                    defer { run.controlsPending = false }
                    return run.controlsPending
                }
                if again { self.controls(run) }
            }
            let stop = run.dir.appendingPathComponent("control/stop.json")
            if FileManager.default.fileExists(atPath: stop.path) {
                var requestID: String?
                do {
                    let data = FileManager.default.contents(atPath: stop.path) ?? Data()
                    guard data.count <= 1024 else { throw Failure("Control request too large") }
                    let request = (try JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    if let id = request?["id"] as? String, id.wholeMatch(of: #/[\w-]{1,80}/#) != nil { requestID = id }
                    unlink(stop.path)
                    self.cancel(run)
                    self.dismissQuestion(run)
                    self.lock.withLock { run.controlNotice = "stop accepted · \(run.state)" }
                } catch {
                    unlink(stop.path)
                    self.lock.withLock { run.controlNotice = "control failed: \(Self.clip(String(describing: error)))" }
                }
                self.lock.withLock { run.controlRequestID = requestID }
                self.save(run)
                return
            }
            let inbox = run.dir.appendingPathComponent("control/steer-requests")
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? [])
                .filter { $0.wholeMatch(of: #/[\w-]+\.json/#) != nil }.sorted().prefix(20)
            for name in names {
                let file = inbox.appendingPathComponent(name)
                do {
                    let data = FileManager.default.contents(atPath: file.path) ?? Data()
                    guard data.count <= Self.maxText + 1024 else { throw Failure("Control request too large") }
                    let request = (try JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    unlink(file.path)
                    guard let message = request?["message"] as? String, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          message.count <= Self.maxText else { throw Failure("Invalid control message") }
                    let receipt = try self.messageChild(run, message, mode: "steer")
                    self.lock.withLock { run.controlNotice = "\(receipt["mode"] as? String == "reply" ? "reply" : "message") accepted or queued" }
                } catch {
                    unlink(file.path)
                    self.lock.withLock { run.controlNotice = "control failed: \(Self.clip(String(describing: error)))" }
                }
                self.lock.withLock { run.controlRequestID = String(name.dropLast(5)) }
                self.save(run)
            }
        }
    }
}
