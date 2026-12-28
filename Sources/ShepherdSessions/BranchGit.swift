import Foundation
import ShepherdProtocol

/// The branch card's git changes in an agent's checkout, each on the person's click (docs/rules.md
/// "Only these paths mutate repositories"): Commit (the ticked files only, or Amend the last
/// commit), Push (never forced), Update from the base (fetch, then rebase or merge; a conflict
/// stops and Abort restores the branch), Switch branch, New branch from here and Rename branch. Every name reaches git only after `check-ref-format --branch`, never as an
/// option. Blocking; call off the main thread.
public enum BranchGit {
    public struct Failure: Error, LocalizedError, Equatable {
        public var message: String
        public var errorDescription: String? { message }
        public init(message: String) { self.message = message }
        var timedOut = false
    }

    /// For what runs hooks or rewrites the tree: commit, rebase, merge and switch.
    @TaskLocal static var writeTimeout: TimeInterval = 600

    /// A device's Update instead: it waits 150 s for the answer and drops its connection after that
    /// (`RemoteHostClient.agentQuery`), so this leaves room for the 20 s fetch before it.
    @TaskLocal static var deviceUpdateTimeout: TimeInterval = 100

    /// A rebase or merge stopped on conflicts: which, how far a rebase got, and the files both sides changed.
    public struct Conflict: Equatable, Sendable {
        public enum Kind: Equatable, Sendable { case rebase, merge }
        public var kind: Kind
        /// A rebase's commit it stopped at and how many it replays.
        public var step: Int?
        public var steps: Int?
        public var files: [String]

        public init(kind: Kind, step: Int? = nil, steps: Int? = nil, files: [String]) {
            self.kind = kind
            self.step = step
            self.steps = steps
            self.files = files
        }
    }

    public enum Update: Equatable, Sendable {
        case done
        case conflict(Conflict)
    }

    // MARK: Reading

    /// A rebase or merge stopped in this checkout, else nil.
    public static func conflict(cwd: String) -> Conflict? {
        func exists(_ gitPath: String) -> String? {
            guard let path = try? git(["rev-parse", "--path-format=absolute", "--git-path", gitPath], cwd: cwd),
                  FileManager.default.fileExists(atPath: path) else { return nil }
            return path
        }
        let files = ((try? git(["diff", "--name-only", "--diff-filter=U", "-z"], cwd: cwd)) ?? "")
            .split(separator: "\0").map(String.init)
        if let dir = exists("rebase-merge") ?? exists("rebase-apply") {
            func number(_ names: [String]) -> Int? {
                names.lazy.compactMap { try? String(contentsOfFile: dir + "/" + $0, encoding: .utf8) }
                    .compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.first
            }
            return Conflict(kind: .rebase, step: number(["msgnum", "next"]), steps: number(["end", "last"]), files: files)
        }
        if exists("MERGE_HEAD") != nil { return Conflict(kind: .merge, files: files) }
        return nil
    }

