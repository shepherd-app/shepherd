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

    @Test func oneRowSaysTheVersionAndTheSignInAndSigningOutAndKeysAreNotTaken() async throws {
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

        let runs = RemoteSignIns()
        for action in [HarnessAccountAction.signOut, .saveKey("fixture")] {
            await #expect(throws: RemoteCreateAgentError.self) { try await store.perform(action, provider: "google", runs: runs) }
        }
        guard case .providers(let checked) = try await store.perform(.check, provider: "google", runs: runs) else {
            Issue.record("Expected the row")
            return
        }
        #expect(checked.first?.auth == .signedIn && changes == 2)
        #expect(stub.launches().allSatisfy { $0.argv == ["--version"] || $0.argv == ["login", "--status"] })
    }

    @Test func theRowAnswersAtOnceAndTheLimitsFollow() async throws {
        let root = try makeScratchDirectory("agy-account-limits")
        defer { try? FileManager.default.removeItem(at: root) }
        let answer = #"{"groups":[{"name":"Gemini models","buckets":[{"name":"Weekly Limit","remaining_fraction":0.25}]}]}"#
        let stub = try StubAgy(installedIn: root, acp: ["usage": answer])
        let discovery = AntigravityDiscovery(runtimes: HarnessRuntimeStore(root: root),
                                             loginPath: { ProcessInfo.processInfo.environment["PATH"] }, verify: { _ in })
        let store = AntigravityAccountStore(account: AntigravityAccount(
            discovery: discovery, catalog: AntigravityModelCache(), usage: AntigravityUsage(home: root.appendingPathComponent("home"))))
        var accounts = 0, limits = 0
        store.didChange = { accounts += 1 }
        store.usageDidChange = { limits += 1 }

        #expect(await store.inventory().first?.usage == nil)
        try await eventuallyOnMain("limits heard") { limits == 1 }
        #expect(await store.inventory().first?.usage == [HostUsageWindow(name: "Weekly Limit", usedPercent: 75)])
        #expect(accounts == 0, "limits are no change of account")
        #expect(stub.launches().filter { $0.argv == ["usage", "--json"] }.count == 1)
    }

    private func start(_ action: HarnessAccountAction, _ store: AntigravityAccountStore, _ runs: RemoteSignIns) async throws -> UUID {
        guard case .signIn(let started) = try await store.perform(action, provider: "google", runs: runs) else {
            throw RemoteCreateAgentError("no sign-in started")
        }
        #expect(started.phase == .starting && started.name == "Google")
        return started.id
    }

    private func reaches(_ phase: HostSignInProgress.Phase, _ id: UUID, _ runs: RemoteSignIns) async throws -> HostSignInProgress {
        let deadline = ContinuousClock.now + defaultWaitTimeout
        while true {
            let progress = try await runs.act(id, .poll)
            if progress.phase == phase { return progress }
            guard progress.phase == .starting || progress.phase == .waiting, ContinuousClock.now < deadline else {
                throw RemoteCreateAgentError("the sign-in was \(progress.phase), not \(phase)")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// On this Mac agy opens the browser and hears from it: Shepherd only waits, and the row follows by itself.
    @Test func theBrowserSignInEndsWhenAgySaysItIsSignedIn() async throws {
        let root = try makeScratchDirectory("agy-browser")
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = try StubAgy(installedIn: root, signedIn: false)
        let store = store(root), runs = RemoteSignIns()
        var changes = 0
        store.didChange = { changes += 1 }
        let id = try await start(.signInInBrowser, store, runs)
        let waiting = try await reaches(.waiting, id, runs)
        #expect(waiting.authorizationURL?.hasPrefix("https://accounts.google.com/") == true && waiting.prompt == nil && !waiting.wantsCode)
        try stub.script(signedIn: true)
        _ = try await reaches(.done, id, runs)
        #expect(changes == 1)
        #expect(await store.inventory().first?.auth == .signedIn)
        let launch = try #require(stub.launches().first { $0.argv == ["login"] })
        #expect(launch.env.contains("AGY_CLI_DISABLE_AUTO_UPDATE") && !launch.env.contains { $0.hasSuffix("API_KEY") || $0.hasPrefix("SHEPHERD_") })
    }

    /// A phone's browser can't answer the host's loopback: it brings back the code Google's page shows.
    @Test func aCodeFromAnotherDeviceSignsInAndAWrongOneFails() async throws {
        let root = try makeScratchDirectory("agy-code")
        defer { try? FileManager.default.removeItem(at: root) }
        let stub = try StubAgy(installedIn: root, signedIn: false)
        let store = store(root), runs = RemoteSignIns()
        for (code, end) in [("wrong-code", HostSignInProgress.Phase.failed), ("good-code", .done)] {
            let id = try await start(.signIn, store, runs)
            let prompt = try #require(try await reaches(.waiting, id, runs).prompt)
            #expect(prompt.kind == .manualCode)
            await #expect(throws: RemoteCreateAgentError.self) { try await runs.act(id, .complete("two words", promptID: prompt.id)) }
            let sent = try await runs.act(id, .complete(" \(code)\n", promptID: prompt.id))
            #expect(sent.prompt == nil && sent.message == "Antigravity is confirming the sign-in.")
            let ended = try await reaches(end, id, runs)
            #expect(ended.message == (end == .failed ? "Google sign-in didn’t finish. Try signing in again." : nil))
        }
        #expect(stub.launches().filter { $0.argv == ["login", "--no-browser"] }.count == 2)
    }

    @Test func aCancelledSignInStopsAgyAndAnotherCanStart() async throws {
        let root = try makeScratchDirectory("agy-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try StubAgy(installedIn: root, signedIn: false)
        let store = store(root), runs = RemoteSignIns()
        let first = try await start(.signInInBrowser, store, runs)
        _ = try await reaches(.waiting, first, runs)
        #expect(try await runs.act(first, .cancel).phase == .failed)
        // It waits for the first agy to end, as "Use a code instead" does.
        let second = try await start(.signIn, store, runs)
        #expect(try await reaches(.waiting, second, runs).prompt != nil)
        // Nor does one whose client went away keep the next from starting.
        let third = try await start(.signInInBrowser, store, runs)
        #expect(try await reaches(.waiting, third, runs).prompt == nil)
        _ = try await runs.act(third, .cancel)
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
