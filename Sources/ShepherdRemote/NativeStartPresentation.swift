import Foundation
import ShepherdProtocol
import ShepherdCore

/// A button of the composer's Can't start banner.
public enum NativeStartAction: Hashable, Sendable {
    /// Starts pi again, looking for the conversation it was resuming.
    case retry
    /// Starts pi again without looking for it (`resumedAsNew`).
    case startNewConversation
    /// The Mac's own app asks where the thread's folder went.
    case locateFolder
    // What fixes a start whose cause the host names (`NativeStartProblem.cause`): each opens its place and starts nothing. Retry stays the
    // person's to say.
    case signIn(AgentEngine, provider: String?)
    case turnOn(AgentEngine)
    case install(AgentEngine)
    case chooseModel

    public var title: String {
        switch self {
        case .retry: "Retry"
        case .startNewConversation: "Start new conversation"
        case .locateFolder: "Locate Folder…"
        case .signIn(let engine, let provider): NewThreadReadiness.Action.signIn(engine, provider: provider).title
        case .turnOn(let engine): NewThreadReadiness.Action.turnOn(engine).title
        case .install(let engine): NewThreadReadiness.Action.install(engine).title
        case .chooseModel: NewThreadReadiness.Action.chooseModel.title
        }
    }

    /// It asks the host to start the agent again; the others open a place.
    public var restarts: Bool { self == .retry || self == .startNewConversation }
}

/// A stopped agent's Retry from a phone or tablet: what the host must offer, and the one way to send it.
public enum NativeStartRestart {
    /// Whether a host takes `restartPi` from this client (`RemoteHostClient.agentAction` needs both).
    public static func isOffered(by capabilities: some Collection<String>) -> Bool {
        capabilities.contains(RemoteProtocol.agentActionsCapability) && capabilities.contains(RemoteProtocol.agentRestartCapability)
    }

    /// The thread reads as restarting at once (`NativeStartRestartState`) while the problem stays, and `send` asks the host.
    /// A host that refuses or can't be reached leaves its reason beside the problem, which is fetched again now.
    /// Sends only what the banner drawn from this same store, `offered` and `connected` offers (`NativeStartBanner.actions`).
    /// A Retry carries what its card reviewed: the held opening, when it holds one, and the model
    /// choice. Without the identity the host sends held content only for what a bare restart can
    /// establish; a choice another client superseded is refused as stale.
    @MainActor
    public static func perform(_ action: NativeStartAction, store: NativeThreadStore, offered: Bool, connected: Bool,
                               send: (RemoteAgentAction) async throws -> Void) async {
        guard action.restarts else { return }
        await restart(action, store: store, offered: offered, connected: connected) {
            try await send(.restartPi(newConversation: action == .startNewConversation, model: store.model,
                                       retry: store.startProblem?.heldOpening))
        }
    }

    /// The model picked from the card: the thread starts on it. One of its own harness goes with Retry; another harness's, or any on a
    /// thread whose host names no cause, switches the thread first (`setModel`). `picked` as listed.
    /// Like Retry, it carries the reviewed held opening when the card holds one.
    @MainActor
    public static func use(_ picked: String, on engine: AgentEngine, store: NativeThreadStore, offered: Bool, connected: Bool,
                           send: (RemoteAgentAction) async throws -> Void,
                           ask: (NativeThreadRequest) async throws -> NativeThreadResult) async {
        await restart(.chooseModel, store: store, offered: offered, connected: connected) {
            let choice = AgentEngine.parse(picked)
            if choice.engine == engine {
                try await send(.restartPi(newConversation: false, model: choice.model, retry: store.startProblem?.heldOpening))
                return
            }
            let held = store.startProblem?.heldOpening
            let result = try await ask(.setModel(expectedSessionID: held?.sessionID.rawValue ?? "", generation: held == nil ? "" : HeldOpening.cardGeneration,
                                                 operationID: UUID(), model: HarnessModelPicker.threadModelChange(for: picked, on: engine)))
            if case .failure(let code, let message) = result { throw RemoteHostClientError.rejected(code: code, message: message) }
        }
    }

