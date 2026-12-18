import CryptoKit
import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol

// The viewer's read model for Orchestrators, shared by Mac and iOS. It owns selection, the selected
// lead's newest page of conversation, the optional assignment inspection, and earlier pages. It
// creates no thread or process: instructions go to the lead's inbox. `schedule` edits only pending
// assignments, separately from a person's standalone Stop and Resume messages.
//
// - Entries are ordered oldest first. `.read` returns the newest page and `before`, the cursor for
//   `.history`; an older page goes in front, and a refresh keeps the pages already loaded.
// - A send carries an operation ID chosen once per (lead, text, images, explicit settings) and reused until the host accepts it,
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
    public private(set) var thread: OrchestratorResult? {
        didSet {
            guard oldValue != thread, let selected else { return }
            native.invalidate(stores[selected])
            native.inspector?.store.revisionAvailable()
        }
    }
    /// The entries of one assignment, while one is being inspected.
    public private(set) var inspection: OrchestratorResult? {
        didSet { if inspection != oldValue { native.invalidate(native.inspector?.store) } }
    }
    public private(set) var inspecting: AssignmentID?
    // A successful poll says nothing about whether a send succeeded. Keep its failure with the draft.
    private var sendErrors: [OrchestratorID: String] = [:]
    private var readError: String?
    public var error: String? { selected.flatMap { sendErrors[$0] } ?? readError }
    /// An initial read, explicit page request or send is in flight, not a background poll.
    public private(set) var loading = false
    /// The native editor and the lead's send path share one draft. These stores never subscribe
    /// to a regular agent: the lead's inbox remains the only transport.
    @ObservationIgnored private var stores: [OrchestratorID: NativeThreadStore] = [:]
    public func composerStore(for lead: OrchestratorID) -> NativeThreadStore {
        if let store = stores[lead] { return store }
        let store = NativeThreadStore()
        stores[lead] = store
        return store
    }

    public var draft: String {
        get { selected.map { composerStore(for: $0).draft } ?? "" }
        set { if let selected { composerStore(for: selected).draft = newValue } }
    }

    private struct Pick: Equatable, Hashable {
        var model: String
        var thinking: String?
        var tier: ServiceTier
    }
    // A pick is part of this draft until its message is accepted. Don't create a blank
    // lead or mutate the running turn just because the picker changed.
    private var pending: [OrchestratorID: Pick] = [:]
    public private(set) var catalog: ModelListing?
    @ObservationIgnored private let host: RemoteHostClient?
    public var supportsComposer: Bool { host?.supports(.orchestratorComposer) ?? (catalog != nil) }
    public var supportsScheduler: Bool { host?.supports(.orchestratorScheduler) ?? (thread?.schedule != nil) }

    public func loadCatalog() async {
        guard let host, supportsComposer else { return }
        do { catalog = try await host.listModels() }
        catch { if !(error is CancellationError) { readError = Self.words(error) } }
    }

    private var summary: OrchestratorSummary? {
        let listed = leads.first { $0.id == selected }
        guard let read = thread?.leads.first(where: { $0.id == selected }) else { return listed }
        return read.revision >= (listed?.revision ?? 0) ? read : listed
    }

    public var composerModel: String? {
        if let selected, let pick = pending[selected] { return pick.model }
        return summary?.model ?? catalog?.defaultModel
    }

    public var canStop: Bool {
        guard let summary, !summary.stopped else { return false }
        return summary.leadBusy == true || summary.working > 0
    }

    public var composerThinking: String? {
        if let selected, let pick = pending[selected] { return pick.thinking }
        return summary?.thinking
    }

    public var offeredServiceTiers: [ServiceTier] {
        guard supportsComposer else { return [] }
        return catalog?.offeredServiceTiers(composerModel) ?? []
    }

    public var composerServiceTier: ServiceTier {
        if let selected, let pick = pending[selected] { return pick.tier }
        return summary?.serviceTier ?? .standard
    }

    public func chooseServiceTier(_ tier: ServiceTier) -> Bool {
        guard let selected, let model = composerModel, offeredServiceTiers.contains(tier) else { return false }
        pending[selected] = Pick(model: model, thinking: composerThinking, tier: tier)
        return true
    }

    public var acceptsImages: Bool {
        guard supportsComposer, let catalog, let model = composerModel else { return false }
        return catalog.imageCapableModels.contains(model)
    }

    public func chooseModel(_ model: String, thinking: String?) -> Bool {
        guard let selected, supportsComposer, let catalog, catalog.models.contains(model) else { return false }
        let levels = catalog.offeredThinkingLevels(model)
        if let thinking, !levels.contains(where: { $0.rawValue == thinking }) { return false }
        let previous = composerThinking.flatMap(ThinkingLevel.init(rawValue:))
        let level = levels.isEmpty ? nil : thinking ?? previous?.clamped(to: levels).rawValue
        let tier: ServiceTier = catalog.offeredServiceTiers(model).contains(composerServiceTier) ? composerServiceTier : .standard
        pending[selected] = Pick(model: model, thinking: level, tier: tier)
        return true
    }

    public func chooseThinking(_ level: String) -> Bool {
        guard let model = composerModel else { return false }
        return chooseModel(model, thinking: level)
    }

    @ObservationIgnored let transport: Transport
    @ObservationIgnored var native = OrchestratorThreads()
    public var supportsLiveThreads: Bool { host?.supports(.orchestratorThreads) == true }
    /// Bumped when the selection or inspection target changes; an older request's answer is dropped.
    @ObservationIgnored private var epoch = 0
    @ObservationIgnored private var started = 0
    @ObservationIgnored private var applied = 0
    @ObservationIgnored private var requests = 0
    @ObservationIgnored private var needsInitialRead = true
    @ObservationIgnored private var operations: [Message: UUID] = [:]
    @ObservationIgnored private var inFlight: Set<Message> = []
    @ObservationIgnored private var sending = false
    @ObservationIgnored private var scheduling = Set<OrchestratorID>()
    @ObservationIgnored private var scheduleRetries: [OrchestratorID: OrchestratorRequest] = [:]
    @ObservationIgnored private var pagingThread = false
    @ObservationIgnored private var pagingInspection = false

    private struct Message: Hashable {
        let lead: OrchestratorID
        let text: String
        let pick: Pick?
        // A refused operation keeps a retry key, not another copy of the image data.
        struct Attachment: Hashable {
            let name: String?
            let mime: String
            let digest: SHA256.Digest
        }
        let attachments: [Attachment]
    }

    public init(client: RemoteHostClient) {
        host = client
        self.transport = { [client] request in
            guard client.supports(.orchestrators) else {
                throw RemoteHostClientError.rejected(
                    code: "update_required", message: "This host is too old for Orchestrators. Update it to continue.")
            }
            return try await client.orchestrators(request)
        }
        client.observeOrchestrators(self)
    }

    /// For tests and other transports.
    public init(transport: @escaping Transport, catalog: ModelListing? = nil) {
        host = nil
        self.catalog = catalog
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
        // An acknowledgement on the previous transport must not clear the replacement
        // connection's draft. Retry with the same operation ID instead.
        for (lead, store) in previous.stores where !store.draft.isEmpty {
            composerStore(for: lead).draft = store.draft
        }
        pending = previous.pending
        operations = previous.operations
        sendErrors = previous.sendErrors
        needsInitialRead = previous.needsInitialRead
        scheduleRetries = previous.scheduleRetries
    }

    // MARK: Selection (synchronous; call `refresh()` to load)

    /// Opens a blank conversation under an ID chosen now. Nothing exists on the host until the first send.
    public func newLead() {
        switchTo(OrchestratorID())
        needsInitialRead = false // An unsent lead has nothing to load.
    }

    public func select(_ id: OrchestratorID) {
        guard id != selected else { return }
        switchTo(id)
    }

    /// Shows one assignment's own entries beside the conversation; `nil` closes it.
    public func inspect(_ id: AssignmentID?) {
        guard id != inspecting else { return }
        epoch += 1
        native.select(lead: selected, assignment: id)
        inspecting = id
        inspection = nil
        // Both kinds of page request from the previous epoch will discard their replies.
        pagingThread = false
        pagingInspection = false
        if id != nil { needsInitialRead = true }
    }

    private func switchTo(_ id: OrchestratorID) {
        epoch += 1
        native.select(lead: id, assignment: nil)
        selected = id
        thread = nil
        inspection = nil
        inspecting = nil
        readError = nil
        needsInitialRead = true
        pagingThread = false
        pagingInspection = false
    }

    // MARK: Reading

    /// Reloads the list, the selected lead's newest page and the inspected assignment's newest page.
    /// Pages loaded earlier stay. Safe to call repeatedly while the view is visible.
    public func refresh() async { await refresh(isPush: false) }

    /// Live text replaces a local tail without another read. A durable change invalidates
    /// the list and selected pages together. Several hints in flight owe only one more read.
    func changed(_ stream: OrchestratorStream?) {
        guard supportsLiveThreads else { return }
        if let stream {
            let work = stream.entry.assignmentID
            guard selected == stream.lead, work == nil || inspecting == work else { return }
            let store = work == nil ? stores[stream.lead] : native.inspector?.store
            native.receive(stream, scope: .init(lead: stream.lead, assignment: work), store: store)
            return
        }
        native.dirty = true
        guard !native.refreshing else { return }
        native.refreshing = true
        Task { [weak self] in
            while let self, self.native.dirty {
                self.native.dirty = false
                await self.refresh(isPush: true)
            }
            self?.native.refreshing = false
        }
    }

    /// A deliberate Try Again can dismiss a send failure after a successful read. It never resends the draft.
    public func retryRead() async {
        await refresh(isPush: false, retrying: true)
    }

    private func refresh(isPush: Bool, retrying: Bool = false) async {
        started += 1
        let sequence = started
        let epoch = epoch
        let lead = selected
        let assignment = inspecting
        let retryError = retrying ? lead.flatMap { sendErrors[$0] } : nil
        let foreground = (!isPush && needsInitialRead) || retrying
        if foreground { begin() }
        defer { if foreground { end() } }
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
            needsInitialRead = false
            if let lead, let retryError, sendErrors[lead] == retryError { sendErrors[lead] = nil }
            if leads != list.leads { leads = list.leads }
            let next = read.map { Self.merged(thread, $0) }
            if thread != next { thread = next }
            if assignment != nil {
                let page = history.map { Self.merged(inspection, $0) }
                if inspection != page { inspection = page }
            }
            readError = nil
        } catch {
            guard epoch == self.epoch, sequence > applied, !(error is CancellationError) else { return }
            needsInitialRead = false
            readError = Self.words(error)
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
            readError = nil
        } catch {
            guard epoch == self.epoch, !(error is CancellationError) else { return }
            readError = Self.words(error)
        }
    }

    /// Keep the host's order across initiative groups, including while a search hides some rows.
    public func orderedWork<Row: Identifiable>(_ rows: [Row]) -> [Row] where Row.ID == AssignmentID {
        guard let schedule = thread?.schedule, rows.count > 1 else { return rows }
        let positions = Dictionary(schedule.compactMap { item in item.position.map { (item.id, $0) } }, uniquingKeysWith: min)
        return rows.sorted { (positions[$0.id] ?? .max) < (positions[$1.id] ?? .max) }
    }

    // MARK: Directing

    /// Operate on the revision of the displayed queue, not a newer revision from a list poll.
    /// Never turn these controls into chat, or retry a stale decision on a newer queue.
    @discardableResult
    public func schedule(_ action: OrchestratorScheduleAction) async -> Bool {
        guard let lead = selected, let revision = thread?.leads.first(where: { $0.id == lead })?.revision else { return false }
        guard supportsScheduler else {
            readError = "Update Shepherd on the host to schedule assignments."
            return false
        }
        guard scheduling.insert(lead).inserted else { return false }
        let request: OrchestratorRequest
        if let retry = scheduleRetries[lead], case .schedule(_, _, revision, action) = retry {
            request = retry
        } else {
            request = .schedule(lead, operationID: UUID(), expectedRevision: revision, action: action)
            scheduleRetries[lead] = request
        }
        begin()
        defer { end(); scheduling.remove(lead) }
        do {
            let response = try await transport(request)
            scheduleRetries[lead] = nil
            if selected == lead, let latest = response.leads.first(where: { $0.id == lead }), latest.revision >= revision {
                // Ignore any older refresh still in flight. This response is a complete team snapshot.
                if latest.revision >= self.revision(of: lead) {
                    applied = started
                    thread = Self.merged(thread, response)
                    if let index = leads.firstIndex(where: { $0.id == lead }) { leads[index] = latest }
                }
                readError = nil
            }
            return true
        } catch {
            if selected == lead, !(error is CancellationError) {
                await refresh()
                if selected == lead { self.readError = Self.words(error) }
            }
            return false
        }
    }

    /// Sends the draft to the selected lead's inbox. While the lead is busy an ordinary message waits
    /// for the previous one to be accepted, but a standalone stop is never held behind it.
    public func send() async {
        guard let lead = selected else { return }
        await send(to: lead, text: draft, images: [])
    }

    @discardableResult
    public func send(to lead: OrchestratorID, text raw: String, images: [NativeImage]) async -> Bool {
        guard selected == lead else { return false }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !images.isEmpty else { return false }
        let control = OrchestratorControl(text, initiatives: thread?.initiatives ?? [])
        let stop = control?.isStop == true
        if control != nil && !images.isEmpty {
            sendErrors[lead] = "Remove the attachments before sending Stop or Resume."
            return false
        }
        let pick = control == nil ? pending[lead] : nil
        let rich = pick != nil || !images.isEmpty
        guard !rich || supportsComposer else {
            sendErrors[lead] = "Update Shepherd on the host to send attachments or choose a lead model."
            return false
        }
        guard images.isEmpty || acceptsImages else {
            sendErrors[lead] = "Choose a model that accepts images or remove the attachments."
            return false
        }
        let key = Message(lead: lead, text: text, pick: pick, attachments: images.map {
            .init(name: $0.name, mime: $0.mimeType, digest: SHA256.hash(data: $0.data))
        })
        guard !inFlight.contains(key), stop || !sending else { return false }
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
        var accepted = false
        do {
            let request: OrchestratorRequest = rich
                ? .compose(lead, operationID: operation, expectedRevision: revision, text: text,
                           images: images, model: pick?.model, thinking: pick?.thinking, serviceTier: pick?.tier)
                : .message(lead, operationID: operation, expectedRevision: revision, text: text)
            let response = try await transport(request)
            accepted = true
            operations[key] = nil
            let store = composerStore(for: lead)
            if store.draft.trimmingCharacters(in: .whitespacesAndNewlines) == text { store.draft = "" }
            if let latest = response.leads.first(where: { $0.id == lead }) {
                if let pick, pending[lead] == pick, latest.model == pick.model,
                   (latest.serviceTier ?? .standard) == pick.tier { pending[lead] = nil }
                if let index = leads.firstIndex(where: { $0.id == lead }) {
                    if latest.revision >= leads[index].revision { leads[index] = latest }
                } else {
                    leads.insert(latest, at: 0)
                }
            }
            sendErrors[lead] = nil
        } catch {
            // The draft and the operation ID stay, so a retry is the same message. The host may have
            // committed it before the reply was lost; a refresh shows what it holds.
            if !(error is CancellationError) { sendErrors[lead] = Self.words(error) }
        }
        await refresh()
        return accepted
    }

    // MARK: Helpers

    private func revision(of lead: OrchestratorID) -> Int {
        let listed = leads.first { $0.id == lead }?.revision
        let read = thread?.leads.first { $0.id == lead }?.revision
        return max(listed ?? 0, read ?? 0)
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

/// Work needing attention is neither queued for dispatch nor confirmed complete.
public enum OrchestratorWorkSection: String, CaseIterable, Identifiable, Sendable {
    case active = "In progress", attention = "Needs attention", waiting = "Waiting", completed = "Completed"
    public var id: Self { self }

    public init(_ phase: OrchestratorAssignment.Phase) {
        switch phase {
        case .reported, .running, .stopping: self = .active
        case .failed, .unknown: self = .attention
        case .queued, .waiting: self = .waiting
        case .verified, .stopped: self = .completed
        }
    }
}
