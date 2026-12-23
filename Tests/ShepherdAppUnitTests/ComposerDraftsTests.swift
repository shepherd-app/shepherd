import Foundation
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// Unsent composer drafts survive a relaunch: written to defaults a moment after typing stops,
/// restored into the agent's store when it is next made, and dropped once sent.
@Suite("Composer drafts")
@MainActor
struct ComposerDraftsTests {
    let defaults = Fixture.defaults()

    @Test func aDraftIsKeptPerAgentAndDroppedWhenEmptied() {
        let drafts = ComposerDrafts(defaults: defaults)
        drafts.note("a", draft: "Half a thought")
        drafts.note("b", draft: "Another")
        drafts.flush()
        #expect(defaults.dictionary(forKey: ComposerDrafts.key) as? [String: String] == ["a": "Half a thought", "b": "Another"])

        let relaunched = ComposerDrafts(defaults: defaults)
        #expect(relaunched.restore("a") == "Half a thought")
        relaunched.note("a", draft: "")
        relaunched.note("b", draft: "")
        relaunched.flush()
        #expect(defaults.object(forKey: ComposerDrafts.key) == nil, "sent drafts are not kept")
    }

    private static let document = String(repeating: "x", count: ComposerDrafts.maxLength + 1)

    private func saved() -> [String: String]? { defaults.dictionary(forKey: ComposerDrafts.key) as? [String: String] }

    @Test func aDocumentSizedDraftIsKeptInItsFileNotInDefaults() throws {
        let file = try makeScratchDirectory("drafts").appendingPathComponent("long-drafts.json")
        let drafts = ComposerDrafts(defaults: defaults, longFile: file)
        drafts.note("short", draft: "Another agent's words")
        drafts.note("replaced", draft: "Saved earlier")
        drafts.flushAndWait()
        #expect(!FileManager.default.fileExists(atPath: file.path))

        drafts.note("long", draft: Self.document)
        drafts.note("replaced", draft: Self.document)
        #expect(drafts.restore("long") == Self.document)
        drafts.flushAndWait()
        #expect(saved() == ["short": "Another agent's words"])
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)

        let relaunched = ComposerDrafts(defaults: defaults, longFile: file)
        #expect(relaunched.restore("long") == Self.document)
        #expect(relaunched.restore("replaced") == Self.document, "not lost, and not the earlier version")