    @MainActor
    private static func restart(_ action: NativeStartAction, store: NativeThreadStore, offered: Bool, connected: Bool,
                                ask: () async throws -> Void) async {
        guard NativeStartBanner(store: store, offered: offered, connected: connected, host: "")?.actions.contains(action) == true
        else { return }
        store.restartRequested()
        do {
            try await ask()
            store.restartAccepted()
        } catch {
            store.restartRefused("Couldn’t start the agent: \(error.localizedDescription)")
        }
        await store.refresh(fresh: true)
    }
}

/// Where a phone's Retry stands, kept by the thread's store so it outlives the banner's views.
public enum NativeStartRestartState: Equatable, Sendable {
    /// The host is being asked.
    case asking
    /// The host took it: pi is starting, until it serves or stops again.
    case starting
    /// The host refused or couldn't be reached; the problem it didn't fix is still there.
    case failed(String)
}

/// The Can't start banner of a phone or tablet: what it says and offers, from the thread's problem and restart, whether the
/// host takes `restartPi` (`NativeStartRestart.isOffered`) and whether it is `live`: connected now and the thread still
/// attached to it (a suspended thread keeps its problem but can't ask the host).
public struct NativeStartBanner: Equatable, Sendable {
    public var title: String
    public var message: String
    public var actions: [NativeStartAction]
    /// A restart is under way: progress instead of the problem and its buttons.
    public var inProgress: Bool
    /// The harness's last lines, behind Details; what `message` doesn't say already.
    public var details: [String] = []

    /// The one eligibility check: the banner is drawn from it, and a tap is sent only if its buttons include the action.
    @MainActor
    public init?(store: NativeThreadStore, offered: Bool, connected: Bool, host: String, engine: AgentEngine? = nil) {
        self.init(problem: store.startProblem, restart: store.startRestart, offered: offered, live: connected && store.isLive, host: host, engine: engine)
    }

    public init?(problem: NativeStartProblem?, restart: NativeStartRestartState?, offered: Bool, live: Bool, host: String, engine: AgentEngine? = .pi) {
        switch restart {
        case .asking?, .starting?:
            self.init(title: "Starting the agent again…", message: "", actions: [], inProgress: true)
        case let restart:
            guard let problem else { return nil }
            let retryHere = offered && live
            let explained = problem.explained(host: host)
            var message = explained?.message ?? problem.message(host: host, retryHere: retryHere)
            if case .failed(let why)? = restart { message += "\n\n" + why }
            self.init(title: explained?.title ?? problem.title(for: engine), message: message,
                      actions: problem.actions(canRestart: retryHere, canLocateFolder: false).filter { live || $0.restarts }, inProgress: false)
            if explained != nil { details = problem.causeDetails }
        }
    }

    private init(title: String, message: String, actions: [NativeStartAction], inProgress: Bool) {
        self.title = title
        self.message = message
        self.actions = actions
        self.inProgress = inProgress
    }
}

/// What the composer's Can't start banner says.
extension NativeStartProblem {
    public var title: String { title(for: .pi) }

    /// The thread header's word for it. A `cause` is a start that never got to serving, however its process ended.
    public var statusLabel: String { kind == .stopped && cause == nil ? "Stopped" : "Can't start" }

    public func title(for engine: AgentEngine?) -> String {
        let name = engine.map { $0 == .pi ? "pi" : HarnessModelPicker.name(of: $0) } ?? "The agent"
        return switch kind {
        case .notSignedIn: missingModel.map { "pi has no model \($0)." } ?? "pi can't reach a model."
        case .extensionFailed: "An extension stopped pi from starting."
        case .engineMissing: "Shepherd can't find its pi."
        case .homeUnsafe: "Shepherd won't start pi here."
        case .resumedAsNew: "pi couldn't find this conversation."
        case .folderMissing: "This thread's folder is missing."
        case .exited: "\(name) exited while starting (\(ended ?? "signal"))."
        case .stopped: "The agent stopped unexpectedly" + (ended.map { " (\($0))" } ?? "") + "."
        // The host's own sentence.
        case .harnessMissing, .refused: lines.first ?? "\(name) couldn't start."
        }
    }

