import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol

// The viewer's read model for Orchestrators, shared by Mac and iOS. It owns selection, the selected
// lead's newest page of conversation, the optional assignment inspection, and earlier pages. It
// creates no thread or process: the only way to direct work is `send()`, a message to the lead's inbox
// (a standalone "stop" or "resume" is recognised by the host, never by this model).
//
// - Entries are ordered oldest first. `.read` returns the newest page and `before`, the cursor for
//   `.history`; an older page goes in front, and a refresh keeps the pages already loaded.
// - A send carries an operation ID chosen once per (lead, text) and reused until the host accepts it,
//   so a retry after a lost reply cannot send twice. A new lead's ID is chosen by `newLead()`, so the
//   first send (revision 0) and its retries all name the same lead.
// - Anything that finishes after the selection or inspection changed is dropped.

@MainActor @Observable
public final class OrchestratorClient {
    /// One request to the owning host.
    public typealias Transport = @MainActor (OrchestratorRequest) async throws -> OrchestratorResult

    public private(set) var leads: [OrchestratorSummary] = []
    public private(set) var selected: OrchestratorID?
    /// The selected lead's newest entries, with the earlier-page cursor in `before`.
    public private(set) var thread: OrchestratorResult?
    /// The entries of one assignment, while one is being inspected.
    public private(set) var inspection: OrchestratorResult?
    public private(set) var inspecting: AssignmentID?
    public private(set) var error: String?
    /// A request is in flight.
    public private(set) var loading = false
    /// The composer text of the selected lead. Each lead keeps its own while another is selected.
    public var draft = ""

    @ObservationIgnored private let transport: Transport
    /// Bumped when the selection or inspection target changes; an older request's answer is dropped.
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var started = 0
    @ObservationIgnored private var applied = 0
    @ObservationIgnored private var requests = 0
    @ObservationIgnored private var drafts: [OrchestratorID: String] = [:]
    @ObservationIgnored private var operations: [Message: UUID] = [:]
    @ObservationIgnored private var inFlight: Set<Message> = []
    @ObservationIgnored private var sending = false
    @ObservationIgnored private var pagingThread = false
    @ObservationIgnored private var pagingInspection = false

    private struct Message: Hashable {
        let lead: OrchestratorID
        let text: String
    }

    public init(client: RemoteHostClient) {
        self.transport = { [client] request in
            guard client.supports(.orchestrators) else {
                throw RemoteHostClientError.rejected(
                    code: "update_required", message: "This host is too old for Orchestrators. Update it to continue.")
            }
            return try await client.orchestrators(request)
        }
    }

    /// For tests and other transports.
    public init(transport: @escaping Transport) {
        self.transport = transport
    }

    /// Only for a replacement connection to the same host. Keep the operation key
    /// even if the reply never arrived; the host may already have committed it.
    /// In-flight tasks and request sequencing stay on the discarded connection.
    public func restoreSession(from previous: OrchestratorClient) {
        leads = previous.leads
        selected = previous.selected
        thread = previous.thread
        inspecting = previous.inspecting
        inspection = previous.inspection
        draft = previous.draft
        drafts = previous.drafts
        operations = previous.operations
    }

    // MARK: Selection (synchronous; call `refresh()` to load)

    /// Opens a blank conversation under an ID chosen now. Nothing exists on the host until the first send.
    public func newLead() {
        switchTo(OrchestratorID())
    }

    public func select(_ id: OrchestratorID) {
        guard id != selected else { return }
        switchTo(id)
    }

    /// Shows one assignment's own entries beside the conversation; `nil` closes it.
    public func inspect(_ id: AssignmentID?) {
        guard id != inspecting else { return }
        epoch += 1
        inspecting = id
        inspection = nil
        pagingInspection = false
    }

    private func switchTo(_ id: OrchestratorID) {
        if let current = selected {
            if draft.isEmpty { drafts[current] = nil } else { drafts[current] = draft }
        }
        epoch += 1
        selected = id
        thread = nil
        inspection = nil
        inspecting = nil
        error = nil
        pagingThread = false
        pagingInspection = false
        draft = drafts[id] ?? ""
    }

    // MARK: Reading

