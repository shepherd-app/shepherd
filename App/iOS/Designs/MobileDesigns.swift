import Foundation
import Observation
import UIKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

/// Which board screen: a design, and the board its route opened on.
struct DesignBoardKey: Hashable {
    let ref: HostDesignRef
    let route: DesignPath?
}

/// What a board screen is in the middle of, held by its window for the screen built again as the Duo opens or shuts, and
/// shared with the old one so a send it finishes clears the new one too. Not saved to disk.
@MainActor
@Observable
final class DesignBoardWork {
    /// The board on screen, which may not be the route's.
    var board: DesignPath?
    /// The element a comment is being written on, and its words.
    var pick: DesignPick?
    var text = ""
    /// The comment whose card is up, and the reply being written.
    var selected: UUID?
    var reply = ""
    var sending = false
    var problem: String?

    func discardComment() {
        pick = nil
        text = ""
        selected = nil
        reply = ""
    }
}

/// The board screens of one window and what each is in the middle of (`MobileNavigator.boardWindow`): two windows on the same
/// board each comment on their own.
@MainActor
final class DesignBoardWindow {
    private var works: [DesignBoardKey: DesignBoardWork] = [:]
    /// The board screen showing each, so one that left can tell whether another took over.
    private var screens: [DesignBoardKey: ObjectIdentifier] = [:]
    /// How long a board screen that left waits for the one built in its place.
    private static let handOver: Duration = .milliseconds(500)

    func work(_ key: DesignBoardKey) -> DesignBoardWork {
        if let work = works[key] { return work }
        let work = DesignBoardWork()
        works[key] = work
        return work
    }

    func appeared(_ key: DesignBoardKey, screen: ObjectIdentifier, work: DesignBoardWork) {
        works[key] = work
        screens[key] = screen
    }

    /// With no screen built in its place the board was left, and the next one opened starts afresh on its own board. A screen
    /// that was only covered still has its work, and brings it back as it appears.
    func disappeared(_ key: DesignBoardKey, screen: ObjectIdentifier) {
        guard screens[key] == screen else { return }
        screens[key] = nil
        Task { [weak self] in
            try? await Task.sleep(for: Self.handOver)
            guard let self, screens[key] == nil else { return }
            works[key] = nil
        }
    }

    func forget(host: UUID) {
        works = works.filter { $0.key.ref.host != host }
        screens = screens.filter { $0.key.ref.host != host }
    }
}

/// Every host's designs on the phone (designs track): each host's `RemoteDesignLibrary` (shared
/// with the iPad's designs, `HostDesignLibraries`), following each host's connection and its
/// Design tool as it turns on and off (`designs.v1`). Views read `model` (the Designs screen's tiles and systems), each design's
/// index and comments, and what a host says it serves; they never derive rows.
///
/// A host that doesn't offer `designs.v1` (an older Shepherd, or its Design tool off) shows no
/// design surface at all. Rendering happens on the phone, from files fetched by hash.
@MainActor
@Observable
final class MobileDesigns {
    /// Everything the Designs screen draws; written only when it changes.
    private(set) var model = RemoteDesignsModel()
    /// Each design's index as last synced, and the files its boards load.
    private(set) var indexes: [HostDesignRef: RemoteDesignIndex] = [:]
    private(set) var comments: [HostDesignRef: DesignComments] = [:]
    /// Why a design couldn't be read, by design.
    private(set) var failures: [HostDesignRef: String] = [:]
    /// Each system's colors, for its row's swatches (`host/namespace`).
    private(set) var swatches: [String: [String]] = [:]
    /// The hosts serving designs now.
    private(set) var serving: Set<UUID> = []
    struct Deletion: Identifiable {
        let ref: HostDesignRef
        let name: String
        let id = UUID()
    }

    struct DeleteFailure: Identifiable {
        let ref: HostDesignRef
        let name: String
        let reason: String
        var id: HostDesignRef { ref }
    }

