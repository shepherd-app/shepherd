import Foundation
import ShepherdSessions
import ShepherdTestKit
import Testing
@testable import ShepherdApp

/// The Mac's app and its host each mark a lapsed sign-in for themselves, over one pi home: a mark lasts only as long as the
/// credential it was raised for.
@MainActor
struct PiAuthExpiryTests {
    @Test func aMarkGoesWhenItsCredentialIsReplacedInTheHome() async throws {
        let dir = try makeScratchDirectory("expiry")
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = dir.appendingPathComponent("pi", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let auth = home.appendingPathComponent("auth.json")
        func write(_ anthropic: String, _ codex: String) throws {
            try Data(#"{"anthropic":{"refresh":"\#(anthropic)"},"openai-codex":{"refresh":"\#(codex)"}}"#.utf8).write(to: auth)
        }
        try write("first", "same")
        let store = PiAuthStore(pi: PiSetup(engine: PiSetup.app.engine, home: home, userHome: dir.path))
        store.noteTurnError("OAuth refresh failed for anthropic")
        store.noteTurnError("OAuth refresh failed for openai-codex")
        await store.forgetReplacedCredentials()
        #expect(store.expired == ["anthropic", "openai-codex"], "nothing changed")

        try write("second", "same")
        await store.forgetReplacedCredentials()
        #expect(store.expired == ["openai-codex"])
    }
}