    /// Reloads the list, the selected lead's newest page and the inspected assignment's newest page.
    /// Pages loaded earlier stay. Safe to call repeatedly while the view is visible.
    public func refresh() async {
        started += 1
        let sequence = started
        let epoch = epoch
        let lead = selected
        let assignment = inspecting
        begin()
        defer { end() }
        do {
            let list = try await transport(.list)
            var read: OrchestratorResult?
            var history: OrchestratorResult?
            // A lead chosen by `newLead()` is not on the host until its first message lands.
            if let lead, list.leads.contains(where: { $0.id == lead }) {
                read = try await transport(.read(lead))
                if let assignment {
                    history = try await transport(.history(lead, assignmentID: assignment, before: nil))
                }
            }
            guard epoch == self.epoch, sequence > applied else { return }
            applied = sequence
            leads = list.leads
            thread = read.map { Self.merged(thread, $0) }
            if assignment != nil { inspection = history.map { Self.merged(inspection, $0) } }
            error = nil
        } catch {
            guard epoch == self.epoch, !(error is CancellationError) else { return }
            self.error = Self.words(error)
        }
    }

    /// Loads the page before the oldest entry shown, for the conversation or the inspection.
    public func earlier(inspection isInspection: Bool) async {
        guard let lead = selected else { return }
        let assignment: AssignmentID?
        if isInspection {
            guard let inspecting, !pagingInspection else { return }
            assignment = inspecting
        } else {
            guard !pagingThread else { return }
            assignment = nil
        }
        guard let cursor = (isInspection ? inspection : thread)?.before else { return }
        let epoch = epoch
        if isInspection { pagingInspection = true } else { pagingThread = true }
        begin()
        defer {
            end()
            if epoch == self.epoch {
                if isInspection { pagingInspection = false } else { pagingThread = false }
            }
        }
        do {
            let page = try await transport(.history(lead, assignmentID: assignment, before: cursor))
            // A refresh that replaced the page moved the cursor; this page no longer fits.
            guard epoch == self.epoch, var current = isInspection ? inspection : thread, current.before == cursor else { return }
            let known = Set(current.entries.map(\.id))
            current.entries = page.entries.filter { !known.contains($0.id) } + current.entries
            current.before = page.before
            if isInspection { inspection = current } else { thread = current }
            error = nil
        } catch {
            guard epoch == self.epoch, !(error is CancellationError) else { return }
            self.error = Self.words(error)
        }
    }

    // MARK: Directing

    /// Sends the draft to the selected lead's inbox. While the lead is busy an ordinary message waits
    /// for the previous one to be accepted, but a standalone stop is never held behind it.
    public func send() async {
        guard let lead = selected else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let key = Message(lead: lead, text: text)
        let stop = Self.isStop(text)
        guard !inFlight.contains(key), stop || !sending else { return }
        let operation = operations[key] ?? UUID()
        operations[key] = operation
        let revision = revision(of: lead)
        inFlight.insert(key)
        if !stop { sending = true }
        begin()
        defer {
            end()
            inFlight.remove(key)
            if !stop { sending = false }
        }
        var failure: String?
        do {
            _ = try await transport(.message(lead, operationID: operation, expectedRevision: revision, text: text))
            operations[key] = nil
            if selected == lead {
                if draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { draft = "" }
            } else if drafts[lead]?.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                drafts[lead] = nil
            }
            error = nil
        } catch {
            // The draft and the operation ID stay, so a retry is the same message. The host may have
            // committed it before the reply was lost; a refresh shows what it holds.
            if !(error is CancellationError) { failure = Self.words(error) }
        }
        await refresh()
        if let failure { error = failure }
    }

    // MARK: Helpers

    private func revision(of lead: OrchestratorID) -> Int {
        let listed = leads.first { $0.id == lead }?.revision
        let read = thread?.leads.first { $0.id == lead }?.revision
        return max(listed ?? 0, read ?? 0)
    }

    /// A message that is only "stop" or "stop <initiative>". The host decides what it means.
    static func isStop(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered == "stop" || lowered.hasPrefix("stop ")
    }

    /// The newest page, with the older pages already loaded kept in front when it continues them.
    private static func merged(_ old: OrchestratorResult?, _ new: OrchestratorResult) -> OrchestratorResult {
        guard let old, let first = new.entries.first,
              let index = old.entries.firstIndex(where: { $0.id == first.id }) else { return new }
        var result = new
        result.entries = Array(old.entries[..<index]) + new.entries
        result.before = old.before
        return result
    }

    private static func words(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func begin() {
        requests += 1
        loading = true
    }

    private func end() {
        requests -= 1
        loading = requests > 0
    }
}
