import CryptoKit
import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestKit
import ShepherdTestSupport

/// A dispatch that carries the checkout it was sent from (slice 4c), between two real scratch hosts that share an origin: an unpushed
/// commit, an edit, an untracked file, an ignored `.env` and a `node_modules` arrive in the worktree the other Mac builds, byte for
/// byte, and the thread there doesn't start until the sender's digest has been checked.
@Suite("Fleet snapshot transfer", .mainActorExclusive)
@MainActor
struct FleetSnapshotTransferTests {
    typealias Mac = FleetDispatchTests.Mac
    static let ignores = ".env\nnode_modules/\n*.log\n.build/\nsecrets.local\n"

    // MARK: Fixtures

    /// Two paired Macs whose origin ignores `.env`, `node_modules` and friends.
    static func pair(sendWork: Bool = true, extra: [String: String] = [:]) async throws -> (a: Mac, b: Mac, origin: FleetDispatchTests.Origin) {
        try await FleetDispatchTests.pair(sendWork: sendWork, originExtra: [".gitignore": ignores, "src/app.ts": "export const app = 1\n", "bin/run.sh": "#!/bin/sh\necho run\n"].merging(extra) { $1 })
    }

    /// The dispatch engine of a Mac, read on its server queue.
    static func engine<T>(_ mac: Mac, _ body: (FleetDispatch) -> T) -> T? {
        mac.server.queue.sync { mac.server.fleet.map { body($0.dispatch) } }
    }

    static func write(_ text: String, to path: String, in folder: URL, executable: Bool = false) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
        if executable { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
    }

