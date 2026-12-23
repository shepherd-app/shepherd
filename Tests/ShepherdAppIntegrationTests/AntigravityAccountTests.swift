import Foundation
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions

@Suite("Antigravity account on the host", .mainActorExclusive)
@MainActor
struct AntigravityAccountTests {
    /// Only the scripted stub, which is unsigned: the discovery accepts it in place of Google's signature.
    private func store(_ directory: URL) -> AntigravityAccountStore {
        let discovery = AntigravityDiscovery(runtimes: HarnessRuntimeStore(root: directory),
                                             loginPath: { ProcessInfo.processInfo.environment["PATH"] }, verify: { _ in })
        return AntigravityAccountStore(account: AntigravityAccount(discovery: discovery, catalog: AntigravityModelCache()))
    }

    @Test func oneRowSaysTheVersionAndTheSignInAndOnlyLookingAgainIsTaken() async throws {
        let root = try makeScratchDirectory("agy-account")
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = try StubAgy(installedIn: root, signedIn: false)
        let store = store(root)
        var changes = 0
        store.didChange = { changes += 1 }

        var rows = await store.inventory()
        #expect(rows.map(\.id) == ["google"])
        #expect(rows.first?.name == "Google" && rows.first?.badge == "Subscription")
        #expect(rows.first?.detail == "1.6.2" && rows.first?.auth == .notSignedIn && rows.first?.problem == nil)
        #expect(changes == 0, "a first read changes nothing")

        try stub.script(signedIn: true)
        rows = await store.inventory()
        #expect(rows.first?.auth == .signedIn && changes == 1)
        _ = await store.inventory()
        #expect(changes == 1, "the same answer says nothing, so no client asks again")

        for action in [HarnessAccountAction.signIn, .signOut, .saveKey("fixture")] {
            await #expect(throws: RemoteCreateAgentError.self) { try await store.perform(action, provider: "google") }
        }
        guard case .providers(let checked) = try await store.perform(.check, provider: "google") else {
            Issue.record("Expected the row")
            return
        }
        #expect(checked.first?.auth == .signedIn && changes == 2)
        #expect(stub.launches().allSatisfy { $0.argv == ["--version"] || $0.argv == ["login", "--status"] })
    }

    @Test func anOldAgyGivesItsReasonAndNoVersion() async throws {
        let root = try makeScratchDirectory("agy-old")
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = try StubAgy(installedIn: root, version: "1.4.8")
        let row = await store(root).inventory().first
        #expect(row?.detail == nil)
        #expect(row?.problem == "Antigravity 1.4.8 is too old. Update it to 1.6.1 or later.")
        #expect(stub.launches().map(\.argv) == [["--version"]], "it is never asked about a sign-in")
    }
}
