import Foundation
import ShepherdCore
import ShepherdProtocol

/// One projection for both native renderers. It consumes only the viewer log: never pi's session
/// file, the launch prompt, a tool's arguments/results or the hidden team-review wakeups.
@MainActor
struct OrchestratorThreads {
    struct Scope: Hashable {
        let lead: OrchestratorID
        let assignment: AssignmentID?
        var session: String { "orchestrator:\(lead.rawValue):\(assignment?.rawValue ?? "lead")" }
    }

    // Keep a short list of recently visited engineers so opening a sibling doesn't
    // discard paged-in history. Never give an inactive inspector live updates.
    private var recent: [(scope: Scope, store: NativeThreadStore)] = []
    private(set) var inspector: (scope: Scope, store: NativeThreadStore)?

    mutating func store(for scope: Scope) -> NativeThreadStore {
        if let inspector, inspector.scope == scope { return inspector.store }
        let store = recent.first { $0.scope == scope }?.store ?? NativeThreadStore()
        recent.removeAll { $0.scope == scope }
        recent.insert((scope, store), at: 0)
        if recent.count > 4 { recent.removeLast() }
        inspector = (scope, store)
        return store
    }
    private(set) var revision: UInt64 = 0
    private var latest: [Scope: OrchestratorStream] = [:]
    var refreshing = false
    var dirty = false

    mutating func invalidate(_ store: NativeThreadStore?) {
        revision &+= 1
        store?.revisionAvailable()
    }

    mutating func select(lead: OrchestratorID?, assignment: AssignmentID?) {
        latest = latest.filter { $0.key.lead == lead && ($0.key.assignment == nil || $0.key.assignment == assignment) }
        if inspector?.scope.lead != lead || inspector?.scope.assignment != assignment { inspector = nil }
    }

    mutating func receive(_ stream: OrchestratorStream, scope: Scope, store: NativeThreadStore?) {
        if let old = latest[scope], old.entry.id == stream.entry.id, old.sequence >= stream.sequence { return }
        latest[scope] = stream
        invalidate(store)
    }

    func snapshot(_ page: OrchestratorResult?, scope: Scope, team: OrchestratorResult?, older: Bool) -> NativeThreadSnapshot {
        let lead = team?.leads.first { $0.id == scope.lead }
        let job = team?.assignments.first { $0.id == scope.assignment }
        var provisional: [NativeThreadMessage] = []
        // The newest page owns the activation. A push before that read completes may advance
        // it, but a delayed push can never resurrect a settled attempt or a discarded turn.
        if !older, var stream = page?.stream, stream.lead == scope.lead, stream.entry.assignmentID == scope.assignment,
           stream.entry.attemptID == job?.attemptID, !((page?.entries ?? []).contains { $0.id == stream.entry.id }) {
            if let pushed = latest[scope], pushed.entry.id == stream.entry.id, pushed.sequence > stream.sequence { stream = pushed }
            if !stream.entry.text.isEmpty {
                var message = Self.message(stream.entry)
                message.status = "streaming"
                provisional = [message]
            }
        }
        let running = scope.assignment == nil ? (page?.stream != nil || (lead?.leadBusy == true && lead?.working == 0))
            : job?.phase == .running || job?.phase == .stopping
        return NativeThreadSnapshot(piSessionID: scope.session, generation: scope.session, revision: revision,
                                    running: !older && running, model: job?.model ?? lead?.model,
                                    thinking: scope.assignment == nil ? lead?.thinking : nil,
                                    supportedActions: [], dialogsSupported: false, dialogs: [],
                                    messages: (page?.entries ?? []).map(Self.message), olderCursor: page?.before?.uuidString,
                                    provisional: provisional, clipped: false, runtime: "rpc")
    }

    private static func message(_ entry: OrchestratorEntry) -> NativeThreadMessage {
        let role: String
        let text: String
        var images = 0
        switch entry.kind {
        case .person:
            role = "user"
            // The count travels beside the words, not in them: the bubble draws it as a label.
            images = max(0, entry.imageCount ?? 0)
            text = images > 0 ? entry.messageText : entry.text
        case .instruction: role = "user"; text = entry.text
        case .lead, .engineer: role = "assistant"; text = entry.text
        case .progress, .evidence, .failure, .usage, .file:
            role = "custom"; text = entry.kind.rawValue.capitalized + " · " + entry.text
        }
        let blocks = [NativeThreadBlock(kind: .text, text: text)]
            + (0..<images).map { _ in NativeThreadBlock(kind: .unsupportedImage, text: "[Image unavailable in native thread]") }
        return NativeThreadMessage(entryID: entry.id.uuidString, role: role, blocks: blocks,
                                   timestamp: entry.date.timeIntervalSince1970 * 1_000)
    }
}

extension OrchestratorClient {
    /// The editor and lead transcript share one store, as a Project's conversation does. An
    /// assignment is read-only and never borrows the lead's draft, identity or live tail.
    public func threadStore(for lead: OrchestratorID, assignmentID: AssignmentID? = nil) -> NativeThreadStore {
        guard let assignmentID else { return composerStore(for: lead) }
        let scope = OrchestratorThreads.Scope(lead: lead, assignment: assignmentID)
        return native.store(for: scope)
    }

    /// Native pagination doesn't append to the viewer's newest page. Resolve the
    /// original record from this conversation's store, never by matching note text.
    public func threadEntry(_ id: UUID, for lead: OrchestratorID, assignmentID: AssignmentID? = nil) -> OrchestratorEntry? {
        guard selected == lead, assignmentID == nil || inspecting == assignmentID else { return nil }
        return threadStore(for: lead, assignmentID: assignmentID).orchestratorNotes[id.uuidString]
    }

    /// `NativeThreadStore.run` pulls a cheap local revision. Only native pagination goes to
    /// the host here; the list and newest pages arrive via refresh and host invalidations.
    public func threadRequest(for lead: OrchestratorID, assignmentID: AssignmentID? = nil) -> NativeThreadStore.Request {
        let scope = OrchestratorThreads.Scope(lead: lead, assignment: assignmentID)
        return { [weak self] request in
            guard case let .snapshot(session, before, after) = request else {
                return .failure(code: "read_only", message: "Send instructions through the lead’s inbox.")
            }
            guard let self, self.selected == lead, assignmentID == nil || self.inspecting == assignmentID,
                  session == nil || session == scope.session else {
                return .failure(code: "stale_session", message: "This conversation is no longer selected.")
            }
            let page: OrchestratorResult?
            if let before {
                guard let cursor = UUID(uuidString: before) else {
                    return .failure(code: "stale_cursor", message: "This history cursor is no longer available.")
                }
                page = try await self.transport(.history(lead, assignmentID: assignmentID, before: cursor))
                guard !Task.isCancelled, self.selected == lead, assignmentID == nil || self.inspecting == assignmentID else {
                    return .failure(code: "stale_session", message: "This conversation is no longer selected.")
                }
            } else if session == scope.session, after == self.native.revision {
                return .unchanged(piSessionID: scope.session, generation: scope.session, revision: self.native.revision)
            } else {
                page = assignmentID == nil ? self.thread : self.inspection
            }
            let snapshot = self.native.snapshot(page, scope: scope, team: self.thread, older: before != nil)
            if let page {
                let store = self.threadStore(for: lead, assignmentID: assignmentID)
                for (message, entry) in zip(snapshot.messages, page.entries) where message.role == "custom" {
                    store.orchestratorNotes[message.entryID] = entry
                }
            }
            return .snapshot(value: snapshot)
        }
    }
}