    static func writeBinary(_ count: Int, to path: String, in folder: URL, seed: UInt8 = 7) throws {
        var bytes = [UInt8](repeating: 0, count: count)
        var state: UInt64 = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1
        for index in 0..<count { state = state &* 6364136223846793005 &+ 1442695040888963407; bytes[index] = UInt8(truncatingIfNeeded: state >> 33) }
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: url)
    }

    /// A `node_modules` of made-up packages: files, an executable, a link, a binary.
    static func nodeModules(in folder: URL, packages: Int = 3) throws {
        for index in 0..<packages {
            try write("module.exports = \(index)\n", to: "node_modules/pkg\(index)/index.js", in: folder)
            try write("{\"name\":\"pkg\(index)\"}\n", to: "node_modules/pkg\(index)/package.json", in: folder)
        }
        try write("#!/bin/sh\necho tool\n", to: "node_modules/pkg0/bin/tool.sh", in: folder, executable: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("node_modules/.bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("node_modules/.bin/tool").path, withDestinationPath: "../pkg0/bin/tool.sh")
        try writeBinary(40_000, to: "node_modules/pkg1/native.bin", in: folder, seed: 3)
    }

    /// What a folder holds, by relative path: kind, content hash or link target, executable bit. `.git` is left out.
    struct Tree: Equatable {
        var entries: [String: String] = [:]
    }

    /// The paths two trees differ at, with what each holds there (for a failure message).
    static func difference(_ built: Tree, _ expected: Tree) -> [String] {
        Set(built.entries.keys).union(expected.entries.keys).sorted().compactMap { path in
            built.entries[path] == expected.entries[path] ? nil : "\(path): built \(built.entries[path] ?? "missing"), expected \(expected.entries[path] ?? "missing")"
        }
    }

    static func tree(of folder: URL, skipping skip: Set<String> = []) throws -> Tree {
        var tree = Tree()
        let manager = FileManager.default
        let root = folder.resolvingSymlinksInPath().path
        guard let walker = manager.enumerator(atPath: root) else { return tree }
        for case let relative as String in walker {
            if relative == ".git" || relative.hasPrefix(".git/") { if relative == ".git" { walker.skipDescendants() }; continue }
            if skip.contains(where: { relative == $0 || relative.hasPrefix($0 + "/") }) { continue }
            let path = root + "/" + relative
            let attributes = try manager.attributesOfItem(atPath: path)
            switch attributes[.type] as? FileAttributeType {
            case .typeSymbolicLink: tree.entries[relative] = "link:" + (try manager.destinationOfSymbolicLink(atPath: path))
            case .typeDirectory: tree.entries[relative] = "dir"
            default:
                let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                tree.entries[relative] = "file:\(mode & 0o100 != 0 ? "x" : "-"):" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
        }
        return tree
    }

    /// Sends one dispatch from `a`'s thread to the Mac mini and returns when the thread is running there.
    static func send(from a: Mac, to b: Mac, key: String = "snap", timeout: Duration = .seconds(60)) async throws -> (parent: FleetDispatchTests.Parent, thread: Agent) {
        let parent = try await a.parent()
        try parent.hello()
        _ = try parent.info(try await parent.dispatch("Fix the flaky payment test.", key: key, title: "Fix flaky payment test", host: "Mac mini"))
        return (parent, try await b.runningThread(timeout: timeout))
    }

    static func porcelain(_ folder: URL) throws -> [String] {
        try git(["status", "--porcelain", "--untracked-files=all"], in: folder).split(separator: "\n").map(String.init).sorted()
    }

    // MARK: Byte for byte

    @Test func aCheckoutWithAnUnpushedCommitEditsNewFilesAndIgnoredFilesArrivesByteForByteWithItsDigest() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        // An unpushed commit, a tracked edit, a deletion, an untracked file, an empty file, a binary, an ignored .env and a node_modules.
        try Self.write("# The guide\n", to: "docs/guide.md", in: a.folder)
        try git(["add", "docs/guide.md"], in: a.folder)
        try git(["commit", "-qm", "guide"], in: a.folder)
        try Self.write("# acme-web\nedited after the commit\n", to: "README.md", in: a.folder)
        try FileManager.default.removeItem(at: a.folder.appendingPathComponent("apps/web/index.js"))
        try Self.write("chmod only\n", to: "bin/run.sh", in: a.folder, executable: true)
        try Self.write("take notes\n", to: "NOTES.md", in: a.folder)
        try Self.write("", to: "empty.txt", in: a.folder)
        try Self.writeBinary(300_000, to: "assets/logo.bin", in: a.folder)
        try Self.write("API_KEY=made-up-value\n", to: ".env", in: a.folder)
        try Self.nodeModules(in: a.folder)
        let expected = try Self.tree(of: a.folder)

        let (_, thread) = try await Self.send(from: a, to: b)
        let worktree = URL(fileURLWithPath: try #require(thread.worktreePath))
        let built = try Self.tree(of: worktree)
        #expect(built == expected, "the worktree is the checkout, byte for byte; differs at \(Self.difference(built, expected))")
        // Git agrees: the same commit, the same edits, the same new files, nothing else.
        #expect(try Self.head(worktree) == Self.head(a.folder))
        #expect(try Self.porcelain(worktree) == Self.porcelain(a.folder))
        #expect(try git(["status", "--porcelain", "--ignored", "--untracked-files=all"], in: worktree).contains("!! .env"))
        // The unpushed commit came as objects and one ref, nothing else; the user's checkout is as it was.
        let refs = try git(["for-each-ref", "--format=%(refname)", "refs/fleet"], in: b.folder).split(separator: "\n")
        #expect(refs.count == 1)
        #expect(try Self.porcelain(b.folder).isEmpty)
        #expect(try git(["worktree", "list", "--porcelain"], in: b.folder).components(separatedBy: "worktree ").count == 3)
        // The records: the receiver measured its file part after the digest, the sender saw the sizes.
        try await FleetDispatchTests.wait("the receiver's record to move past preparing") { b.taken().first?.state != .preparing }
        let taken = try #require(b.taken().first)
        #expect(taken.fileMillis != nil, "fileMillis: \(String(describing: taken.fileMillis))")
        #expect([.running, .delivering, .done].contains(taken.state), "state: \(taken.state) \(String(describing: taken.failure))")
        #expect(taken.snapshotBytes != nil)
        #expect(a.sent().first?.failure == nil)
    }

    static func head(_ folder: URL) throws -> String { try FleetDispatchTests.head(folder) }

    // MARK: Failing safe

    @Test func aFlippedByteFailsWithSnapshotMismatchAndLeavesNoWorktreeAndNoAgent() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        try Self.write("take notes, then lose a bit of them\n", to: "NOTES.md", in: a.folder)
        _ = Self.engine(a) { $0.wire = { chunk in
            var chunk = chunk
            if chunk.offset == 0, !chunk.data.isEmpty { chunk.data[0] ^= 0xFF }
            return chunk
        } }
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "flip", host: "Mac mini")
        try await FleetDispatchTests.wait("the dispatch to fail") { a.sent().first?.state == .failed }
        #expect(a.sent().first?.failure == FleetDispatchCode.snapshotMismatch)
        #expect(b.taken().first?.failure == FleetDispatchCode.snapshotMismatch)
        // Nothing started there, and nothing is left behind: no thread, no worktree, no branch, no half received content.
        #expect(b.dispatched.isEmpty && !b.server.state.agents.contains { $0.dispatchedFrom != nil })
        #expect(try git(["worktree", "list", "--porcelain"], in: b.folder).components(separatedBy: "worktree ").count == 2)
        #expect(try git(["branch", "--list", "fleet/*"], in: b.folder).isEmpty)
        let blobs = try FileManager.default.contentsOfDirectory(atPath: b.host.dir.appendingPathComponent("fleet/snapshot-blobs").path)
        #expect(blobs.allSatisfy { !$0.hasSuffix(".part") } && blobs.isEmpty)
    }

    /// The Mac that receives holds an old checkout of the repository: nothing its content index knows matches the pinned commit's files, so the
    /// digest check reads every one of them back from git. Together they are more than one `git cat-file --batch` answer may be (the bound a
    /// command's output has), which failed the dispatch at once as `snapshot_failed` / `cat-file`.
    @Test func aCommitWhoseFilesTheTargetsIndexDoesNotHoldIsReadBackFromGitInPartsAndArrives() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        // The target's spare is at the commit it was made from (the repository's first); the pushed one differs from it by the large files.
        let canonical = PiHome.canonical(b.folder.path)
        try await FleetDispatchTests.wait("the target's spare", timeout: .seconds(60)) { Self.engine(b) { $0.spares.current(repo: canonical) } != nil }
        // 72 MiB over three files, each different, pushed: the target gets the commit from origin and has none of these blobs.
        for index in 0..<3 { try Self.writeLargeTracked(24, to: "assets/large\(index).bin", in: a.folder, seed: index) }
        try git(["add", "assets"], in: a.folder)
        try git(["commit", "-qm", "large files"], in: a.folder)
        try git(["push", "-q", "origin", "HEAD"], in: a.folder)
        try Self.write("take notes\n", to: "NOTES.md", in: a.folder)
        let expected = try Self.tree(of: a.folder)

        let thread: Agent
        do { thread = try await Self.send(from: a, to: b, timeout: .seconds(45)).thread } catch {
            Issue.record("the dispatch ended \(a.sent().first?.state.rawValue ?? "unsent"): \(a.sent().first?.failure ?? "no failure") \(a.sent().first?.failureDetail ?? "")")
            throw error
        }
        let worktree = URL(fileURLWithPath: try #require(thread.worktreePath))
        let built = try Self.tree(of: worktree)
        #expect(built == expected, "differs at \(Self.difference(built, expected))")
        #expect(try Self.head(worktree) == Self.head(a.folder))
        #expect(a.sent().first?.failure == nil && b.taken().first?.failure == nil)
        // The files that differ from the spare were written from the repository's objects, and the spare was what the worktree started from.
        let id = try #require(a.sent().first?.id)
        let stats = try #require(Self.engine(b) { $0.applyStats[id] } ?? nil)
        #expect(stats.usedSpare && stats.filesWritten == 3 && stats.bytesWritten == 3 * (24 << 20), "stats: \(stats)")
    }

    /// `megabytes` MiB that compress well and that no other seed's file shares.
    static func writeLargeTracked(_ megabytes: Int, to path: String, in folder: URL, seed: Int) throws {
        var bytes = [UInt8](repeating: 0, count: megabytes << 20)
        for index in 0..<64 { bytes[index] = UInt8(truncatingIfNeeded: seed &* 31 &+ index &+ 1) }
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(bytes).write(to: url)
    }

    @Test func aSnapshotAboveTheCapSendsNothingAndOneAboveTheWarningSizeSendsAndSaysSo() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let parent = try await a.parent()
        try parent.hello()
        try Self.writeBinary(50_000, to: "big/blob.bin", in: a.folder)
        try Self.write("small\n", to: "NOTES.md", in: a.folder)
        // Past the cap: refused before anything is sent, naming the biggest path.
        _ = Self.engine(a) { $0.caps = (warn: 1_000, refuse: 20_000) }
        guard case .error(_, FleetDispatchCode.snapshotTooLarge, let message) = try await parent.dispatch("Fix it.", key: "big", host: "Mac mini") else {
            Issue.record("a dispatch over the cap was not refused"); return
        }
        #expect(message.contains("big/blob.bin") || a.sent().first?.failureDetail?.contains("big/blob.bin") == true)
        #expect(a.sent().first?.failure == FleetDispatchCode.snapshotTooLarge && a.sent().first?.failureDetail?.contains("big/blob.bin:50000") == true)
        #expect(b.taken().isEmpty && b.dispatched.isEmpty, "the other Mac was never asked")
        // Above the warning size but under the cap: it goes, and the record says it was large.
        _ = Self.engine(a) { $0.caps = (warn: 1_000, refuse: 10_000_000) }
        _ = try await parent.dispatch("Fix it.", key: "warn", host: "Mac mini")
        try await FleetDispatchTests.wait("the Mac mini to run it") { b.dispatched.count == 1 }
        let sent = try #require(a.sent().first { $0.state != .failed })
        #expect(sent.sendWarning && (sent.snapshotBytes ?? 0) > 50_000)
    }

    @Test func aManifestThatClaimsMoreThanTheTargetHoldsIsRepairedByAskingForTheContentNotFailed() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let bID = try await b.hostID()
        let repo = FleetDispatchTests.repoKey
        let contents = "a file the other Mac does not have\n"
        try Self.write(contents, to: "src/claimed.ts", in: a.folder)
        // The sender's copy of the target's manifest is made to claim the content.
        let claimed = FleetHash(of: Data(contents.utf8)).prefix
        try await FleetDispatchTests.wait("the sender to hold the target's manifest") {
            a.server.queue.sync { a.server.fleet?.index.peerHead(of: bID, repo: repo) != nil }
        }
        let accepted = a.server.queue.sync { () -> Bool in
            guard let index = a.server.fleet?.index, let head = index.peerHead(of: bID, repo: repo), let held = index.manifest(of: bID, repo: repo) else { return false }
            var prefixes = Array(held.prefixes)
            prefixes.append(claimed)
            let update = FleetRepoManifestUpdate(repo: repo, kind: .full, generation: head.generation + 100, seq: 1, added: FleetHashPrefix.pack(prefixes),
                                                 digest: FleetManifest(prefixes).digest)
            return !index.received(update, from: bID).resend
        }
        try #require(accepted, "the sender holds the target's manifest")
        let (_, thread) = try await Self.send(from: a, to: b)
        let worktree = URL(fileURLWithPath: try #require(thread.worktreePath))
        #expect(try String(contentsOf: worktree.appendingPathComponent("src/claimed.ts"), encoding: .utf8) == contents)
        #expect(a.sent().first?.failure == nil && b.taken().first?.failure == nil)
    }

    /// "closed" is the link's own refusal; `.disconnected` and `.timeout` are what the client throws for one that goes under a request.
    @Test(arguments: ["closed", "disconnected", "timeout"])
    func aLinkThatDropsMidTransferResumesWithoutSendingWhatAlreadyArrived(how: String) async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        for index in 0..<6 { try Self.writeBinary(600_000, to: "assets/part\(index).bin", in: a.folder, seed: UInt8(index + 1)) }
        let first = Locked<[FleetHash: Int]>([:])
        let cut = Locked(false)
        _ = Self.engine(a) { $0.wire = { chunk in
            if chunk.offset == 0 { first.withValue { $0[chunk.hash, default: 0] += 1 } }
            // The third content's second chunk: the link goes away once.
            if first.current.count == 3, chunk.offset > 0, !cut.current {
                cut.withValue { $0 = true }
                switch how {
                case "disconnected": throw RemoteHostClientError.disconnected
                case "timeout": throw RemoteHostClientError.timeout
                default: throw RemoteHostClientError.rejected(code: "closed", message: "The link went away.")
                }
            }
            return chunk
        } }
        let (_, thread) = try await Self.send(from: a, to: b, timeout: .seconds(90))
        #expect(cut.current, "the link was cut")
        // Each content started once, except the one the cut interrupted.
        let counts = first.current
        #expect(counts.count == 6 && counts.values.filter { $0 > 1 }.count <= 1 && counts.values.max() ?? 0 <= 2)
        let worktree = URL(fileURLWithPath: try #require(thread.worktreePath))
        let built = try Self.tree(of: worktree)
        let expected = try Self.tree(of: a.folder)
        #expect(built == expected, "differs at \(Self.difference(built, expected))")
    }

    // MARK: Sent again

    static func expectEdits(in thread: Agent) throws {
        let worktree = URL(fileURLWithPath: try #require(thread.worktreePath))
        #expect(try String(contentsOf: worktree.appendingPathComponent("NOTES.md"), encoding: .utf8) == "take notes\n")
    }

    @Test func tryingAgainAfterAFailureStillSendsTheUncommittedEdits() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        try Self.write("take notes\n", to: "NOTES.md", in: a.folder)
        _ = Self.engine(a) { $0.wire = { chunk in
            var chunk = chunk
            if chunk.offset == 0, !chunk.data.isEmpty { chunk.data[0] ^= 0xFF }
            return chunk
        } }
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "again", host: "Mac mini")
        try await FleetDispatchTests.wait("the dispatch to fail") { a.sent().first?.state == .failed }
        _ = Self.engine(a) { $0.wire = nil }
        let failed = try #require(a.sent().first)
        _ = try await a.local.fleetAction(.retryDispatch(id: failed.id, host: nil))
        try Self.expectEdits(in: try await b.runningThread())
    }

    @Test func tryingAgainAfterATooLargeRefusalSendsTheCheckoutAsItIsNow() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        try Self.writeBinary(5_000, to: "big.bin", in: a.folder)
        _ = Self.engine(a) { $0.caps = (500, 1_000) }
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "large", host: "Mac mini")
        try await FleetDispatchTests.wait("the dispatch to be refused") { a.sent().first?.failure == FleetDispatchCode.snapshotTooLarge }
        _ = Self.engine(a) { $0.caps = (FleetSnapshotCap.warnAbove, FleetSnapshotCap.refuseAbove) }
        try FileManager.default.removeItem(at: a.folder.appendingPathComponent("big.bin"))
        try Self.write("take notes\n", to: "NOTES.md", in: a.folder)
        try git(["add", "NOTES.md"], in: a.folder)
        try git(["commit", "-qm", "notes"], in: a.folder)
        let refused = try #require(a.sent().first)
        _ = try await a.local.fleetAction(.retryDispatch(id: refused.id, host: nil))
        let thread = try await b.runningThread()
        #expect(try Self.head(URL(fileURLWithPath: try #require(thread.worktreePath))) == Self.head(a.folder))
    }

    /// Mac A with an edit and a dispatch that waits for the Mac mini, which is off.
    private static func waitingWithEdits() async throws -> (a: Mac, b: Mac, origin: FleetDispatchTests.Origin, parent: FleetDispatchTests.Parent) {
        let (a, b, origin) = try await pair()
        try write("take notes\n", to: "NOTES.md", in: a.folder)
        let parent = try await a.parent()
        try parent.hello()
        b.stop(keepFiles: true)
        try await FleetDispatchTests.wait("A to see B's link down") { try await a.local.fleetRead().snapshot.peers.first?.link != .connected }
        _ = try await parent.dispatch("Fix it.", key: "later", host: "Mac mini")
        #expect(a.sent().first?.state == .waitingWake)
        return (a, b, origin, parent)
    }

    @Test func sendAfterTheSenderRestartsStillCarriesTheUncommittedEdits() async throws {
        let (a, b, origin, _) = try await Self.waitingWithEdits()
        let (dir, port) = (a.host.dir, a.port)
        a.stop(keepFiles: true)
        let restartedA = try await Mac("MacBook Pro", origin: origin, dir: dir, port: port)
        defer { restartedA.stop() }
        try await FleetDispatchTests.wait("the record to come back held") { restartedA.sent().first?.state == .heldRestart }
        let restartedB = try await Mac("Mac mini", origin: origin, dir: b.host.dir, port: b.port)
        defer { restartedB.stop() }
        try await FleetDispatchTests.waitForReports(restartedA, restartedB)
        let held = try #require(restartedA.sent().first)
        _ = try await restartedA.local.fleetAction(.retryDispatch(id: held.id, host: nil))
        try Self.expectEdits(in: try await restartedB.runningThread())
    }

    /// An update taken in place is no restart: what waited goes by itself, from the checkout it was pinned at.
    @Test func whatWaitedThroughAnUpdateGoesByItselfWithItsEdits() async throws {
        let (a, b, origin, _) = try await Self.waitingWithEdits()
        defer { a.stop() }
        // The next build has only what was saved.
        _ = Self.engine(a) { engine in
            engine.stop()
            engine.pins = [:]
            engine.start(tookOver: true)
        }
        #expect(a.sent().first?.state == .waitingWake)
        let restartedB = try await Mac("Mac mini", origin: origin, dir: b.host.dir, port: b.port)
        defer { restartedB.stop() }
        try Self.expectEdits(in: try await restartedB.runningThread())
    }

    /// Mac A with an edit whose transfer is held on the wire, which keeps both Macs from becoming another build.
    private static func stoppedMidTransfer() async throws -> (a: Mac, b: Mac, origin: FleetDispatchTests.Origin, gate: FleetTestGate) {
        let (a, b, origin) = try await pair()
        try write("take notes\n", to: "NOTES.md", in: a.folder)
        let gate = FleetTestGate()
        await gate.close()
        _ = engine(a) { engine in engine.wire = { chunk in await gate.pass(); return chunk } }
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "held", host: "Mac mini")
        try await FleetDispatchTests.wait("the files to be on their way") { await gate.waiting > 0 }
        #expect((engine(a) { $0.handoffBlocker } ?? nil) == "sending a thread to another Mac")
        #expect((engine(b) { $0.handoffBlocker } ?? nil) == "taking a thread from another Mac")
        return (a, b, origin, gate)
    }

    @Test func anUpdateWaitsForASnapshotOnItsWayAndASenderThatRestartsFinishesIt() async throws {
        let (a, b, origin, gate) = try await Self.stoppedMidTransfer()
        defer { b.stop() }
        let (dir, port) = (a.host.dir, a.port)
        a.stop(keepFiles: true)
        let restarted = try await Mac("MacBook Pro", origin: origin, dir: dir, port: port)
        defer { restarted.stop() }
        try Self.expectEdits(in: try await b.runningThread())
        try await FleetDispatchTests.wait("neither Mac to hold an update back") {
            (Self.engine(restarted) { $0.handoffBlocker } ?? nil) == nil && (Self.engine(b) { $0.handoffBlocker } ?? nil) == nil
        }
        await gate.open()
    }

    @Test func aReceiverThatRestartsMidTransferSaysItRestarted() async throws {
        let (a, b, origin, gate) = try await Self.stoppedMidTransfer()
        defer { a.stop() }
        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        let restarted = try await Mac("Mac mini", origin: origin, dir: dir, port: port)
        defer { restarted.stop() }
        #expect(restarted.taken().first?.failure == FleetDispatchCode.restarted)
        await gate.open()
    }

    @Test func aSenderThatCannotReadItsCheckoutAgainAfterARestartStopsTheOtherMacWaiting() async throws {
        let (a, b, origin, gate) = try await Self.stoppedMidTransfer()
        defer { b.stop() }
        let (dir, port, folder) = (a.host.dir, a.port, a.folder)
        a.stop(keepFiles: true)
        try FileManager.default.moveItem(at: folder, to: dir.appendingPathComponent("web-moved"))
        let restarted = try await Mac("MacBook Pro", origin: origin, dir: dir, port: port, checkout: false)
        defer { restarted.stop() }
        try await FleetDispatchTests.wait("the other Mac to stop waiting") { b.taken().first?.state == .cancelled }
        #expect(restarted.sent().first?.state == .failed)
        await gate.open()
    }

    @Test func tryingAgainWhileTheOtherMacIsOffStillTellsItToDropTheFirstTry() async throws {
        let (a, b, origin, gate) = try await Self.stoppedMidTransfer()
        defer { a.stop() }
        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        try await FleetDispatchTests.wait("A to see B's link down") { try await a.local.fleetRead().snapshot.peers.first?.link != .connected }
        let first = try #require(a.sent().first)
        _ = Self.engine(a) { engine in
            guard var record = engine.outbound[first.id] else { return }
            engine.endSending(&record, FleetDispatchCode.snapshotFailed, "made up")
        }
        _ = try await a.local.fleetAction(.retryDispatch(id: first.id, host: nil))
        #expect((Self.engine(a) { $0.owedCancels[first.id] } ?? nil) != nil)
        await gate.open()
        let restarted = try await Mac("Mac mini", origin: origin, dir: dir, port: port)
        defer { restarted.stop() }
        try await FleetDispatchTests.wait("the other Mac to be told") { Self.engine(a) { $0.owedCancels.isEmpty } == true }
    }

    /// The snapshot kept for the first Mac names the folder that Mac holds; the second has no such folder, so it is sent one made for it.
    @Test func sendingToAnotherMacAfterTheLinkDropsSendsWhatOnlyTheFirstMacHeld() async throws {
        let (a, b, origin) = try await Self.pair()
        defer { a.stop() }
        let c = try await Mac("Studio Mac", origin: origin)
        defer { c.stop() }
        try await a.pair(with: c)
        try await FleetDispatchTests.waitForReports(a, c)
        for folder in [a.folder, b.folder] { try Self.nodeModules(in: folder) }
        try await Self.waitForNodeModules(of: b, heldBy: a)
        let bID = try await b.hostID(), cID = try await c.hostID()
        try Self.write("take notes\n", to: "NOTES.md", in: a.folder)
        let gate = FleetTestGate()
        await gate.close()
        _ = Self.engine(a) { engine in engine.wire = { chunk in await gate.pass(); return chunk } }
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "elsewhere", host: "Mac mini")
        try await FleetDispatchTests.wait("the files to be on their way") { await gate.waiting > 0 }
        let first = try #require(a.sent().first)
        let named = Self.engine(a) { $0.snapshots[first.id]?.plan.manifest.directories.map(\.path) } ?? nil
        #expect(named == ["node_modules"])

        b.stop()
        try await FleetDispatchTests.wait("A to see B's link down") {
            try await a.local.fleetRead().snapshot.peers.first { $0.hostID == bID }?.link != .connected
        }
        _ = Self.engine(a) { $0.wire = nil }
        await gate.open()
        try await FleetDispatchTests.wait("the dispatch to wait for the first Mac") {
            a.sent().first?.state == .waitingWake && Self.engine(a) { $0.transferring.isEmpty } == true
        }

        _ = try await a.local.fleetAction(.retryDispatch(id: first.id, host: cID))
        let thread = try await c.runningThread(dispatch: first.id)
        let built = try Self.tree(of: URL(fileURLWithPath: try #require(thread.worktreePath)))
        let expected = try Self.tree(of: a.folder)
        #expect(built == expected, "differs at \(Self.difference(built, expected))")
        #expect(a.sent().first?.failure == nil)
    }

    /// A full Mac keeps nothing of what it answers, and Auto chooses again: the snapshot made for it leaves out the folder it holds,
    /// which the next Mac has not.
    @Test func workThatWaitsForRoomGoesToAnotherMacWithASnapshotMadeForIt() async throws {
        let (a, b, origin) = try await FleetDispatchTests.pair(busyA: 90, busyB: 10, originExtra: [".gitignore": Self.ignores])
        defer { a.stop(); b.stop() }
        let c = try await Mac("Studio Mac", origin: origin, busy: 40)
        defer { c.stop() }
        try await a.pair(with: c)
        try await FleetDispatchTests.waitForReports(a, c)
        for folder in [a.folder, b.folder] { try Self.nodeModules(in: folder) }
        try await Self.waitForNodeModules(of: b, heldBy: a)
        let aID = try await a.hostID(), bID = try await b.hostID()
        try Self.write("take notes\n", to: "NOTES.md", in: a.folder)
        Self.fill(b, from: aID)
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "room")
        let waiting = try await Self.waitForRoom(a)

        a.settings.withValue { $0.apply(.fleetWeight(hostID: bID, weight: .manualOnly)) }
        a.server.fleetHostSettingsChanged(a.settings.current)
        a.server.queue.sync { a.server.fleet?.dispatch.evaluate() }
        try await FleetDispatchTests.wait("the dispatch to go to C") { c.dispatched.count == 1 || a.sent().first?.state == .failed }
        #expect(a.sent().first?.failure == nil, "\(a.sent().first?.failureDetail ?? "")")
        let thread = try await c.runningThread(dispatch: waiting.id)
        let built = try Self.tree(of: URL(fileURLWithPath: try #require(thread.worktreePath)))
        let expected = try Self.tree(of: a.folder)
        #expect(built == expected, "differs at \(Self.difference(built, expected))")
    }

    /// Server queue: `mac` answers as one on an older build, and runs as many threads from the Mac `sender` as that admits.
    private static func fill(_ mac: Mac, from sender: UUID) {
        mac.server.queue.sync {
            mac.server.fleet?.dispatch.olderAdmissionLimit = 8
            for number in 0..<8 {
                var record = FleetDispatchRecord(parentHostID: sender, parentHostName: "MacBook Pro", state: .running, title: "Held \(number)", task: "",
                                                 repoKey: FleetDispatchTests.repoKey, createdAt: 1)
                record.remoteAgentID = AgentID()
                mac.server.fleet?.dispatch.inbound[record.id] = FleetDispatch.Inbound(record: record)
            }
        }
    }

    /// The one dispatch of `mac`, once a full Mac has turned it away and no try is under way.
    private static func waitForRoom(_ mac: Mac) async throws -> FleetDispatchRecord {
        var waiting: FleetDispatchRecord?
        try await FleetDispatchTests.wait("the dispatch to wait for room") {
            waiting = engine(mac) { engine -> FleetDispatchRecord? in
                guard let record = engine.outbound.values.first, record.state == .waitingRoom, engine.sending.isEmpty, engine.placing.isEmpty else { return nil }
                return record
            } ?? nil
            return waiting != nil
        }
        return try #require(waiting)
    }

    /// A full Mac is tried again every few seconds. The card doesn't show each try, and the copy goes again unless the checkout changed.
    @Test func workForAFullMacKeepsWaitingForRoomAndKeepsItsCopyUntilTheCheckoutChanges() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        try Self.write("take notes\n", to: "NOTES.md", in: a.folder)
        let aID = try await a.hostID()
        Self.fill(b, from: aID)
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "full", host: b.name)
        let id = try await Self.waitForRoom(a).id

        let states = Locked<(real: Set<FleetDispatchState>, shown: Set<FleetDispatchState>)>((real: [], shown: []))
        _ = Self.engine(a) { engine in
            engine.timings[id] = nil
            let onChange = Unchecked(value: engine.onChange)
            engine.onChange = { @Sendable [weak engine] in
                if let engine, let real = engine.outbound[id]?.state, let shown = engine.log().first?.state {
                    states.withValue { $0.real.insert(real); $0.shown.insert(shown) }
                }
                onChange.value?()
            }
            engine.evaluate()
        }
        try await FleetDispatchTests.wait("another try to be turned away") { states.current.real == [.preparing, .waitingRoom] }
        _ = try await Self.waitForRoom(a)
        #expect(states.current.shown == [.waitingRoom])
        #expect(Self.engine(a) { $0.timings[id] == nil && $0.snapshots[id] != nil } == true, "the copy was not made again")

        try Self.write("take more notes\n", to: "NOTES.md", in: a.folder)
        try await FleetDispatchTests.wait("the copy to be made again") { Self.engine(a) { $0.timings[id] != nil } == true }
        b.server.queue.sync {
            if let held = b.server.fleet?.dispatch.inbound.keys.first { b.server.fleet?.dispatch.inbound[held]?.record.state = .done }
        }
        let thread = try await b.runningThread(dispatch: id)
        let built = try Self.tree(of: URL(fileURLWithPath: try #require(thread.worktreePath)))
        let expected = try Self.tree(of: a.folder)
        #expect(built == expected, "differs at \(Self.difference(built, expected))")
    }

    @Test func workWaitingForRoomLeavesItsEditsBehindOnceTheSettingSaysSo() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        try Self.write("take notes\n", to: "NOTES.md", in: a.folder)
        let aID = try await a.hostID()
        Self.fill(b, from: aID)
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "leave", host: b.name)
        let id = try await Self.waitForRoom(a).id
        #expect(Self.engine(a) { $0.snapshots[id] != nil } == true, "the copy with the edits is kept")

        a.settings.withValue { $0.apply(.fleetUncommitted(.leaveBehind)) }
        a.server.fleetHostSettingsChanged(a.settings.current)
        // A try already on its way was made under the old setting: it is turned away before a place is free.
        _ = try await Self.waitForRoom(a)
        b.server.queue.sync {
            if let held = b.server.fleet?.dispatch.inbound.keys.first { b.server.fleet?.dispatch.inbound[held]?.record.state = .done }
        }
        let thread = try await b.runningThread(dispatch: id)
        let worktree = URL(fileURLWithPath: try #require(thread.worktreePath))
        #expect(!FileManager.default.fileExists(atPath: worktree.appendingPathComponent("NOTES.md").path))
        #expect(try Self.head(worktree) == Self.head(a.folder))
        #expect(a.sent().first?.snapshotBytes == nil)
    }

    /// Run here now, pressed during a try: while the Macs are asked for their room, or while the copy is checked.
    @Test(arguments: [true, false])
    func runHereNowPressedDuringATryIsDoneOnceItIsOver(asking: Bool) async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let aID = try await a.hostID()
        Self.fill(b, from: aID)
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "here", host: b.name)
        let id = try await Self.waitForRoom(a).id

        let answer = Locked<Result<FleetDispatchRecord, FleetDispatchRefusal>?>(nil)
        let pressed = Locked(false)
        _ = Self.engine(a) { engine in
            let queue = a.server.queue
            let press: @Sendable () -> Void = { [weak engine] in
                engine?.retry(id, host: aID) { @Sendable result in answer.withValue { $0 = result } }
            }
            if asking {
                engine.place(id, completion: nil)
                return press()
            }
            let onChange = Unchecked(value: engine.onChange)
            engine.onChange = { @Sendable [weak engine] in
                onChange.value?()
                guard engine?.outbound[id]?.state == .preparing, !pressed.current else { return }
                pressed.withValue { $0 = true }
                queue.async(execute: press)
            }
        }
        try await FleetDispatchTests.wait("the press to be answered") { answer.current != nil }
        if case .failure(let refusal)? = answer.current { Issue.record("\(refusal.message)") }
        _ = try await a.runningThread(dispatch: id)
        #expect(a.sent().first?.targetHostID == aID)
        #expect(b.dispatched.isEmpty)
        #expect(Self.engine(a) { $0.roomPresses.isEmpty && $0.roomWaits.isEmpty } == true)
    }

    /// Three Macs that hold the checkout: Auto picks `b` first, then `c`, and leaves `a` for last.
    private static func three() async throws -> (a: Mac, b: Mac, c: Mac) {
        let (a, b, origin) = try await FleetDispatchTests.pair(busyA: 90, busyB: 10, originExtra: [".gitignore": ignores])
        let c = try await Mac("Studio Mac", origin: origin, busy: 40)
        try await a.pair(with: c)
        try await FleetDispatchTests.waitForReports(a, c)
        return (a, b, c)
    }

    /// In one step on the server queue: the record stands as it does after `state`'s cause, and is sent again to `target`.
    private static func sendAgain(_ id: UUID, on mac: Mac, to target: UUID?, from state: FleetDispatchState) {
        _ = engine(mac) { engine in
            engine.outbound[id]?.state = state
            engine.retry(id, host: target) { @Sendable _ in }
        }
    }

    /// The first Mac stays up with part of the snapshot. Left alone it would hold that place until it restarted.
    @Test func sendingToAnotherMacTellsTheFirstToDropItsPartOfTheWork() async throws {
        let (a, b, c) = try await Self.three()
        defer { a.stop(); b.stop(); c.stop() }
        let cID = try await c.hostID()
        try Self.write("take notes\n", to: "NOTES.md", in: a.folder)
        _ = Self.engine(a) { engine in engine.wire = { _ in throw RemoteHostClientError.disconnected } }
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "part", host: "Mac mini")
        try await FleetDispatchTests.wait("the dispatch to be sent on while it waits for the first Mac") {
            Self.engine(a) { engine -> Bool in
                guard let record = engine.outbound.values.first, record.state == .waitingWake, engine.transferring.isEmpty,
                      engine.sending.isEmpty else { return false }
                engine.wire = nil
                engine.retry(record.id, host: cID) { @Sendable _ in }
                return true
            } == true
        }
        try await FleetDispatchTests.wait("the first Mac to drop it") {
            b.taken().first?.state == .cancelled && Self.engine(a) { $0.owedCancels.isEmpty } == true
        }
        try Self.expectEdits(in: try await c.runningThread())
        #expect(b.dispatched.isEmpty && Self.engine(b) { $0.snapshotsIn.isEmpty } == true)
    }

    /// The answer to the create was lost after all of it arrived, so the first Mac runs the thread. `named` is Send to another Mac;
    /// otherwise it is Send on a card held after a restart, where Auto picks the Mac.
    @Test(arguments: [true, false])
    func aFirstMacThatAlreadyRunsTheThreadIsStoppedWhenTheWorkGoesElsewhere(named: Bool) async throws {
        let (a, b, c) = try await Self.three()
        defer { a.stop(); b.stop(); c.stop() }
        let bID = try await b.hostID(), cID = try await c.hostID()
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "both")
        _ = try await b.runningThread()
        try await FleetDispatchTests.wait("A to follow it as running") { a.sent().first?.state == .running }
        let id = try #require(a.sent().first?.id)
        if !named {
            a.settings.withValue { $0.apply(.fleetWeight(hostID: bID, weight: .manualOnly)) }
            a.server.fleetHostSettingsChanged(a.settings.current)
        }
        Self.sendAgain(id, on: a, to: named ? cID : nil, from: named ? .waitingWake : .heldRestart)
        _ = try await c.runningThread(dispatch: id)
        try await FleetDispatchTests.wait("the first Mac to stop it") {
            b.taken().first?.state == .cancelled && Self.engine(a) { $0.owedCancels.isEmpty && $0.leftBehind.isEmpty } == true
        }
        #expect(a.sent().first?.targetHostID == cID)
    }

    @Test func workSentBackToAMacThatDroppedItStartsThereAgain() async throws {
        let (a, b, c) = try await Self.three()
        defer { a.stop(); b.stop(); c.stop() }
        let bID = try await b.hostID(), cID = try await c.hostID()
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "back", host: "Mac mini")
        _ = try await b.runningThread()
        try await FleetDispatchTests.wait("A to follow it as running") { a.sent().first?.state == .running }
        let id = try #require(a.sent().first?.id)
        Self.sendAgain(id, on: a, to: cID, from: .waitingWake)
        _ = try await c.runningThread(dispatch: id)
        try await FleetDispatchTests.wait("the first Mac to stop it") { b.taken().first?.state == .cancelled }

        Self.sendAgain(id, on: a, to: bID, from: .waitingWake)
        try await FleetDispatchTests.wait("the first Mac to run it anew") { b.taken().first?.state == .running && b.dispatched.count == 2 }
        try await FleetDispatchTests.wait("the second to stop") { c.taken().first?.state == .cancelled }
        try await FleetDispatchTests.wait("A to follow it as running again") { a.sent().first?.state == .running }
    }

    /// Each try leaves its branch on the Mac it ran on.
    @Test func everyNewTryOnTheSameMacGetsABranchOfItsOwn() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let bID = try await b.hostID()
        let id = try await Self.running(from: a, on: b)
        let first = try #require(a.sent().first?.branch)
        var names = [first]
        for number in 2...3 {
            _ = Self.engine(a) { $0.owe(id, to: bID) }
            Self.sendAgain(id, on: a, to: bID, from: .waitingWake)
            try await FleetDispatchTests.wait("try \(number) to run there") {
                let record = a.sent().first
                #expect(record?.state != .failed, "\(record?.failureDetail ?? "")")
                return b.dispatched.count == number && record?.state == .running && record?.branch != nil
            }
            try names.append(#require(a.sent().first?.branch))
        }
        let own = "\(first)-\(id.uuidString.lowercased().prefix(6))"
        #expect(names == [first, own, "\(own)-2"])
    }

    @Test func aBranchNameIsKeptWhenFreeAndNumberedWhenTheDispatchsOwnIsTakenToo() throws {
        let repo = try makeScratchRepo()
        let id = UUID()
        let own = "fleet/fix-it-\(id.uuidString.lowercased().prefix(6))"
        func name(_ requested: String? = nil) -> String {
            FleetDispatchGit.branchName(title: "Fix it", requested: requested, dispatchID: id, repo: repo.path, exact: requested != nil)
        }
        for expected in ["fleet/fix-it", own, "\(own)-2", "\(own)-3"] {
            #expect(name() == expected)
            try git(["branch", expected], in: repo)
        }
        #expect(name("payments/retry") == "payments/retry")
    }

    /// Until the Mac has dropped the first try, what it says is about that one: taken for the new one, it would stop it from being sent.
    @Test func reportsFromAMacStillToBeToldToDropTheFirstTryAreIgnored() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let bID = try await b.hostID()
        let id = try await Self.running(from: a, on: b)
        let ignored = Self.engine(a) { engine -> Bool in
            guard let old = engine.outbound[id] else { return false }
            engine.owe(id, to: bID)
            Self.create(id, engine)
            let heard = engine.changed(old, from: bID) || engine.result(id, text: "The first try's result.", facts: nil, from: bID)
            return !heard && engine.outbound[id]?.state == .preparing && engine.outbound[id]?.resultText == nil
        }
        #expect(ignored == true)
        try await FleetDispatchTests.wait("the new try to run there") { b.dispatched.count == 2 && a.sent().first?.state == .running }
        #expect(Self.engine(a) { engine in engine.outbound[id].map { engine.changed($0, from: bID) } ?? false } == true, "the new try is heard")
    }

    /// Stopped while the Mac it goes back to is still being told to drop the first try: nothing may start there after that.
    @Test func workStoppedWhileItsOldMacIsToldToDropItDoesNotStartThereAgain() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let bID = try await b.hostID()
        let id = try await Self.running(from: a, on: b)
        _ = Self.engine(a) { engine in
            engine.owe(id, to: bID)
            Self.create(id, engine)
            engine.cancel(id)
        }
        // The create, had it gone, would have been answered by now.
        try await FleetDispatchTests.wait("the send to end") { Self.engine(a) { $0.sending.isEmpty && $0.owedCancels.isEmpty } == true }
        #expect(b.taken().map(\.state) == [.cancelled])
        #expect(b.dispatched.count == 1)
        #expect(a.sent().map(\.state) == [.cancelled])
    }

    /// A cancel that reached the other Mac before the create would be answered, and the create would start the thread after it.
    @Test func aStopWaitsForTheAnswerToACreateThatIsOnItsWay() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let id = try await Self.running(from: a, on: b)
        let held = Self.engine(a) { engine -> Bool in
            Self.create(id, engine)
            engine.cancel(id)
            return engine.cancelling.isEmpty && engine.outbound[id]?.cancelPending == true
        }
        #expect(held == true)
        try await FleetDispatchTests.wait("the other Mac to stop it") {
            b.taken().first?.state == .cancelled && Self.engine(a) { $0.creating.isEmpty && $0.outbound[id]?.cancelPending == nil } == true
        }
        #expect(b.dispatched.count == 1)
    }

    /// The first try's snapshot is still being checked when the same dispatch comes again: what is found of it isn't about the new one.
    @Test func aDroppedSnapshotDoesNotEndTheTryThatReplacedIt() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        let aID = try await a.hostID()
        let record = FleetDispatchRecord(parentHostID: aID, parentHostName: "MacBook Pro", state: .preparing, title: "Fix it", task: "",
                                         repoKey: FleetDispatchTests.repoKey, createdAt: 1)
        let id = record.id
        // One file is promised and no part lists it, so the check fails.
        let hash = FleetHash(a: 1, b: 2, c: 3, d: 4)
        let header = FleetSnapshotHeader(commit: "", rootHash: hash, digest: hash, files: 1, directories: 0, deletions: 0, parts: 1, fileCount: 1, bytes: 0)
        let answer = Locked<String?>(nil)
        _ = Self.engine(b) { engine in
            let dropped = FleetDispatch.SnapshotIn(header: header, space: nil, requestedBranch: nil)
            engine.inbound[id] = FleetDispatch.Inbound(record: record)
            engine.snapshotsIn[id] = FleetDispatch.SnapshotIn(header: header, space: nil, requestedBranch: nil)
            engine.refreshNeeds(id, dropped) { @Sendable result in
                if case .failure(let refusal) = result { answer.withValue { $0 = refusal.code } }
            }
        }
        try await FleetDispatchTests.wait("the check to end") { answer.current != nil }
        #expect(answer.current == FleetDispatchProtocol.Code.unknownDispatch)
        #expect(Self.engine(b) { $0.snapshotsIn[id] != nil && $0.inbound[id]?.record.state == .preparing } == true)
    }

    /// A dispatch from `a` that runs on `b`.
    private static func running(from a: Mac, on b: Mac) async throws -> UUID {
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Fix it.", key: "stop", host: b.name)
        _ = try await b.runningThread()
        try await FleetDispatchTests.wait("the sender to follow it as running") { a.sent().first?.state == .running }
        return try #require(a.sent().first?.id)
    }

    /// Server queue: sends the create of `id` again to the Mac it is on, as `send` does.
    private static func create(_ id: UUID, _ engine: FleetDispatch) {
        engine.outbound[id]?.state = .preparing
        engine.sending.insert(id)
        engine.sendCreate(id, completion: nil)
    }

    // MARK: What stays home

    @Test func pathBoundCachesAndASpacesExcludesStayHomeWhileIgnoredFilesTravel() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        try Self.write("API_KEY=made-up-value\n", to: ".env", in: a.folder)
        try Self.write("kept home\n", to: "secrets.local", in: a.folder)
        try Self.write("built\n", to: ".build/debug/product.o", in: a.folder)
        try Self.write("env\n", to: ".venv/pyvenv.cfg", in: a.folder)
        try Self.write("x\n", to: ".venv/lib/mod.py", in: a.folder)
        try Self.nodeModules(in: a.folder)
        // The space lists secrets.local to keep home; the index follows once the setting reaches the host.
        a.settings.withValue { $0.apply(.fleetSnapshotExcludes(spaceID: a.space.id.rawValue, excludes: FleetSnapshotExcludes(excluded: ["secrets.local"]))) }
        a.server.fleetHostSettingsChanged(a.settings.current)
        try await FleetDispatchTests.wait("the index to take the space's exclude") {
            a.server.queue.sync { a.server.fleet?.index.index(at: a.folder.path) }.map { index in index.queue.sync { index.exclusions.overrides.excluded } } == ["secrets.local"]
        }
        let (_, thread) = try await Self.send(from: a, to: b)
        let worktree = URL(fileURLWithPath: try #require(thread.worktreePath))
        let there = try Self.tree(of: worktree).entries
        #expect(there[".env"] != nil && there["node_modules/pkg0/index.js"] != nil, "ignored files and node_modules travel")
        #expect(there["secrets.local"] == nil, "a space's exclude stays home")
        #expect(there[".build"] == nil && there[".build/debug/product.o"] == nil, "a Swift build stays home")
        #expect(there[".venv"] == nil && there[".venv/lib/mod.py"] == nil, "a virtualenv stays home")
    }

    @Test func theUncommittedChangesSettingSetToLeaveThemBehindSendsTheCommitAlone() async throws {
        let (a, b, _) = try await Self.pair()
        defer { a.stop(); b.stop() }
        a.settings.withValue { $0.apply(.fleetUncommitted(.leaveBehind)) }
        a.server.fleetHostSettingsChanged(a.settings.current)
        try Self.write("take notes\n", to: "NOTES.md", in: a.folder)
        try Self.write("API_KEY=made-up-value\n", to: ".env", in: a.folder)
        let (_, thread) = try await Self.send(from: a, to: b)
        let worktree = URL(fileURLWithPath: try #require(thread.worktreePath))
        #expect(!FileManager.default.fileExists(atPath: worktree.appendingPathComponent("NOTES.md").path))
        #expect(!FileManager.default.fileExists(atPath: worktree.appendingPathComponent(".env").path))
        #expect(try Self.head(worktree) == Self.head(a.folder))
        #expect(b.taken().first?.snapshotBytes == nil)
    }

    // MARK: The budget

    /// A file of `megabytes`, made of one block that differs from every other file's in its first bytes (so each has its own hash).
    /// The one minute load average, for the measurement lines.
    static func load() -> String {
        var loads = [Double](repeating: 0, count: 3)
        return getloadavg(&loads, 3) > 0 ? String(format: "%.0f", loads[0]) : "?"
    }

    static func writeLarge(_ megabytes: Int, to path: String, in folder: URL, seed: Int) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var block = Data(repeating: UInt8(truncatingIfNeeded: seed &* 31 &+ 7), count: 1 << 20)
        withUnsafeBytes(of: seed) { block.replaceSubrange(0..<8, with: $0) }
        for _ in 0..<megabytes { try handle.write(contentsOf: block) }
    }

    /// The warm fixture of the plan: about 2,000 tracked files, a `node_modules` both Macs hold (so a dispatch names it by hash), and the
    /// target's spare built. Five files then change on the sender: three tracked edits and two new ones.
    struct Warm {
        var a: Mac
        var b: Mac
        var edited: [String]
        var editedBytes: UInt64
        var nodeModulesBytes: UInt64
    }

    /// Waits until `a` knows that `b` holds the same node_modules, so a dispatch names the folder by its hash.
    static func waitForNodeModules(of b: Mac, heldBy a: Mac) async throws {
        let bID = try await b.hostID()
        let repo = FleetDispatchTests.repoKey
        try await FleetDispatchTests.wait("the sender to hold a manifest of node_modules on the target", timeout: .seconds(120)) {
            let index = a.server.queue.sync { a.server.fleet?.index.index(at: a.folder.path) }
            // node_modules is not in the event stream, so a directory made after an index's first scan is found by a catch-up, as a dispatch does.
            if let held = b.server.queue.sync(execute: { b.server.fleet?.index.index(at: b.folder.path) }) { held.queue.sync { _ = held.catchUp() } }
            guard let hash = index.flatMap({ index in index.queue.sync { _ = index.catchUp(); return index.hash(ofDirectory: "node_modules") } }) else { return false }
            return a.server.queue.sync { a.server.fleet?.index.manifest(of: bID, repo: repo)?.contains(hash) } == true
        }
    }

    static func warm(nodeModulesMegabytes: Int = 0, tracked: Int = 2_000, edits: Int = 5) async throws -> Warm {
        var extra: [String: String] = [:]
        for index in 0..<tracked { extra["src/gen/f\(index).ts"] = "export const v\(index) = \(index)\n" }
        let (a, b, _) = try await Self.pair(extra: extra)
        for folder in [a.folder, b.folder] {
            try Self.nodeModules(in: folder, packages: 60)
            for index in 0..<(nodeModulesMegabytes / 5) { try Self.writeLarge(5, to: "node_modules/big/native\(index).bin", in: folder, seed: index + 1) }
        }
        // The sender's index has the directory, and holds the target's manifest naming it; the target has its spare. The directory's hash
        // is read again at every look: the first one is the directory as far as the index had read it, and the target never holds that.
        try await Self.waitForNodeModules(of: b, heldBy: a)
        let canonical = PiHome.canonical(b.folder.path)
        try await FleetDispatchTests.wait("the target's spare and its listing", timeout: .seconds(120)) {
            Self.engine(b) { engine in engine.spares.current(repo: canonical).flatMap { engine.spares.listing(repo: canonical, commit: $0.commit) } } != nil
        }
        // Let the sender's index settle (on a loaded machine its first pass can still be hashing), so what it hashes for the dispatch is only what changes now.
        let settling = try #require(a.server.queue.sync { a.server.fleet?.index.index(at: a.folder.path) })
        var stableSince = ContinuousClock.now
        var lastCount = settling.queue.sync { settling.filesHashed }
        try await FleetDispatchTests.wait("the sender's index to stop hashing", timeout: .seconds(120)) {
            let count = settling.queue.sync { settling.filesHashed }
            if count != lastCount { (lastCount, stableSince) = (count, .now) }
            return ContinuousClock.now - stableSince > .seconds(1)
        }
        try await Task.sleep(for: .seconds(3))
        var sizes: UInt64 = 0
        // Five by default: three tracked edits and two new files; more are further tracked edits.
        let edited = ["src/gen/f1.ts", "src/gen/f2.ts", "README.md", "NOTES.md", "docs/plan.md"] + (5..<max(edits, 5)).map { "src/gen/f\($0 + 10).ts" }
        for (index, path) in edited.enumerated() {
            let text = "changed \(index) in the working tree, with enough text to make it its own content\n"
            try Self.write(text, to: path, in: a.folder)
            sizes += UInt64(text.utf8.count)
        }
        let big = UInt64(nodeModulesMegabytes) * 1_048_576
        return Warm(a: a, b: b, edited: edited, editedBytes: sizes, nodeModulesBytes: big)
    }

    @Test func aWarmDispatchHashesWalksAndSendsOnlyTheFiveEditedFilesAndClonesEverythingElse() async throws {
        let fixture = try await Self.warm()
        let (a, b) = (fixture.a, fixture.b)
        defer { a.stop(); b.stop() }
        let index = try #require(a.server.queue.sync { a.server.fleet?.index.index(at: a.folder.path) })
        let hashedBefore = index.queue.sync { index.filesHashed }
        let pushed = Locked<[FleetBlobChunk]>([])
        _ = Self.engine(a) { $0.wire = { chunk in pushed.withValue { $0.append(FleetBlobChunk(hash: chunk.hash, size: chunk.size, offset: chunk.offset, data: Data())); $0.append(chunk) }; return chunk } }
        let (_, thread) = try await Self.send(from: a, to: b)

        // The sender read only what changed: the five files (never the thousands the index already held).
        let hashed = index.queue.sync { index.filesHashed } - hashedBefore
        #expect(hashed <= fixture.edited.count * 3, "the sender hashed \(hashed) files")
        // It sent those five contents and no other: their sizes, to the byte.
        let sent = pushed.current.filter { !$0.data.isEmpty }
        #expect(sent.count == fixture.edited.count && sent.reduce(UInt64(0)) { $0 + UInt64($1.data.count) } == fixture.editedBytes)
        // The target cloned every unchanged file and directory (the spare, node_modules, the five), wrote no other content, and ran no checkout.
        let id = try #require(a.sent().first?.id)
        // The sender ran no git but, at most, the listing of the commit's tree (the dispatch asked for it when it pinned the commit).
        #expect(try #require(Self.engine(a) { $0.senderLog[id] } ?? nil).git.allSatisfy { $0 == "ls-tree" })
        let stats = try #require(Self.engine(b) { $0.applyStats[id] } ?? nil)
        #expect(stats.usedSpare && stats.copies == 0 && stats.filesWritten == 0 && stats.bytesWritten == 0)
        #expect(stats.clones == 2 + fixture.edited.count, "clones: \(stats.clones)")
        #expect(stats.heldLocally == 1 && stats.receivedFiles == fixture.edited.count)
        // The receiver ran no git at all: the worktree is written directly (no `worktree add`), the files are cloned (no checkout, no
        // `read-tree`), the index is written (no `update-index`), the spare is at the commit and its listing is kept (no `ls-tree`, no diff or
        // `cat-file`), and nothing is read from a held directory.
        #expect(stats.git.isEmpty, "git ran: \(stats.git)")
        // And the result is the checkout.
        let worktree = URL(fileURLWithPath: try #require(thread.worktreePath))
        #expect(try Self.tree(of: worktree) == Self.tree(of: a.folder))
        #expect(try Self.porcelain(worktree) == Self.porcelain(a.folder))
        // A second dispatch from the same commit lists nothing: the commit's tree is kept.
        let parent = try await a.parent()
        try parent.hello()
        _ = try await parent.dispatch("Again.", key: "again", host: "Mac mini")
        try await FleetDispatchTests.wait("the second thread on the Mac mini") { b.dispatched.count == 2 }
        let again = try #require(a.sent().first { $0.id != id }?.id)
        #expect(try #require(Self.engine(a) { $0.senderLog[again] } ?? nil).git.isEmpty)
    }

}

