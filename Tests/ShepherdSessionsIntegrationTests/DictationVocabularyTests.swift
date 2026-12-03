import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Dictation's vocabulary lives on the host: one client replaces it, the host keeps a clean list on disk, and every other
/// client reads the same list; saving the same list again changes nothing.
@Suite("Dictation vocabulary", .integrationTimeLimit)
struct DictationVocabularyTests {
    @Test func oneClientsEditReachesTheOthersAndIsKeptOnDisk() async throws {
        let host = try RemoteHost()
        defer { host.stop() }
        let mac = try await host.typed()
        defer { mac.disconnect() }
        let phone = try await host.typed()
        defer { phone.disconnect() }
        #expect(mac.supports(.dictationVocabulary))

        #expect(try await phone.dictationVocabulary() == DictationVocabulary())
        let saved = try await mac.dictationVocabulary(.setWords([" Shepherd", "webhook_retry", "shepherd", ""]))
        #expect(saved == DictationVocabulary(words: ["Shepherd", "webhook_retry"], revision: 1))
        #expect(try await phone.dictationVocabulary() == saved)
        #expect(host.server.dictationVocabulary.vocabulary() == saved)

        // Kept across a restart of the store: the file is the host's.
        let reread = DictationVocabularyStore(url: host.server.dictationVocabulary.url)
        #expect(reread.vocabulary() == saved)

        // The same list again: nothing changes, the revision stays.
        #expect(try await phone.dictationVocabulary(.setWords(["Shepherd", "webhook_retry"])).revision == 1)
        let edited = try await phone.dictationVocabulary(.setWords(["Shepherd"]))
        #expect(edited == DictationVocabulary(words: ["Shepherd"], revision: 2))
        #expect(try await mac.dictationVocabulary().words == ["Shepherd"])
    }

    @Test func aDamagedFileReadsAsEmptyAndTheNextSaveRepairsIt() async throws {
        let host = try RemoteHost()
        defer { host.stop() }
        let client = try await host.typed()
        defer { client.disconnect() }
        try Data("{truncated".utf8).write(to: host.server.dictationVocabulary.url)
        #expect(try await client.dictationVocabulary() == DictationVocabulary())
        #expect(try await client.dictationVocabulary(.setWords(["pi-engine"])).words == ["pi-engine"])
    }
}