        // Sent, and shortened below the limit: neither stays in the file.
        relaunched.note("long", draft: "")
        relaunched.note("replaced", draft: "Short again")
        relaunched.flushAndWait()
        #expect(saved() == ["short": "Another agent's words", "replaced": "Short again"])
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(ComposerDrafts(defaults: defaults, longFile: file).restore("long") == nil)
    }

    @Test func aLongDraftThatCannotBeFiledKeepsItsEarlierVersion() throws {
        // A file where the folder should be: nothing can be written under it.
        let blocked = try makeScratchDirectory("drafts").appendingPathComponent("blocked")
        try Data().write(to: blocked)
        let drafts = ComposerDrafts(defaults: defaults, longFile: blocked.appendingPathComponent("long-drafts.json"))
        drafts.note("a", draft: "Saved earlier")
        drafts.flushAndWait()
        drafts.note("a", draft: Self.document)
        drafts.flushAndWait()
        #expect(saved() == ["a": "Saved earlier"])
        #expect(drafts.restore("a") == Self.document)
    }

    @Test func aDraftIsCountedInCharactersNotBytes() {
        let drafts = ComposerDrafts(defaults: defaults)
        // Two bytes each: 128 KB, but exactly the limit in Characters.
        let atLimit = String(repeating: "é", count: ComposerDrafts.maxLength)
        drafts.note("limit", draft: atLimit)
        drafts.note("over", draft: atLimit + "é")
        // Typed past the limit and back under it before the write: the short words are the draft.
        drafts.note("trimmed", draft: atLimit + "é")
        drafts.note("trimmed", draft: "Trimmed")
        drafts.flush()
        #expect(defaults.dictionary(forKey: ComposerDrafts.key) as? [String: String] == ["limit": atLimit, "trimmed": "Trimmed"])
    }

    /// Typing notes the draft on every key, so noting costs nothing in its length: the check
    /// belongs to the write, which a pause (not a key) brings. Asserted as scaling, not a wall-clock
    /// budget: a draft 100 times longer must not make a note meaningfully slower.
    @Test(.timingSensitive) func notingADraftOnEveryKeystrokeCountsNothing() throws {
        let file = try makeScratchDirectory("drafts").appendingPathComponent("long-drafts.json")
        let drafts = ComposerDrafts(defaults: defaults, longFile: file)
        func best(characters: Int) -> Duration {
            let draft = String(repeating: "é", count: characters)
            return (0..<5).map { _ in
                ContinuousClock().measure { for _ in 0..<200 { drafts.note("agent", draft: draft) } }
            }.min() ?? .zero
        }
        let short = best(characters: 5_000)
        let long = best(characters: 500_000)
        // Counting Characters scales ~100x; a note that only stores the string stays level.
        #expect(long < short * 10 + .milliseconds(1), "200 keystrokes noted in \(long) on a long draft vs \(short) on a short one")
        drafts.flushAndWait()
        #expect(defaults.object(forKey: ComposerDrafts.key) == nil, "the document-sized draft goes to its file")
    }

    @Test func aStoreRestoresItsAgentsDraftAndNotesWhatIsTyped() async throws {
        let id = AgentID()
        let kept = ComposerDrafts(defaults: defaults)
        kept.note(id.rawValue, draft: "Before the quit")
        kept.flush()

        let stores = NativeThreadStores<AgentID>()
        stores.drafts = ComposerDrafts(defaults: defaults)
        let store = stores.store(for: id)
        #expect(store.draft == "Before the quit")

        store.draft = "Before the quit, and after"
        // The change is noted on the main actor after the store's willSet; the write itself waits for the pause.
        try await eventuallyOnMain("the typed words are noted") { stores.drafts?.restore(id.rawValue) == store.draft }
        #expect(stores.drafts?.restore(id.rawValue) == "Before the quit, and after")
        stores.drafts?.flush()
        #expect(ComposerDrafts(defaults: defaults).restore(id.rawValue) == "Before the quit, and after")

        // A key with no string identity keeps nothing and asks for nothing.
        let remote = NativeThreadStores<Int>()
        remote.drafts = ComposerDrafts(defaults: defaults)
        #expect(remote.store(for: 7).draft.isEmpty)
    }

    enum Held: String, CaseIterable, Sendable {
        case image, file, reference
    }

    private static func attach(_ held: Held, to store: NativeThreadStore, input: ThreadInput) throws {
        switch held {
        case .image: input.attachments.add([ComposerAttachmentsTests.image("shot.png")])
        case .file: store.attach(files: [NativeAttachedFile(name: "notes.txt", path: "/acme-web/notes.txt")])
        case .reference:
            let reference = try #require(DesignReference(designID: DesignID()))
            #expect(store.attach(reference: NativeAttachedReference(reference: reference, label: "Checkout")))
        }
    }

    private static func detach(from store: NativeThreadStore, input: ThreadInput) {
        input.attachments.removeAll()
        for file in store.attachedFiles { store.detachFile(file.id) }
        for reference in store.attachedReferences { store.detachReference(reference.id) }
    }

    /// Attachments are not kept across launches, so a restored draft says they are gone.
    @Test(arguments: Held.allCases)
    func aDraftThatHadAttachmentsSaysTheyAreGone(_ held: Held) async throws {
        let id = AgentID()
        let first = app()
        let store = first.local.store(for: id)
        store.draft = "Fix the layout in this"
        try Self.attach(held, to: store, input: first.local.input(for: id))
        try await eventuallyOnMain("both are noted") {
            first.drafts.restore(id.rawValue) != nil && first.drafts.hadAttachments(id.rawValue)
        }
        first.drafts.flush()

        // Still said after a second relaunch with nothing done about it.
        for _ in 0..<2 {
            let next = app()
            #expect(next.local.store(for: id).draft == "Fix the layout in this")
            #expect(next.local.input(for: id).attachments.error == ComposerAttachments.unsavedMessage)
            next.drafts.flush()
        }

        // Attached again: the line goes in the same run, though a file or a design piece never touches the images.
        let last = app()
        let again = last.local.store(for: id)
        let input = last.local.input(for: id)
        #expect(input.attachments.error == ComposerAttachments.unsavedMessage)
        try Self.attach(held, to: again, input: input)
        try await eventuallyOnMain("the line to go") { input.attachments.error == nil }
        #expect(again.draft == "Fix the layout in this")
    }

    /// Only the relaunch's own line goes with the draft; another refusal stays as it did.
    @Test func emptyingTheDraftKeepsAnotherRefusal() async throws {
        let id = AgentID()
        let run = app()
        let store = run.local.store(for: id)
        let input = run.local.input(for: id)
        store.draft = "Words"
        run.newThread.prompt = "Words"
        try await eventuallyOnMain("the words are noted") {
            run.drafts.restore(id.rawValue) == "Words" && run.drafts.restore(NewThreadState.draftID) == "Words"
        }
        input.attachments.add([("notes.txt", nil)])
        run.newThread.attachments.add([("notes.txt", nil)])
        store.draft = ""
        run.newThread.prompt = ""
        try await eventuallyOnMain("the emptied drafts are noted") {
            run.drafts.restore(id.rawValue) == nil && run.drafts.restore(NewThreadState.draftID) == nil
        }
        #expect(input.attachments.error == "notes.txt is not an image Shepherd can attach.")
        #expect(run.newThread.attachments.error == "notes.txt is not an image Shepherd can attach.")
    }

    enum Ending: String, CaseIterable, Sendable {
        case neverAttached, removed, sent, emptiedAfterRelaunch
    }

    @Test(arguments: Ending.allCases)
    func aDraftWithNothingToMissSaysNothing(_ ending: Ending) async throws {
        let id = AgentID()
        let first = app()
        let store = first.local.store(for: id)
        let input = first.local.input(for: id)
        store.draft = "Words"
        try await eventuallyOnMain("the words are noted") { first.drafts.restore(id.rawValue) == "Words" }
        if ending != .neverAttached {
            try Self.attach(.image, to: store, input: input)
            try await eventuallyOnMain("the image is noted") { first.drafts.hadAttachments(id.rawValue) }
        }
        if ending == .removed || ending == .sent {
            if ending == .sent { store.draft = "" }
            Self.detach(from: store, input: input)
            try await eventuallyOnMain("nothing is held") { !first.drafts.hadAttachments(id.rawValue) }
        }
        first.drafts.flush()
        if ending == .emptiedAfterRelaunch {
            let between = app()
            let store = between.local.store(for: id)
            let input = between.local.input(for: id)
            #expect(input.attachments.error == ComposerAttachments.unsavedMessage)
            store.draft = ""
            try await eventuallyOnMain("nothing is held") { !between.drafts.hadAttachments(id.rawValue) }
            #expect(input.attachments.error == nil, "the line goes with the draft it is about")
            between.drafts.flush()
        }

        let next = app()
        _ = next.local.store(for: id)
        #expect(next.local.input(for: id).attachments.error == nil)
    }

    @Test func theNewThreadPageSaysItsAttachmentsAreGone() async throws {
        let first = app()
        first.newThread.prompt = "Match this"
        first.newThread.attachments.add([ComposerAttachmentsTests.image("shot.png")])
        try await eventuallyOnMain("both are noted") {
            first.drafts.restore(NewThreadState.draftID) != nil && first.drafts.hadAttachments(NewThreadState.draftID)
        }
        first.drafts.flush()

        let second = app()
        #expect(second.newThread.attachments.error == ComposerAttachments.unsavedMessage)
        // Emptying the page leaves nothing to miss them.
        second.newThread.prompt = ""
        try await eventuallyOnMain("nothing is held") { !second.drafts.hadAttachments(NewThreadState.draftID) }
        #expect(second.newThread.attachments.error == nil, "the line goes with the prompt it is about")

        // Attached and removed again before the relaunch.
        second.newThread.prompt = "Another"
        second.newThread.attachments.add([ComposerAttachmentsTests.image("again.png")])
        try await eventuallyOnMain("the image is noted") { second.drafts.hadAttachments(NewThreadState.draftID) }
        for image in second.newThread.attachments.ids { second.newThread.attachments.remove(image) }
        try await eventuallyOnMain("nothing is held") { !second.drafts.hadAttachments(NewThreadState.draftID) }
        second.drafts.flush()
        #expect(app().newThread.attachments.error == nil)
    }

    /// iPhone's and iPad's New thread form keeps its prompt under its own key.
    @Test func thePhonesNewThreadPromptIsKeptUntilEmptied() {
        NativeDraftKey.saveNewThreadPrompt("Typed on the phone", in: defaults)
        #expect(NativeDraftKey.newThreadPrompt(in: defaults) == "Typed on the phone")
        NativeDraftKey.saveNewThreadPrompt("", in: defaults)
        #expect(NativeDraftKey.newThreadPrompt(in: defaults).isEmpty)
    }

    /// The app's three places for typing, wired as the view model wires them.
    private func app() -> (drafts: ComposerDrafts, local: NativeThreadStores<AgentID>, remote: NativeThreadStores<RemoteAgentRef>, newThread: NewThreadState) {
        let drafts = ComposerDrafts(defaults: defaults)
        let local = NativeThreadStores<AgentID>()
        let remote = NativeThreadStores<RemoteAgentRef>()
        let newThread = NewThreadState()
        drafts.keep(local: local, remote: remote, newThread: newThread)
        return (drafts, local, remote, newThread)
    }

    @Test func aPairedMacsDraftAndCapturedSendSurviveARelaunch() async throws {
        let ref = RemoteAgentRef(hostID: UUID(), agentID: AgentID())
        let local = AgentID()
        let first = app()

        let sending = first.remote.store(for: ref)
        let admit = try #require(sending.captureAdmission)
        let submission = NativeThreadSubmission(id: UUID(), typed: "Sent over a slow link", files: [], references: [], elements: [],
                                                images: [], delivery: .followUp, state: .sending)
        #expect(admit(submission))
        sending.draft = "Typed since"
        first.local.store(for: local).draft = "On this Mac"
        let remoteID = "\(ref.hostID.uuidString)/\(ref.agentID.rawValue)"
        try await eventuallyOnMain("both drafts are noted") {
            first.drafts.restore(local.rawValue) == "On this Mac" && first.drafts.restore(remoteID) == "Typed since"
        }
        first.drafts.flush()

        let second = app()
        let restored = second.remote.store(for: ref)
        #expect(restored.draft == "Typed since")
        #expect(restored.recoverySnapshot.map(\.typed) == ["Sent over a slow link"])
        #expect(second.local.store(for: local).draft == "On this Mac", "one set's write keeps the other's words")
    }

    @Test func theNewThreadPromptSurvivesARelaunchUntilItIsCleared() async throws {
        let first = app()
        first.newThread.prompt = "A long opening prompt"
        try await eventuallyOnMain("the prompt is noted") { first.drafts.restore(NewThreadState.draftID) == "A long opening prompt" }
        first.drafts.flush()

        let second = app()
        #expect(second.newThread.prompt == "A long opening prompt")
        // A send clears the prompt; the next launch starts empty.
        second.newThread.prompt = ""
        try await eventuallyOnMain("the cleared prompt is noted") { second.drafts.restore(NewThreadState.draftID) == nil }
        second.drafts.flush()
        #expect(app().newThread.prompt.isEmpty)
    }
}