    /// Why Amend can't replace the last commit, else nil: there is none, or a rebase or merge is stopped.
    public static func amendBlocked(cwd: String) -> String? {
        guard (try? git(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], cwd: cwd)) != nil else { return "There’s no commit to amend yet." }
        if conflict(cwd: cwd) != nil { return "A rebase or merge is in progress." }
        return nil
    }

    /// The remote-tracking ref that already has the last commit ("origin/agent/x"), else nil.
    /// Amending it makes the branch differ from that ref, so a push afterwards is refused.
    public static func pushedTo(cwd: String) -> String? {
        let remotes = (try? git(["branch", "--remotes", "--contains", "HEAD", "--format=%(refname:short)"], cwd: cwd)) ?? ""
        return remotes.split(separator: "\n").map(String.init).first { !$0.hasSuffix("/HEAD") }
    }

    /// A name git takes as a new branch, else why not.
    public static func invalidName(_ name: String, cwd: String) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Name the branch." }
        if !isValidBranchName(name, cwd: cwd) {
            return "“\(name)” isn’t a valid branch name."
        }
        let full = "refs/heads/\(name)"
        guard let existing = try? raw(["for-each-ref", "--format=%(refname)", full], cwd: cwd) else {
            return "Can’t check branches in this checkout."
        }
        let lines = existing.split(separator: 10)
        if lines.contains(where: { $0.elementsEqual(full.utf8) })
            || (try? raw(["symbolic-ref", "--quiet", full], cwd: cwd)) != nil
            || (try? raw(["symbolic-ref", "--quiet", "--no-recurse", "HEAD"], cwd: cwd)) == Data((full + "\n").utf8) {
            return "A branch named “\(name)” already exists."
        }
        if !lines.isEmpty {
            return "“\(name)” conflicts with an existing branch."
        }
        var prefix = ""
        for part in name.split(separator: "/").dropLast() {
            prefix = prefix.isEmpty ? String(part) : "\(prefix)/\(part)"
            let parent = "refs/heads/\(prefix)"
            if (try? raw(["show-ref", "--verify", "--quiet", parent], cwd: cwd)) != nil
                || (try? raw(["symbolic-ref", "--quiet", parent], cwd: cwd)) != nil {
                return "“\(name)” conflicts with an existing branch."
            }
        }
        return nil
    }

    // MARK: Changing

    /// Pushes the actual current commit through an ephemeral remote bound to the validated
    /// URL: never forced, so a diverged remote refuses, and a first publish creates atomically,
    /// so a branch that appears after the check refuses instead of being adopted. The transport
    /// resolves HEAD itself and aborts anything but the validated commit, then chains the user's
    /// own pre-push with origin's identity. Pushes only to a same-name origin upstream, or on an
    /// explicit first publish after verifying origin has no such branch. A final gate re-verifies
    /// checkout, tracking and destination immediately before the transport runs. A rejection
    /// after the branch was rewritten here (amended after it was pushed) says so.
    public static func push(cwd: String, branch: String) throws {
        try push(cwd: cwd, branch: branch, expected: nil)
    }

    public static func push(cwd: String, branch: String, expected: PushConfirmation?) throws {
        try push(cwd: cwd, branch: branch, expected: expected, onPhase: nil)
    }

    /// Test seams around the transport: after validation (before the final gate), after the
    /// final gate (before the push runs), after the push lands (before tracking is checked), and
    /// between that check and the tracking write. Production passes nil.
    enum PushPhase: Equatable { case afterValidation, beforeTransport, beforeTrackingWrite, beforeTrackingCAS }

    static func push(cwd: String, branch: String, expected: PushConfirmation?, onPhase: ((PushPhase) -> Void)?) throws {
        try checkName(branch, cwd: cwd)
        if conflict(cwd: cwd) != nil { throw Failure(message: "Checkout changed or integration in progress. Refresh first.") }
        let validated = try confirmPush(cwd: cwd, branch: branch)
        if let expected {
            guard validated == expected else {
                throw Failure(message: "Checkout or origin changed. Refresh first.")
            }
        }
        // The transport binds the validated destination through an ephemeral remote that lives
        // only in the child's environment: later origin swaps can't redirect it, and nothing is
        // written to config or shown in arguments.
        let (alias, destination) = try pushDestination(cwd: cwd, branch: branch, validated: validated)
        if !validated.configured {
            // No tracking configuration is not proof the remote branch is new. Never adopt
            // an existing branch, even when a push would be a fast-forward.
            let remote: String
            do {
                remote = try git(["ls-remote", "--heads", alias, "refs/heads/\(branch)"], cwd: cwd, timeout: 30, env: destination)
            } catch {
                throw Failure(message: "Couldn’t verify origin has no \(branch). Check the connection and try again.")
            }
            guard remote.isEmpty else {
                throw Failure(message: "This branch exists on origin. Fetch and configure tracking first.")
            }
        }
        onPhase?(.afterValidation)
        let final = try confirmPush(cwd: cwd, branch: branch)
        guard final == validated else {
            throw Failure(message: "Checkout or origin changed. Refresh first.")
        }
        onPhase?(.beforeTransport)
        // Last look before sending: the rules must be exactly those validated. Only a proven
        // match proceeds: git has no way to freeze file config for one transport while running
        // the user's hooks, so a rewrite landing between this read and git's config read inside
        // the push below is the irreducible residual (sub-execution window, needs local
        // config-write access).
        guard let rewriting = try? rewriteFingerprint(cwd: cwd), rewriting == validated.rewrites else {
            throw Failure(message: "Checkout or origin changed. Refresh first.")
        }
        // The refspec resolves HEAD inside the transport, so only the actual current commit can
        // go; the shim aborts anything else and chains the user's own pre-push with origin's
        // identity. Hook output is untrusted: when a pre-push hook could run, failures stay
        // generic instead of quoting it.
        let hooksPossible = hooksMayRun(cwd: cwd, names: ["pre-push"])
        let hook = try installPushHook(cwd: cwd, expected: validated.head, aliasEnv: destination)
        defer { try? FileManager.default.removeItem(atPath: hook.dir) }
        do {
            // A first publish only ever creates: the empty lease makes the server refuse rather
            // than adopt a branch that appeared after the check. It can never force-update.
            var arguments = ["push", "--no-progress", "--no-follow-tags", "--recurse-submodules=no"]
            if !validated.configured { arguments.append("--force-with-lease=refs/heads/\(branch):") }
            arguments += ["--", alias, "HEAD:refs/heads/\(branch)"]
            try git(arguments, cwd: cwd, timeout: 120, env: hook.env)
        } catch {
            // A moved HEAD explains any failure (and force guidance would be wrong for it), so it
            // reports first.
            if (try? git(["rev-parse", "--verify", "HEAD"], cwd: cwd)) != validated.head {
                throw Failure(message: "The branch moved during the push. Review and try again.")
            }
            if rewrittenAfterPush(cwd: cwd, branch: branch) {
                throw Failure(message: "\(branch) was amended after it was pushed; push with --force-with-lease in a terminal if you mean to replace it.")
            }
            if !validated.configured,
               let raced = try? git(["ls-remote", "--heads", alias, "refs/heads/\(branch)"], cwd: cwd, timeout: 30, env: destination),
               !raced.isEmpty {
                throw Failure(message: "This branch exists on origin. Fetch and configure tracking first.")
            }
            // A hook installed mid-transport could have contributed output, so re-check now.
            if hooksPossible || hooksMayRun(cwd: cwd, names: ["pre-push"]) {
                throw Failure(message: "Check the connection, then push in a terminal for details.")
            }
            throw redactedPushFailure(error, branch: branch, cwd: cwd, validated: validated)
        }
        // Only bind local tracking state while origin still is the validated destination: after a
        // swap the replacement must never be marked as holding the commit. `--no-deref` on every
        // write means a symref planted after the check refuses instead of redirecting the write
        // into another ref. (The aliased transport records no tracking refs itself, so every
        // record here is ours to re-verify.)
        onPhase?(.beforeTrackingWrite)
        let ref = "refs/remotes/origin/\(branch)"
        let originURL = { (try? raw(["remote", "get-url", "--all", "origin"], cwd: cwd)) == validated.checkout.origin }
        let noSymref = { (try? raw(["symbolic-ref", "--quiet", ref], cwd: cwd)) == nil }
        // Remove only what this push recorded, and only if it is still exactly that: never a
        // concurrent update, never through a symref.
        let removeRecorded = { _ = try? git(["update-ref", "--no-deref", "-d", ref, validated.head], cwd: cwd) }
        if validated.configured {
            // Advance the tracking ref like before, without overwriting a concurrent update. If
            // origin moved under us, take back our own record and stay silent: the push landed,
            // and the missing ref forces the next operation to fetch and rebind honestly.
            if originURL(), noSymref(), let tip = validated.upstreamTip {
                onPhase?(.beforeTrackingCAS)
                if (try? git(["update-ref", "--no-deref", ref, validated.head, tip], cwd: cwd)) == nil,
                   (try? git(["rev-parse", "--verify", ref], cwd: cwd)) != validated.head {
                    return
                }
                // A swap landing inside the write must not leave our commit marked on it.
                if !originURL() { removeRecorded() }
            } else if !originURL() {
                removeRecorded()
            }
            return
        }
        // First publish: the ref must still be absent (a concurrent fetch may have recorded
        // exactly our commit, which is equivalent); then record exactly what landed and bind
        // tracking to it. Local only; the branch name is validated already. Any failure removes
        // our record and says the upstream needs binding: never a half-bound state.
        guard originURL(), noSymref() else {
            removeRecorded()
            throw Failure(message: "Pushed \(branch), but couldn’t set its upstream. Fetch and configure tracking in Git.")
        }
        onPhase?(.beforeTrackingCAS)
        let recorded = (try? git(["update-ref", "--no-deref", ref, validated.head, String(repeating: "0", count: 40)], cwd: cwd)) != nil
            || (try? git(["rev-parse", "--verify", ref], cwd: cwd)) == validated.head
        guard recorded, noSymref(), originURL(),
              (try? git(["branch", "--show-current"], cwd: cwd))?.utf8.elementsEqual(branch.utf8) == true,
              (try? git(["branch", "--set-upstream-to=\(ref)", branch], cwd: cwd)) != nil else {
            removeRecorded()
            throw Failure(message: "Pushed \(branch), but couldn’t set its upstream. Fetch and configure tracking in Git.")
        }
    }

    /// An unpredictable remote alias bound to the validated fetch/push URL through process-only
    /// environment. Environment values add to (not replace) file values for multi-valued keys,
    /// so only a fresh name with no file config resolves to exactly the validated URL; pushing
    /// under origin's name would also reach a swapped file URL and let git's own tracking
    /// update follow symrefs. Fails closed on collisions, unusable URL bytes, or anything
    /// unexpected.
    private static func pushDestination(cwd: String, branch: String, validated: PushConfirmation) throws -> (alias: String, env: [String: String]) {
        guard let origin = validated.checkout.origin else {
            throw Failure(message: "Check the origin push destination and tracking in Git.")
        }
        var bytes = origin
        if bytes.last == 0x0A { bytes.removeLast() }
        guard !bytes.isEmpty, !bytes.contains(0x0A), !bytes.contains(0x00),
              let url = String(data: bytes, encoding: .utf8), !url.isEmpty else {
            throw Failure(message: "Check the origin push destination and tracking in Git.")
        }
        for _ in 0..<3 {
            let alias = String(format: "shepherd-push-%016llx%016llx", UInt64.random(in: .min ... .max), UInt64.random(in: .min ... .max))
            let remotes = (try? git(["remote"], cwd: cwd))?.split(separator: "\n").map(String.init) ?? []
            if remotes.contains(alias) { continue }
            let env = ["GIT_CONFIG_COUNT": "2",
                       "GIT_CONFIG_KEY_0": "remote.\(alias).url", "GIT_CONFIG_VALUE_0": url,
                       "GIT_CONFIG_KEY_1": "remote.\(alias).pushurl", "GIT_CONFIG_VALUE_1": url]
            // The alias must resolve back to the validated URL: rules that rewrite their own
            // output would otherwise send somewhere unconfirmed. Fetch resolution is observable
            // (`remote get-url` is blind to environment remotes); push-only rules have no
            // resolver, so any prefix that could re-match refuses instead.
            guard (try? raw(["ls-remote", "--get-url", alias], cwd: cwd, env: env)) == origin,
                  (try? pushRewriteMatches(url: origin, cwd: cwd)) == false else {
                throw Failure(message: "Check the origin push destination and tracking in Git.")
            }
            return (alias, env)
        }
        throw Failure(message: "Couldn’t push \(branch). Try again.")
    }

    /// Commit and push sends exactly the commit produced on the approved checkout: the destination
    /// must be unchanged since `expected` (taken before committing), and the produced commit must
    /// descend exactly from the confirmed prior HEAD (or replace it, when amending).
    public static func pushCommitted(cwd: String, commit: String, branch: String, amend: Bool, expected: PushConfirmation) throws {
        try checkName(branch, cwd: cwd)
        if conflict(cwd: cwd) != nil { throw Failure(message: "Checkout or upstream changed after committing. Review before pushing.") }
        let current = try confirmPush(cwd: cwd, branch: branch)
        guard current.sameDestination(as: expected), current.configured == expected.configured,
              current.upstreamTip == expected.upstreamTip, current.rewrites == expected.rewrites else {
            throw Failure(message: "Checkout or upstream changed after committing. Review before pushing.")
        }
        // Bind the full produced object: a short prefix match can't distinguish it from a
        // hook-swapped sibling, and HEAD no longer containing it means it was replaced.
        guard !commit.isEmpty else {
            throw Failure(message: "Checkout or upstream changed after committing. Review before pushing.")
        }
        let producedFull = try? git(["rev-parse", "--verify", "\(commit)^{commit}"], cwd: cwd)
        guard producedFull == current.head else {
            if producedFull != nil,
               (try? git(["merge-base", "--is-ancestor", commit, "HEAD"], cwd: cwd)) == nil {
                throw Failure(message: "The new commit was replaced before pushing. Review in Git before pushing.")
            }
            throw Failure(message: "Checkout or upstream changed after committing. Review before pushing.")
        }
        // The produced commit is exactly one transition from the confirmed tip: a child of it, or
        // its replacement sharing its parent. Anything else (an intervening commit, a moved HEAD)
        // refuses. Failures here stay generic: git's diagnostics can name URLs.
        let produced: String
        do {
            produced = try git(["rev-parse", "--verify", "\(current.head)^{commit}"], cwd: cwd)
            guard (try? git(["rev-parse", "--verify", "\(produced)^2"], cwd: cwd)) == nil else {
                throw Failure(message: "Checkout or upstream changed after committing. Review before pushing.")
            }
            let parent = try? git(["rev-parse", "--verify", "\(produced)^"], cwd: cwd)
            if amend {
                guard parent == (try? git(["rev-parse", "--verify", "\(expected.head)^"], cwd: cwd)) else {
                    throw Failure(message: "Checkout or upstream changed after committing. Review before pushing.")
                }
            } else {
                guard parent == expected.head else {
                    throw Failure(message: "Checkout or upstream changed after committing. Review before pushing.")
                }
            }
        } catch let failure as Failure where failure.message.hasPrefix("Checkout or upstream changed") {
            throw failure
        } catch {
            throw Failure(message: "Checkout or upstream changed after committing. Review before pushing.")
        }
        try push(cwd: cwd, branch: branch, expected: current)
    }

    /// git's push diagnostics with origin URLs removed (exact validated and current values, plus
    /// any userinfo git echoes). Falls back to a generic message when redaction can't be exact.
    /// Internal for unit tests.
    static func redactedPushFailure(_ error: Error, branch: String, cwd: String, validated: PushConfirmation) -> Failure {
        var secrets: [String] = []
        var exact = true
        var validatedURLs: [Data] = []
        if let origin = validated.checkout.origin { validatedURLs.append(origin) }
        for bytes in validatedURLs {
            guard let text = String(data: bytes, encoding: .utf8) else { exact = false; break }
            secrets += text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        }
        // Effective URLs plus the raw configured values: a pre-rewrite query can carry
        // secrets the effective URL doesn't, and either rendering may appear in diagnostics.
        for arguments in [["remote", "get-url", "--all", "origin"], ["remote", "get-url", "--push", "--all", "origin"],
                          ["config", "--get-all", "remote.origin.url"], ["config", "--get-all", "remote.origin.pushurl"]] {
            // Unreadable URLs can't be redacted exactly (a hook may echo them), so say nothing.
            // A missing raw value is fine (pushurl often unset); an unreadable one is not.
            let bytes = try? raw(arguments, cwd: cwd)
            if bytes == nil, arguments[0] == "config" { continue }
            guard let bytes, let text = String(data: bytes, encoding: .utf8) else {
                return Failure(message: "Couldn’t push \(branch). Check the connection, then push in a terminal for details.")
            }
            secrets += text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        }
        // git also names the host apart from the URL ("Failed to connect to <host> port <n>").
        for secret in secrets {
            if secret.isEmpty { continue }
            if let host = urlHost(secret) { secrets.append(host) }
        }
        guard exact else {
            return Failure(message: "Couldn’t push \(branch). Check the connection, then push in a terminal for details.")
        }
        var text = (error as? Failure)?.message ?? "git push failed."
        for secret in secrets {
            text = text.replacingOccurrences(of: secret, with: "origin")
            if let pattern = urlRedactionPattern(secret) {
                text = text.replacingOccurrences(of: pattern, with: "origin", options: .regularExpression)
            }
        }
        text = text.replacingOccurrences(of: #"://[^/\s@]+@"#, with: "://…@", options: .regularExpression)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Failure(message: trimmed.isEmpty ? "Couldn’t push \(branch)." : text)
    }

    /// The bare host of an origin URL, for echoes that name it apart from the URL. Skips tiny
    /// hosts that would shred ordinary words.
    private static func urlHost(_ url: String) -> String? {
        guard let schemeEnd = url.range(of: "://") else { return nil }
        var rest = String(url[schemeEnd.upperBound...])
        if let at = rest.firstIndex(of: "@"), rest[..<at].firstIndex(of: "/") == nil {
            rest = String(rest[rest.index(after: at)...])
        }
        if let slash = rest.firstIndex(of: "/") { rest = String(rest[..<slash]) }
        if let colon = rest.firstIndex(of: ":") { rest = String(rest[..<colon]) }
        guard rest.count >= 4 else { return nil }
        return rest
    }

    /// git echoes URLs with userinfo stripped and a slash possibly added, so match that shape too.
    private static func urlRedactionPattern(_ url: String) -> String? {
        guard let schemeEnd = url.range(of: "://") else { return nil }
        let scheme = NSRegularExpression.escapedPattern(for: String(url[..<schemeEnd.lowerBound]))
        var rest = String(url[schemeEnd.upperBound...])
        if rest.isEmpty { return nil }
        if let at = rest.firstIndex(of: "@"), rest[..<at].firstIndex(of: "/") == nil {
            rest = String(rest[rest.index(after: at)...])
        }
        while rest.hasSuffix("/") { rest.removeLast() }
        guard !rest.isEmpty else { return nil }
        return "\(scheme)://([^/\\s@]+@)?\(NSRegularExpression.escapedPattern(for: rest))/?"
    }

    /// What git itself would run for a hook: `rev-parse --git-path hooks` resolves the
    /// effective hooks directory exactly (default, absolute or cwd-relative core.hooksPath, and
    /// worktrees, which run the common dir's hooks). Unknown on anything unreadable, so callers
    /// fail closed.
    private enum UserHook: Equatable { case none, one(String), unknown }

    private static func userHook(cwd: String, name: String) -> UserHook {
        guard let dir = try? git(["rev-parse", "--path-format=absolute", "--git-path", "hooks"], cwd: cwd),
              dir.hasPrefix("/") else { return .unknown }
        let path = URL(fileURLWithPath: dir).appendingPathComponent(name).path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
              FileManager.default.isExecutableFile(atPath: path) else { return .none }
        return .one(path)
    }

    /// Whether any of the named hooks could run here. Callers use this to keep hook output,
    /// which can carry arbitrary secrets no pattern can enumerate, out of failure messages.
    private static func hooksMayRun(cwd: String, names: [String]) -> Bool {
        names.contains { userHook(cwd: cwd, name: $0) != .none }
    }

    /// The pre-push shim installed for one transport: it aborts unless the single update carries
    /// the expected commit (nothing already sent stays silent, as before), then runs the user's
    /// own pre-push with origin's identity, forwarding its input. Fixed text; everything it
    /// checks arrives via environment, so no value is ever parsed as code.
    private static let pushHookShim = """
        #!/bin/sh
        url=$2
        input=$(cat)
        if [ -z "$input" ]; then
          if [ -z "$SHEPHERD_USER_HOOK" ]; then exit 0; fi
          printf '' | "$SHEPHERD_USER_HOOK" origin "$url"
          exit $?
        fi
        if [ "$(printf '%s\\n' "$input" | wc -l | tr -d ' ')" -ne 1 ]; then exit 1; fi
        set -- $input
        if [ "$2" != "$SHEPHERD_EXPECTED_OID" ]; then exit 1; fi
        if [ -z "$SHEPHERD_USER_HOOK" ]; then exit 0; fi
        printf '%s\\n' "$input" | "$SHEPHERD_USER_HOOK" origin "$url"
        """

    /// Install the push shim in a fresh temporary hooks directory for one transport, chaining
    /// the user's pre-push when there is one. Returns the directory and the transport env
    /// additions; the caller removes the directory afterwards. Refuses when the user's hook
    /// can't be pinned down or the shim can't be installed.
    private static func installPushHook(cwd: String, expected: String, aliasEnv: [String: String]) throws -> (dir: String, env: [String: String]) {
        let user: String
        switch userHook(cwd: cwd, name: "pre-push") {
        case .none: user = ""
        case .one(let path): user = path
        case .unknown:
            throw Failure(message: "Check the connection, then push in a terminal for details.")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shepherd-push-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let shim = dir.appendingPathComponent("pre-push")
            try pushHookShim.write(to: shim, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim.path)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw Failure(message: "Check the connection, then push in a terminal for details.")
        }
        var env = aliasEnv
        env["GIT_CONFIG_COUNT"] = "3"
        env["GIT_CONFIG_KEY_2"] = "core.hooksPath"
        env["GIT_CONFIG_VALUE_2"] = dir.path
        env["SHEPHERD_EXPECTED_OID"] = expected
        env["SHEPHERD_USER_HOOK"] = user
        return (dir.path, env)
    }

    /// Opaque, local-only push confirmation. No URLs, paths or config values leave the process.
    public struct PushConfirmation: Equatable, Sendable {
        fileprivate let checkout: Checkout
        fileprivate let upstreamTip: String?
        fileprivate let configured: Bool
        fileprivate let rewrites: Data
        public var branch: String { checkout.branch }
        public var head: String { checkout.head }

        /// Same checkout, branch and destination, ignoring HEAD (a commit advanced it).
        fileprivate func sameDestination(as other: Self) -> Bool {
            checkout.branch.utf8.elementsEqual(other.checkout.branch.utf8) && checkout.directory == other.checkout.directory
                && checkout.origin == other.checkout.origin && checkout.remote == other.checkout.remote
                && checkout.merge == other.checkout.merge
        }
    }

    /// Verify the checkout is on `branch`, origin is safe to push to, and tracking is either a
    /// same-name origin upstream or absent for a first publish. Fails closed on any unsafe destination.
    public static func confirmPush(cwd: String, branch: String) throws -> PushConfirmation {
        try checkName(branch, cwd: cwd)
        if conflict(cwd: cwd) != nil { throw Failure(message: "Checkout changed or integration in progress. Refresh first.") }
        guard hasSafeOrigin(cwd: cwd) else {
            throw Failure(message: "Check the origin push destination and tracking in Git.")
        }
        let state = try checkout(cwd, checkMergeOptions: false)
        guard state.branch.utf8.elementsEqual(branch.utf8), state.origin != nil else {
            throw Failure(message: "Checkout changed or integration in progress. Refresh first.")
        }
        // Push must go where fetch comes from, with nothing redirecting this branch elsewhere.
        let config = try Configuration(cwd)
        guard (try? raw(["remote", "get-url", "--push", "--all", "origin"], cwd: cwd)) == state.origin else {
            throw Failure(message: "Check the origin push destination and tracking in Git.")
        }
        // URL rewriting reaches even aliased transport, so its exact rules are bound: stable
        // rules are honored like git honors them, and any change refuses downstream.
        let rewrites = rewriteFingerprint(config: config)
        let pushRemote = config.values("branch.\(branch).pushremote")
        let pushDefault = config.values("remote.pushdefault")
        guard pushRemote.isEmpty || pushRemote == [Data("origin".utf8)],
              pushDefault.isEmpty || pushDefault == [Data("origin".utf8)] else {
            throw Failure(message: "Check the origin push destination and tracking in Git.")
        }
        let remoteKey = "branch.\(branch).remote", mergeKey = "branch.\(branch).merge"
        let remote = config.values(remoteKey), merge = config.values(mergeKey)
        guard remote.count <= 1, merge.count <= 1 else {
            throw Failure(message: "Check the origin push destination and tracking in Git.")
        }
        if remote.isEmpty, merge.isEmpty {
            // Unconfigured, but a local tracking ref means origin had (or has) this branch.
            let ref = "refs/remotes/origin/\(branch)"
            let listed = (try? raw(["for-each-ref", "--format=%(refname)", ref], cwd: cwd)) ?? Data()
            let symref = (try? raw(["symbolic-ref", "--quiet", ref], cwd: cwd)) != nil
            guard listed.isEmpty, !symref else {
                throw Failure(message: "Fetch origin and repair tracking in Git.")
            }
            return PushConfirmation(checkout: state, upstreamTip: nil, configured: false, rewrites: rewrites)
        }
        guard remote == [Data("origin".utf8)], merge == [Data("refs/heads/\(branch)".utf8)] else {
            throw Failure(message: "Only a same-name origin upstream can push here. Use Git for other tracking configurations.")
        }
        guard let tip = try? tip("refs/remotes/origin/\(branch)", cwd: cwd) else {
            throw Failure(message: "Fetch origin or repair the missing upstream.")
        }
        return PushConfirmation(checkout: state, upstreamTip: tip, configured: true, rewrites: rewrites)
    }

    /// Canonical bytes of the effective URL-rewriting rules (sorted raw entries). Compared
    /// for equality, never interpreted: any byte difference refuses, so git's matching semantics
    /// need no mirroring. Matched byte-wise so no encoding hides a rule.
    private static func rewriteFingerprint(cwd: String) throws -> Data {
        rewriteFingerprint(config: try Configuration(cwd))
    }

    private static func rewriteFingerprint(config: Configuration) -> Data {
        var entries: [Data] = []
        for entry in config.entries {
            let pair = entry.split(separator: 10, maxSplits: 1, omittingEmptySubsequences: false)
            if let rawKey = pair.first, isRewriteKey(rawKey) { entries.append(entry) }
        }
        entries.sort { $0.lexicographicallyPrecedes($1) }
        return Data(entries.joined(separator: [0]))
    }

    private static func isRewriteKey(_ rawKey: Data) -> Bool {
        let lower = asciiLower(rawKey)
        let prefix = Data("url.".utf8)
        guard lower.count > prefix.count, lower.prefix(prefix.count) == prefix else { return false }
        let instead = Data(".insteadof".utf8), pushInstead = Data(".pushinsteadof".utf8)
        return lower.suffix(instead.count) == instead || lower.suffix(pushInstead.count) == pushInstead
    }

    /// Whether any push-only rewrite prefix could re-match the validated URL. Conservative:
    /// empty prefixes refuse too, since git exposes no push-side resolver to ask.
    private static func pushRewriteMatches(url: Data, cwd: String) throws -> Bool {
        let config = try Configuration(cwd)
        let lowerURL = asciiLower(url)
        for entry in config.entries {
            let pair = entry.split(separator: 10, maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let key = asciiLower(Data(pair[0]))
            guard isRewriteKey(Data(pair[0])),
                  key.suffix(Data(".pushinsteadof".utf8).count) == Data(".pushinsteadof".utf8) else { continue }
            let prefix = asciiLower(Data(pair[1]))
            if prefix.isEmpty || lowerURL.prefix(prefix.count) == prefix { return true }
        }
        return false
    }

    private static func asciiLower(_ bytes: Data) -> Data {
        Data(bytes.map { $0 >= 65 && $0 <= 90 ? $0 + 32 : $0 })
    }

    /// origin's copy of `branch` was once this branch's tip and HEAD has moved off it (an amend or
    /// reset here), rather than someone else pushing to it.
    public static func rewrittenAfterPush(cwd: String, branch: String) -> Bool {
        guard let remote = try? git(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(branch)"], cwd: cwd),
              (try? git(["merge-base", "--is-ancestor", remote, "HEAD"], cwd: cwd)) == nil,
              let tips = try? git(["reflog", "--format=%H", "refs/heads/\(branch)"], cwd: cwd) else { return false }
        return tips.split(separator: "\n").contains { $0 == remote }
    }

    /// `git commit --only -- <paths>`: the ticked files as they are now, whatever else is staged
    /// stays staged. `amend` replaces the last commit instead (`amendBlocked` must be nil; with no
    /// paths only the message changes). Returns the produced commit's short id, read from the
    /// summary git prints for the object it created: post-commit hooks run before that print but
    /// their output goes to stderr, so the stdout summary names the produced commit even when a
    /// hook then replaces HEAD. Missing or ambiguous evidence fails closed.
    @discardableResult
    public static func commit(cwd: String, paths: [String], message: String, amend: Bool) throws -> String {
        if conflict(cwd: cwd) != nil { throw Failure(message: "A rebase or merge is in progress here. Finish or abort it first.") }
        if amend, let reason = amendBlocked(cwd: cwd) { throw Failure(message: reason) }
        guard amend || !paths.isEmpty else { throw Failure(message: "Choose at least one file.") }
        guard paths.allSatisfy(ReviewCommitGit.isSafePath) else { throw Failure(message: "A file’s path is outside the repository.") }
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure(message: "Write a commit message.") }
        // New files join the index as intent-to-add so `--only` takes them; a failed commit takes that back.
        let untracked = paths.isEmpty ? [] : try git(["--literal-pathspecs", "ls-files", "-z", "--others", "--"] + paths, cwd: cwd)
            .split(separator: "\0").map(String.init)
        if !untracked.isEmpty { try git(["--literal-pathspecs", "add", "-N", "--"] + untracked, cwd: cwd) }
        // Hook output is untrusted: when a commit hook could run, failures stay generic instead
        // of quoting it. The checks above already cover the common git failures specifically.
        let hooksPossible = hooksMayRun(cwd: cwd, names: ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "post-rewrite"])
        let output: String
        do {
            output = try git(["--literal-pathspecs", "commit", "-m", message] + (amend ? ["--amend"] : []) + ["--only", "--"] + paths, cwd: cwd, timeout: writeTimeout)
        } catch {
            if !untracked.isEmpty { _ = try? git(["--literal-pathspecs", "reset", "-q", "--"] + untracked, cwd: cwd) }
            if hooksPossible {
                throw Failure(message: "Couldn’t commit. Run git commit in a terminal for details.")
            }
            throw error
        }
        // Bind the produced object, not post-hook HEAD: a hook may have replaced it already.
        // The short id must resolve unambiguously to a commit; anything else fails closed.
        guard let short = Self.commitSummaryShortId(output),
              (try? git(["rev-parse", "--verify", "\(short)^{commit}"], cwd: cwd)) != nil else {
            throw Failure(message: "Couldn’t verify the new commit. Check it in Git before pushing.")
        }
        return short
    }

    /// The short id from git-commit's summary line (`[branch abc1234] subject`; also covers
    /// `[branch (root-commit) abc1234]` and detached HEAD). The first summary-shaped line wins:
    /// git prints exactly one, hook output can't reach stdout, and anything else-shaped is not
    /// evidence.
    private static func commitSummaryShortId(_ output: String) -> String? {
        for line in output.split(separator: "\n") {
            guard line.hasPrefix("["), let end = line.firstIndex(of: "]") else { continue }
            let fields = line[line.index(after: line.startIndex)..<end].split(separator: " ")
            guard fields.count >= 2, let short = fields.last.map(String.init),
                  short.count >= 4, short.count <= 40, short.allSatisfy(\.isHexDigit) else { continue }
            return short
        }
        return nil
    }

    /// Whether this checkout holds a copy of origin's `base`, fetched now or before.
    public static func hasOriginRef(cwd: String, base: String) -> Bool {
        isValidBranchName(base, cwd: cwd) && (try? tip("refs/remotes/origin/\(base)", cwd: cwd)) != nil
    }

    private static let changed = Failure(message: "Branch, remote or checkout changed. Refresh before updating.")

    /// Keep effective config as bytes. In particular, a space at the end of a
    /// local URL is part of its path. Never put these values in diagnostics.
    private struct Configuration {
        let entries: [Data]

        init(_ cwd: String) throws {
            entries = try raw(["config", "--null", "--list"], cwd: cwd).split(separator: 0)
        }

        func values(_ key: String) -> [Data] {
            entries.compactMap { entry in
                let pair: [Data] = entry.split(separator: 10, maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.first?.elementsEqual(key.utf8) == true else { return nil }
                return pair.count == 2 ? Data(pair[1]) : Data()
            }
        }

        /// A `remote.origin.fetch` refspec that only writes into `refs/remotes/origin/` (never
        /// `refs/heads/`, `refs/tags/`, `origin/HEAD`, or remapping one branch onto another).
        /// Allows standard `+refs/heads/*:refs/remotes/origin/*`, single-branch clones like
        /// `+refs/heads/main:refs/remotes/origin/main`, benign extra specs like
        /// `+refs/pull/*/head:refs/remotes/origin/pr/*`, and negative refspecs (`^refs/...`).
        private static func isSafeFetchSpec(_ data: Data) -> Bool {
            guard let raw = String(data: data, encoding: .utf8), !raw.isEmpty,
                  !raw.contains("\0"), !raw.contains(".."), !raw.contains("//"),
                  !raw.contains("@{"), !raw.contains("\\"),
                  raw.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7f }) else { return false }
            if raw.hasPrefix("^") {
                return raw.hasPrefix("^refs/") && !raw.contains(":") && !raw.hasSuffix("/")
            }
            let body = raw.hasPrefix("+") ? String(raw.dropFirst()) : raw
            let parts = body.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return false }
            let src = String(parts[0]), dst = String(parts[1])
            guard src.hasPrefix("refs/"), !src.hasSuffix("/"),
                  dst.hasPrefix("refs/remotes/origin/"), !dst.hasSuffix("/"),
                  dst != "refs/remotes/origin/HEAD" else { return false }
            let dstTail = String(dst.dropFirst("refs/remotes/origin/".count))
            guard !dstTail.isEmpty, dstTail.filter({ $0 == "*" }).count <= 1 else { return false }
            if src.hasPrefix("refs/heads/") {
                return String(src.dropFirst("refs/heads/".count)) == dstTail
            }
            // Anything else (pull requests and the like) must map pattern to pattern: a pinned
            // mapping onto a branch tail would silently substitute foreign content for it.
            return src.filter { $0 == "*" }.count == 1 && dstTail.filter { $0 == "*" }.count == 1
        }

        func origin(_ cwd: String) throws -> Data? {
            let urls = values("remote.origin.url")
            let specs = values("remote.origin.fetch")
            if urls.isEmpty, specs.isEmpty,
               try !git(["remote"], cwd: cwd).split(separator: "\n").contains("origin") { return nil }
            let hasHeadsMapping = specs.contains { data in
                guard let raw = String(data: data, encoding: .utf8) else { return false }
                let body = raw.hasPrefix("+") ? String(raw.dropFirst()) : raw
                return body.hasPrefix("refs/heads/")
            }
            guard urls.count == 1, urls.first?.isEmpty == false,
                  !specs.isEmpty, hasHeadsMapping, specs.allSatisfy(Self.isSafeFetchSpec),
                  values("remote.origin.mirror").isEmpty else {
                throw Failure(message: "Update requires a single origin with remote-tracking fetch mappings under refs/remotes/origin/.")
            }
            return try raw(["remote", "get-url", "--all", "origin"], cwd: cwd)
        }
    }

    fileprivate struct Checkout: Equatable, Sendable {
        let branch: String
        let head: String
        let directory: Data
        let origin: Data?
        let remote: [Data]
        let merge: [Data]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.branch.utf8.elementsEqual(rhs.branch.utf8) && lhs.head == rhs.head && lhs.directory == rhs.directory
                && lhs.origin == rhs.origin && lhs.remote == rhs.remote && lhs.merge == rhs.merge
        }
    }

    private static func checkout(_ cwd: String, checkMergeOptions: Bool = true) throws -> Checkout {
        let output = try raw(["symbolic-ref", "--no-recurse", "HEAD"], cwd: cwd)
        guard output.last == 10, let ref = String(data: output.dropLast(), encoding: .utf8),
              ref.hasPrefix("refs/heads/") else { throw changed }
        let branch = String(ref.dropFirst("refs/heads/".count))
        try checkName(branch, cwd: cwd)
        let config = try Configuration(cwd)
        if checkMergeOptions {
            guard config.values("branch.\(branch).mergeoptions").isEmpty else {
                throw Failure(message: "Branch merge options can change Update’s behavior. Review them in Git first.")
            }
        }
        let origin = try config.origin(cwd)
        let head = try tip(ref, cwd: cwd)
        guard try git(["rev-parse", "--verify", "HEAD"], cwd: cwd) == head else { throw changed }
        return try Checkout(branch: branch, head: head, directory: raw(["rev-parse", "--absolute-git-dir"], cwd: cwd),
                            origin: origin, remote: config.values("branch.\(branch).remote"), merge: config.values("branch.\(branch).merge"))
    }

    private static func tip(_ ref: String, cwd: String) throws -> String {
        guard (try? raw(["symbolic-ref", "--quiet", ref], cwd: cwd)) == nil else { throw changed }
        let oid = try git(["show-ref", "--verify", "--hash", ref], cwd: cwd)
        guard try git(["for-each-ref", "--format=%(symref)", ref], cwd: cwd).isEmpty,
              try git(["cat-file", "-t", oid], cwd: cwd) == "commit" else { throw changed }
        return oid
    }

    private static func hasLocalBranch(_ name: String, cwd: String) throws -> Bool {
        let full = "refs/heads/\(name)"
        let output = try raw(["for-each-ref", "--format=%(refname)", full], cwd: cwd)
        return output.split(separator: 10).contains { $0.elementsEqual(full.utf8) }
    }

    static func hasSafeOrigin(cwd: String) -> Bool {
        (try? Configuration(cwd).origin(cwd)) != nil
    }

    private static func ready(_ cwd: String) throws -> Checkout {
        if conflict(cwd: cwd) != nil { throw Failure(message: "A rebase or merge is already in progress here.") }
        let state = try checkout(cwd)
        guard try git(["--no-optional-locks", "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=none"], cwd: cwd).isEmpty else {
            throw Failure(message: "Commit or revert the uncommitted changes first.")
        }
        return state
    }

    // Explicit destination and empty refmap: even if config changes during the
    // fetch, never apply its implicit mappings, prune, fetch tags or recurse.
    static func fetchOrigin(cwd: String, branch: String?, allowOptionLikeName: Bool = false) throws {
        guard try Configuration(cwd).origin(cwd) != nil else { throw changed }
        let name = branch ?? "*"
        if let branch {
            if allowOptionLikeName {
                guard !branch.isEmpty, branch != "HEAD", !branch.contains("\0"),
                      (try? raw(["check-ref-format", "refs/heads/\(branch)"], cwd: cwd)) != nil else {
                    throw Failure(message: "“\(branch)” isn’t a valid branch name.")
                }
            } else {
                try checkName(branch, cwd: cwd)
            }
            if (try? raw(["symbolic-ref", "--quiet", "refs/remotes/origin/\(branch)"], cwd: cwd)) != nil {
                throw changed
            }
        }
        try rejectUnsafeOriginSymrefs(cwd: cwd, branch: branch)
        try git(["fetch", "--quiet", "--no-progress", "--no-tags", "--no-prune", "--no-recurse-submodules",
                 "--refmap=", "--", "origin", "+refs/heads/\(name):refs/remotes/origin/\(name)"],
                cwd: cwd, timeout: GitWorktree.networkTimeout * (branch == nil ? 3 : 1))
    }

    /// Reject live and dangling symrefs under `refs/remotes/origin/` (except a safe `origin/HEAD`
    /// pointing inside `refs/remotes/origin/`) so a fetch cannot follow one into `refs/heads/`.
    private static func rejectUnsafeOriginSymrefs(cwd: String, branch: String?) throws {
        let refs: String = try git(["for-each-ref", "--format=%(refname) %(symref)", "refs/remotes/origin"], cwd: cwd)
        for line in refs.split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count > 1 else { continue }
            if fields[0] == "refs/remotes/origin/HEAD",
               fields[1].hasPrefix("refs/remotes/origin/"),
               fields[1] != "refs/remotes/origin/HEAD" { continue }
            if branch == nil || fields[0] == "refs/remotes/origin/\(branch!)" { throw changed }
        }
        guard branch == nil else { return }
        // `for-each-ref` omits dangling loose symrefs; scan loose ref files under refs/remotes/origin too.
        let commonDir = try git(["rev-parse", "--path-format=absolute", "--git-common-dir"], cwd: cwd)
        let originDir = URL(fileURLWithPath: commonDir).appendingPathComponent("refs/remotes/origin")
        guard FileManager.default.fileExists(atPath: originDir.path) else { return }
        guard let enumerator = FileManager.default.enumerator(
            at: originDir, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey],
            options: []
        ) else { throw changed }
        let prefix = Data("ref:".utf8)
        let basePath = originDir.standardizedFileURL.path + "/"
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            if values.isSymbolicLink == true { throw changed }
            guard values.isRegularFile == true else { continue }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let head = try handle.read(upToCount: 4) ?? Data()
            guard head == prefix else { continue }
            let rel = String(url.standardizedFileURL.path.dropFirst(basePath.count))
            let ref = "refs/remotes/origin/\(rel)"
            if rel == "HEAD",
               let target = try? git(["symbolic-ref", "--quiet", ref], cwd: cwd),
               target.hasPrefix("refs/remotes/origin/"), target != ref { continue }
            throw changed
        }
    }

    private static func fetch(_ cwd: String, branch: String?) throws {
        try fetchOrigin(cwd: cwd, branch: branch)
    }

    public static func fetchBase(cwd: String, base: String) throws {
        _ = try checkout(cwd)
        try fetch(cwd, branch: base)
    }

    /// Opaque, local-only confirmation. No comparison base or client refspec.
    public struct SyncConfirmation: Sendable {
        fileprivate let checkout: Checkout
        public let tip: String
        public var branch: String { checkout.branch }
        public var head: String { checkout.head }
    }

    public static func confirmSync(cwd: String) throws -> SyncConfirmation {
        let state = try checkout(cwd)
        guard state.origin != nil, state.remote == [Data("origin".utf8)],
              state.merge == [Data("refs/heads/\(state.branch)".utf8)] else {
            throw Failure(message: "Sync requires a same-name upstream on origin.")
        }
        return try SyncConfirmation(checkout: state, tip: tip("refs/remotes/origin/\(state.branch)", cwd: cwd))
    }

    public enum SyncMethod: Sendable { case pull, merge, rebase }

    public static func sync(cwd: String, expected: SyncConfirmation, method: SyncMethod) throws -> Update {
        func validate() throws {
            let current = try confirmSync(cwd: cwd)
            guard current.checkout == expected.checkout, current.tip == expected.tip,
                  try ready(cwd) == expected.checkout else { throw changed }
        }
        try validate()
        try fetch(cwd, branch: expected.branch)
        guard try git(["rev-parse", "--verify", "FETCH_HEAD"], cwd: cwd) == expected.tip else { throw changed }
        try validate()
        return try integrate(cwd, state: expected.checkout, target: expected.tip, method: method, timeout: nil)
    }

    /// The Mac sheet records both tips after its preview fetch. A later
    /// change requires another review, not a different target on the same click.
    public struct UpdateConfirmation: Sendable {
        fileprivate let checkout: Checkout
        fileprivate let ref: String
        fileprivate let tip: String
    }

    public static func confirmUpdate(cwd: String, base: String, requireOrigin: Bool = false) throws -> UpdateConfirmation {
        try checkName(base, cwd: cwd)
        let state = try checkout(cwd)
        guard !state.branch.utf8.elementsEqual(base.utf8) else { throw changed }
        let ref = try baseRef(cwd: cwd, base: base, state: state, requireOrigin: requireOrigin)
        return try UpdateConfirmation(checkout: state, ref: ref, tip: tip(ref, cwd: cwd))
    }

    // A local-only recorded branch stays local. Never substitute it after an
    // origin fetch fails, or when the base explicitly requires origin.
    private static func baseRef(cwd: String, base: String, state: Checkout, requireOrigin: Bool = false) throws -> String {
        let local = "refs/heads/\(base)"
        let remote = "refs/remotes/origin/\(base)"
        if requireOrigin {
            guard state.origin != nil else { throw changed }
            return remote
        }
        guard state.origin != nil else { return local }
        let refs = try git(["for-each-ref", "--format=%(refname)", remote, local], cwd: cwd).split(separator: "\n")
        if refs.contains(where: { $0.utf8.elementsEqual(remote.utf8) }) { return remote }
        return refs.contains(where: { $0.utf8.elementsEqual(local.utf8) }) ? local : remote
    }

    /// Existing Update from base only. A device must not silently use a cached
    /// origin tip. A repository without origin can still update from a local base.
    public static func update(cwd: String, base: String, rebase: Bool, timeout: TimeInterval? = nil,
                              requiresFetch: Bool = false, expectedBranch: String? = nil,
                              confirmation: UpdateConfirmation? = nil, requireOrigin: Bool = false) throws -> Update {
        try checkName(base, cwd: cwd)
        let state = try ready(cwd)
        guard expectedBranch.map({ $0.utf8.elementsEqual(state.branch.utf8) }) ?? true,
              !state.branch.utf8.elementsEqual(base.utf8) else { throw changed }
        let ref = try baseRef(cwd: cwd, base: base, state: state, requireOrigin: requireOrigin)
        if let confirmation {
            guard confirmation.checkout == state, confirmation.ref.utf8.elementsEqual(ref.utf8),
                  try tip(ref, cwd: cwd) == confirmation.tip else { throw changed }
        }
        let remoteRef = "refs/remotes/origin/\(base)"
        let target: String
        if ref == remoteRef {
            let cached = try? tip(remoteRef, cwd: cwd)
            do {
                try fetch(cwd, branch: base)
            } catch {
                guard !requiresFetch, let cached, confirmation == nil || confirmation?.tip == cached,
                      try tip(remoteRef, cwd: cwd) == cached,
                      try ready(cwd) == state else { throw error }
                return try integrate(cwd, state: state, target: cached, method: rebase ? .rebase : .merge, timeout: timeout)
            }
            target = try tip(remoteRef, cwd: cwd)
            guard try git(["rev-parse", "--verify", "FETCH_HEAD"], cwd: cwd) == target else { throw changed }
        } else {
            target = try tip(ref, cwd: cwd)
        }
        guard try ready(cwd) == state, confirmation == nil || confirmation?.tip == target else { throw changed }
        return try integrate(cwd, state: state, target: target, method: rebase ? .rebase : .merge, timeout: timeout)
    }

    private static func integrate(_ cwd: String, state: Checkout, target: String, method: SyncMethod, timeout: TimeInterval?) throws -> Update {
        let arguments: [String]
        switch method {
        case .pull:
            try git(["merge-base", "--is-ancestor", state.head, target], cwd: cwd)
            arguments = ["merge", "--ff-only", "--no-squash", "--no-autostash", target]
        case .merge: arguments = ["merge", "--no-edit", "--no-squash", "--no-autostash", target]
        case .rebase: arguments = ["rebase", "--no-autostash", "--no-update-refs", target]
        }
        do {
            try git(arguments, cwd: cwd, timeout: timeout ?? writeTimeout)
        } catch let failure as Failure where failure.timedOut || method == .pull {
            // Killed part-way, git leaves the rebase or merge behind: that is not a conflict.
            throw failure
        } catch {
            let expectedKind: Conflict.Kind = method == .rebase ? .rebase : .merge
            guard let stopped = conflict(cwd: cwd), stopped.kind == expectedKind else { throw error }
            // A signer or hook that fails stops git too, with nothing unmerged: undo it and report git's reason.
            // What is in progress is this Update's own, begun on a clean tree.
            if stopped.files.isEmpty, (try? abort(cwd: cwd, stopped.kind)) != nil { throw error }
            return .conflict(stopped)
        }
        let after = try checkout(cwd)
        guard after.branch.utf8.elementsEqual(state.branch.utf8),
              after.directory == state.directory, after.origin == state.origin,
              after.remote == state.remote, after.merge == state.merge else { throw changed }
        if method == .pull {
            guard after.head == target, try ready(cwd) == after else { throw changed }
        } else {
            try git(["merge-base", "--is-ancestor", target, after.head], cwd: cwd)
        }
        return .done
    }

    /// `git rebase --abort` or `git merge --abort`: the branch exactly as it was before Update.
    public static func abort(cwd: String, _ kind: Conflict.Kind) throws {
        try git([kind == .rebase ? "rebase" : "merge", "--abort"], cwd: cwd, timeout: writeTimeout)
    }

    /// Switch to `name`; a remote branch ("origin/x") switches to its local copy, made to track it
    /// when there is none. git refuses a branch another worktree has, or changes it would overwrite.
    /// Returns the local branch now checked out.
    @discardableResult
    public static func switchBranch(cwd: String, to name: String) throws -> String {
        if conflict(cwd: cwd) != nil { throw Failure(message: "A rebase or merge is in progress here. Finish or abort it first.") }
        if name.hasPrefix("origin/") {
            let local = String(name.dropFirst("origin/".count))
            try checkName(local, cwd: cwd)
            _ = try tip("refs/remotes/origin/\(local)", cwd: cwd)
            if try hasLocalBranch(local, cwd: cwd) {
                _ = try tip("refs/heads/\(local)", cwd: cwd)
                try git(["switch", "--no-progress", "--no-guess", "--", local], cwd: cwd, timeout: writeTimeout)
                return local
            }
            guard (try? raw(["symbolic-ref", "--quiet", "refs/heads/\(local)"], cwd: cwd)) == nil else { throw changed }
            try git(["switch", "--no-progress", "--no-guess", "--create", local, "--track", "refs/remotes/origin/\(local)"], cwd: cwd, timeout: writeTimeout)
            return local
        }
        try checkName(name, cwd: cwd)
        _ = try tip("refs/heads/\(name)", cwd: cwd)
        try git(["switch", "--no-progress", "--no-guess", "--", name], cwd: cwd, timeout: writeTimeout)
        return name
    }

    /// `git switch -c <name>` from HEAD, carrying uncommitted changes along.
    public static func createBranch(cwd: String, name: String) throws {
        if conflict(cwd: cwd) != nil { throw Failure(message: "A rebase or merge is in progress here. Finish or abort it first.") }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = invalidName(trimmed, cwd: cwd) { throw Failure(message: problem) }
        try git(["switch", "--no-progress", "--no-guess", "--create", trimmed], cwd: cwd, timeout: writeTimeout)
    }

    /// `git branch -m <old> <new>`: the local branch only; a pushed one keeps its remote name.
    public static func renameBranch(cwd: String, from old: String, to new: String) throws {
        if conflict(cwd: cwd) != nil { throw Failure(message: "A rebase or merge is in progress here. Finish or abort it first.") }
        try checkName(old, cwd: cwd)
        let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = invalidName(trimmed, cwd: cwd) { throw Failure(message: problem) }
        if try hasLocalBranch(old, cwd: cwd) {
            _ = try tip("refs/heads/\(old)", cwd: cwd)
        } else {
            guard (try? raw(["symbolic-ref", "--quiet", "--no-recurse", "HEAD"], cwd: cwd)) == Data(("refs/heads/\(old)\n").utf8) else {
                throw Failure(message: "Branch “\(old)” doesn’t exist.")
            }
        }
        try git(["branch", "--move", "--", old, trimmed], cwd: cwd)
    }

    /// `git fetch origin`: the picker's Fetch from origin. Remote-tracking refs only.
    public static func fetchAll(cwd: String) throws {
        try fetch(cwd, branch: nil)
    }

    // MARK: Running

    private static func isValidBranchName(_ name: String, cwd: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-") && !name.contains("\0")
            && (try? raw(["check-ref-format", "--branch", name], cwd: cwd)) == Data((name + "\n").utf8)
    }

    static func checkName(_ name: String, cwd: String) throws {
        guard isValidBranchName(name, cwd: cwd) else {
            throw Failure(message: "“\(name)” isn’t a valid branch name.")
        }
    }

    @discardableResult
    public static func git(_ arguments: [String], cwd: String, timeout: TimeInterval = 60, env: [String: String]? = nil) throws -> String {
        String(decoding: try raw(arguments, cwd: cwd, timeout: timeout, env: env), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func raw(_ arguments: [String], cwd: String, timeout: TimeInterval = 60, env: [String: String]? = nil) throws -> Data {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // A rebase or merge never stops for an editor: merges keep git's message.
        environment["GIT_EDITOR"] = "true"
        if let env { for (key, value) in env { environment[key] = value } }
        // Hooks, filters and signing tools are on the person's PATH, which an app opened from Finder lacks.
        if let path = LoginShell.path { environment["PATH"] = path }
        let result: BoundedCommand.Result
        do {
            result = try BoundedCommand.run(["/usr/bin/git", "-C", (cwd as NSString).expandingTildeInPath] + arguments,
                                            environment: environment, timeout: timeout, outputLimit: 8 << 20)
        } catch {
            var failure = Failure(message: "git stopped: \(error)")
            failure.timedOut = error as? BoundedCommand.Failure == .timedOut
            throw failure
        }
        guard result.status == 0 else {
            let errors = GitOutputText.failure(String(decoding: result.errors, as: UTF8.self))
            let output = GitOutputText.failure(String(decoding: result.output, as: UTF8.self))
            let text = errors.isEmpty ? output : errors
            throw Failure(message: text.isEmpty ? "git \(arguments.first ?? "") failed (exit \(result.status))." : text)
        }
        return result.output
    }
}

/// What git says once the card opens: the lines changed since the base, and how far behind it the
/// branch is. `base` nil when no base resolves (no origin, no such branch).
public struct BranchCardGit: Equatable, Sendable {
    public var sync: BranchSyncStatus?
    public var featureBranch: String?
    public var additions = 0
    public var deletions = 0
    public var base: String?
    public var behind = 0
    /// Legacy Push eligibility, including first publish. Never display this as a sync count.
    public var ahead = 0
    /// When this checkout last fetched the branch it is on; nil when its last fetch was of something else.
    public var fetchedAt: Date?

    public init(additions: Int = 0, deletions: Int = 0, base: String? = nil, behind: Int = 0, ahead: Int = 0) {
        self.additions = additions
        self.deletions = deletions
        self.base = base
        self.behind = behind
        self.ahead = ahead
    }
}

/// The card's git reads, in one checkout. Blocking; call off the main thread.
public enum BranchCardGitReader {
    private enum ReadPurpose { case update, status(String?) }

    /// Original base lookup for the Update sheet. Never consult the Changes preference here.
    public static func read(cwd: String, base: String?, executable: String = "/usr/bin/git") -> BranchCardGit {
        read(cwd: cwd, base: base, executable: executable, purpose: .update)
    }

    public static func status(cwd: String, base: String?, changesBase: String?) -> BranchCardGit {
        read(cwd: cwd, base: base, executable: "/usr/bin/git", purpose: .status(changesBase))
    }

    /// Test seam inside a card read: after the status read, before its push confirmation.
    /// Production passes nil.
    public enum ReadPhase: Sendable { case didReadStatus }

    /// The card's read with its push binding: status, conflict and the confirmation Push binds to.
    /// The confirmation brackets the status read, so both describe the same checkout, HEAD and
    /// destination; a change mid-read retries, and persistent instability binds nothing (Push then
    /// refuses until the card reads again). Blocking; call off the main thread.
    public static func stableRead(cwd: String, branch: String, base: String?, changesBase: String?,
                                  attempts: Int = 3, onPhase: ((ReadPhase) -> Void)? = nil)
        -> (git: BranchCardGit, conflict: BranchGit.Conflict?, pushConfirmation: BranchGit.PushConfirmation?) {
        for _ in 0..<max(1, attempts) {
            let before = try? BranchGit.confirmPush(cwd: cwd, branch: branch)
            let read = status(cwd: cwd, base: base, changesBase: changesBase)
            let conflict = BranchGit.conflict(cwd: cwd)
            onPhase?(.didReadStatus)
            let after = try? BranchGit.confirmPush(cwd: cwd, branch: branch)
            if before == after { return (read, conflict, after) }
        }
        return (status(cwd: cwd, base: base, changesBase: changesBase), BranchGit.conflict(cwd: cwd), nil)
    }

    private static func read(cwd: String, base: String?, executable: String, purpose: ReadPurpose) -> BranchCardGit {
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_TERMINAL_PROMPT"] = "0"
        // The diffstat runs the repository's filters (Git LFS), from the person's PATH.
        if let path = LoginShell.path { environment["PATH"] = path }
        let directory = (cwd as NSString).expandingTildeInPath
        func git(_ arguments: [String]) -> String? {
            guard let result = try? BoundedCommand.run([executable, "--no-optional-locks", "-C", directory] + arguments,
                                                       environment: environment, timeout: 10, outputLimit: 1 << 20),
                  result.status == 0 else { return nil }
            return String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // The thread's base preference, worktree override else space (origin's copy first, or remote-only
        // when prefixed `origin/`); else origin's default branch. An explicit base never falls back to the
        // default when it is missing. Always qualify refs so tags or options never match.
        let candidates: [String]
        if let base {
            let remoteOnly = base.hasPrefix("origin/")
            let name = baseName(base)
            if !name.isEmpty, !name.hasPrefix("-"), !name.contains("\0"),
               git(["check-ref-format", "--branch", name]) == name {
                candidates = remoteOnly ? ["refs/remotes/origin/\(name)"] : ["refs/remotes/origin/\(name)", "refs/heads/\(name)"]
            } else {
                candidates = []
            }
        } else if let full = git(["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"]),
                  full.hasPrefix("refs/remotes/origin/"), full != "refs/remotes/origin/HEAD" {
            candidates = [full]
        } else {
            candidates = []
        }
        let ref = candidates.first {
            git(["symbolic-ref", "--quiet", $0]) == nil && git(["rev-parse", "--verify", "--quiet", "\($0)^{commit}"]) != nil
        }
        var status = BranchCardGit()
        if let ref {
            status.base = ref.hasPrefix("refs/remotes/origin/") ? String(ref.dropFirst("refs/remotes/origin/".count))
                : ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count))
                : baseName(ref)
            status.behind = git(["rev-list", "--count", "HEAD..\(ref)"]).flatMap { Int($0) } ?? 0
        }
        status.ahead = (git(["rev-list", "--count", "@{upstream}..HEAD"]) ?? ref.flatMap { git(["rev-list", "--count", "\($0)..HEAD"]) })
            .flatMap { Int($0) } ?? 0
        guard case .status(let preference) = purpose else {
            let from = ref.flatMap { git(["merge-base", $0, "HEAD"]) } ?? "HEAD"
            (status.additions, status.deletions) = shortstat(git(["diff", "--shortstat", from]) ?? "")
            return status
        }

        // Leave the legacy Update base/lag and Push eligibility above untouched.
        status.sync = tracking(git)
        if let upstream = status.sync?.upstream {
            status.fetchedAt = fetchedUpstreamAt(upstream: upstream, directory: directory, git: git)
        }
        var from = "HEAD"
        if let branch = status.sync?.branch, let comparison = ChangesService.comparisonBase(preference, git: git),
           branch != comparison.branch {
            status.featureBranch = branch
            from = git(["merge-base", comparison.oid, "HEAD"]) ?? "HEAD"
        }
        // Use the Changes snapshot rules (including size limits and nested repositories)
        // only when git diff would omit untracked files. Never write the user's index.
        var args = ["diff", "--shortstat", from]
        if git(["ls-files", "-z", "--others", "--exclude-standard", "--full-name", "--", ":/"]) != "",
           let tree = try? snapshotTree(directory) {
            args.append(tree)
        }
        (status.additions, status.deletions) = shortstat(git(args) ?? "")
        return status
    }

    private static func snapshotTree(_ directory: String) throws -> String {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let changes = ChangesService(directory: temp)
        return try changes.snapshot(changes.repository(directory)).tree
    }

    /// FETCH_HEAD's date, if the last fetch read the branch's own upstream: its remote branch from its
    /// remote's URL. A local branch tracking another name still matches its upstream (`myfix` tracking
    /// `origin/main` reads "branch 'main'"); the same branch name fetched from another remote does not.
    /// Nil for a local upstream, an unreadable FETCH_HEAD, or anything that does not verify.
    /// Remote URLs are compared in memory only, never kept or logged.
    private static func fetchedUpstreamAt(upstream: String, directory: String, git: ([String]) -> String?) -> Date? {
        // Remote-tracking upstreams read "refs/remotes/<remote>/<branch…>"; a remote name with a slash
        // mis-splits and fails the URL match below, omitting the age rather than misdating it.
        guard upstream.hasPrefix("refs/remotes/") else { return nil }
        let rest = String(upstream.dropFirst("refs/remotes/".count))
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let remote = String(rest[..<slash]), branch = String(rest[rest.index(after: slash)...])
        // The remote reaches a command line: never an option, control byte, or blank.
        guard !remote.hasPrefix("-"), !remote.isEmpty, remote.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7f }),
              let path = git(["rev-parse", "--git-path", "FETCH_HEAD"]),
              let text = try? String(contentsOf: URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: directory, isDirectory: true)),
                                       encoding: .utf8),
              let want = git(["remote", "get-url", remote]).map(Self.normalizedRemoteURL) else { return nil }
        for line in text.split(separator: "\n") {
            // "<oid>\t[\tnot-for-merge]\tbranch '<branch>' of <url>": the branch matches literally (a quote
            // in a name fails closed), and the URL is git's effective, normalized form for that fetch.
            guard let mark = line.range(of: "branch '\(branch)' of ") else { continue }
            if normalizedRemoteURL(String(line[mark.upperBound...])) == want {
                let file = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: directory, isDirectory: true))
                return (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            }
        }
        return nil
    }

    /// Remote URLs as FETCH_HEAD records them: no trailing slashes, no trailing ".git".
    private static func normalizedRemoteURL(_ url: String) -> String {
        var rest = url
        while rest.hasSuffix("/") { rest.removeLast() }
        if rest.hasSuffix(".git") { rest.removeLast(".git".count) }
        while rest.hasSuffix("/") { rest.removeLast() }
        return rest
    }

    static func tracking(_ git: ([String]) -> String?) -> BranchSyncStatus? {
        guard let ref = git(["symbolic-ref", "-q", "HEAD"]), ref.hasPrefix("refs/heads/") else { return nil }
        let branch = String(ref.dropFirst("refs/heads/".count))
        guard let upstream = git(["for-each-ref", "--format=%(upstream)", ref]), !upstream.isEmpty else {
            return BranchSyncStatus(branch: branch, upstream: nil)
        }
        guard let tip = git(["show-ref", "--verify", "--hash", upstream]), ChangesService.isOID(tip),
              let counts = git(["rev-list", "--left-right", "--count", "HEAD...\(tip)"])?.split(whereSeparator: \.isWhitespace),
              counts.count == 2, let ahead = Int(counts[0]), let behind = Int(counts[1]) else {
            return BranchSyncStatus(branch: branch, upstream: upstream)
        }
        return BranchSyncStatus(branch: branch, upstream: upstream, ahead: ahead, behind: behind)
    }

    /// "origin/main" reads as "main".
    public static func baseName(_ ref: String) -> String { ref.hasPrefix("origin/") ? String(ref.dropFirst("origin/".count)) : ref }

    /// `git diff --shortstat`: " 3 files changed, 71 insertions(+), 8 deletions(-)".
    public static func shortstat(_ text: String) -> (additions: Int, deletions: Int) {
        var additions = 0, deletions = 0
        for part in text.split(separator: ",") {
            let words = part.split(separator: " ")
            guard let count = words.first.flatMap({ Int($0) }), let kind = words.dropFirst().first else { continue }
            if kind.hasPrefix("insertion") { additions = count } else if kind.hasPrefix("deletion") { deletions = count }
        }
        return (additions, deletions)
    }
}
