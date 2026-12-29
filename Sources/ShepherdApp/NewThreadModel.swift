import Foundation
import AppKit
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdSidebar
import ShepherdUI

/// Where a new thread runs. Nil space is a standalone thread (No space) on that host.
struct NewThreadPlace: Hashable {
    var host: UUID?
    var space: SpaceID?
}

/// The New thread page's workplace chip and its menu, as plain values (NavNewThread): every
/// host's projects (its spaces as a tree, each nested one after its parent), "Add folder…" on each, and the chip's
/// "project · host". Pure.
enum NewThreadPlaces {
    struct Host: Equatable {
        /// Nil for This Mac.
        var id: UUID?
        var name: String
        var spaces: [Space]
        /// It starts threads with no space: This Mac always, a host with `createAgentNoSpaceCapability`.
        var takesNoSpace = true
    }

    static let thisMac = "This Mac"

    /// This Mac's projects, then each connected host's, the chosen one checked.
    static func sections(_ hosts: [Host], chosen: NewThreadPlace?) -> [SHPlaceSection] {
        hosts.map { host in
            SHPlaceSection(id: sectionID(host.id), title: host.name, options: (host.takesNoSpace ? [
                SHPlaceOption(id: optionID(NewThreadPlace(host: host.id, space: nil)), section: sectionID(host.id), title: "No space",
                              detail: "Own scratch folder", isCurrent: chosen == NewThreadPlace(host: host.id, space: nil))
            ] : []) + tree(host.spaces).map { space, ancestors in
                SHPlaceOption(id: optionID(NewThreadPlace(host: host.id, space: space.id)), section: sectionID(host.id),
                              title: space.name, path: NewThreadRules.abbreviatedPath(space.path),
                              isCurrent: chosen == NewThreadPlace(host: host.id, space: space.id),
                              ancestors: ancestors.map { optionID(NewThreadPlace(host: host.id, space: $0)) })
            })
        }
    }

    /// Spaces depth first, in their given order, each with its ancestors (outermost first), as the
    /// sidebar nests them (`ProjectNesting`).
    static func tree(_ spaces: [Space]) -> [(Space, [SpaceID])] {
        let parents = ProjectNesting.parents(in: spaces)
        let children = Dictionary(grouping: spaces.filter { parents[$0.id] != nil }, by: { parents[$0.id]! })
        func walk(_ space: Space, _ ancestors: [SpaceID]) -> [(Space, [SpaceID])] {
            [(space, ancestors)] + (children[space.id] ?? []).flatMap { walk($0, ancestors + [space.id]) }
        }
        return spaces.filter { parents[$0.id] == nil }.flatMap { walk($0, []) }
    }

    /// The chip's words: the project and its host ("shepherd", "This Mac").
    static func chip(_ hosts: [Host], chosen: NewThreadPlace?) -> (project: String, host: String) {
        if chosen == NewThreadPlace(host: nil, space: nil) { return ("No space", thisMac) }
        guard let chosen, let host = hosts.first(where: { $0.id == chosen.host }) else {
            return ("Choose a space", hosts.first?.name ?? thisMac)
        }
        if chosen.space == nil, host.takesNoSpace { return ("No space", host.name) }
        guard let space = host.spaces.first(where: { $0.id == chosen.space }) else {
            return ("Choose a space", hosts.first?.name ?? thisMac)
        }
        return (space.name, host.name)
    }

    /// The project a page opens on: the one chosen while it still exists, else the space of the
    /// thread last on screen, else This Mac's first, else the first host's first, else No space.
    static func fallback(_ hosts: [Host], chosen: NewThreadPlace?, recent: NewThreadPlace?) -> NewThreadPlace? {
        func exists(_ place: NewThreadPlace?) -> NewThreadPlace? {
            guard let place else { return nil }
            if place == NewThreadPlace(host: nil, space: nil) { return place }
            guard hosts.contains(where: { host in
                host.id == place.host && (place.space == nil ? host.takesNoSpace : host.spaces.contains { $0.id == place.space })
            }) else { return nil }
            return place
        }
        if let chosen = exists(chosen) { return chosen }
        if let recent = exists(recent) { return recent }
        for host in hosts {
            if let space = host.spaces.first { return NewThreadPlace(host: host.id, space: space.id) }
        }
        return NewThreadPlace(host: nil, space: nil)
    }

    static func sectionID(_ host: UUID?) -> String { host?.uuidString ?? "local" }

    static func optionID(_ place: NewThreadPlace) -> String { "\(sectionID(place.host))/\(place.space?.rawValue ?? "no-space")" }

    /// The place an option stands for.
    static func place(_ option: SHPlaceOption) -> NewThreadPlace? {
        let parts = option.id.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let host = parts[0] == "local" ? nil : UUID(uuidString: parts[0])
        if parts[0] != "local", host == nil { return nil }
        if parts[1] == "no-space" { return NewThreadPlace(host: host, space: nil) }
        return NewThreadPlace(host: host, space: SpaceID(rawValue: parts[1]))
    }

    /// The host an "Add folder…" row adds to.
    static func host(of section: SHPlaceSection) -> UUID? {
        section.id == "local" ? nil : UUID(uuidString: section.id)
    }

    /// Why design references cannot go with a new thread there, or nil: they are this Mac's
    /// designs, and reach this Mac's threads only. `host` is
    /// nil for This Mac.
    static func referencesRefusal(count: Int, host: UUID?) -> String? {
        count > 0 && host != nil ? referencesNote + " Remove them, or choose a space on this Mac." : nil
    }

    /// What the @ picker says, and Send's tooltip, for a project on another host.
    static let referencesNote = "Design references go to spaces on this Mac."

    /// Why the attached images cannot go with a new thread there, or nil: a host from before
    /// `createAgentImagesCapability` would drop them. How much they come to doesn't matter, as the
    /// client compresses them to fit. `host` is nil for This Mac.
    static func imagesRefusal(_ images: [NativeImage], host: (name: String, takesImages: Bool)?) -> String? {
        guard !images.isEmpty, let host, !host.takesImages else { return nil }
        return "Update Shepherd on \(host.name) to start a thread with images."
    }

    /// Why the images are too much for a new design, which sends them as they are, or nil.
    static func designImagesRefusal(_ images: [NativeImage]) -> String? {
        guard NativeImage.fitOneSend(images) else {
            return "The images come to over \(NativeImage.maxBytesPerSend / 1024 / 1024) MiB together. Remove one to send."
        }
        return nil
    }
}

