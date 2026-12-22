import Foundation
import ShepherdCore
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
        relaunched.note("b", draft: String(repeating: "x", count: ComposerDrafts.maxLength + 1))
        relaunched.flush()
        #expect(defaults.object(forKey: ComposerDrafts.key) == nil, "a sent draft and a document-sized one are not kept")
    }

    @Test func aDocumentSizedDraftIsDroppedWhenWrittenAndNeverRestored() {
        let drafts = ComposerDrafts(defaults: defaults)
        drafts.note("short", draft: "Another agent's words")
        drafts.note("replaced", draft: "Saved earlier")
        drafts.flush()

        let document = String(repeating: "x", count: ComposerDrafts.maxLength + 1)
        drafts.note("long", draft: document)
        drafts.note("replaced", draft: document)
        #expect(drafts.restore("long") == nil, "an over-length draft is not handed back before its write either")
        #expect(drafts.restore("replaced") == nil)
        #expect(drafts.restore("short") == "Another agent's words")

        drafts.flush()
        #expect(defaults.dictionary(forKey: ComposerDrafts.key) as? [String: String] == ["short": "Another agent's words"])
        #expect(ComposerDrafts(defaults: defaults).restore("long") == nil)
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
    @Test(.timingSensitive) func notingADraftOnEveryKeystrokeCountsNothing() {
        let drafts = ComposerDrafts(defaults: defaults)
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
        drafts.flush()
        #expect(defaults.object(forKey: ComposerDrafts.key) == nil, "the document-sized draft is dropped when written")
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
