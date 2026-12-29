import SwiftUI
import UIKit
import ShepherdProtocol
import ShepherdRemote

/// An image waiting in the composer: what goes with the send, and its thumbnail.
struct ComposerAttachment: Identifiable {
    let id = UUID()
    let image: NativeImage
    let thumbnail: Image?
}

/// What only the composer knows about one thread, beside its `NativeThreadStore` (which holds
/// the draft and the host's queue): attachments, the Up next rows with their Undo places, the
/// slash matches. Kept per agent for the app's lifetime (`ComposerStates`),
/// so a thread shown again keeps its attachments. Rows and matches are derived here once per
/// change, never while drawing.
@MainActor
@Observable
final class ComposerState {
    private(set) var attachments: [ComposerAttachment] = []
    var pendingImports = 0
    /// Why an image was refused, above the composer until the next attach or send.
    var attachmentError: String?
    private(set) var rows: [NativeQueueStackRow] = []
    /// The queued messages (not steering), in the order they go: Steer all and Clear.
    private(set) var queuedIDs: [UUID] = []
    /// The host's model catalog, including readable names and thinking support.
    private(set) var models: ModelListing?
    /// The commands a "/…" draft matches.
    private(set) var matches: NativeSlashMatches?
    /// The draft Esc closed the slash list for.
    @ObservationIgnored private var dismissedDraft: String?
    /// The subagent tray: collapsed to its header, and a long one showing every run.
    var trayCollapsed = false
    var trayExpanded = false
    /// pi's question folded on iPad (Hide the question): only that one stays folded.
    var questionHiding = NativeQuestionHiding()
    /// What is half chosen or typed for each waiting question, by `<session>:<dialog>`. Not saved to disk.
    var questionDrafts: [String: NativeQuestionDraft] = [:]
    @ObservationIgnored private var undo: [NativeQueueUndo] = []
    @ObservationIgnored private var queue: [NativeQueuedMessage] = []
    @ObservationIgnored private var undoTasks: [String: Task<Void, Never>] = [:]

    /// How long a deleted message's Undo row stays.
    static let undoWindow: Duration = .seconds(5)
    static let draftSaveDelay: Duration = .milliseconds(300)

    @ObservationIgnored private var forgotten = false
    @ObservationIgnored private var restoredDraft = false
    @ObservationIgnored private let ref: AgentRef?

    init(ref: AgentRef? = nil) { self.ref = ref }

    func restoreDraft(in store: NativeThreadStore) {
        guard !forgotten, !restoredDraft, let ref else { return }
        restoredDraft = true
        let defaults = UserDefaults.standard
        if store.draft.isEmpty {
            store.draft = defaults.string(forKey: NativeDraftKey.text(host: ref.host, agent: ref.agent)) ?? ""
        }
        if attachments.isEmpty, defaults.bool(forKey: NativeDraftKey.images(host: ref.host, agent: ref.agent)) {
            attachmentError = "Draft images weren't saved across app restarts. Attach them again before sending."
        }
    }