    /// The model pi refused because it has none by that id (`Error: Model "muse/x" not found`): its provider (an extension's, or
    /// a sign-in) isn't there. Nil for every other cause, and for pi finding no model at all.
    public var missingModel: String? {
        guard kind == .notSignedIn else { return nil }
        for line in lines.reversed() {
            guard let open = line.range(of: "Model \""), let close = line[open.upperBound...].range(of: "\" not found") else { continue }
            let model = line[open.upperBound..<close.lowerBound]
            if !model.isEmpty { return String(model) }
        }
        return nil
    }

    /// How pi ended, when it says: "code 1", or "signal 9".
    private var ended: String? {
        exitCode.map { "code \($0)" } ?? signal.map { "signal \($0)" }
    }

    /// What to do about it, then Retry. `host` names the Mac where the agent runs when this
    /// client is not that Mac's own app. Its banner has a Retry only while `retryHere` (a phone or
    /// tablet whose host takes `restartPi`, `NativeStartRestart.isOffered`); otherwise the advice
    /// sends the person to the host.
    public func advice(host: String? = nil, retryHere: Bool? = nil) -> String {
        let here = retryHere ?? (host == nil)
        let retry = here ? "Retry" : "Retry on \(host ?? "the host")"
        let retryAgain = here ? "Retry to start it again." : "Retry on \(host ?? "the host") to start it again."
        if let model = missingModel {
            // Not a sign-in in general: this one provider is missing where the agent runs.
            let provider = model.split(separator: "/", maxSplits: 1).first.map(String.init) ?? model
            // Which Mac lacks it matters to a phone even where it can retry from here.
            let away = host != nil || !here
            let mac = away ? host ?? "The host" : "Shepherd's pi"
            let on = away ? " on \(host ?? "the host")" : ""
            return "\(mac) has no \(provider) models: that provider isn't installed or signed in\(away ? " there" : ""). Sign in to it\(on) (Settings ▸ Pi), "
                + "then \(retry). Or start a new thread on another model."
        }
        return switch kind {
        case .notSignedIn: "Sign in to a provider for Shepherd's pi (Settings ▸ Pi), then \(retry)."
        case .extensionFailed: "Fix or remove it, then \(retry)."
        case .engineMissing: "Its copy of pi is missing from the app. Reinstall Shepherd, then \(retry)."
        case .homeUnsafe: "Its pi home and your own pi overlap. Move one of them, then \(retry)."
        case .resumedAsNew:
            "It would have started a new, empty one, so Shepherd stopped it. The conversation's file is untouched."
                + (here ? "" : " Retry on \(host ?? "the host").")
        case .folderMissing:
            "It was moved, renamed or deleted. Locate Folder… moves this thread and its conversation to where it is now"
                + (host.map { ", on \($0)." } ?? ".")
        case .exited: retryAgain
        case .stopped: retryAgain + " Its conversation is saved."
        // The title says what to do; a client elsewhere still has to hear where.
        case .harnessMissing: host.map { "Install it on \($0)." } ?? ""
        case .refused: host.map { "The thread runs on \($0)." } ?? ""
        }
    }

    /// The buttons the banner offers, in order, wherever it is drawn. `canRestart`: the client can
    /// ask the agent's host to start pi again (the Mac's own app always can; a phone or tablet
    /// when the host takes `restartPi`). `canLocateFolder`: the client has Locate Folder…, which
    /// only the Mac's app does; a missing folder is fixed on the host, never retried.
    /// `installs`: this client can install a harness on the thread's Mac (that Mac's own app).
    public func actions(canRestart: Bool, canLocateFolder: Bool, installs: Bool = false) -> [NativeStartAction] {
        guard canRestart else { return [] }
        if let cause {
            let engine = AgentEngine(rawValue: cause.harness)
            switch cause.reason {
            case .signedOut: return [.signIn(engine, provider: cause.provider), .retry, .chooseModel]
            case .off: return [.turnOn(engine), .retry, .chooseModel]
            case .notInstalled: return (installs ? [.install(engine)] : []) + [.retry, .chooseModel]
            case .modelGone: return [.chooseModel, .retry]
            case .timedOut, .exited, .unreadable, .stoppedByPerson, .routeMismatch: return [.retry, .chooseModel]
            }
        }
        switch kind {
        case .folderMissing: return canLocateFolder ? [.locateFolder] : []
        case .resumedAsNew where heldOpening == nil: return [.startNewConversation, .retry]
        default: return [.retry]
        }
    }