/// The New thread page's draft (NavNewThread): what to do, with which images, where, with which
/// model, thinking and speed, and whether in a new worktree. Owned by the view model, so it survives the
/// page going away.
@MainActor @Observable
final class NewThreadState {
    var prompt = ""
    /// The prompt's name in `ComposerDrafts`, which no thread's can be.
    static let draftID = "newThread"
    /// Go to pi with the opening prompt, as a thread's composer sends them.
    var attachments = ComposerAttachments()
    /// Dropped or pasted images still being resized and read off the main actor.
    private(set) var preparingImages = 0
    /// How dropped images are resized and read; a test holds it to see a send wait.
    @ObservationIgnored var prepareImages: ([NSItemProvider]) async -> [(URL, ImageFile?)] = { providers in
        await ImageFile.read(await AppImageDrop.resolve(providers))
    }
    /// Why Send waits for the images being read; nil when none are.
    var imagesPending: String? { preparingImages > 0 ? "Adding images…" : nil }
    /// Design pieces (this Mac's designs) that go with the opening message, each pinned at the
    /// revision it was picked at: the @ picker's, and a pasted reference's. They reach this Mac's
    /// projects only; with none typed, they alone start the thread, as a thread's composer sends
    /// them alone.
    private(set) var references: [NativeAttachedReference] = []
    /// Why the last design couldn't join the message.
    var referenceError: String?
    /// The @ picker's and the chips' state, made as the page opens, while the Design tool is on.
    var referenceChips: DesignReferenceChips?
    /// A new project (chosen, or the fallback when the chosen one is gone) drops the worktree base
    /// picked in the last one: a branch of one repository means nothing in another.
    private(set) var place: NewThreadPlace? { didSet { if place != oldValue { worktreeBase = nil; worktreeBranch = nil } } }
    var worktree = false
    /// The thread will be an Orchestrator (`ShepherdViewModel.newOrchestrator`): it stays in the space itself and hands work to threads
    /// with worktrees of their own. Every other way to the page turns it off.
    var orchestrator = false
    /// Where the thread runs while it starts in one of This Mac's spaces: Auto or a Mac (FleetNewThread). Nil follows Settings ▸ Fleet ▸
    /// Auto dispatch. It sticks for the page, as the model does.
    var wherePick: FleetPlacePick?
    /// The branch a new worktree on this Mac starts from, picked in the workplace menu; nil lets
    /// Settings ▸ Worktrees decide. A host's projects keep the base the host resolves.
    var worktreeBase: String?
    /// The new worktree's branch, from the workplace menu's Branch row (BranchPicker); nil makes a new branch with a generated name from the base.
    var worktreeBranch: NewThreadBranch?
    /// The model, thinking and speed the thread starts with; a blank model is the target's default.
    private(set) var model = ""
    private(set) var thinking: ThinkingLevel = .medium
    private(set) var serviceTier: ServiceTier = .standard
    /// The target's catalog, for the model picker and the levels its model takes.
    private(set) var listing: ModelListing? {
        didSet { if listing != oldValue { derivePicker() } }
    }
    /// The picker's harnesses and models, derived once per listing (`HarnessModelPicker`).
    private(set) var harnessPicker: HarnessModelPicker?
    /// This Mac's harnesses that are on, while the thread would start on This Mac's harnesses; nil for another host's (its
    /// listing says which it offers).
    @ObservationIgnored private var harnessesOn: [HarnessModelPicker.Harness]? {
        didSet { if harnessesOn != oldValue { derivePicker() } }
    }
    private func derivePicker() { harnessPicker = listing.map { HarnessModelPicker(listing: $0, on: harnessesOn) } }
    private(set) var catalog: ModelCatalog?
    /// The target's defaults and model capabilities are loading.
    private(set) var loadingDefaults = false
    private(set) var starting = false
    var error: String?
    /// One draft's creation id across taps (remote or local): retrying the same draft reuses it,
    /// so a lost reply never duplicates the thread.
    @ObservationIgnored private var attemptIDs = CreationAttemptIDs()
    /// The generated worktree branch of the current draft, memoized so retries reuse both the branch and the id.
    @ObservationIgnored private var generatedBranchMemo: (creation: NewThreadCreation, images: [NativeImage], host: UUID, branch: String)?
    /// Sentinel host UUID for local Mac creation attempts in `attemptIDs`.
    private static let localAttemptHost = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    /// Bumped to give the field the keyboard (⌘N, the destination).
    var focusRequest = 0
    /// Choose Space… or Choose Model… pressed over the page: which menu to open, bumped each time.
    private(set) var pickerRequest = PickerRequest(picker: .space, serial: 0)
    struct PickerRequest: Equatable {
        enum Picker { case space, model }
        var picker: Picker
        var serial: Int
    }
    /// Brings back the prompt typed before the last quit or crash and keeps it saved from here on. Its words only:
    /// images, design pieces and the chosen place are not kept, as with a thread's draft, and the page says so.
    func keepPrompt(in drafts: ComposerDrafts) {
        if prompt.isEmpty, let saved = drafts.restore(Self.draftID) { prompt = saved }
        if drafts.hadAttachments(Self.draftID), !holdsAttachments { attachments.reject(ComposerAttachments.unsavedMessage) }
        watchPrompt(drafts)
        watchAttachments(drafts, had: false)
    }

    private var holdsAttachments: Bool { !attachments.isEmpty || !references.isEmpty }