    /// Saves the draft alone. A send the store captured is saved apart from it (`ThreadRecovery`,
    /// by `ThreadStores`), so the draft typed after it never overwrites it nor it the draft.
    func saveDraft(_ store: NativeThreadStore) {
        guard !forgotten, restoredDraft, let ref else { return }
        let text = store.draft
        let key = NativeDraftKey.text(host: ref.host, agent: ref.agent)
        if text.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(text, forKey: key) }
    }

    private func saveImagePresence() {
        guard !forgotten, let ref else { return }
        let key = NativeDraftKey.images(host: ref.host, agent: ref.agent)
        if attachments.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(true, forKey: key) }
    }

    /// A refused send's images, back beside its restored text (`NativeThreadStore.restoreSubmission`),
    /// after any the composer holds: an image added meanwhile is never replaced.
    func restore(_ images: [NativeImage]) async {
        guard !images.isEmpty else { return }
        pendingImports += 1
        defer { pendingImports -= 1 }
        let thumbnailPixels = MobileLayout.attachmentThumbnailPixels
        for image in images {
            let thumbnail = await Task.detached(priority: .userInitiated) {
                UIImage(data: image.data)?.preparingThumbnail(of: thumbnailPixels)
            }.value
            guard !forgotten else { return }
            attachments.append(ComposerAttachment(image: image, thumbnail: thumbnail.map { Image(uiImage: $0) }))
        }
        saveImagePresence()
    }

    /// Where a failed reply's prompt goes back (`NativeThreadStore.retry`).
    var promptComposer: NativeThreadStore.PromptComposer {
        .init(isEmpty: { [weak self] in self.map { !$0.forgotten && $0.attachments.isEmpty && $0.pendingImports == 0 } ?? false },
              attach: { [weak self] images in Task { await self?.restore(images) } })
    }

    /// Whether a refused send can come back now: nothing typed, attached or still being added.
    func canRestore(into store: NativeThreadStore) -> Bool {
        !store.hasDraft && attachments.isEmpty && pendingImports == 0
    }

    func forget() {
        forgotten = true
        queueEditor?.editing = nil
        queueEditor = nil
        clearAttachments()
        for task in undoTasks.values { task.cancel() }
        undoTasks = [:]
        undo = []
        queue = []
        models = nil
        matches = nil
        questionDrafts = [:]
        rebuild()
    }

    /// A question that is gone (answered, skipped, withdrawn) takes its draft with it.
    func keepQuestionDrafts(_ keys: [String]) {
        guard questionDrafts.keys.contains(where: { !keys.contains($0) }) else { return }
        questionDrafts = questionDrafts.filter { keys.contains($0.key) }
    }

    // MARK: Attachments

    var room: Int { NativeImagePreparation.room(attachments.count) }

    /// An image resized for the send, with its thumbnail.
    typealias Prepared = Result<(image: NativeImage, thumbnail: UIImage?), Error>

    /// `data` resized for the send and thumbnailed. Slow for a camera photo: call it off the main thread.
    nonisolated static func prepare(_ data: Data, name: String, thumbnailPixels: CGSize) -> Prepared {
        Result {
            let image = try NativeImagePreparation.prepare(data, name: name)
            return (image, UIImage(data: image.data)?.preparingThumbnail(of: thumbnailPixels))
        }
    }

    /// Adds a prepared image; returns why it was refused, nil when it was taken (or the thread is gone).
    func append(_ prepared: Prepared) -> String? {
        guard !forgotten else { return nil }
        switch prepared {
        case .success(let (image, thumbnail)):
            // Another attach may have filled the message meanwhile.
            guard room > 0 else { return NativeImagePreparation.Failure.full.description }
            attachments.append(ComposerAttachment(image: image, thumbnail: thumbnail.map { Image(uiImage: $0) }))
            saveImagePresence()
            return nil
        case .failure(let error):
            return String(describing: error)
        }
    }

    /// Adds images the picker loaded, resized for the send off the main thread (a camera photo
    /// takes a moment to decode and re-encode); refused ones say why.
    func attach(_ loaded: [(data: Data, name: String)]) async {
        guard !loaded.isEmpty else { return }
        pendingImports += 1
        defer { pendingImports -= 1 }
        attachmentError = nil
        for (data, name) in loaded {
            guard room > 0 else {
                attachmentError = NativeImagePreparation.Failure.full.description
                break
            }
            let thumbnailPixels = MobileLayout.attachmentThumbnailPixels
            let prepared = await Task.detached(priority: .userInitiated) { Self.prepare(data, name: name, thumbnailPixels: thumbnailPixels) }.value
            guard !forgotten else { return }
            if let error = append(prepared) {
                attachmentError = error
                if room == 0 { return }
            }
        }
    }

    func remove(_ id: UUID) {
        attachments.removeAll { $0.id == id }
        saveImagePresence()
    }

    func clearAttachments() {
        if !attachments.isEmpty { attachments = [] }
        saveImagePresence()
        attachmentError = nil
    }

    // MARK: Up next

    // The host has one hold bit, not per-window leases. Only one window may edit a queued
    // message in this thread; keep ownership until its save/release is acknowledged.
    @ObservationIgnored private weak var queueEditor: ComposerPresentation?

    @discardableResult
    func beginQueueEdit(_ message: NativeQueuedMessage, presentation: ComposerPresentation) -> Bool {
        guard !forgotten, queueEditor == nil, message.isEditable else { return false }
        queueEditor = presentation
        presentation.editText = NativeCaptureCard.queueEditText(message.text)
        presentation.editing = message
        return true
    }

    func closeQueueEdit(presentation: ComposerPresentation, store: NativeThreadStore, save: Bool) async {
        guard queueEditor === presentation, let message = presentation.editing else { return }
        let text = NativeCaptureCard.queueEdited(presentation.editText, original: message.text)
        presentation.editing = nil
        defer { if queueEditor === presentation { queueEditor = nil } }
        if save, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text != message.text {
            await store.editQueued(message.id, text: text)
        } else {
            await store.holdQueued(message.id, false)
        }
    }

    /// The host's queue changed (or this client's view of it).
    func update(queue: [NativeQueuedMessage]) {
        self.queue = queue
        rebuild()
    }

    /// A delete went to the host: its Undo row takes the message's place for a few seconds.
    func deleted(_ message: NativeQueuedMessage, index: Int) {
        keepUndo(NativeQueueUndo(messages: [message], index: index, cleared: false))
    }

    func cleared(_ messages: [NativeQueuedMessage]) {
        guard !messages.isEmpty else { return }
        keepUndo(NativeQueueUndo(messages: messages, index: 0, cleared: true))
    }

    /// Takes an Undo row away (Undo was chosen, or its time ran out); returns what it held.
    @discardableResult
    func takeUndo(_ id: String) -> NativeQueueUndo? {
        undoTasks.removeValue(forKey: id)?.cancel()
        guard let index = undo.firstIndex(where: { $0.id == id }) else { return nil }
        let taken = undo.remove(at: index)
        rebuild()
        return taken
    }

    private func keepUndo(_ item: NativeQueueUndo) {
        undo.removeAll { $0.id == item.id }
        undo.append(item)
        rebuild()
        undoTasks[item.id]?.cancel()
        undoTasks[item.id] = Task { [weak self] in
            try? await Task.sleep(for: Self.undoWindow)
            guard !Task.isCancelled else { return }
            self?.takeUndo(item.id)
        }
    }

    private func rebuild() {
        let rows = NativeQueueStack.rows(queue, undo: undo)
        if rows != self.rows { self.rows = rows }
        let queued = queue.filter { $0.state == .queued }.map(\.id)
        if queued != queuedIDs { queuedIDs = queued }
    }

    func message(_ id: UUID?) -> NativeQueuedMessage? {
        id.flatMap { id in queue.first { $0.id == id } }
    }

    /// Where a queued message stands among the queued ones (the index Undo restores it to).
    func queuedIndex(_ id: UUID) -> Int? {
        NativeQueueRules.queuedIndex(of: id, in: queue)
    }

    // MARK: Models

    /// Asks the host's catalog (once per connection, `ComposerStates`) for the thinking chip.
    func loadModels(host: MobileHost?) async {
        guard !forgotten, let host, let listing = await ComposerStates.shared.listing(for: host), !forgotten else { return }
        adoptModels(listing)
    }

    func adoptModels(_ listing: ModelListing) {
        if listing != models { models = listing }
    }

    // MARK: Slash commands

    func update(draft: String, commands: [NativeCommand]) {
        if draft != dismissedDraft { dismissedDraft = nil }
        let matches = dismissedDraft == nil ? NativeSlashMatches(draft: draft, commands: commands) : nil
        if matches != self.matches { self.matches = matches }
    }

    /// Closes the slash list until the draft changes.
    func closeCommands(for draft: String) {
        dismissedDraft = draft
        if matches != nil { matches = nil }
    }
}