/// What a dispatch costs on bigger trees, printed for the PR's table (`SHEPHERD_FLEET_MEASURE=1`). Nothing here asserts a time.
@Suite("Fleet snapshot measurements", .mainActorExclusive, .enabled(if: ProcessInfo.processInfo.environment["SHEPHERD_FLEET_MEASURE"] == "1", "set SHEPHERD_FLEET_MEASURE=1"))
@MainActor
struct FleetSnapshotMeasurementTests {
    /// The file part of a warm dispatch in numbers: the sender's build, the transfer and the receiver's build, by step.
    static func report(_ label: String, _ fixture: FleetSnapshotTransferTests.Warm) async throws {
        let (a, b) = (fixture.a, fixture.b)
        defer { a.stop(); b.stop() }
        _ = try await FleetSnapshotTransferTests.send(from: a, to: b, timeout: .seconds(300))
        try await FleetDispatchTests.wait("the record to move on") { b.taken().first?.state != .preparing }
        let id = try #require(a.sent().first?.id)
        let timing = FleetSnapshotTransferTests.engine(a) { $0.timings[id] } ?? nil
        let sender = FleetSnapshotTransferTests.engine(a) { $0.senderLog[id]?.phases } ?? nil
        let stats = FleetSnapshotTransferTests.engine(b) { $0.applyStats[id] } ?? nil
        print("FLEET-MEASURE \(label): sender \(timing?.build ?? -1) ms \(String(describing: sender)), transfer \(timing?.transfer ?? -1) ms, receiver \(b.taken().first?.fileMillis ?? -1) ms \(String(describing: stats?.phases)) git \(String(describing: stats?.git)) load \(FleetSnapshotTransferTests.load())")
    }

