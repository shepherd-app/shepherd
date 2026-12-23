import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

/// Several accounts per provider: auth.json holds the active one, switching saves it back first,
/// and rotation on a limit stops once every account has hit one. Every credential is a fake.
@Suite("Saved accounts", .integrationTimeLimit)
struct PiAccountsTests {
    let dir: URL
    let accounts: PiAccounts

    init() throws {
        dir = try makeScratchDirectory("acct")
        accounts = PiAccounts(directory: dir)
    }

    func signIn(_ token: String) throws {
        _ = try PiSettingsFile(url: dir.appendingPathComponent("auth.json")).update { auth in
            auth["anthropic"] = ["type": "oauth", "refresh": token]
            return []
        }
    }

    func activeToken() throws -> String? {
        let data = try Data(contentsOf: dir.appendingPathComponent("auth.json"))
        let auth = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (auth["anthropic"] as? [String: Any])?["refresh"] as? String
    }

    /// Two accounts signed in through Add account, A first.
    func twoAccounts() throws -> (a: String, b: String) {
        try signIn("A1")
        try accounts.beginAdding("anthropic")
        try signIn("B1")
        try accounts.landed("anthropic", adding: true)
        let list = try #require(accounts.lists()["anthropic"])
        return (list.accounts[0].id, list.accounts[1].id)
    }

    @Test("Adding keeps the first account, and switching saves the refreshed token back")
    func switching() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let (a, b) = try twoAccounts()
        #expect(accounts.lists()["anthropic"]?.accounts.map(\.name) == ["Account 1", "Account 2"])
        #expect(accounts.lists()["anthropic"]?.active == b)
        #expect(try activeToken() == "B1")

        // pi rotates B's refresh token while it is active.
        try signIn("B2")
        try accounts.activate("anthropic", a)
        #expect(try activeToken() == "A1")
        try accounts.activate("anthropic", b)
        #expect(try activeToken() == "B2")

        let mode = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(PiAccounts.fileName).path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test("Removing the active account switches to the next; removing the last signs out")
    func removing() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let (a, b) = try twoAccounts()
        try accounts.remove("anthropic", b)
        #expect(try activeToken() == "A1")
        #expect(accounts.lists()["anthropic"]?.active == a)
        try accounts.remove("anthropic", a)
        #expect(try activeToken() == nil)
        #expect(accounts.lists()["anthropic"] == nil)
    }

    @Test("Rotation moves past limited accounts and stops when all have hit a limit")
    func rotation() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let (a, b) = try twoAccounts()
        let now = Date()
        // Off by default.
        #expect(try accounts.rotate("anthropic", now: now) == .unchanged)
        #expect(try activeToken() == "B1")

        try accounts.setRotate("anthropic", true)
        #expect(try accounts.rotate("anthropic", now: now) == .switched(from: "Account 2", to: "Account 1", at: now.timeIntervalSince1970))
        #expect(accounts.lists()["anthropic"]?.active == a)

        // Another agent's error from the old account moments later doesn't switch again.
        #expect(try accounts.rotate("anthropic", now: now.addingTimeInterval(5))
            == .alreadySwitched(at: now.timeIntervalSince1970, to: "Account 1"))
        #expect(accounts.lists()["anthropic"]?.active == a)

        // A hits its limit too: B still sits out, so nothing switches.
        #expect(try accounts.rotate("anthropic", now: now.addingTimeInterval(PiAccounts.grace + 1)) == .unchanged)
        #expect(accounts.lists()["anthropic"]?.active == a)
        #expect(accounts.lists()["anthropic"]?.accounts.allSatisfy { $0.limitedUntil != nil } == true)

        // Once B's cooldown passes, it is back in rotation.
        let later = now.addingTimeInterval(PiAccounts.cooldown + PiAccounts.grace + 2)
        #expect(try accounts.rotate("anthropic", now: later)
            == .switched(from: "Account 1", to: "Account 2", at: later.timeIntervalSince1970))
        #expect(accounts.lists()["anthropic"]?.active == b)
    }

    @Test("Adding an Anthropic account that is already saved leaves one copy once usage names it")
    func sameAnthropicAccountTwice() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let window = [PiUsageWindow(name: "Weekly", usedPercent: 4, resetsAt: nil)]
        let (a, b) = try twoAccounts()
        try accounts.saveUsage("anthropic", a, window, email: "dev@acme.test")
        try accounts.rename("anthropic", a, to: "Work")
        try accounts.saveUsage("anthropic", b, window, email: "other@acme.test")
        #expect(accounts.lists()["anthropic"]?.accounts.count == 2)

        // A signs in again through Add account; its token says nothing about who it is.
        try accounts.beginAdding("anthropic")
        try signIn("A2")
        let again = try #require(try accounts.landed("anthropic", adding: true))
        #expect(accounts.lists()["anthropic"]?.accounts.count == 3)

        // The usage reading names it, and the older copy goes; the new sign-in stays active.
        try accounts.saveUsage("anthropic", nil, window, email: "Dev@acme.test")
        let list = try #require(accounts.lists()["anthropic"])
        #expect(list.accounts.map(\.id) == [b, again])
        #expect(list.active == again)
        #expect(list.activeAccount?.name == "Work")
        #expect(try activeToken() == "A2")
    }

    @Test("Adding an account whose token names one already saved updates that account")
    func sameTokenAccountTwice() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        func token(_ email: String, _ refresh: String) throws {
            let claims = try JSONSerialization.data(withJSONObject: ["email": email])
            let payload = claims.base64EncodedString().replacingOccurrences(of: "=", with: "")
            _ = try PiSettingsFile(url: dir.appendingPathComponent("auth.json")).update { auth in
                auth["anthropic"] = ["type": "oauth", "access": "h.\(payload).s", "refresh": refresh]
                return []
            }
        }
        try token("dev@acme.test", "A1")
        try accounts.beginAdding("anthropic")
        try token("other@acme.test", "B1")
        let b = try #require(try accounts.landed("anthropic", adding: true))
        let a = try #require(accounts.lists()["anthropic"]?.accounts.first?.id)

        try accounts.beginAdding("anthropic")
        try token("dev@acme.test", "A2")
        #expect(try accounts.landed("anthropic", adding: true) == a)
        let list = try #require(accounts.lists()["anthropic"])
        #expect(list.accounts.map(\.id) == [a, b])
        #expect(list.active == a)
        #expect(try activeToken() == "A2")
        try accounts.activate("anthropic", b)
        #expect(try activeToken() == "B1")
    }
}