    /// The banner's message: the advice, then pi's own lines.
    public func message(host: String? = nil, retryHere: Bool? = nil) -> String {
        // A start the host refused has its first line as the title.
        let said = kind == .harnessMissing || kind == .refused ? Array(lines.dropFirst()) : lines
        return [advice(host: host, retryHere: retryHere), said.joined(separator: "\n")].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

extension NativeStartCause {
    /// The thread's model as a picker lists it.
    public var listedModel: String? { model.map { AgentEngine(rawValue: harness).qualified(AgentEngine.parse($0).model) } }

    /// "Kestrel, gpt-6, Medium, on Studio": what was starting, and where.
    public func source(thinking: String?, host: String) -> String {
        [HarnessModelPicker.name(of: AgentEngine(rawValue: harness)), model.map { NewThreadRules.shortModel(AgentEngine.parse($0).model) },
         thinking.map(NativeThinkingLevel.title), "on \(host)"].compactMap { $0 }.joined(separator: ", ")
    }

    /// "OpenAI", of the thread's model.
    var provider: String? { model.flatMap { NewThreadReadiness.provider(of: AgentEngine.parse($0).model) } }
}

extension NativeStartBanner {
    /// The line under the opening message while the agent starts for it.
    public static func starting(_ engine: AgentEngine, host: String) -> String { "Starting \(HarnessModelPicker.name(of: engine)) on \(host)" }
}

extension NativeStartProblem {
    /// What the card says of a start whose cause the host names, on the Mac it calls `host` (HarnessReadyReasons); nil without one,
    /// where `title(for:)` and `message` say it.
    public func explained(host: String) -> (title: String, message: String)? {
        guard let cause else { return nil }
        let name = HarnessModelPicker.name(of: AgentEngine(rawValue: cause.harness))
        let saved = holdsMessage == true ? "Your message is saved here." : nil
        func say(_ title: String, _ parts: String?...) -> (String, String) { (title, parts.compactMap { $0 }.joined(separator: " ")) }
        switch cause.reason {
        case .signedOut:
            return say("Couldn’t start: \(name) isn’t signed in" + (cause.provider.map { " to \($0)" } ?? ""),
                       "Nothing has run.", saved, "Sign in, then retry, or choose another model.")
        case .timedOut:
            return say("Couldn’t start: \(name) took too long", "It wasn’t ready after 60 seconds, so Shepherd stopped it.", saved)
        case .exited:
            return say("Couldn’t start: \(name) quit before it was ready",
                       exitCode.map { "It exited with code \($0)." } ?? signal.map { "It ended on signal \($0)." }, saved)
        case .off:
            return say("Couldn’t start: \(name) is off on \(host)", "This thread uses \(name). Turn it on, then retry, or choose another model.", saved)
        case .notInstalled:
            return say("Couldn’t start: \(name) isn’t installed on \(host)",
                       "This thread uses \(name). Install it on \(host), then retry, or choose another model.", saved)
        case .modelGone:
            let model = cause.model.map { NewThreadRules.shortModel(AgentEngine.parse($0).model) } ?? "its model"
            return say("Couldn’t start: \(name) no longer offers \(model)", "Nothing was picked in its place.", saved)
        case .unreadable:
            return say("Couldn’t start: \(name) didn’t answer", "Its models on \(host) couldn’t be read.", saved)
        case .routeMismatch:
            return say("Couldn’t start: \(name) didn’t confirm the selection", "Check the model and thinking level before retrying.", saved)
        case .stoppedByPerson:
            return say("Stopped before it started", "You stopped it while \(name) was starting.", saved)
        }
    }

    /// The harness's own last lines, for Details: only of one that ran and ended by itself.
    public var causeDetails: [String] { cause?.reason == .exited || cause?.reason == .signedOut ? lines.filter { !$0.isEmpty } : [] }
}
