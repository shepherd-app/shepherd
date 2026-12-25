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
    @MainActor
    public static func perform(_ action: NativeStartAction, store: NativeThreadStore, offered: Bool, connected: Bool,
                               send: (RemoteAgentAction) async throws -> Void) async {
        guard action != .locateFolder,
              NativeStartBanner(store: store, offered: offered, connected: connected, host: "")?.actions.contains(action) == true
        else { return }
        store.restartRequested()
        do {
            try await send(.restartPi(newConversation: action == .startNewConversation))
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
            var message = problem.message(host: host, retryHere: retryHere)
            if case .failed(let why)? = restart { message += "\n\n" + why }
            self.init(title: problem.title(for: engine), message: message, actions: problem.actions(canRestart: retryHere, canLocateFolder: false), inProgress: false)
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

    /// The thread header's word for it.
    public var statusLabel: String { kind == .stopped ? "Stopped" : "Can't start" }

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
    public func actions(canRestart: Bool, canLocateFolder: Bool) -> [NativeStartAction] {
        guard canRestart else { return [] }
        switch kind {
        case .folderMissing: return canLocateFolder ? [.locateFolder] : []
        case .resumedAsNew: return [.startNewConversation, .retry]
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