    var deletions: [Deletion] = []
    var deleteFailures: [DeleteFailure] = []
    /// Why the last design action failed, until dismissed.
    private(set) var problem: String?
    /// Moves when a host's systems change: a system's page reads its system again.
    private(set) var systemsRevision = 0

    @ObservationIgnored private let hosts: MobileHosts
    @ObservationIgnored private let libraries: HostDesignLibraries
    /// Each host's connection as last seen, and whether it offered designs.
    @ObservationIgnored private var connections: [UUID: (session: UUID?, serves: Bool)] = [:]
    @ObservationIgnored private var signatures: [UUID: String] = [:]
    /// The screens watching each design, by their tokens: a design is watched while any is.
    @ObservationIgnored private var watchers: [HostDesignRef: Set<UUID>] = [:]
    @ObservationIgnored private var listing: Set<UUID> = []
    @ObservationIgnored private var again: Set<UUID> = []
    /// Called when a watched design changed on its host, with what moved.
    @ObservationIgnored private var observers: [UUID: (HostDesignRef, Bool, Bool) -> Void] = [:]

    private static var stores: [ObjectIdentifier: MobileDesigns] = [:]

    /// The designs of the app's hosts: one per `MobileHosts`, made on first use.
    static func of(_ hosts: MobileHosts) -> MobileDesigns {
        if let store = stores[ObjectIdentifier(hosts)] { return store }
        let store = MobileDesigns(hosts: hosts)
        stores[ObjectIdentifier(hosts)] = store
        return store
    }

    static func forget(host: UUID, in hosts: MobileHosts) {
        guard let store = stores[ObjectIdentifier(hosts)] else { return }
        for (ref, tokens) in store.watchers where ref.host == host {
            for token in tokens { store.observers[token] = nil }
        }
        store.watchers = store.watchers.filter { $0.key.host != host }
        store.indexes = store.indexes.filter { $0.key.host != host }
        store.comments = store.comments.filter { $0.key.host != host }
        store.failures = store.failures.filter { $0.key.host != host }
        store.swatches = store.swatches.filter { !$0.key.hasPrefix(host.uuidString + "/") }
        let pictures = store.mentionPictures.keys.filter { $0.ref.host == host }
        for key in pictures { store.mentionPictures.removeValue(forKey: key)?.task?.cancel() }
        if !pictures.isEmpty { store.mentionPicturesVersion &+= 1 }
        store.connections[host] = nil
        store.signatures[host] = nil
        store.again.remove(host)
        store.setServing(host, false)
        store.derive()
        DesignRendering.shared.forget(host: host)
        #if DEBUG
        store.mentionRenderingForTesting?.forget(host: host)
        #endif
    }

    private init(hosts: MobileHosts) {
        self.hosts = hosts
        libraries = HostDesignLibraries.of(hosts)
        libraries.observe("phone") { [weak self] host, design, revision, comments in
            self?.changed(HostDesignRef(host: host, design: design), files: revision != nil, comments: comments != nil)
        }
        // Another device changed a host's systems: the Designs screen and Design systems list them again.
        libraries.observeSystems("phone") { [weak self] host in
            guard let self else { return }
            self.swatches = self.swatches.filter { !$0.key.hasPrefix(host.uuidString + "/") }
            self.systemsRevision &+= 1
            Task { await self.list(host) }
        }
        track()
    }

    // MARK: Hosts