/// One `ComposerState` per agent, for the app's lifetime.
@MainActor
final class ComposerStates {
    static let shared = ComposerStates()
    private var states: [AgentRef: ComposerState] = [:]
    /// Each host's model catalog, keyed by connection and invalidated by a harness change.
    private var models: [UUID: (session: UUID?, listing: ModelListing)] = [:]
    private var forgottenHosts: Set<UUID> = []
    /// What each host last listed, in an earlier connection or launch too: a picker's first frame, while `listing` asks.
    private(set) var known = KnownModels()

    /// The shipped app keeps the listings on disk; a fixture keeps them in memory.
    func keep(in cache: ModelListingCache) { known = KnownModels(cache: cache) }

    func state(for ref: AgentRef) -> ComposerState {
        if forgottenHosts.contains(ref.host) { return ComposerState() }
        if let state = states[ref] { return state }
        let state = ComposerState(ref: ref)
        states[ref] = state
        return state
    }

    func forget(host: UUID) {
        forgottenHosts.insert(host)
        let prefix = NativeDraftKey.prefix(host: host)
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        for (ref, state) in states where ref.host == host { state.forget() }
        states = states.filter { $0.key.host != host }
        models[host] = nil
        known.forget(host)
    }

    func models(host: UUID, session: UUID?) -> ModelListing? {
        guard let cached = models[host], cached.session == session else { return nil }
        return cached.listing
    }