    /// A `node_modules` of about 6,000 files and 200 MB that the target holds nothing of.
    @Test func aNodeModulesHeavyDispatchTheTargetHoldsNothingOf() async throws {
        let (a, b, _) = try await FleetSnapshotTransferTests.pair()
        defer { a.stop(); b.stop() }
        try FleetSnapshotTransferTests.nodeModules(in: a.folder, packages: 2_900)
        for index in 0..<40 { try FleetSnapshotTransferTests.writeLarge(5, to: "node_modules/big/native\(index).bin", in: a.folder, seed: index + 1) }
        try await Task.sleep(for: .seconds(5))
        let (_, _) = try await FleetSnapshotTransferTests.send(from: a, to: b, timeout: .seconds(900))
        try await FleetDispatchTests.wait("the record to move on") { b.taken().first?.state != .preparing }
        let id = try #require(a.sent().first?.id)
        let timing = try #require(FleetSnapshotTransferTests.engine(a) { $0.timings[id] } ?? nil)
        let stats = try #require(FleetSnapshotTransferTests.engine(b) { $0.applyStats[id] } ?? nil)
        print("FLEET-MEASURE node_modules heavy (~6,000 files, 200 MB, nothing held): sender \(timing.build) ms, transfer \(timing.transfer) ms, receiver \(b.taken().first?.fileMillis ?? -1) ms \(stats.phases)")
    }
}