    /// Reads the hosts under observation tracking, follows each new connection and what it
    /// offers, and tracks again. A host serves designs while it is connected and offers
    /// `designs.v1` (its Design tool on); MobileHosts follows `capabilitiesChanged`.
    private func track() {
        let inputs = withObservationTracking {
            hosts.hosts.filter { !libraries.cache.isForgotten(host: $0.id) }.map { host in
                (host: host, session: host.session,
                 serves: host.connectedClient != nil && host.supports(RemoteProtocol.designsCapability),
                 signature: host.state.designs.map { "\($0.id.rawValue)/\($0.lastActiveAt)/\($0.boardCount ?? -1)/\($0.agentID?.rawValue ?? "")" }
                    .joined(separator: ",") + "|" + host.state.agents.filter { $0.designID != nil }
                    .map { "\($0.id.rawValue):\($0.status.rawValue)" }.joined(separator: ","))
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.track() }
        }
        let live = Set(inputs.map(\.host.id))
        for id in Set(connections.keys).subtracting(live) {
            libraries.forget(id)
            Self.forget(host: id, in: hosts)
        }
        var changed = false
        for input in inputs {
            let id = input.host.id
            libraries.connect(input.host)
            let connection = (session: input.session, serves: input.serves)
            if connections[id]?.session != connection.session || connections[id]?.serves != connection.serves {
                connections[id] = connection
                setServing(id, input.serves)
                changed = true
                if input.serves {
                    Task { await list(id) }
                    reread(id)
                }
            }
            if signatures[id] != input.signature {
                signatures[id] = input.signature
                changed = true
                if input.serves { Task { await list(id) } }
            }
        }
        if changed { derive() }
    }

    /// A new connection: what the host pushed while this phone was away is lost, so the screens
    /// watching its designs read them again, as after a push.
    private func reread(_ host: UUID) {
        for ref in watchers.keys where ref.host == host {
            for observer in observers.values { observer(ref, true, true) }
        }
    }

    private func setServing(_ id: UUID, _ serves: Bool) {
        var next = serving
        if serves { next.insert(id) } else { next.remove(id) }
        if next != serving { serving = next }
    }

    func library(_ host: UUID) -> RemoteDesignLibrary? {
        serving.contains(host) && !libraries.cache.isForgotten(host: host) ? libraries.library(host) : nil
    }

    func source(_ ref: HostDesignRef) -> RemoteDesignSource? {
        library(ref.host)?.source(ref.design)
    }

    // MARK: Reading

    /// Lists every serving host's designs again (pull to refresh, the Designs screen appearing).
    func refresh() async {
        for id in serving { await list(id) }
    }

    /// Lists one host's designs; a request while one is under way lists once more after it.
    private func list(_ id: UUID) async {
        guard let library = library(id) else { return }
        guard !listing.contains(id) else {
            again.insert(id)
            return
        }
        listing.insert(id)
        defer { listing.remove(id) }
        repeat {
            again.remove(id)
            await library.refresh()
            derive()
        } while again.contains(id)
        await readSwatches(id)
    }

    private func derive() {
        let serving = hosts.hosts.filter { self.serving.contains($0.id) && $0.phase.isConnected }
        let next = RemoteDesignsModel(hosts: serving.map { host in
            RemoteDesignsModel.Host(id: host.id, name: host.name, listing: library(host.id)?.listing, state: host.state,
                                    sharesFleetDesigns: host.supports(RemoteProtocol.fleetDesignsCapability))
        }, now: Date())
        if next != model { model = next }
        DesignRendering.shared.prune(keeping: Set(next.tiles.map(\.ref)))
    }

    /// Reads each listed system once for its row's colors.
    private func readSwatches(_ id: UUID) async {
        guard let library = library(id), let systems = library.listing?.systems else { return }
        for system in systems {
            let key = "\(id.uuidString)/\(system.namespace)"
            guard swatches[key] == nil, case .system(let read)? = try? await library.request(.system(namespace: system.namespace)) else { continue }
            swatches[key] = DesignSystemPresentation.swatches(read.tokens, count: 3).map(\.light)
        }
    }

    /// A design system whole (its screen).
    func system(host: UUID, namespace: String) async throws -> DesignSystemRead {
        guard let library = library(host) else { throw RemoteHostClientError.rejected(code: "designs_off", message: RemoteHostClient.designsRefusal) }
        guard case .system(let read) = try await library.request(.system(namespace: namespace)) else { throw MobileDesignsError.unexpected }
        return read
    }