    /// Keeps the host's answer and returns what to show for it (`KnownModels.learn`). One it couldn't wholly read is asked
    /// for again rather than cached.
    @discardableResult
    func setModels(_ answer: ModelListing, host: UUID, session: UUID?) -> ModelListing {
        guard !forgottenHosts.contains(host) else { return answer }
        let listing = known.learn(answer, of: host)
        guard !answer.isMissingAHarness, answer.failedHarnesses == nil else { return listing }
        models[host] = (session, listing)
        return listing
    }

    /// The host's catalog for this connection, asked when not yet known; nil while the host is
    /// offline or when it cannot answer.
    func listing(for host: MobileHost) async -> ModelListing? {
        if let cached = models(host: host.id, session: host.modelCatalogID) { return cached }
        return await ask(host, retryFailed: false)
    }

    /// A picker's Try again: the catalog, with the harnesses the host couldn't read asked again; nil as `listing` is.
    func retryListing(for host: MobileHost) async -> ModelListing? { await ask(host, retryFailed: true) }

    private func ask(_ host: MobileHost, retryFailed: Bool) async -> ModelListing? { try? await read(host, retryFailed: retryFailed) }

    private var asking: [UUID: (session: UUID?, answer: Task<ModelListing, any Error>)] = [:]

    /// Asks the host, once for everyone waiting on the same connection's catalog; throws where it can't answer, or the catalog
    /// changed meanwhile.
    func read(_ host: MobileHost, retryFailed: Bool = false) async throws -> ModelListing {
        let session = host.modelCatalogID, id = host.id
        guard let client = host.connectedClient else { throw RemoteHostClientError.disconnected }
        let answer: Task<ModelListing, any Error>
        if !retryFailed, let asked = asking[id], asked.session == session {
            answer = asked.answer
        } else {
            answer = Task { try await client.listModels(retryFailed: retryFailed) }
            asking[id] = (session, answer)
        }
        defer { if asking[id]?.answer == answer { asking[id] = nil } }
        let listing = try await answer.value
        guard host.modelCatalogID == session, host.connectedClient === client else { throw CancellationError() }
        return setModels(listing, host: id, session: session)
    }
}