    /// Notes a change only, so what an earlier run held stays noted while the page is still empty.
    private func watchAttachments(_ drafts: ComposerDrafts, had: Bool) {
        let has = holdsAttachments
        if has != had { drafts.note(Self.draftID, hasAttachments: has) }
        if has, attachments.saysUnsaved { attachments.clearError() }
        withObservationTracking { _ = holdsAttachments } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watchAttachments(drafts, had: has) }
        }
    }

    private func watchPrompt(_ drafts: ComposerDrafts) {
        withObservationTracking { _ = prompt } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                drafts.note(Self.draftID, draft: prompt)
                if prompt.isEmpty, !holdsAttachments {
                    drafts.note(Self.draftID, hasAttachments: false)
                    if attachments.saysUnsaved { attachments.clearError() }
                }
                watchPrompt(drafts)
            }
        }
    }

    /// The harness setup just turned on, which the picker it asks for opens at.
    @ObservationIgnored var setupHarnessShown: AgentEngine?

    func requestPicker(_ picker: PickerRequest.Picker) {
        pickerRequest = PickerRequest(picker: picker, serial: pickerRequest.serial + 1)
    }
    /// The model is the one last picked for a thread there, not a saved default (`NewThreadReadiness.Choice.picked`).
    private var startsOnPicked = false
    /// Cached rows are for display; Send needs a live answer for the current connection's catalog revision.
    private var verifiedCatalog: UUID?
    private var edited = (model: false, thinking: false, speed: false)
    @ObservationIgnored private var defaultsRequest = UUID()
    @ObservationIgnored private var defaultsHost: UUID??

    /// Every host a thread can start on: This Mac, and each connected host. In client mode the
    /// background host is This Mac: its workspace is the app's own (`localHost`), or it is
    /// listed as a host and the app's own empty workspace isn't offered.
    static func hosts(_ vm: ShepherdViewModel) -> [NewThreadPlaces.Host] {
        (vm.localHost != nil ? [NewThreadPlaces.Host(id: nil, name: NewThreadPlaces.thisMac, spaces: vm.visibleSpaces)] : [])
            + vm.remoteHosts.connections.filter { $0.phase == .connected }.map {
                NewThreadPlaces.Host(id: $0.id, name: $0.config.name, spaces: $0.state.spaces.filter { !$0.hidden },
                                     takesNoSpace: $0.supportsNoSpace)
            }
    }

    /// The page is opening: keep the chosen project while it exists, else pick one, and load
    /// the target's defaults.
    func prepare(for vm: ShepherdViewModel) {
        let recent: NewThreadPlace? = if let remote = vm.selectedRemoteAgent, let agent = vm.remoteAgent(remote) {
            NewThreadPlace(host: remote.hostID, space: vm.remoteHosts.allConnections.first { $0.id == remote.hostID }?.state.spaces
                .first { $0.id == agent.spaceID }?.holdsThreads == true ? nil : agent.spaceID)
        } else {
            vm.selectedSpaceID.map { id in
                NewThreadPlace(host: nil, space: vm.state.spaces.first { $0.id == id }?.holdsThreads == true ? nil : id)
            }
        }
        let next = NewThreadPlaces.fallback(Self.hosts(vm), chosen: place, recent: recent)
        if next != place {
            place = next
            useProjectDefaults(vm)
        }
        // The Design tool turned off since: its pieces don't go, and its picker isn't made.
        if vm.designToolEnabled {
            if referenceChips == nil { referenceChips = vm.makeNewThreadReferenceChips() }
        } else {
            referenceChips = nil
            if !references.isEmpty { references = [] }
            referenceError = nil
        }
        loadDefaults(vm)
    }

    /// Pins `reference` and puts its chip beside the prompt, in place of the same piece; at most
    /// `DesignReferenceRecord.maxPerMessage`. Throws why it can't (a design that is gone).
    func attach(reference: DesignReference, vm: ShepherdViewModel) async throws {
        let prepared = try await vm.prepareDesignReference(reference)
        let attached = NativeAttachedReference(reference: prepared.reference, label: prepared.reference.label ?? prepared.piece,
                                               outline: prepared.outline)
        var next = references
        guard next.attach(attached) else {
            throw DesignReferenceFailure("A message carries at most \(DesignReferenceRecord.maxPerMessage) design references.")
        }
        references = next
        referenceError = nil
    }

    func detach(reference id: UUID) {
        references.removeAll { $0.id == id }
    }

    /// What a thread that starts from design pieces alone is called until its first turn names it:
    /// the first piece, as its chip says it ("A · Funnel first").
    static func pieceName(_ references: [NativeAttachedReference]) -> String {
        references.first.flatMap { DesignReferenceChips.crumbs(label: $0.label).last } ?? "Design"
    }

    /// Why the pieces attached cannot go where the thread would start, or nil.
    func referencesRefusal() -> String? {
        NewThreadPlaces.referencesRefusal(count: references.count, host: place?.host)
    }

    /// Why no design can be picked where the thread would start, or nil: the note the @ picker says.
    var referencesUnavailable: String? {
        place?.host == nil ? nil : NewThreadPlaces.referencesNote
    }

    /// Where Auto would send the thread now and every Mac ranked by room (FleetNewThread); empty unless another Mac is paired and the
    /// project is one of This Mac's.
    func fleetPicker(_ vm: ShepherdViewModel) -> FleetWherePicker {
        guard let place, place.host == nil, let id = place.space,
              let space = vm.state.spaces.first(where: { $0.id == id }) else { return .empty }
        let snapshot = vm.fleetPage.snapshot
        return FleetWherePicker.make(
            snapshot: snapshot, pick: wherePick, repoKey: space.repoKey, repoName: space.name,
            autoDispatch: vm.settings.autoDispatch(pairedMacs: snapshot.peers.count),
            // Read the folder only when a Mac lacks Xcode: the rest never care.
            needsXcode: snapshot.macs.contains { $0.readiness?.lacks.contains(.xcode) == true } && FleetPlacement.hasXcodeProject(atPath: space.path),
            provider: FleetPlacement.provider(ofModel: model.trimmingCharacters(in: .whitespaces)),
            model: model.trimmingCharacters(in: .whitespaces).isEmpty ? nil : model.trimmingCharacters(in: .whitespaces), weight: { vm.settings.fleetWeight(of: $0) },
            batteryCountsHalf: vm.settings.fleetBatteryCountsHalf, snapshotAge: max(0, Date().timeIntervalSince(vm.fleetPage.snapshotAt)),
            baseBranch: workplaceBase(vm), startsInCheckout: !(worktree && offersWorktree(vm)))
    }

    /// The provider of the thread's model is limiting the fleet's requests now: the host holds the thread, as it would a dispatch, until the limit lifts
    /// (`FleetProviderLimits`). It takes words only, as any dispatch does.
    func limitHolds(_ vm: ShepherdViewModel) -> Bool {
        let chosen = model.trimmingCharacters(in: .whitespaces)
        guard attachments.images.isEmpty, references.isEmpty,
              let provider = FleetPlacement.provider(ofModel: chosen.isEmpty ? listing?.defaultModel : chosen) else { return false }
        let age = Date().timeIntervalSince(vm.fleetPage.snapshotAt)
        return vm.fleetPage.snapshot.limits.contains { $0.provider == provider && $0.seconds - age >= 1 }
    }

    /// The workplace choice of the form, as the Mac that runs the thread takes it (`FleetThreadStart`). The base a new worktree starts from is
    /// the one picked, else the project's, else what Settings ▸ Worktrees resolves (without fetching: the Mac that runs it does that).
    func fleetStart(_ vm: ShepherdViewModel, spaceID: SpaceID, worktree useWorktree: Bool, base picked: String?, branch: NewThreadBranch?) async -> FleetThreadStart {
        guard useWorktree else { return FleetThreadStart(place: .checkout) }
        if case .existing(let name)? = branch { return FleetThreadStart(place: .existingBranch, branch: name) }
        var named: String?
        if case .named(let name)? = branch { named = name }
        if let base = picked ?? projectBase(vm) { return FleetThreadStart(place: .newWorktree, base: base, branch: named) }
        guard let repo = vm.state.spaces.first(where: { $0.id == spaceID })?.path else { return FleetThreadStart(place: .newWorktree, branch: named) }
        let mode = vm.settings.worktreeBaseMode
        let resolved = await Task.detached(priority: .userInitiated) {
            GitWorktree.resolveBase(repo: repo, mode: mode, fetchFirst: false, projectBase: nil).startPoint
        }.value
        return FleetThreadStart(place: .newWorktree, base: resolved, branch: named)
    }

    /// A place from Where's popover: a Mac picked by name offers its own models (`pickedMac`).
    func choose(where pick: FleetPlacePick?, vm: ShepherdViewModel) {
        guard pick != wherePick else { return }
        wherePick = pick
        loadDefaults(vm)
    }

    /// The Mac picked by name in Where, when it isn't This Mac: the thread starts on its pi, so the model picker offers its catalog. Nil for
    /// This Mac and Auto, which the host places only on a Mac whose pi has the model (`FleetPlacement`).
    func pickedMac(_ vm: ShepherdViewModel) -> RemoteHostStore.Connection? {
        guard case .mac? = wherePick, let target = fleetPicker(vm).target else { return nil }
        return vm.remoteHosts.allConnections.first { $0.fleetID == target && $0.phase == .connected }
    }

    /// A project from the chip's menu.
    func choose(host: UUID?, space: SpaceID?, vm: ShepherdViewModel) {
        let next = NewThreadPlace(host: host, space: space)
        guard next != place else { return }
        place = next
        error = nil
        useProjectDefaults(vm)
        loadDefaults(vm)
    }

    /// What the line under the picker says the thread starts from: the branch picked, the base picked, else the project's.
    func workplaceBase(_ vm: ShepherdViewModel) -> String? {
        if case .existing(let name)? = worktreeBranch { return name }
        return worktreeBase ?? projectBase(vm)
    }

    /// The chosen project's default base (`Space.worktreeBase`), on this Mac or its host.
    func projectBase(_ vm: ShepherdViewModel) -> String? {
        guard let place, let id = place.space else { return nil }
        let spaces = place.host.map { host in vm.remoteHosts.allConnections.first { $0.id == host }?.state.spaces ?? [] } ?? vm.state.spaces
        return spaces.first { $0.id == id }?.worktreeBase
    }

    /// A project with a default base starts its threads in a worktree; one without, in the checkout.
    func useProjectDefaults(_ vm: ShepherdViewModel) {
        worktree = projectBase(vm) != nil && offersWorktree(vm)
    }

    /// Dropped or pasted images, resized on the way in as the thread's composer does.
    func attach(_ providers: [NSItemProvider]) {
        attachments.clearError()
        // Send waits while images are being read (`imagesPending`), so a read never lands in a draft sent without it.
        preparingImages += 1
        let prepare = prepareImages
        Task {
            let files = await prepare(providers)
            preparingImages -= 1
            attachments.add(files: files)
        }
    }

    /// Images from the file importer.
    func attach(urls: [URL]) {
        attach(urls.map { NSItemProvider(contentsOf: $0) ?? NSItemProvider() })
    }

    /// Why the attached images cannot go where the thread would start, or nil.
    func imagesRefusal(_ vm: ShepherdViewModel) -> String? {
        let host: (name: String, takesImages: Bool)? = place?.host.flatMap { id in
            vm.remoteHosts.allConnections.first { $0.id == id }.map { ($0.config.name, $0.supportsCreateAgentImages) }
        }
        return NewThreadPlaces.imagesRefusal(attachments.images, host: host)
    }

    /// What the line under the card says: a failed start, an image left out, or why the images
    /// cannot go.
    func notice(_ vm: ShepherdViewModel) -> String? {
        error ?? attachments.error ?? referenceError ?? referencesRefusal() ?? imagesRefusal(vm)
    }

    func setModel(_ id: String) {
        model = id
        edited.model = true
    }

    func setThinking(_ level: ThinkingLevel) {
        thinking = level
        edited.thinking = true
    }

    func setServiceTier(_ tier: ServiceTier) {
        serviceTier = tier
        edited.speed = true
    }

    var selectedHarness: AgentEngine? { NativeModelChoices.selectedHarness(model) }

    /// Whether the slash menu offers /goal: Goals on, and the chosen model's harness runs them.
    func offersGoals(_ enabled: Bool) -> Bool {
        let chosen = model.isEmpty ? listing?.defaultModel ?? "" : model
        return enabled && !HarnessSupport.missing(.goals, harness: AgentEngine.parse(chosen).engine.rawValue)
    }

    func serviceTiers(_ vm: ShepherdViewModel) -> [ServiceTier] {
        if let host = place?.host,
           vm.remoteHosts.allConnections.first(where: { $0.id == host })?.supportsCreateAgentServiceTier != true { return [] }
        return listing?.offeredServiceTiers(model) ?? []
    }

    /// The levels the chosen model takes before its pi starts; empty when it takes none.
    func thinkingLevels(_ vm: ShepherdViewModel) -> [ThinkingLevel] {
        let all = place?.host.flatMap { id in vm.remoteHosts.allConnections.first { $0.id == id }?.supportsAllThinkingLevels } ?? true
        return ThinkingLevel.offered(model: model, listing: listing, hostTakesAllLevels: all)
    }

    /// Explicit user choices are preserved; unknown capabilities don't silently downgrade defaults.
    func thinkingLevel(_ vm: ShepherdViewModel) -> ThinkingLevel {
        if edited.thinking { return thinking }
        let id = model.trimmingCharacters(in: .whitespaces)
        let knowsModel = listing?.models.contains(id.isEmpty ? listing?.defaultModel ?? "" : id) == true
        if knowsModel, listing?.takesThinking(id) == false { return .off }
        let takesAllLevels = place?.host.flatMap { host in
            vm.remoteHosts.allConnections.first(where: { $0.id == host })?.supportsAllThinkingLevels
        } ?? true
        return knowsModel || !takesAllLevels ? thinking.clamped(to: thinkingLevels(vm)) : thinking
    }

    /// Whether the chosen project can take a new worktree: a git checkout here, or a host that
    /// makes them.
    func offersWorktree(_ vm: ShepherdViewModel) -> Bool {
        guard let place else { return false }
        if let host = place.host {
            return place.space != nil && vm.remoteHosts.allConnections.first { $0.id == host }?.supportsWorktreeCreation == true
        }
        return vm.state.spaces.first { $0.id == place.space }.map(vm.spaceIsRepo) ?? false
    }

    /// Model, thinking and speed from the target: This Mac's settings, or the host's `creationOptions`,
    /// and the target's catalog. A user's pick survives a reload for the same target.
    /// Opening the destination and choosing a space can both request defaults. Only
    /// the last request may submit, and only while the original draft is still visible.
    func startFromSetup(_ text: String, harness: String?, vm: ShepherdViewModel) {
        prompt = text
        edited.model = false
        // Setup's pages promise the first thread its own worktree, with or without a project base.
        worktree = offersWorktree(vm)
        loadDefaults(vm, setupPrompt: text, setupHarness: harness)
    }

    private func loadDefaults(_ vm: ShepherdViewModel, setupPrompt: String? = nil, setupHarness: String? = nil) {
        let host = place?.host
        if defaultsHost != .some(host) { edited = (false, false, false) }
        defaultsHost = .some(host)
        let request = UUID()
        defaultsRequest = request
        harnessesOn = host == nil && pickedMac(vm) == nil ? vm.harnessesOn : nil
        // The picker opens on what the target last listed while it is asked again.
        let picked = host == nil ? pickedMac(vm) : nil
        let known = vm.remoteHosts.knownModels(hostID: host ?? picked?.id)
        listing = picked == nil ? known?.forNewThreads : known
        verifiedCatalog = nil
        catalog = nil
        loadingDefaults = true
        guard let host else {
            if !edited.model {
                // Shepherd's own default stays though its harness is off; pi's settings speak for pi only while it is on.
                let piOn = harnessesOn?.contains { $0.id == .pi } ?? true
                model = vm.settings.agentDefaults.model ?? (piOn ? vm.settings.defaultModel(piHome: vm.pi.home) : nil) ?? ""
                startsOnPicked = false
            }
            if !edited.thinking { thinking = vm.settings.defaultThinking }
            if !edited.speed { serviceTier = vm.settings.defaultServiceTier }
            let space = place?.space
            let accountsRevision = vm.harnessAccountsRevision
            let saved = model
            let knownVerified = picked == nil ? vm.remoteHosts.verifiedModelsRevision(hostID: nil) : nil
            Task {
                async let models = Self.listing(on: picked, vm)
                // With no list yet the models wait for This Mac's host; the space's model is asked of it once it answers.
                if self.listing == nil { _ = await models }
                var spaceModel: String?
                if picked == nil, let space, let owner = vm.localHost, !edited.model {
                    spaceModel = try? await vm.remoteHosts.creationOptions(hostID: owner.id, spaceID: space, cwd: nil, fetchFirst: false).spaceModel
                }
                var readied = false
                // Ready on the last list, unless setup is about to send: its harness may have signed in since.
                if let known = self.listing, setupPrompt == nil {
                    let catalog = await ModelCatalog.derive(known, hostTakesAllLevels: picked?.supportsAllThinkingLevels ?? true)
                    guard defaultsRequest == request else { return }
                    self.catalog = catalog
                    self.verifiedCatalog = knownVerified
                    applyDefaults(known, over: saved, spaceModel: spaceModel, picked: picked)
                    loadingDefaults = false
                    readied = true
                }
                let (listing, all, verified) = await models
                let catalog = await ModelCatalog.derive(listing, hostTakesAllLevels: all)
                guard defaultsRequest == request, !starting else { return }
                // A sign-in or install can finish while the host is enumerating models.
                // Retry the same request, including any pending first message, before publishing.
                if picked == nil, accountsRevision != vm.harnessAccountsRevision || harnessesOn != vm.harnessesOn {
                    loadDefaults(vm, setupPrompt: setupPrompt, setupHarness: setupHarness)
                    return
                }
                self.listing = listing
                self.catalog = catalog
                self.verifiedCatalog = verified
                if !(readied && settled) {
                    applyDefaults(listing, over: saved, spaceModel: spaceModel, picked: picked)
                }
                loadingDefaults = false
                // Setup's first thread runs on the harness just chosen there, never on one an earlier thread or default names.
                if let setupHarness, !edited.model, !model.isEmpty, AgentEngine.parse(model).engine.rawValue != setupHarness { model = "" }
                if let setupPrompt, vm.destination == .newThread, prompt == setupPrompt, !edited.model {
                    // Setup's Start thread sends on a model somebody chose. With none that runs, the page asks, on the harness just set up.
                    if blocker(vm) == nil { send(vm) } else if readiness(vm) != nil {
                        setupHarnessShown = setupHarness.map { AgentEngine(rawValue: $0) }
                        requestPicker(.model)
                    }
                }
            }
            return
        }
        // No space asks for the host's defaults with an empty space id.
        let space = place?.space ?? SpaceID(rawValue: "")
        let knownVerified = vm.remoteHosts.verifiedModelsRevision(hostID: host)
        Task {
            do {
                let options = try await vm.remoteHosts.creationOptions(hostID: host, spaceID: space, cwd: nil, fetchFirst: nil)
                guard defaultsRequest == request else { return }
                if !edited.model { (model, startsOnPicked) = (options.spaceModel ?? options.model ?? "", false) }
                if !edited.thinking { thinking = options.thinking }
                if !edited.speed { serviceTier = options.serviceTier ?? .standard }
                let all = vm.remoteHosts.allConnections.first { $0.id == host }?.supportsAllThinkingLevels ?? false
                @MainActor func take(_ listing: ModelListing, choosing: Bool = true, verified: UUID?) async {
                    self.listing = listing
                    self.verifiedCatalog = verified
                    if choosing, !edited.model {
                        adopt(LastNewThreadModel.starting(spaceModel: options.spaceModel, hostModel: options.model, listing: listing, host: host), listing)
                    }
                    let catalog = await ModelCatalog.derive(listing, hostTakesAllLevels: all)
                    guard defaultsRequest == request else { return }
                    self.catalog = catalog
                    loadingDefaults = false
                }
                let known = self.listing
                if let known { await take(known, verified: knownVerified) }
                let revision = vm.remoteHosts.modelCatalogID(hostID: host)
                if let listing = try? await vm.remoteHosts.listModels(hostID: host).forNewThreads, defaultsRequest == request, !starting {
                    let verified = revision != nil && vm.remoteHosts.modelCatalogID(hostID: host) == revision ? revision : nil
                    await take(listing, choosing: known == nil || !settled, verified: verified)
                } else if defaultsRequest == request, !starting {
                    verifiedCatalog = nil
                }
                guard defaultsRequest == request else { return }
                loadingDefaults = false
            } catch {
                guard defaultsRequest == request else { return }
                loadingDefaults = false
                self.error = "\(error)"
            }
        }
    }

    /// Someone is writing with a model on the chip: a list that arrives now doesn't change it. One it no longer has says so (`blocker`).
    private var settled: Bool { !model.isEmpty && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// What the page watches for model changes: the cached listing and its catalog revision. A Mac that comes back
    /// is read as it connects, and one that lists identical models under a new revision re-verifies, as on iOS.
    func modelsWatch(_ vm: ShepherdViewModel) -> NewThreadModelsWatch {
        let hostID = place?.host ?? pickedMac(vm)?.id
        return NewThreadModelsWatch(listing: vm.remoteHosts.knownModels(hostID: hostID),
                                    revision: vm.remoteHosts.modelCatalogID(hostID: hostID))
    }

    /// The host's models may have changed while the page is up. The draft stays as it is, and sendable, while its model is still
    /// offered; This Mac's harnesses switched, or its model gone from an empty draft, starts the defaults over.
    func modelsChanged(_ vm: ShepherdViewModel) {
        let local = place?.host == nil
        guard !local || pickedMac(vm) != nil || harnessesOn == vm.harnessesOn, listing != nil else { return prepare(for: vm) }
        Task {
            await refreshModels(vm)
            if local, !settled, !loadingDefaults, listing?.models.contains(model) != true { prepare(for: vm) }
        }
    }

    /// The model a draft nobody has picked one for starts on, from what This Mac or the picked Mac lists; `saved` is Settings'. Only one
    /// somebody chose: with none the page asks for it (`readiness`), and one that can't run stays, with why.
    private func applyDefaults(_ listing: ModelListing, over saved: String, spaceModel: String?, picked: RemoteHostStore.Connection?) {
        guard !edited.model else { return }
        if picked == nil {
            adopt(LastNewThreadModel.starting(spaceModel: spaceModel, hostModel: saved, listing: listing, host: nil), listing)
            return
        }
        // Fleet starts threads on the picked Mac's own pi, on that Mac's default where it lacks this one.
        var model = saved
        if model.isEmpty || (!listing.models.isEmpty && !listing.models.contains(model)), let own = listing.defaultModel { model = own }
        adopt(.init(model: model, picked: false), listing)
    }

    private func adopt(_ choice: NewThreadReadiness.Choice, _ listing: ModelListing) {
        var model = choice.model
        // A host from before readiness, with pi alone: the chip names the model its pi would start on, never "Default".
        if model.isEmpty, listing.harnessProblems == nil, listing.newThreadModels == nil, let own = listing.defaultModel { model = own }
        startsOnPicked = choice.picked
        if self.model != model { self.model = model }
    }

    /// Why the draft can't start on the model it holds, or that none is chosen; nil when it can, and while the target's answers are
    /// still to come. A Mac picked in Where has its own rules (`blocker`).
    func readiness(_ vm: ShepherdViewModel) -> NewThreadReadiness? {
        guard !loadingDefaults, let place, pickedMac(vm) == nil else { return nil }
        let picked = edited.model || startsOnPicked
        let choice = NewThreadReadiness.Choice(model: model, picked: picked,
                                               savedThinking: picked || edited.thinking ? nil : thinking,
                                               requestedThinking: edited.thinking ? thinking : nil)
        let connection = place.host.flatMap { id in vm.remoteHosts.allConnections.first { $0.id == id } }
        let host = connection?.config.name ?? (place.host == nil ? "this Mac" : "the host")
        let current = vm.remoteHosts.modelCatalogID(hostID: place.host)
        let fresh = verifiedCatalog != nil && verifiedCatalog == current
        return NewThreadReadiness(choice, listing: fresh ? listing : nil, levels: thinkingLevels(vm),
                                  host: host, installs: place.host == nil)
    }

    /// The target's models with the draft's own, when that can't run, and why.
    func shownPicker(_ vm: ShepherdViewModel) -> HarnessModelPicker? { harnessPicker?.keeping(model, readiness: readiness(vm)) }

    /// Opening the picker rechecks its host's catalog without replacing the draft or defaults.
    func refreshModels(_ vm: ShepherdViewModel) async {
        let place = place
        let request = defaultsRequest
        let loaded: ModelCatalog
        let listing: ModelListing
        let verified: UUID?
        if let host = place?.host {
            let revision = vm.remoteHosts.modelCatalogID(hostID: host)
            guard let remote = try? await vm.remoteHosts.listModels(hostID: host) else {
                if self.place == place, defaultsRequest == request, !loadingDefaults { verifiedCatalog = nil }
                return
            }
            listing = remote.forNewThreads
            let all = vm.remoteHosts.allConnections.first { $0.id == host }?.supportsAllThinkingLevels ?? false
            loaded = await ModelCatalog.derive(listing, hostTakesAllLevels: all)
            verified = revision != nil && vm.remoteHosts.modelCatalogID(hostID: host) == revision ? revision : nil
        } else {
            let all: Bool
            (listing, all, verified) = await Self.listing(on: pickedMac(vm), vm)
            loaded = await ModelCatalog.derive(listing, hostTakesAllLevels: all)
        }
        guard self.place == place, defaultsRequest == request, !loadingDefaults else { return }
        harnessesOn = place?.host == nil && pickedMac(vm) == nil ? vm.harnessesOn : nil
        self.listing = listing
        catalog = loaded
        verifiedCatalog = verified
    }

    /// The catalog of the Mac picked in Where, else This Mac's (also when that Mac doesn't answer: the host still checks the model at send),
    /// whether it takes every thinking level, and the catalog revision it verified.
    private static func listing(on picked: RemoteHostStore.Connection?, _ vm: ShepherdViewModel) async -> (ModelListing, Bool, UUID?) {
        // What New thread offers: where the Mac has another harness on, its models too.
        // A Mac picked for Fleet to send to takes pi's models only.
        if let picked {
            let revision = picked.modelCatalogID
            if let remote = try? await vm.remoteHosts.listModels(hostID: picked.id) {
                let verified = revision != nil && picked.modelCatalogID == revision && picked.phase == .connected ? revision : nil
                return (remote, picked.supportsAllThinkingLevels, verified)
            }
            return (await vm.modelListing(), true, nil)
        }
        let (own, verified) = await vm.verifiedModelListing()
        return (own.forNewThreads, true, verified)
    }

    /// Why Send is unavailable; nil when it can send.
    func blocker(_ vm: ShepherdViewModel) -> String? {
        if starting { return "Starting…" }
        guard let place else { return "Choose where to start the thread." }
        if let host = place.host {
            guard let connection = vm.remoteHosts.allConnections.first(where: { $0.id == host }), connection.phase == .connected else {
                return "That host is offline."
            }
            if loadingDefaults { return "Loading \(connection.config.name)'s defaults…" }
        } else if let space = place.space, vm.missingSpaces.contains(space) {
            return "This space's folder is missing. Locate it or remove the space from the sidebar."
        } else if loadingDefaults { return "This Mac isn't ready yet." }
        if let readiness = readiness(vm) { return readiness.blocker }
        // While the Mac hasn't said what can run: only a harness that is on.
        if place.host == nil, pickedMac(vm) == nil, vm.settings.harnessManager?.managesPi == true,
           model.isEmpty || !vm.harnessesOn.contains(where: { $0.id == AgentEngine.parse(model).engine }) {
            return NewThreadReadiness.pickModel
        }
        // A default model this pi has no provider for (one an extension registers, switched off) fails at start: say so here.
        if let listing, !listing.models.isEmpty, !model.isEmpty, !listing.models.contains(model) {
            // The Mac whose catalog this is, by name, when it isn't This Mac.
            let mac = place.host.flatMap { id in vm.remoteHosts.allConnections.first { $0.id == id }?.config.name } ?? pickedMac(vm)?.config.name
            return mac.map { "\($0) has no model \(model): its provider isn't installed or signed in there. Choose another model." }
                ?? "Shepherd’s pi has no model \(model). Choose another."
        }
        // A design piece alone starts a thread, as it sends from a thread's composer.
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, references.isEmpty { return "Describe the task first." }
        if let imagesPending { return imagesPending }
        if let big = attachments.oversize { return ComposerAttachments.oversizeMessage(big.name) }
        // A thread another Mac starts carries words, and pieces of the fleet's designs (every Mac holds them), but no images.
        if place.host == nil, fleetPicker(vm).dispatches, !attachments.images.isEmpty {
            return "Images go with threads that start on This Mac. Remove them, or choose This Mac."
        }
        return referencesRefusal() ?? imagesRefusal(vm)
    }

    /// One draft's creation id and generated branch across taps: retrying the same draft
    /// reuses both, so a lost reply lands on the first attempt's thread instead of duplicating it.
    func creationAttempt(host: UUID, spaceID: SpaceID, cwd: String?, model: String?, thinking: ThinkingLevel?,
                         prompt: String?, worktree: Bool, selectedBranch: NewThreadBranch? = nil, worktreeBase: String? = nil,
                         references: [NativeAttachedReference] = [], orchestrator: Bool = false,
                         images: [NativeImage], tier: ServiceTier?, thinkingPicked: Bool,
                         generateBranch: () -> String) -> (branch: String?, branchExists: Bool, id: AgentID) {
        let (explicitBranch, branchExists): (String?, Bool) = switch selectedBranch {
        case .existing(let name): (name, true)
        case .named(let name): (name, false)
        case nil: (nil, false)
        }
        var key = NewThreadCreation(spaceID: spaceID, cwd: cwd, model: model, thinking: thinking, initialPrompt: prompt,
                                    worktreeBranch: explicitBranch, worktreeBase: worktreeBase, worktreeFetchFirst: nil)
        key.designReferences = references.map(\.reference)
        key.orchestrator = orchestrator
        key.worktreeBranchExists = branchExists
        key.serviceTier = tier
        key.thinkingPicked = thinkingPicked
        let branch: String?
        if worktree {
            if let explicitBranch {
                branch = explicitBranch
            } else if let memo = generatedBranchMemo, memo.creation == key, memo.images == images, memo.host == host {
                branch = memo.branch
            } else {
                let fresh = generateBranch()
                generatedBranchMemo = (key, images, host, fresh)
                branch = fresh
            }
        } else { branch = nil }
        key.worktreeBranch = branch
        return (branch, branchExists, attemptIDs.id(for: key, images: images, host: host).0)
    }

    /// Send: creates the agent with the prompt as its opening message, in a new worktree when
    /// asked, and selects it. The draft clears once the agent exists.
    func send(_ vm: ShepherdViewModel) {
        guard blocker(vm) == nil, let place else {
            NSSound.beep()
            // Its card has the way forward.
            if !starting, readiness(vm) != nil { requestPicker(.model) }
            return
        }
        let submittedPrompt = prompt
        let submittedImages = attachments.ids
        let submittedReferences = references
        let submittedWorktree = worktree
        let asOrchestrator = orchestrator
        let submittedBase = worktreeBase
        let submittedBranch = worktreeBranch
        // pi runs only a leading command: a skill chip mid-prompt moves to the front, as a thread's composer sends it.
        let text = ComposerSkillToken.message(submittedPrompt.trimmingCharacters(in: .whitespacesAndNewlines))
        let chosenModel = model.trimmingCharacters(in: .whitespaces)
        // What the host is asked for: a row of pi's says so where its bare id could be another harness's too.
        let launchModel = chosenModel.isEmpty ? nil : NewThreadReadiness.launchModel(chosenModel, listing: listing)
        if pickedMac(vm) == nil { LastNewThreadModel.record(chosenModel, host: place.host) }
        let preference = thinkingLevel(vm)
        let level: ThinkingLevel? = if let listing { listing.launchThinking(preference, model: chosenModel) } else { preference }
        // Explicit user thinking choices are always marked picked; defaults are fitted by the host.
        let thinkingPicked = edited.thinking
        let tier = place.host == nil || vm.remoteHosts.allConnections.first(where: { $0.id == place.host })?.supportsCreateAgentServiceTier == true
            ? serviceTier : nil
        let useWorktree = worktree && offersWorktree(vm) && !asOrchestrator
        let images = attachments.images
        // Where the thread goes when Fleet is on: another Mac, with the words and nothing else. The local host confirms the Mac at send.
        let picker = place.host == nil ? fleetPicker(vm) : .empty
        let held = place.host == nil && limitHolds(vm)
        let submittedAttachments = attachments
        // The draft clears once: as the thread shows on This Mac, else when it started.
        var cleared = false
        func clearSent() {
            guard !cleared else { return }
            cleared = true
            generatedBranchMemo = nil
            attemptIDs.opened()
            if prompt == submittedPrompt { prompt = "" }
            // A sent harness choice is now a per-host preference, not an edit to the next draft.
            // Revalidate it on opening in case the harness has since been turned off.
            if model == chosenModel, self.place == place, listing?.newThreadModels != nil { edited.model = false }
            for id in submittedImages { attachments.remove(id) }
            let sent = Set(submittedReferences.map(\.id))
            references.removeAll { sent.contains($0.id) }
            if worktree == submittedWorktree { useProjectDefaults(vm) }
            if worktreeBase == submittedBase { worktreeBase = nil }
            if worktreeBranch == submittedBranch { worktreeBranch = nil }
        }
        // Send takes another draft once the thread shows, and this send's end leaves it alone.
        var released = false
        // The thread on another Mac (or this Mac) that showed before its host answered: the page comes back if it fails after.
        var remoteRef: RemoteAgentRef?
        var localThreadID: AgentID?
        let remoteShown: @MainActor (RemoteAgentRef) -> Void = { shownRef in
            remoteRef = shownRef
            vm.heldRemoteSelections.insert(shownRef.agentID)
            clearSent()
            released = true
            self.starting = false
        }
        starting = true
        error = nil
        Task {
            defer {
                if !released { starting = false }
                if let remoteRef { vm.heldRemoteSelections.remove(remoteRef.agentID) }
            }
            do {
                if picker.dispatches || held, let spaceID = place.space {
                    let named: String? = if case .mac(let id)? = wherePick { id.uuidString } else { nil }
                    // Where the form would have started it here: a new worktree from a base, a new worktree on a branch, or the checkout.
                    let start = await fleetStart(vm, spaceID: spaceID, worktree: useWorktree, base: submittedBase, branch: submittedBranch)
                    // Its design pieces go by name: the Mac that runs it sends them from its own copy of each design, as it is then.
                    let user = FleetUserThread(spaceID: spaceID, task: text, host: named, model: chosenModel.isEmpty ? nil : chosenModel,
                                               thinking: level?.rawValue, start: start,
                                               designReferences: submittedReferences.map(\.reference.unpinned.string))
                    if let record = try await vm.fleet.sendThread(user) {
                        if prompt == submittedPrompt { prompt = "" }
                        let sent = Set(submittedReferences.map(\.id))
                        references.removeAll { sent.contains($0.id) }
                        // It opens as it shows on that Mac, as a thread started here opens as it shows.
                        vm.openWhenShown(sent: record.id)
                        return
                    }
                    // The host kept it on this Mac (it had the room, and no limit holds it): it starts here as it always did.
                }
                if let host = place.host, place.space == nil {
                    // The host makes the thread's folder as it starts it (`createAgentNoSpaceCapability`).
                    let attempt = creationAttempt(host: host, spaceID: SpaceID(rawValue: ""), cwd: nil, model: launchModel,
                                                  thinking: level, prompt: text, worktree: false, images: images, tier: tier,
                                                  thinkingPicked: thinkingPicked, generateBranch: NewThreadRules.generatedBranch)
                    try await vm.createRemoteAgent(
                        hostID: host, spaceID: SpaceID(rawValue: ""), cwd: nil, model: launchModel,
                        thinking: level, initialPrompt: text, initialImages: images, serviceTier: tier, thinkingPicked: thinkingPicked,
                        agentID: attempt.id, shown: remoteShown)
                } else if let host = place.host {
                    guard let space = vm.remoteHosts.allConnections.first(where: { $0.id == host })?.state.spaces
                        .first(where: { $0.id == place.space }) else { throw AgentStartFailure(message: "That space is gone.") }
                    // The host resolves the new worktree's base itself, with its own fetch setting, as it makes the checkout: asking
                    // for it first cost a round trip and a second fetch before the thread could start.
                    let attempt = creationAttempt(host: host, spaceID: space.id, cwd: space.path, model: launchModel,
                                                  thinking: level, prompt: text, worktree: useWorktree, images: images, tier: tier,
                                                  thinkingPicked: thinkingPicked, generateBranch: NewThreadRules.generatedBranch)
                    try await vm.createRemoteAgent(
                        hostID: host, spaceID: space.id, cwd: space.path, model: launchModel,
                        thinking: level, initialPrompt: text,
                        worktreeBranch: attempt.branch, initialImages: images, serviceTier: tier,
                        thinkingPicked: thinkingPicked, agentID: attempt.id, shown: remoteShown)
                } else {
                    let spaceID: SpaceID
                    let directory: String
                    if place.space == nil {
                        // The background host makes the thread's folder as it starts it.
                        (spaceID, directory) = (SpaceID(rawValue: ""), "")
                    } else if let space = vm.state.spaces.first(where: { $0.id == place.space }) {
                        spaceID = space.id
                        directory = space.path
                    } else {
                        throw AgentStartFailure(message: "That space is gone.")
                    }
                    // Design pieces go in the message the thread starts with, which the host sends once
                    // pi serves (`deliverOpeningDesignReferences`); the prompt waits for it, with the images.
                    let withPieces = !submittedReferences.isEmpty
                    let attempt = creationAttempt(host: Self.localAttemptHost, spaceID: spaceID, cwd: directory, model: launchModel,
                                                  thinking: level, prompt: text, worktree: useWorktree,
                                                  selectedBranch: submittedBranch, worktreeBase: submittedBase,
                                                  references: submittedReferences, orchestrator: asOrchestrator,
                                                  images: images, tier: tier, thinkingPicked: thinkingPicked,
                                                  generateBranch: GitWorktree.generatedBranch)
                    localThreadID = attempt.id
                    var config = NewAgentConfig(spaceID: spaceID, workingDirectory: directory,
                                                model: launchModel, thinking: level,
                                                initialPrompt: withPieces ? nil : text)
                    config.reservedAgentID = attempt.id
                    config.requestedThinking = thinkingPicked ? level : nil
                    if withPieces {
                        config.openingReferencesPending = true
                        config.initialName = NewAgentConfig.provisionalName(for: text.isEmpty ? Self.pieceName(submittedReferences) : text)
                    } else {
                        config.initialImages = images
                    }
                    config.serviceTier = tier
                    config.orchestrator = asOrchestrator
                    if useWorktree {
                        // The host makes the checkout (a fetch, then git worktree add) once the thread shows.
                        config.worktreeBranchExists = attempt.branchExists
                        config.worktreeBranch = attempt.branch
                        config.worktreeBase = submittedBase
                    }
                    // The page goes as the thread shows, before its checkout and pi are ready: the draft clears then.
                    let agentID = try await vm.startAgent(config, focusWindow: false) {
                        clearSent()
                        released = true
                        self.starting = false
                    }
                    if withPieces { vm.deliverOpeningDesignReferences(submittedReferences, text: text, attachments: submittedAttachments, to: agentID) }
                }
                clearSent()
            } catch {
                if case RemoteHostClientError.rejected(_, let message) = error { self.error = message }
                else { self.error = (error as? LocalizedError)?.errorDescription ?? "\(error)" }
                // The thread showed, then failed to start (its checkout couldn't be made) and went: the draft comes back
                // unless another was started, and so does the page, unless the person went elsewhere.
                guard cleared else {
                    // It was turned down on what the host knows now: the list here may be older, and its card says how to fix it.
                    await refreshModels(vm)
                    return
                }
                if prompt.isEmpty, attachments.isEmpty, references.isEmpty {
                    (prompt, attachments, references) = (submittedPrompt, submittedAttachments, submittedReferences)
                    (worktree, worktreeBase, worktreeBranch) = (submittedWorktree, submittedBase, submittedBranch)
                }
                if let shownThread: SidebarRowID = remoteRef.map({ .remote($0) }) ?? localThreadID.map({ .local($0) }),
                   vm.selectionHistory.last == shownThread, vm.destination == nil { vm.openNewThread() }
            }
        }
    }
}

/// A new worktree's branch picked in the ⚙ popover: one that exists (local, or "origin/x"), or a
/// new one by name.
enum NewThreadBranch: Equatable, Sendable {
    case existing(String)
    case named(String)

    /// The Branch row's value: "new from main" stands for nil.
    var title: String {
        switch self {
        case .existing(let name): name
        case .named(let name): "new: \(name)"
        }
    }
}
