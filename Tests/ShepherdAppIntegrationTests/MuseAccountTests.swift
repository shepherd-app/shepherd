import Foundation
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

@Suite("Muse Code accounts on the host", .mainActorExclusive)
@MainActor
struct MuseAccountTests {
    // Only a scratch executable and memory-backed credentials. Never invoke Muse or the Keychain.
    // Markers in the scratch home choose the behaviour; `reads`, `logins` and `overlap` record it.
    private func fixture(_ home: URL, limits: MuseAccounts.Limits = .init()) throws -> MuseAccounts {
        let helper = home.appendingPathComponent("muse-fixture")
        let script = #"""
        #!/bin/sh
        set -eu
        test "$1" = serve && test -z "${META_API_KEY+x}" && test "$MUSE_HOME" -ef "$PWD" || exit 1
        read -r request
        case "$request" in *'"experimentalApi":true'*) ;; *) exit 2 ;; esac
        if test -f unsupported; then
            echo '{"jsonrpc":"2.0","id":1,"result":{"experimentalApi":false}}'
            read -r request && touch unexpected
            exit 3
        fi
        if test -f chatty; then
            # Unsolicited chatter shares chunks with replies and the wait: all ignored.
            printf '%s\n%s\n' '{"jsonrpc":"2.0","id":1,"result":{"experimentalApi":true}}' '{"jsonrpc":"2.0","method":"tick","params":[1,2]}'
        else
            echo '{"jsonrpc":"2.0","id":1,"result":{"experimentalApi":true}}'
        fi
        read -r notification
        case "$notification" in *'"initialized"'*) ;; *) exit 4 ;; esac
        read -r request
        case "$request" in *'"account/read"'*) ;; *) exit 5 ;; esac
        mkdir busy 2>/dev/null || touch overlap
        echo read >> reads
        if test -f slow-read; then sleep 0.4; fi
        while test -f hold-read; do sleep 0.02; done
        state=loggedOut
        if test -f signed-in; then state=accountLogin; fi
        if test -f shared-key; then state=apiKey; fi
        rmdir busy 2>/dev/null || true
        save() { mkdir -p config/muse; echo '{"providers":{"meta":{"storage":"file","grant":"'"$$"'","access_token":"fixture-access","refresh_token":"fixture-refresh"}}}' > config/muse/auth.json; touch signed-in; }
        grant='{"jsonrpc":"2.0","method":"account/loginCompleted","params":{"outcome":"granted"}}'
        denial='{"jsonrpc":"2.0","method":"account/loginCompleted","params":{"outcome":"denied"}}'
        if test -f premature && ! test -f signed-in; then
            save
            baseline='{"jsonrpc":"2.0","id":2,"result":{"state":"loggedOut"}}'
            challenge='{"jsonrpc":"2.0","id":3,"result":{"verificationUrl":"https://dev.meta.ai/device","userCode":"ABCD-1234"}}'
            printf '%s\n%s\n%s\n' "$baseline" "$challenge" "$grant"
            exit 0
        fi
        if test -f chatty; then
            printf '%s\n%s\n' '{"jsonrpc":"2.0","id":2,"result":{"credentialRequired":true,"state":"'"$state"'"}}' '{"jsonrpc":"2.0","method":"note","params":{"state":7,"label":false}}'
        elif test -f split-frames; then
            # One reply in two writes: chunk splitting must not fail a legitimate read.
            printf '%s' '{"jsonrpc":"2.0","id":2,"result":{"credentialRequired":true,"sta'
            sleep 0.2
            printf '%s\n' 'te":"'"$state"'"}}'
        elif test -f read-late-conflict || { test -f verify-late-conflict && test -f signed-in; }; then
            # A second, conflicting answer after the first one: never the account's state.
            echo '{"jsonrpc":"2.0","id":2,"result":{"credentialRequired":true,"state":"'"$state"'"}}'
            sleep 0.3
            if test "$state" = accountLogin; then conflict=loggedOut; else conflict=accountLogin; fi
            echo '{"jsonrpc":"2.0","id":2,"result":{"credentialRequired":true,"state":"'"$conflict"'"}}'
        elif test -f read-error-and-result || { test -f verify-error-and-result && test -f signed-in; }; then
            echo '{"jsonrpc":"2.0","id":2,"result":{"credentialRequired":true,"state":"'"$state"'"},"error":{"code":-32000,"message":"fixture"}}'
        elif test -f reply-params; then
            echo '{"jsonrpc":"2.0","id":2,"params":{},"result":{"state":"accountLogin"}}'
        elif test -f reply-method; then
            echo '{"jsonrpc":"2.0","id":2,"method":"account/loginCompleted","result":{"state":"accountLogin"}}'
        elif test -f read-malformed; then
            echo '{"jsonrpc":"2.0","id":2,"result":{"credentialRequired":true,"state":7}}'
        elif test -f read-stateless; then
            echo '{"jsonrpc":"2.0","id":2,"result":{"credentialRequired":true}}'
        else
            echo '{"jsonrpc":"2.0","id":2,"result":{"credentialRequired":true,"state":"'"$state"'"}}'
        fi
        read -r request
        case "$request" in
          *'"account/loginStart"'*'"deviceCode"'*)
            echo '{"jsonrpc":"2.0","id":3,"result":{"verificationUrl":"https://dev.meta.ai/device","userCode":"ABCD-1234"}}'
            echo login >> logins
            if test -f wait; then read -r request; exit 6; fi
            if test -f double || test -f after-eof || test -f buffered || test -f duplicate || test -f escaped || test -f truncated-grant || test -f outcome-wrongtype || test -f completion-noparams || test -f chatty-malformed || test -f dup-method-trailing || test -f dup-method-escaped; then
                save
                if test -f double; then
                    printf '%s\n%s\n' "$grant" "$denial"
                elif test -f after-eof; then
                    printf '%s\n' "$grant"
                    read -r request && exit 8
                    printf '%s\n' "$denial"
                elif test -f buffered; then
                    printf '%s\n%s' "$grant" '{"jsonrpc":"2.0",'
                    # The runner closes stdin to start the settle window.
                    read -r request && exit 8
                    printf '%s\n' '"method":"account/loginCompleted","params":{"outcome":"denied"}}'
                elif test -f duplicate; then
                    printf '%s\n' '{"jsonrpc":"2.0","method":"account/loginCompleted","params":{"outcome":"granted","outcome":"denied"}}'
                elif test -f truncated-grant; then
                    # Announced but never finished: a partial grant confirms nothing.
                    printf '%s' "$grant"
                elif test -f outcome-wrongtype; then
                    printf '%s\n' '{"jsonrpc":"2.0","method":"account/loginCompleted","params":{"outcome":7}}'
                elif test -f completion-noparams; then
                    printf '%s\n' '{"jsonrpc":"2.0","method":"account/loginCompleted"}'
                elif test -f chatty-malformed; then
                    # Even beside a grant, a malformed line confirms nothing.
                    printf '%s\n%s\n' "$grant" '{broken-json'
                elif test -f dup-method-trailing; then
                    # A denial hiding behind a duplicate top-level key is still a conflict.
                    printf '%s\n%s\n' "$grant" '{"jsonrpc":"2.0","method":"tick","method":"account/loginCompleted","params":{"outcome":"denied"}}'
                elif test -f dup-method-escaped; then
                    printf '%s\n%s\n' "$grant" '{"jsonrpc":"2.0","method":"tick","meth\u006fd":"account/loginCompleted","params":{"outcome":"denied"}}'
                else
                    printf '%s\n' '{"jsonrpc":"2.0","method":"account/loginCompleted","params":{"outcome":"granted","out\u0063ome":"denied"}}'
                fi
                exit 0
            fi
            if test -f completion-extra; then
                save
                echo '{"jsonrpc":"2.0","method":"account/loginCompleted","params":{"outcome":"granted"},'"$(cat completion-extra)"'}'
                exit 0
            fi
            if test -f denied; then
                echo '{"jsonrpc":"2.0","method":"account/loginCompleted","params":{"outcome":"denied"}}'
                exit 0
            fi
            mkdir busy 2>/dev/null || touch overlap
            if test -f delay-write || test -f lose-write; then
                # Meta's grant is announced before the login is saved.
                echo '{"jsonrpc":"2.0","method":"account/loginCompleted","params":{"outcome":"granted"}}'
                sleep 0.5
                if test -f delay-write; then save; fi
                # What Muse saved changes without a new Meta login in it.
                if test -f metadata; then echo '{"providers":{"meta":{"storage":"file","grant":"prior","updated":1}}}' > config/muse/auth.json; fi
                if test -f malformed-meta; then echo '{"providers":{"meta":{"unexpected":42}}}' > config/muse/auth.json; fi
                if test -f refreshed; then echo '{"providers":{"meta":{"storage":"file","grant":"prior","access_token":"rotated"}}}' > config/muse/auth.json; fi
                if test -f saved-garbage; then echo 'not json' > config/muse/auth.json; fi
                if test -f saved-removed; then rm -f config/muse/auth.json; fi
                if test -f saved-without-meta; then echo '{"providers":{"other":{"grant":"new"}}}' > config/muse/auth.json; fi
                if test -f saved-other-provider; then
                    echo '{"version":2,"providers":{"other":{"grant":"'"$$"'"},"meta":{"grant":"prior","storage":"file"}}}' > config/muse/auth.json
                fi
                rmdir busy 2>/dev/null || true
                exit 0
            fi
            save
            rmdir busy 2>/dev/null || true
            if test -f chatty; then
                printf '%s\n' '{"jsonrpc":"2.0","method":"waiting","params":{"progress":"half"}}'
                sleep 0.2
                printf '%s\n%s\n' "$grant" '{"jsonrpc":"2.0","method":"note","params":[]}'
            elif test -f split-frames; then
                # One grant in two writes: chunk splitting must not fail a legitimate login.
                printf '%s' '{"jsonrpc":"2.0","method":"account/loginCom'
                sleep 0.2
                printf '%s\n' 'pleted","params":{"outcome":"granted"}}'
            else
                echo '{"jsonrpc":"2.0","method":"account/loginCompleted","params":{"outcome":"granted"}}'
            fi ;;
          *'"account/logout"'*)
            mkdir busy 2>/dev/null || touch overlap
            mv signed-in signed-out
            rmdir busy 2>/dev/null || true
            echo '{"jsonrpc":"2.0","id":3,"result":{"credentialRequired":true,"state":"loggedOut"}}' ;;
          *) exit 7 ;;
        esac
        """#
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
        let memory = InMemorySecretStore()
        return MuseAccounts(home: home, executable: { helper }, readKey: { memory.value(for: "meta-api") }, writeKey: { value in
            if let value { try memory.set(value, for: "meta-api") } else { memory.remove("meta-api") }
        }, limits: limits)
    }

    private func lines(_ name: String, in home: URL) -> Int {
        (try? String(contentsOf: home.appendingPathComponent(name), encoding: .utf8))?.split(separator: "\n").count ?? 0
    }

    private func exists(_ name: String, in home: URL) -> Bool {
        FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path)
    }

    /// Starts a sign-in with `markers` set and returns how it ended.
    private func signIn(_ markers: [String], limits: MuseAccounts.Limits = .init(), savedBefore: String? = nil,
                        completionExtra: String? = nil,
                        check: (URL, MuseAccountStore, HostSignInProgress) async throws -> Void) async throws {
        let home = try makeScratchDirectory("muse-sign-in")
        defer { try? FileManager.default.removeItem(at: home) }
        for marker in markers { try Data().write(to: home.appendingPathComponent(marker)) }
        if let completionExtra {
            try Data(completionExtra.utf8).write(to: home.appendingPathComponent("completion-extra"))
        }
        if let savedBefore {
            try FileManager.default.createDirectory(at: home.appendingPathComponent("config/muse"), withIntermediateDirectories: true)
            try Data(savedBefore.utf8).write(to: home.appendingPathComponent("config/muse/auth.json"))
        }
        let store = MuseAccountStore(accounts: try fixture(home, limits: limits))
        var changes = 0
        store.didChange = { changes += 1 }
        let runs = RemoteSignIns()
        guard case .signIn(let started) = try await store.perform(.signIn, provider: "meta", runs: runs) else {
            Issue.record("Expected a sign-in"); return
        }
        var ended = started
        try await eventuallyAsync("the sign-in to end") {
            ended = try await runs.act(started.id, .poll)
            return ended.phase == .done || ended.phase == .failed
        }
        #expect(!store.pending && changes == 1)
        #expect(ended.authorizationURL == nil && ended.deviceCode == nil)
        #expect(lines("logins", in: home) == 1 && !exists("overlap", in: home))
        try await check(home, store, ended)
    }

    @Test func aLoginSavedAfterTheGrantIsWaitedForAndReadBackBeforeSuccess() async throws {
        try await signIn(["delay-write"]) { home, store, ended in
            #expect(ended.phase == .done)
            #expect(exists("signed-in", in: home))
            // The account before the sign-in, the login's own read, the fresh one that verified it, and this one.
            #expect(await store.inventory().map(\.auth) == [.signedIn, .notSignedIn])
            #expect(lines("reads", in: home) == 4)
        }
    }

    @Test func aGrantedLoginMuseCannotReadBackFailsWithoutAnotherLoginOrChange() async throws {
        try await signIn(["lose-write"]) { home, store, ended in
            #expect(ended.phase == .failed && ended.message?.contains("can’t read the account") == true)
            #expect(!exists("signed-in", in: home) && !exists("signed-out", in: home))
            #expect(await store.inventory().map(\.auth) == [.notSignedIn, .notSignedIn])
        }
    }

    @Test func aConflictingReplyAfterTheReadBackIsNotAVerifiedGrant() async throws {
        var limits = MuseAccounts.Limits()
        limits.readSettle = 10
        try await signIn(["verify-late-conflict"], limits: limits) { home, store, ended in
            #expect(ended.phase == .failed && ended.message?.contains("can’t read the account") == true)
            #expect(exists("signed-in", in: home))
            try FileManager.default.removeItem(at: home.appendingPathComponent("verify-late-conflict"))
            #expect(await store.inventory().first?.auth == .signedIn)
            #expect(lines("logins", in: home) == 1 && !exists("signed-out", in: home))
        }
    }

    @Test func repliesSplitAcrossWritesStillCompleteALogin() async throws {
        try await signIn(["split-frames"]) { home, store, ended in
            #expect(ended.phase == .done)
            #expect(exists("signed-in", in: home))
            // The account before the sign-in, the login's own read, the fresh one that verified it, and this one.
            #expect(await store.inventory().map(\.auth) == [.signedIn, .notSignedIn])
            #expect(lines("reads", in: home) == 4)
        }
    }

    @Test func benignNotificationsDoNotDisturbALogin() async throws {
        try await signIn(["chatty"]) { home, store, ended in
            #expect(ended.phase == .done)
            #expect(exists("signed-in", in: home))
            // The account before the sign-in, the login's own read, the fresh one that verified it, and this one.
            #expect(await store.inventory().map(\.auth) == [.signedIn, .notSignedIn])
            #expect(lines("reads", in: home) == 4)
        }
    }

    /// An account already signed in reads as signed in whether or not the new grant was saved.
    @Test func signingInAgainCannotBeVerifiedByChangesToSavedData() async throws {
        func expectUnverified(_ ended: HostSignInProgress) {
            #expect(ended.phase == .failed)
            #expect(ended.message == "Muse Code is signed in, but we couldn’t verify whether it saved this new sign-in.")
        }
        let prior = #"{"providers":{"meta":{"storage":"file","grant":"prior"}}}"#
        func saved(_ home: URL) -> String? { try? String(contentsOf: home.appendingPathComponent("config/muse/auth.json"), encoding: .utf8) }
        try await signIn(["signed-in", "lose-write"], savedBefore: prior) { home, store, ended in
            expectUnverified(ended)
            #expect(saved(home) == prior && exists("signed-in", in: home))
            #expect(await store.inventory().map(\.auth) == [.signedIn, .notSignedIn])
        }
        // Neither losing sight of the saved login nor a change to anything but Meta's entry is a new grant.
        for change in ["saved-garbage", "saved-removed", "saved-without-meta", "saved-other-provider", "metadata", "malformed-meta", "refreshed"] {
            try await signIn(["signed-in", "lose-write", change], savedBefore: prior) { home, store, ended in
                expectUnverified(ended)
                #expect(lines("reads", in: home) == 3 && !exists("signed-out", in: home))
                #expect(await store.inventory().first?.auth == .signedIn)
                #expect(saved(home) != prior && exists("signed-in", in: home), "\(change)")
            }
        }
        // Nor is a saved login that could not be read when the challenge was issued.
        try await signIn(["signed-in"], savedBefore: "not json") { home, _, ended in
            #expect(ended.phase == .failed && saved(home)?.contains("grant") == true)
        }
        for markers in [["signed-in"], ["signed-in", "delay-write"]] {
            try await signIn(markers, savedBefore: prior) { home, store, ended in
                expectUnverified(ended)
                #expect(saved(home) != prior && saved(home)?.contains("grant") == true)
                #expect(await store.inventory().map(\.auth) == [.signedIn, .notSignedIn])
            }
        }
    }

    @Test func repliesCannotAnticipateLoginStart() throws {
        let home = try makeScratchDirectory("muse-premature")
        defer { try? FileManager.default.removeItem(at: home) }
        let accounts = try fixture(home)
        try Data().write(to: home.appendingPathComponent("premature"))
        #expect(throws: RemoteCreateAgentError.self) {
            try accounts.login { _, _ in Issue.record("Challenge before loginStart") }
        }
        #expect(lines("reads", in: home) == 1 && lines("logins", in: home) == 0)
        #expect(accounts.inventory().first?.auth == .signedIn)
    }

    @Test func conflictingCompletionsFailEvenAcrossGracefulShutdown() async throws {
        for marker in ["double", "after-eof", "buffered", "duplicate", "escaped", "truncated-grant", "outcome-wrongtype",
                       "completion-noparams", "chatty-malformed", "dup-method-trailing", "dup-method-escaped"] {
            try await signIn([marker]) { home, store, ended in
                #expect(ended.phase == .failed, "\(marker)")
                #expect(lines("reads", in: home) == 2 && !exists("signed-out", in: home))
                #expect(await store.inventory().first?.auth == .signedIn)
            }
        }
    }

    @Test func contradictoryCompletionCannotConfirmEvenASavedLogin() async throws {
        for extra in [#""error":{"code":-32000,"message":"fixture"}"#, #""error":null"#, #""result":{}"#, #""id":null"#] {
            try await signIn([], completionExtra: extra) { home, store, ended in
                #expect(ended.phase == .failed && ended.message?.contains("fixture") == false)
                #expect(lines("reads", in: home) == 2 && !exists("signed-out", in: home))
                #expect(await store.inventory().first?.auth == .signedIn)
            }
        }
    }

    @Test func anAccountReplyWithAnErrorOrNoUnderstoodStateConfirmsNothing() async throws {
        // A granted and saved login whose read-back carries both a result and an error is not verified.
        try await signIn(["verify-error-and-result"]) { home, store, ended in
            #expect(ended.phase == .failed && ended.message?.contains("can’t read the account") == true)
            #expect(ended.message?.contains("fixture") == false && exists("signed-in", in: home))
            try FileManager.default.removeItem(at: home.appendingPathComponent("verify-error-and-result"))
            #expect(await store.inventory().first?.auth == .signedIn)
            #expect(lines("logins", in: home) == 1 && !exists("signed-out", in: home))
        }
        let home = try makeScratchDirectory("muse-replies")
        defer { try? FileManager.default.removeItem(at: home) }
        var replyLimits = MuseAccounts.Limits()
        replyLimits.readSettle = 10
        let accounts = try fixture(home, limits: replyLimits)
        try Data().write(to: home.appendingPathComponent("signed-in"))
        #expect(accounts.inventory().first?.auth == .signedIn && accounts.inventory().first?.problem == nil)
        for marker in ["read-error-and-result", "read-malformed", "read-stateless", "reply-method", "reply-params",
                       "read-late-conflict"] {
            let file = home.appendingPathComponent(marker)
            try Data().write(to: file)
            let row = accounts.inventory().first
            #expect(row?.auth != .signedIn && row?.problem != nil && row?.problem?.contains("fixture") == false, "\(marker)")
            #expect(throws: RemoteCreateAgentError.self) { try accounts.logout() }
            #expect(throws: RemoteCreateAgentError.self) { try accounts.login { _, _ in Issue.record("Unexpected challenge") } }
            #expect(exists("signed-in", in: home) && !exists("signed-out", in: home) && lines("logins", in: home) == 0)
            try FileManager.default.removeItem(at: file)
        }
        #expect(accounts.inventory().first?.auth == .signedIn)
    }

    @Test func readsWaitingWhenASignInStartsAreAnsweredBeforeThePersonApproves() async throws {
        let home = try makeScratchDirectory("muse-waiting-reads")
        defer { try? FileManager.default.removeItem(at: home) }
        for marker in ["wait", "hold-read"] { try Data().write(to: home.appendingPathComponent(marker)) }
        let store = MuseAccountStore(accounts: try fixture(home))
        let runs = RemoteSignIns()
        var answers: [[HostProviderStatus.Auth]] = []
        // One read is in flight when the sign-in starts, and one arrives while it is still fenced.
        Task { answers.append(await store.inventory().map(\.auth)) }
        try await eventuallyOnMain("the read to start") { lines("reads", in: home) == 1 }
        guard case .signIn(let started) = try await store.perform(.signIn, provider: "meta", runs: runs) else {
            Issue.record("Expected a sign-in"); return
        }
        Task { answers.append(await store.inventory().map(\.auth)) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(answers.isEmpty && store.pending)
        try FileManager.default.removeItem(at: home.appendingPathComponent("hold-read"))
        do {
            try await eventuallyOnMain("both readers to be answered") { answers.count == 2 }
        } catch {
            _ = try? await runs.act(started.id, .cancel)
            throw error
        }
        #expect(answers == Array(repeating: [.notSignedIn, .notSignedIn], count: 2))
        // Nobody has approved anything: the sign-in is still waiting, and the held read was the only one besides its own.
        try await eventuallyAsync("the device code") { try await runs.act(started.id, .poll).deviceCode == "ABCD-1234" }
        #expect(store.pending && lines("reads", in: home) == 2 && !exists("overlap", in: home))
        _ = try await runs.act(started.id, .cancel)
        try await eventuallyOnMain("release the cancelled login") { !store.pending }
    }

    @Test func aRejectedOrTimedOutLoginSaysSoAndLeavesTheAccountAlone() async throws {
        try await signIn(["denied"]) { home, _, ended in
            #expect(ended.phase == .failed && ended.message == "Meta sign-in didn’t finish. Try signing in again.")
            // The account before the sign-in and the login's own read: nothing is verified or retried.
            #expect(!exists("signed-in", in: home) && lines("reads", in: home) == 2)
        }
        var limits = MuseAccounts.Limits()
        limits.login = 0.5
        try await signIn(["wait"], limits: limits) { home, _, ended in
            #expect(ended.phase == .failed && ended.message == "Meta sign-in timed out. Try signing in again.")
            // The account before the sign-in and the login's own read: nothing is verified or retried.
            #expect(!exists("signed-in", in: home) && lines("reads", in: home) == 2)
        }
    }

    @Test func equalReadsShareOneProcessAndAReadBegunBeforeAChangeIsNotItsAnswer() async throws {
        let home = try makeScratchDirectory("muse-reads")
        defer { try? FileManager.default.removeItem(at: home) }
        for marker in ["slow-read", "signed-in"] { try Data().write(to: home.appendingPathComponent(marker)) }
        let store = MuseAccountStore(accounts: try fixture(home))
        async let first = store.inventory(), second = store.inventory(), third = store.inventory()
        #expect(await [first, second, third].map { $0.map(\.auth) } == Array(repeating: [.signedIn, .notSignedIn], count: 3))
        #expect(lines("reads", in: home) == 1)

        // A read is in flight when the sign-out arrives: the sign-out waits for it, and the reader
        // gets the account as it is after the change, never the answer from before it.
        let stale = Task { await store.inventory() }
        try await eventuallyOnMain("the read to start") { lines("reads", in: home) == 2 }
        guard case .providers(let after) = try await store.perform(.signOut, provider: "meta", runs: RemoteSignIns()) else {
            Issue.record("Expected accounts"); return
        }
        #expect(after.map(\.auth) == [.notSignedIn, .notSignedIn])
        #expect(await stale.value.map(\.auth) == [.notSignedIn, .notSignedIn])
        #expect(exists("signed-out", in: home) && !exists("overlap", in: home))
        // The stale read, the sign-out's own, and one shared read of the result.
        #expect(lines("reads", in: home) == 4)
    }

    @Test func aWaitingSignInAnswersReadsFromBeforeItAndCancellingReleasesIt() async throws {
        let home = try makeScratchDirectory("muse-cancel")
        defer { try? FileManager.default.removeItem(at: home) }
        try Data().write(to: home.appendingPathComponent("wait"))
        let store = MuseAccountStore(accounts: try fixture(home))
        let runs = RemoteSignIns()
        guard case .signIn(let started) = try await store.perform(.signIn, provider: "meta", runs: runs) else {
            Issue.record("Expected a sign-in"); return
        }
        try await eventuallyAsync("the device code") { try await runs.act(started.id, .poll).deviceCode == "ABCD-1234" }
        let reads = lines("reads", in: home)
        #expect(await store.inventory().map(\.auth) == [.notSignedIn, .notSignedIn])
        #expect(lines("reads", in: home) == reads)
        await #expect(throws: RemoteCreateAgentError.self) { try await store.perform(.signOut, provider: "meta", runs: runs) }
        let cancelled = try await runs.act(started.id, .cancel)
        #expect(cancelled.phase == .failed)
        try await eventuallyOnMain("release the cancelled login") { !store.pending }
        #expect(!exists("signed-in", in: home) && lines("logins", in: home) == 1)
        #expect(await store.inventory().map(\.auth) == [.notSignedIn, .notSignedIn])
        #expect(lines("reads", in: home) == reads + 1 && !exists("overlap", in: home))
    }

    @Test func deviceLoginAndKeyLifecycleOverHostSocket() async throws {
        let host = try ScratchServer()
        defer { host.stop() }
        let accounts = try fixture(host.dir)
        let store = MuseAccountStore(accounts: accounts)
        let pi = host.server.pi
        HostStores(mcp: MCPStore(dependencies: .app(pi: pi, openURL: { _ in }, copy: { _ in })),
                   subagents: { SubagentDefinitionsModel(pi: pi) }, piAuth: PiAuthStore(pi: pi), yourPi: YourPiModel(pi: pi),
                   remoteSignIns: RemoteSignIns(), muse: store).serve(on: host.server)
        let socket = host.dir.appendingPathComponent("h.sock").path
        let tokenURL = host.dir.appendingPathComponent("remote-token")
        try host.server.startLocalListener(path: socket, tokenURL: tokenURL)
        let token = try String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let client = RemoteHostClient(localSocket: socket)
        _ = try await client.connect(host: "", port: 0, token: token, clientName: "Shepherd")
        defer { client.disconnect() }
        func perform(_ provider: String, _ action: HarnessAccountAction) async throws -> RemoteHostConfigResult {
            try await client.hostConfig(.harnessAccount(harness: "muse", provider: provider, action: action))
        }
        func login() async throws -> UUID {
            guard case .signIn(let progress) = try await perform("meta", .signIn) else { throw RemoteCreateAgentError("Expected login") }
            return progress.id
        }
        let wait = host.dir.appendingPathComponent("wait")
        try Data().write(to: wait)
        let first = try await login()
        try await eventuallyAsync("the initiating client's device code") {
            guard case .signIn(let progress) = try await client.hostConfig(.signIn(id: first, action: .poll)) else { return false }
            return progress.phase == .waiting && progress.authorizationURL == "https://dev.meta.ai/device" && progress.deviceCode == "ABCD-1234"
        }
        _ = try await client.hostConfig(.signIn(id: first, action: .cancel))
        try await eventuallyOnMain("release the cancelled login") { !store.pending }
        try FileManager.default.removeItem(at: wait)
        #expect(try accounts.environment().isEmpty)
        let saved = try await perform("meta-api", .saveKey("fixture-secret"))
        #expect(!String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("fixture-secret"))
        await #expect(throws: RemoteHostClientError.self) { try await perform("meta-api", .saveKey("$META_API_KEY")) }
        await #expect(throws: RemoteHostClientError.self) { try await perform("meta", .saveKey("wrong-lane")) }
        #expect(try accounts.environment() == ["META_API_KEY": "fixture-secret"])
        let second = try await login()
        try await eventuallyAsync("the completed login without the challenge") {
            guard case .signIn(let progress) = try await client.hostConfig(.signIn(id: second, action: .poll)) else { return false }
            return progress.phase == .done && progress.authorizationURL == nil && progress.deviceCode == nil
        }
        guard case .providers(let rows) = try await client.hostInventory(.harnessAccounts(harness: "muse")) else {
            Issue.record("Expected Muse accounts"); return
        }
        #expect(rows.map(\.auth) == [.signedIn, .apiKey])
        guard case .providers(let after) = try await perform("meta", .signOut) else { Issue.record("Expected sign-out"); return }
        #expect(after.map(\.auth) == [.notSignedIn, .apiKey])
        _ = try await perform("meta-api", .signOut)
        #expect(try accounts.environment().isEmpty)
    }

    @Test func unsupportedAndSharedKeyStatesRefuseMutations() throws {
        let home = try makeScratchDirectory("muse-refusal")
        defer { try? FileManager.default.removeItem(at: home) }
        let accounts = try fixture(home)
        for marker in ["unsupported", "shared-key"] {
            let file = home.appendingPathComponent(marker)
            try Data().write(to: file)
            #expect(accounts.inventory().first?.problem != nil)
            #expect(throws: RemoteCreateAgentError.self) { try accounts.logout() }
            #expect(throws: RemoteCreateAgentError.self) { try accounts.login { _, _ in Issue.record("Unexpected challenge") } }
            #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("unexpected").path))
            #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("signed-in").path))
            try FileManager.default.removeItem(at: file)
        }
        for url in ["https://meta.ai/device", "https://accounts.meta.com/verify"] { #expect(MuseAccounts.accepts(url)) }
        for url in ["http://meta.ai", "https://meta.ai.evil.invalid", "https://notmeta.com", "https://x@meta.ai", "https://meta.com:8443"] {
            #expect(!MuseAccounts.accepts(url))
        }
    }
}