    /// Reads a design's index and fetches the files whose hashes this phone lacks.
    @discardableResult
    func sync(_ ref: HostDesignRef) async -> RemoteDesignIndex? {
        guard !libraries.cache.isForgotten(host: ref.host) else { return nil }
        guard let source = source(ref) else { return indexes[ref] }
        do {
            let index = try await source.sync()
            guard !libraries.cache.isForgotten(host: ref.host) else { return nil }
            if indexes[ref] != index { indexes[ref] = index }
            if failures[ref] != nil { failures[ref] = nil }
            return index
        } catch {
            guard !libraries.cache.isForgotten(host: ref.host) else { return nil }
            failures[ref] = MobileDesignsError.words(error)
            return indexes[ref]
        }
    }

    func loadComments(_ ref: HostDesignRef) async {
        guard let library = library(ref.host),
              case .comments(let next)? = try? await library.request(.comments(designID: ref.design)) else { return }
        if comments[ref] != next { comments[ref] = next }
    }

    // MARK: Watching

    /// A design came on screen (`on`) or left it: its host pushes changes for the designs on
    /// screen alone, and `observer` hears them.
    /// Screens stack (a design, its board over it), so a design stays watched until the last
    /// screen showing it leaves.
    func watch(_ ref: HostDesignRef, on: Bool, token: UUID, observer: ((HostDesignRef, Bool, Bool) -> Void)? = nil) {
        guard !libraries.cache.isForgotten(host: ref.host) else { return }
        if on {
            watchers[ref, default: []].insert(token)
            observers[token] = observer
        } else {
            watchers[ref]?.remove(token)
            if watchers[ref]?.isEmpty == true { watchers[ref] = nil }
            observers[token] = nil
        }
        libraries.watch(Set(watchers.keys.filter { $0.host == ref.host }.map(\.design)), on: ref.host, for: "phone")
    }

    private func changed(_ ref: HostDesignRef, files: Bool, comments: Bool) {
        for observer in observers.values { observer(ref, files, comments) }
        if files { Task { await list(ref.host) } }
    }

    // MARK: Changing

    /// Pins a comment on the host, as its own canvas does; answers it as kept, and why it didn't
    /// reach the design agent when it didn't.
    func addComment(_ ref: HostDesignRef, draft: DesignCommentDraft) async throws -> (comment: DesignComment, undelivered: String?) {
        try await writeComment(ref) { .addComment(designID: ref.design, draft: draft, baseRevision: $0) }
    }

    func writeComment(_ ref: HostDesignRef, request: (UInt64?) -> RemoteDesignRequest) async throws
        -> (comment: DesignComment, undelivered: String?) {
        guard let library = library(ref.host) else { throw MobileDesignsError.offline }
        let base = comments[ref]?.revision
        let result: RemoteDesignResult
        do {
            result = try await library.request(request(base))
        } catch RemoteHostClientError.rejected(let code, _) where code == "stale_revision" {
            // The comments moved on: read them again and pin it once more.
            await loadComments(ref)
            result = try await library.request(request(comments[ref]?.revision))
        }
        guard case .comment(let comment, let undelivered) = result else { throw MobileDesignsError.unexpected }
        await loadComments(ref)
        return (comment, undelivered)
    }

    /// Makes a design on `host` as its New design does; answers the design.
    func create(host: UUID, brief: String, system: String?) async throws -> HostDesignRef {
        guard let library = library(host) else { throw MobileDesignsError.offline }
        guard case .created(let id, _) = try await library.request(.create(RemoteDesignCreate(brief: brief, systemNamespace: system))) else {
            throw MobileDesignsError.unexpected
        }
        await list(host)
        return HostDesignRef(host: host, design: id)
    }

    // MARK: Lifecycle (design.agent.v1, design.lifecycle.v1, design.delete.v1, design.systems.v1)

    /// Whether `host` offers `capability` beside its designs.
    func supports(_ host: UUID, _ capability: String) -> Bool {
        library(host) != nil && hosts.host(host)?.supports(capability) == true
    }

