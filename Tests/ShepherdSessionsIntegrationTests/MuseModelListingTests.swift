import Foundation
import os
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing

/// Asking Muse Code for its models, of a script that answers as Muse does.
@Suite("Muse Code's model list", .integrationTimeLimit)
struct MuseModelListingTests {
    /// A stand-in installed as Muse. `account` holds what it says of the sign-in; `models` holds the ids it lists, and
    /// `newer`, where there is one, what it lists when asked again, and `stderr`, what it logs before listing. It refuses the
    /// flag that stops Muse saving its list.
    private struct StubMuse {
        let dir: URL
        let binary: URL
        let home: URL

        init() throws {
            dir = try makeScratchDirectory("muse-models")
            home = dir.appendingPathComponent("muse")
            let version = dir.appendingPathComponent("harnesses/muse/versions/1.0.0-R100.1/Helpers")
            try FileManager.default.createDirectory(at: version, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data(#"{"active":"1.0.0-R100.1"}"#.utf8).write(to: dir.appendingPathComponent("harnesses/muse/current.json"))
            binary = version.appendingPathComponent("muse")
            try #"""
            #!/bin/sh
            case "$*" in *--no-session-log*) exit 9 ;; esac
            case "$*" in *"--contributor-mode off"*) ;; *) exit 8 ;; esac
            here='\#(dir.path)'
            echo run >> "$here/runs"
            reply() { echo "{\"jsonrpc\":\"2.0\",\"id\":$1,\"result\":$2}"; }
            listed() {
              ids=''
              for id in $(cat "$1" 2>/dev/null); do ids="$ids${ids:+,}{\"modelId\":\"$id\"}"; done
              echo "{\"models\":[$ids]}"
            }
            asked=0
            while IFS= read -r line; do
              case "$line" in
                *'"method":"initialize"'*) reply 1 '{"experimentalApi":true}' ;;
                *'"method":"account/read"'*) reply 2 "{\"state\":\"$(cat "$here/account")\"}" ;;
                *'"method":"model/list"'*)
                  asked=$((asked + 1))
                  echo ask >> "$here/asks"
                  cat "$here/stderr" >&2 2>/dev/null
                  if [ $asked -gt 1 ] && [ -f "$here/newer" ]; then reply $((asked + 2)) "$(listed "$here/newer")"
                  else reply $((asked + 2)) "$(listed "$here/models")"; fi ;;
              esac
            done
            """#.write(to: binary, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        }

        func says(account: String) throws { try account.write(to: dir.appendingPathComponent("account"), atomically: true, encoding: .utf8) }
        func lists(_ ids: String, file: String = "models") throws {
            try ids.write(to: dir.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        func logs(_ line: String) throws {
            try (line + "\n").write(to: dir.appendingPathComponent("stderr"), atomically: true, encoding: .utf8)
        }
        func count(_ file: String) -> Int {
            ((try? String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)) ?? "").split(separator: "\n").count
        }

        func catalog(refreshWait: Duration = .milliseconds(100), revised: (@Sendable (ModelListing) -> Void)? = nil) throws -> ModelListing {
            try MuseHarness.catalog(binary: binary, home: home, environment: MuseHarness.environment(home: home, inherited: ["HOME": dir.path]),
                                    refreshWait: refreshWait, revised: revised)
        }

        func offer() -> HarnessOffer {
            let offer = HarnessOffer(pi: PiSetup(engine: .missing(app: dir), home: dir.appendingPathComponent("pi")), retryDelays: [0.05, 0.05, 0.05, 0.05])
            _ = offer.set(["muse": true])
            return offer
        }
    }

    @Test(arguments: ["accountLogin", "envKey", "apiKey"])
    func aSignedInMuseListsItsModels(account: String) throws {
        let muse = try StubMuse()
        try muse.says(account: account)
        try muse.lists("fixture-large")
        #expect(try muse.catalog().models == ["meta/fixture-large"])
    }

    @Test func malformedAccountReplyThenRecovery() throws {
        let muse = try StubMuse()
        let accounts = MuseAccounts(home: muse.home, executable: { muse.binary }, readKey: { nil }, writeKey: { _ in })
        try muse.says(account: "accountLogin")
        #expect(accounts.inventory()[0].auth == .signedIn)
        try muse.says(account: "bad\"json")
        let failed = accounts.inventory()[0]
        #expect(failed.auth == .checkFailed && failed.problem != nil && !failed.isSignedIn)
        try muse.says(account: "loggedOut")
        #expect(accounts.inventory()[0].auth == .notSignedIn)
        try muse.says(account: "accountLogin")
        #expect(accounts.inventory()[0].auth == .signedIn)
    }

    @Test func unreadableAccountCannotExposeASavedCatalog() throws {
        let muse = try StubMuse()
        try muse.says(account: "unknown")
        try muse.lists("saved")
        #expect(throws: MuseHarness.Problem.self) { try muse.catalog() }
        #expect(muse.count("asks") == 0)
        try muse.says(account: "accountLogin")
        #expect(try muse.catalog().models == ["meta/saved"])
    }

    @Test func aSignedOutMuseListsNoneWithoutBeingAskedForThem() throws {
        let muse = try StubMuse()
        try muse.says(account: "loggedOut")
        try muse.lists("saved-from-before")
        #expect(try muse.catalog(revised: { _ in Issue.record("Signed out, there is no newer list") }).models.isEmpty)
        #expect(muse.count("asks") == 0)
        #expect(try muse.catalog().museEmptyReason == .loggedOut)
    }

    @Test func anEmptyListFromASignedInMuseIsAFailureNotASignOut() throws {
        let muse = try StubMuse()
        try muse.says(account: "accountLogin")
        try muse.lists("")
        #expect(throws: MuseHarness.Problem.self) { try muse.catalog() }
        #expect(throws: MuseHarness.Problem.self) { try muse.catalog(revised: { _ in }) }
        let harness = MuseHarness(home: muse.home)
        #expect(harness.listingFailed(CocoaError(.fileReadUnknown)) && harness.retriesFailedListing)
    }

    /// Muse still says it is signed in when Meta refuses the login, even on later runs: only its log tells that apart.
    @Test(arguments: ["accountLogin", "envKey"])
    func aLoginMetaRefusesListsNoneAsSignedOutDoes(account: String) throws {
        let muse = try StubMuse()
        try muse.says(account: account)
        try muse.lists("")
        try muse.logs("tbh serve: startup model-catalog fetch rejected the credential (failed to fetch model catalog: "
                      + "authentication failed) — composing the logged-out fallback")
        let refused = try muse.catalog()
        #expect(refused.models.isEmpty && refused.museEmptyReason == .rejected)
        #expect(try muse.catalog(revised: { _ in Issue.record("There is no newer list") }).models.isEmpty)
    }

    @Test func aFetchThatFailedOtherwiseIsNotASignOut() throws {
        let muse = try StubMuse()
        try muse.says(account: "accountLogin")
        try muse.lists("")
        try muse.logs("tbh serve: startup model-catalog fetch failed (failed to fetch model catalog: API error 500); "
                      + "no cached default — composing the logged-out fallback")
        #expect(throws: MuseHarness.Problem.self) { try muse.catalog() }
    }

    /// Muse answers with its saved list at once and fetches the current one behind it.
    @Test func aNewerListBehindTheSavedOneArrivesAfterTheAnswer() async throws {
        let muse = try StubMuse()
        try muse.says(account: "accountLogin")
        try muse.lists("old")
        try muse.lists("new", file: "newer")
        let newer = OSAllocatedUnfairLock<[String]>(initialState: [])
        #expect(try muse.catalog(revised: { found in newer.withLock { $0 = found.models } }).models == ["meta/old"])
        try await eventually("the newer list arrived") { newer.withLock { $0 } == ["meta/new"] }
    }

    @Test func aListEmptyAtFirstArrivesOnItsOwnAndSignOutTakesItAway() async throws {
        let muse = try StubMuse()
        try muse.says(account: "accountLogin")
        try muse.lists("")
        let harness = MuseHarness(home: muse.home), offer = muse.offer()
        let told = OSAllocatedUnfairLock(initialState: 0)
        offer.modelsChanged = { told.withLock { $0 += 1 } }

        let first = offer.offer(of: harness)
        #expect(first.failed && first.listing.models.isEmpty)
        try muse.lists("fixture-large")
        try await eventually("the host asked again and said so") { told.withLock { $0 } > 0 }
        let found = offer.offer(of: harness)
        #expect(!found.failed && found.listing.models == ["meta/fixture-large"])

        try muse.says(account: "loggedOut")
        offer.invalidate(.muse)
        let gone = offer.offer(of: harness)
        #expect(!gone.failed && gone.listing.models.isEmpty)
    }
}