    /// The design's agent: the one its host has, else one its host starts as its own Open does.
    func ensureAgent(_ ref: HostDesignRef) async throws -> AgentRef {
        if let agent = agent(ref) { return agent }
        guard let library = library(ref.host) else { throw MobileDesignsError.offline }
        guard case .agent(let id) = try await library.request(.ensureAgent(designID: ref.design)) else { throw MobileDesignsError.unexpected }
        return AgentRef(host: ref.host, agent: id)
    }

    func report(_ problem: String?) {
        if self.problem != problem { self.problem = problem }
    }

    /// Delete, then Undo over the Designs screen for the host's window (counted from here: the
    /// host's clock isn't this device's).
    func deleteWithUndo(_ ref: HostDesignRef, name: String) async -> Bool {
        dismissFailure(ref)
        do {
            guard let library = library(ref.host) else { throw MobileDesignsError.offline }
            guard case .deleted = try await library.request(.delete(designID: ref.design)) else { throw MobileDesignsError.unexpected }
        } catch {
            dismissFailure(ref)
            deleteFailures.append(DeleteFailure(ref: ref, name: name, reason: MobileDesignsError.words(error)))
            return false
        }
        let deletion = Deletion(ref: ref, name: name)
        deletions.insert(deletion, at: 0)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(DesignDeletion.undoWindow))
            self?.dismiss(deletion)
        }
        // Fetching the list must not delay Undo or restart its deadline.
        Task { await list(ref.host) }
        return true
    }

    func dismissFailure(_ ref: HostDesignRef) {
        deleteFailures.removeAll { $0.ref == ref }
    }

    func dismiss(_ deletion: Deletion) {
        deletions.removeAll { $0.id == deletion.id }
    }

    func undo(_ deletion: Deletion) async {
        guard deletions.contains(where: { $0.id == deletion.id }) else { return }
        dismiss(deletion)
        do { try await undoDelete(deletion.ref) } catch {
            report("Couldn't bring back \(deletion.name): \(MobileDesignsError.words(error))")
        }
    }

    /// Rename: the design's canvas title through its host's canvas update, as the Mac's does.
    func rename(_ ref: HostDesignRef, to name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let library = library(ref.host) else { throw MobileDesignsError.offline }
        _ = try await library.request(.updateIndex(designID: ref.design, patch: .object(["title": .string(trimmed)]), baseRevision: nil))
        await list(ref.host)
    }

    func undoDelete(_ ref: HostDesignRef) async throws {
        guard let library = library(ref.host) else { throw MobileDesignsError.offline }
        _ = try await library.request(.undoDelete(designID: ref.design))
        await list(ref.host)
    }

    /// "Build one from a repo" in one of `host`'s spaces: the build's agent there.
    func buildSystem(host: UUID, space: SpaceID) async throws -> AgentRef? {
        guard let library = library(host) else { throw MobileDesignsError.offline }
        guard case .created(_, let agent) = try await library.request(.buildSystem(spaceID: space)) else { throw MobileDesignsError.unexpected }
        await list(host)
        return agent.map { AgentRef(host: host, agent: $0) }
    }

    /// Each serving host's system builds still reading their space (their agent hasn't written a
    /// system yet), for Design systems' Building section.
    var builds: [(host: UUID, hostName: String, build: Design, space: String?)] {
        hosts.hosts.filter { serving.contains($0.id) }.flatMap { host -> [(host: UUID, hostName: String, build: Design, space: String?)] in
            let built = Set(library(host.id)?.listing?.systems.compactMap(\.info.ownerDesignID) ?? [])
            return host.state.designs.filter { $0.buildsSystem && !built.contains($0.id) }.map { build in
                (host.id, host.name, build, build.sourceSpaceID.flatMap { id in host.state.spaces.first { $0.id == id }?.name })
            }
        }
    }

    /// A build's agent there, while it has one.
    func buildAgent(host: UUID, build: DesignID) -> AgentRef? {
        guard let state = hosts.host(host)?.state, let design = state.designs.first(where: { $0.id == build }) else { return nil }
        let agent = state.agents.first { $0.id == design.agentID } ?? state.agents.first { $0.designID == build }
        return agent.map { AgentRef(host: host, agent: $0.id) }
    }

    /// The spaces of each host that builds systems for other devices (`design.systems.v1`).
    var buildableSpaces: [(host: UUID, name: String, spaces: [Space])] {
        hosts.hosts.filter { supports($0.id, RemoteProtocol.designSystemsCapability) }.map { host in
            (host.id, host.name, host.state.spaces.filter { !$0.holdsDesigns && !$0.holdsProjects })
        }.filter { !$0.spaces.isEmpty }
    }

    /// A Claude Design ZIP from Files, imported on `host` (`design.import.v1`); answers the design.
    func importProject(host: UUID, url: URL, progress: @escaping (Double) -> Void) async throws -> HostDesignRef {
        guard let library = library(host) else { throw MobileDesignsError.offline }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let (design, _) = try await library.importProject(file: url, progress: progress)
        await list(host)
        return HostDesignRef(host: host, design: design)
    }

    /// Duplicate on the host; answers the copy.
    func duplicate(_ ref: HostDesignRef) async throws -> HostDesignRef {
        guard let library = library(ref.host) else { throw MobileDesignsError.offline }
        guard case .designDuplicated(let copy) = try await library.request(.duplicate(designID: ref.design)) else {
            throw MobileDesignsError.unexpected
        }
        await list(ref.host)
        return HostDesignRef(host: ref.host, design: copy.id)
    }

    func removeFromRecents(_ ref: HostDesignRef) async throws {
        guard let library = library(ref.host) else { throw MobileDesignsError.offline }
        _ = try await library.request(.removeFromRecents(designID: ref.design))
    }

    /// A design system change on its host (rename, duplicate, delete, re-sync), then the
    /// systems listed again. Answers the system it left, if one.
    @discardableResult
    func changeSystem(host: UUID, _ request: RemoteDesignRequest) async throws -> DesignSystemSummary? {
        guard let library = library(host) else { throw MobileDesignsError.offline }
        let result = try await library.request(request)
        library.systemsChanged()
        await list(host)
        switch result {
        case .systemChanged(let summary): return summary
        case .systemSynced(let synced): return synced.summary
        default: return nil
        }
    }

    // MARK: References (design.references.v1)

    /// Moves when a picture an @ picker row draws lands.
    private(set) var mentionPicturesVersion = 0
    private struct MentionPictureKey: Hashable {
        var ref: HostDesignRef
        var board: DesignPath?
    }

    /// The renderer owns its bounded image cache. Picker values may keep a displayed image,
    /// but this lookup must not keep every board/revision alive after renderer eviction.
    private final class MentionPicture {
        let revision: UInt64
        weak var image: UIImage?
        var task: Task<Void, Never>?
        init(revision: UInt64) { self.revision = revision }
    }
    @ObservationIgnored private var mentionPictures: [MentionPictureKey: MentionPicture] = [:]

    #if DEBUG
    @ObservationIgnored var mentionRenderingForTesting: DesignRendering?
    @ObservationIgnored private(set) var mentionCompletionsForTesting = 0
    var mentionImageCountForTesting: Int { mentionPictures.values.count { $0.image != nil } }
    var mentionRequestsForTesting: Int { mentionPictures.values.count { $0.task != nil } }
    var mentionImageBytesForTesting: Int {
        mentionPictures.values.reduce(0) { total, value in
            total + (value.image?.cgImage.map { $0.bytesPerRow * $0.height } ?? 0)
        }
    }
    #endif

    private var mentionRendering: DesignRendering {
        #if DEBUG
        if let mentionRenderingForTesting { return mentionRenderingForTesting }
        #endif
        return .shared
    }

    /// An @ picker row's picture while one is drawn: a design's first board, a board's own; an
    /// element's is its board's (the phone cuts no element out of it).
    func mentionPicture(_ item: DesignMentionItem, host: UUID) -> UIImage? {
        let value = mentionPictures[Self.mentionKey(item, host: host)]
        return value?.revision == (item.revision ?? 0) ? value?.image : nil
    }

    /// A row came on screen: its picture is drawn on this device from the host's files.
    func wantMentionPicture(_ item: DesignMentionItem, host: UUID) {
        // Check availability before reserving work: an offline picker can retry on reentry.
        guard hosts.host(host)?.connectedClient != nil, let library = library(host) else { return }
        let key = Self.mentionKey(item, host: host)
        let revision = item.revision ?? 0
        for (key, value) in mentionPictures where value.image == nil && value.task == nil {
            mentionPictures[key] = nil
        }
        // Two windows may briefly have different catalogs. An older one must not supersede
        // the newer revision's request or image; revisions belong to the whole design.
        guard !mentionPictures.contains(where: { $0.key.ref == key.ref && $0.value.revision > revision }) else { return }
        for (oldKey, value) in mentionPictures where oldKey.ref == key.ref && value.revision < revision {
            value.task?.cancel()
            mentionPictures[oldKey] = nil
        }
        if let value = mentionPictures[key], value.image != nil || value.task != nil { return }
        let value = MentionPicture(revision: revision)
        mentionPictures[key] = value
        let rendering = mentionRendering
        value.task = Task {
            defer {
                value.task = nil
                for (key, value) in mentionPictures where value.image == nil && value.task == nil {
                    mentionPictures[key] = nil
                }
                #if DEBUG
                mentionCompletionsForTesting += 1
                #endif
            }
            guard !Task.isCancelled, mentionPictures[key] === value else { return }
            let source = library.source(item.reference.designID)
            let image: UIImage?
            if item.kind == .design, let summary = library.listing?.designs.first(where: { $0.id == item.reference.designID }),
               let first = summary.firstBoard {
                image = await rendering.image(key.ref, source: source, path: first.path, sha256: first.sha256,
                                              size: CGSize(width: first.width, height: first.height), width: SHReferenceMetrics.thumbnail.width,
                                              revision: summary.revision)
            } else {
                guard let path = item.reference.board, let index = await sync(key.ref), !Task.isCancelled,
                      mentionPictures[key] === value, let board = index.snapshot.index.boards[path],
                      let sha = index.snapshot.boards[path] else { return }
                image = await rendering.image(key.ref, source: source, path: path, sha256: sha,
                                              size: CGSize(width: board.w, height: board.h), width: SHReferenceMetrics.thumbnail.width)
            }
            guard !Task.isCancelled, mentionPictures[key] === value, hosts.host(host) != nil,
                  self.library(host) != nil, let image else { return }
            value.image = image
            mentionPicturesVersion &+= 1
        }
    }

    private static func mentionKey(_ item: DesignMentionItem, host: UUID) -> MentionPictureKey {
        MentionPictureKey(ref: HostDesignRef(host: host, design: item.reference.designID), board: item.reference.board)
    }

    /// A piece of `host`'s design pinned by the host (named `local`, as the host sees it).
    func pinReference(host: UUID, _ reference: DesignReference) async throws -> RemoteDesignReferencePin {
        guard let library = library(host) else { throw MobileDesignsError.offline }
        guard case .referencePinned(let pin) = try await library.request(.pinReference(reference)) else { throw MobileDesignsError.unexpected }
        return pin
    }

    /// A pasted or picked reference for a thread on `host`, named as that host sees it: one this
    /// device copied names the host (`remote(host)`), one from the host's own thread `local`; one
    /// naming another Mac is the host's own copy of that design when the host holds it too (`held`: the
    /// fleet's designs are on every Mac of it), as it is there now, and is refused otherwise.
    static func onHost(_ reference: DesignReference, host: UUID, held: Set<DesignID> = []) throws -> DesignReference {
        switch reference.host {
        case .local: return reference
        case .remote(let id) where id == host: return reference.onHost(host) ?? reference
        case .remote where held.contains(reference.designID):
            var same = reference
            same.host = .local
            same.revision = nil
            return same
        case .remote: throw RemoteHostClientError.rejected(code: "remote_design", message: RemoteHostClient.designReferencesRefusal)
        }
    }

    /// Pins a reference and puts it beside the draft of a thread on that host.
    func attachReference(_ reference: DesignReference, to store: NativeThreadStore, host: UUID) async throws {
        let held = Set(library(host)?.listing?.designs.map(\.id) ?? [])
        let pin = try await pinReference(host: host, try Self.onHost(reference, host: host, held: held))
        let attached = NativeAttachedReference(reference: pin.reference, label: pin.label ?? DesignReferencePresentation.crumbs(
            DesignReferenceRecord(ref: pin.reference.string, design: pin.design, boardTitle: pin.boardTitle)).joined(separator: " › "),
                                               outline: pin.outline)
        guard store.attach(reference: attached) else {
            throw RemoteHostClientError.rejected(code: "too_many", message: "A message carries at most \(DesignReferenceRecord.maxPerMessage) design references.")
        }
    }

    /// The host's ordinary threads a piece can go to: never a design's agent, a Project's
    /// coordinator or worker, most recently active first.
    func referenceThreads(host: UUID) -> [Agent] {
        guard let state = hosts.host(host)?.state else { return [] }
        let workers = state.projectWorkerIDs
        return state.agents.filter { state.isSidebarThread($0, workers: workers) && $0.designID == nil }
            .sorted { ($0.lastActiveAt ?? -1) > ($1.lastActiveAt ?? -1) }
    }

    /// Implement in a thread…: `references` (pinned, `local`) and `text` to one of the host's
    /// threads now, waiting while its pi starts.
    func sendReferences(_ references: [NativeAttachedReference], text: String, to agent: AgentRef) async throws {
        guard let client = hosts.host(agent.host)?.connectedClient else { throw MobileDesignsError.offline }
        try await NativeReferenceSend.send(references, text: text) { try await client.nativeThread(agentID: agent.agent, request: $0) }
    }

    // MARK: Pages

    /// The page the design shows, shared with the iPad's canvas; nil on a canvas without pages
    /// or before it synced.
    func page(_ ref: HostDesignRef) -> String? {
        indexes[ref].flatMap { RemoteDesignPresentation.page(libraries.pages.chosen[ref], in: $0.snapshot.index) }
    }

    /// The design has pages to choose between: its screens offer the page menu.
    func hasPages(_ ref: HostDesignRef) -> Bool {
        (indexes[ref]?.snapshot.index.pages?.count ?? 0) > 1
    }

    func showPage(_ ref: HostDesignRef, _ id: String) {
        guard libraries.pages.chosen[ref] != id else { return }
        libraries.pages.chosen[ref] = id
    }

    // MARK: Lookups

    func design(_ ref: HostDesignRef) -> Design? {
        hosts.host(ref.host)?.state.designs.first { $0.id == ref.design }
            ?? library(ref.host)?.listing?.designs.first { $0.id == ref.design }?.design
    }

    /// The agent that draws it, while its host has one.
    func agent(_ ref: HostDesignRef) -> AgentRef? {
        guard let host = hosts.host(ref.host) else { return nil }
        let design = design(ref)
        let agent = host.state.agents.first { $0.id == design?.agentID } ?? host.state.agents.first { $0.designID == ref.design }
        return agent.map { AgentRef(host: ref.host, agent: $0.id) }
    }

    func agentWorking(_ ref: HostDesignRef) -> Bool {
        guard let agent = agent(ref) else { return false }
        return hosts.agent(agent)?.status == .working
    }

    func summary(_ ref: HostDesignRef) -> RemoteDesignSummary? {
        library(ref.host)?.listing?.designs.first { $0.id == ref.design }
    }
}

enum MobileDesignsError: Error, CustomStringConvertible {
    case offline
    case unexpected

    var description: String {
        switch self {
        case .offline: "The host isn't serving designs right now."
        case .unexpected: "The host answered something unexpected."
        }
    }

    static func words(_ error: Error) -> String {
        switch error {
        case RemoteHostClientError.rejected(_, let message): message
        case let error as MobileDesignsError: error.description
        default: String(describing: error)
        }
    }
}
