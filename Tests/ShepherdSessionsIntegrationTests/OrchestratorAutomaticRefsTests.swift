import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// Automatic placement checks the worktree's branch and HEAD on the owner's serial queue. Branches can live only in
/// packed refs, a repository can have hundreds of thousands of them, and every pending writer is checked on each
/// dispatch, so the check must see packed branches exactly, stay fast, and give a truthful reason when it can't check.
/// The store, reservations and Git are real; only the processes are stand-ins (`Fixture`).
@Suite("Orchestrator automatic placement refs", .integrationTimeLimit)
struct OrchestratorAutomaticRefsTests {
    typealias Fixture = OrchestratorOwnerTests.Fixture
    let scratch = ScratchDirectories()

    /// Git with its output in a file beside the repository, not the system temporary folder, which a sandboxed runner can't write.
    @discardableResult
    private func git(_ arguments: [String], in dir: URL) throws -> String {
        let output = dir.deletingLastPathComponent().appendingPathComponent(".git-output-\(UUID().uuidString)")
        try Data().write(to: output)
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=test@example.com"] + arguments
        process.currentDirectoryURL = dir
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = try FileHandle(forWritingTo: output)
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
        return try String(contentsOf: output, encoding: .utf8)
    }

    @discardableResult
    private func commit(_ dir: URL) throws -> String {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("base".utf8).write(to: dir.appendingPathComponent("tracked"))
        try git(["init", "-q", "-b", "main"], in: dir)
        try git(["add", "tracked"], in: dir)
        try git(["commit", "-qm", "Base"], in: dir)
        return try git(["rev-parse", "HEAD"], in: dir).trimmingCharacters(in: .newlines)
    }

    /// `count` packed branches, then `last` lines, as Git writes them (no "sorted" trait, so nothing relies on order).
    private func pack(_ repo: URL, count: Int, sha: String, last: [String] = [], padTo size: Int? = nil) throws -> Int {
        var text = "# pack-refs with: peeled \n"
        text.reserveCapacity(count * 64 + 1024)
        for i in 0..<count { text += "\(sha) refs/heads/bulk/b-\(String(format: "%06d", i))\n" }
        var data = Data(text.utf8)
        let tail = Data(last.map { "\(sha) \($0)\n" }.joined().utf8)
        if let size {
            let filler = size - data.count - tail.count
            precondition(filler >= 0)
            // Comment lines Git ignores: '#' then spaces, each line ending in a newline.
            var pad = Data(repeating: UInt8(ascii: " "), count: filler)
            var at = 0
            while at < filler { pad[at] = UInt8(ascii: "#"); let end = min(at + 4095, filler - 1); pad[end] = UInt8(ascii: "\n"); at = end + 1 }
            data += pad
        }
        data += tail
        try data.write(to: repo.appendingPathComponent(".git/packed-refs"))
        return data.count
    }

    private func unavailable(_ result: Result<OrchestratorIsolation, OrchestratorIsolation.Unavailable>) -> OrchestratorIsolation.Unavailable? {
        if case .failure(let reason) = result { return reason }
        return nil
    }

    private func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    @Test func packedBranchesAreSeenExactlyWithLooseDetachedAndPackedHeads() throws {
        let repo = try scratch.make("packed").appendingPathComponent("repo")
        try commit(repo)
        let storage = repo.deletingLastPathComponent().appendingPathComponent("storage")
        func placement(_ work: AssignmentID) -> Result<OrchestratorIsolation, OrchestratorIsolation.Unavailable> {
            OrchestratorIsolation.placement(source: repo.path, assignment: work, directory: storage)
        }
        for head in ["loose", "detached", "packed"] {
            let work = AssignmentID()
            let branch = try placement(work).get().worktree.branch
            // Neighbours that are not this branch: a longer name, a tag of the same name, a remote branch.
            try git(["branch", branch + "-old"], in: repo)
            try git(["tag", branch], in: repo)
            try git(["update-ref", "refs/remotes/origin/" + branch, "HEAD"], in: repo)
            try git(["pack-refs", "--all"], in: repo)
            switch head {
            case "loose": try git(["commit", "-q", "--allow-empty", "-m", "Loose"], in: repo)
            case "detached": try git(["checkout", "-q", "--detach"], in: repo)
            default: break
            }
            let headRefIsLoose = FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git/refs/heads/main").path)
            #expect(headRefIsLoose == (head == "loose"), "\(head)")
            #expect((try? placement(work).get()) != nil, "\(head): neighbours are not this branch")

            // The branch itself, packed only.
            try git(["branch", branch], in: repo)
            try git(["pack-refs", "--all"], in: repo)
            #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git/refs/heads/" + branch).path))
            #expect(unavailable(placement(work)) == .occupied, "\(head): a packed branch is taken")
            try git(["branch", "-q", "-D", branch], in: repo)
            #expect((try? placement(work).get()) != nil, "\(head): free again")
            let log = repo.appendingPathComponent(".git/logs/refs/heads/" + branch)
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: log)
            #expect(unavailable(placement(work)) == .occupied, "\(head): a leftover reflog")
            try FileManager.default.removeItem(at: log)

            // A packed branch below it would stop Git creating it.
            try git(["branch", branch + "/below"], in: repo)
            try git(["pack-refs", "--all"], in: repo)
            #expect(unavailable(placement(work)) == .occupied, "\(head): a packed branch below it")
            if head == "detached" { try git(["checkout", "-q", "main"], in: repo) }
        }
        // Unborn branch: the reason says so.
        let unborn = repo.deletingLastPathComponent().appendingPathComponent("unborn")
        try FileManager.default.createDirectory(at: unborn, withIntermediateDirectories: false)
        try git(["init", "-q", "-b", "main"], in: unborn)
        #expect(unavailable(OrchestratorIsolation.placement(source: unborn.path, assignment: AssignmentID(), directory: storage)) == .noCommit)
    }

    @Test func aLinkedWorktreeSpaceChecksTheSharedRefs() throws {
        let root = try scratch.make("linked")
        let repo = root.appendingPathComponent("repo"), linked = root.appendingPathComponent("linked")
        try commit(repo)
        try git(["worktree", "add", "-q", "-b", "side", linked.path], in: repo)
        try git(["pack-refs", "--all"], in: repo)
        let storage = root.appendingPathComponent("storage")
        let work = AssignmentID()
        let plan = try OrchestratorIsolation.placement(source: linked.path, assignment: work, directory: storage).get()
        #expect(OrchestratorIsolation.committedHead(linked.path), "its own HEAD, packed only")
        try git(["branch", plan.worktree.branch], in: repo)
        try git(["pack-refs", "--all"], in: repo)
        #expect(unavailable(OrchestratorIsolation.placement(source: linked.path, assignment: work, directory: storage)) == .occupied)
    }

    /// Many packed branches with HEAD's branch on the last line: one check, repeated as the scheduler does, stays in
    /// single-digit milliseconds in an optimized build. The bounds asserted are loose so a busy CI runner still passes.
    @Test(arguments: [67_000, 200_000]) func manyPackedRefsAreCheckedQuickly(_ count: Int) throws {
        let repo = try scratch.make("many").appendingPathComponent("repo")
        let sha = try commit(repo)
        let storage = repo.deletingLastPathComponent().appendingPathComponent("storage")
        try git(["update-ref", "-d", "refs/heads/main"], in: repo)   // HEAD's branch now exists only where we put it
        let size = try pack(repo, count: count, sha: sha, last: ["refs/heads/main"])
        #expect(OrchestratorIsolation.committedHead(repo.path))
        var times: [Double] = []
        for _ in 0..<20 {
            let start = ContinuousClock.now
            let result = OrchestratorIsolation.placement(source: repo.path, assignment: AssignmentID(), directory: storage)
            times.append(milliseconds(ContinuousClock.now - start))
            #expect((try? result.get()) != nil)
        }
        times.sort()
        print("\(count) refs (\(size) bytes, HEAD last): placement median \(times[10]) ms, max \(times[19]) ms over 20")
        #expect(times[10] < 50)
    }

    /// Packed refs are read into owned memory (never mapped, so truncation can't fault the host), and a read that ends
    /// early, runs past the size the file had, or fails, concludes nothing. Driven by a scripted `pread`, so nothing is
    /// truncated or raced for real.
    @Test func packedRefsAreReadExactlyOrNotAtAll() throws {
        let contents = Array("0123456789abcdef".utf8)
        let size = contents.count
        enum Step { case bytes(Int), eof, fail(Int32) }
        func run(_ steps: [Step]) -> (outcome: String, requested: Int, copy: [UInt8]) {
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size + 1, alignment: 16)
            defer { buffer.deallocate() }
            var script = steps[...]
            var requested = 0
            let result = OrchestratorIsolation.readExactly(size, into: buffer) { pointer, count, offset in
                requested += count
                switch script.popFirst() ?? .eof {
                case .eof: return 0
                case .fail(let code): errno = code; return -1
                case .bytes(let n):
                    // Bytes past the file's original size stand for a file that grew while it was read.
                    let available = Array(contents.dropFirst(offset)) + [UInt8](repeating: UInt8(ascii: "+"), count: n)
                    let given = min(n, count)
                    pointer.copyMemory(from: available, byteCount: given)
                    return given
                }
            }
            let outcome: String
            switch result {
            case .read: outcome = "read"
            case .changed: outcome = "changed"
            case .unusable: outcome = "unusable"
            case .missing: outcome = "missing"
            case .tooLarge: outcome = "tooLarge"
            }
            return (outcome, requested, Array(buffer.prefix(size)))
        }
        let whole = run([.bytes(size), .eof])
        #expect(whole.outcome == "read" && whole.copy == contents && whole.requested <= 2 * (size + 1))
        #expect(run([.fail(EINTR), .bytes(size), .eof]).outcome == "read", "EINTR is retried")
        #expect(run((0..<size).map { _ in .bytes(1) } + [.eof]).outcome == "read", "short reads that add up")
        #expect(run([.bytes(size / 2), .eof]).outcome == "changed", "the file ended early (truncated)")
        #expect(run([.bytes(size + 1)]).outcome == "changed", "a byte past the size it had (it grew)")
        #expect(run([.bytes(size), .bytes(1)]).outcome == "changed", "it grew after a full read")
        #expect(run([.bytes(3), .fail(EIO)]).outcome == "unusable")
        let empty = UnsafeMutableRawBufferPointer.allocate(byteCount: 1, alignment: 16)
        defer { empty.deallocate() }
        if case .read = OrchestratorIsolation.readExactly(0, into: empty, { _, _, _ in 0 }) {} else { Issue.record("an empty file reads") }
        if case .unusable = OrchestratorIsolation.readExactly(0, into: empty, { _, count, _ in count + 1 }) {} else {
            Issue.record("a count larger than requested is refused")
        }
        #expect(OrchestratorIsolation.Unavailable.changing.reason.contains("changed while they were being checked"))

        // The real file path: an owned copy, with every guard of the open.
        let dir = try scratch.make("owned")
        let file = dir.appendingPathComponent("packed-refs")
        try Data(contents).write(to: file)
        func owned(_ path: String, limit: Int = 1024) -> String {
            switch OrchestratorIsolation.ownedFile(path, limit: limit, { Array($0) }) {
            case .read(let bytes): return bytes == contents ? "read" : "wrong"
            case .changed: return "changed"
            case .unusable: return "unusable"
            case .missing: return "missing"
            case .tooLarge: return "tooLarge"
            }
        }
        #expect(owned(file.path) == "read")
        #expect(owned(file.path, limit: size - 1) == "tooLarge")
        #expect(owned(file.path, limit: size) == "read", "exactly at the limit")
        #expect(owned(dir.appendingPathComponent("absent").path) == "missing")
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("link").path, withDestinationPath: file.path)
        #expect(owned(dir.appendingPathComponent("link").path) == "unusable")
        try #require(mkfifo(dir.appendingPathComponent("fifo").path, 0o600) == 0)
        #expect(owned(dir.appendingPathComponent("fifo").path) == "unusable")
        #expect(owned(dir.path) == "unusable")
    }

    @Test func packedRefsAtTheLimitAreReadAndOverItQueueWithTheReason() throws {
        let repo = try scratch.make("limit").appendingPathComponent("repo")
        let sha = try commit(repo)
        let storage = repo.deletingLastPathComponent().appendingPathComponent("storage")
        try git(["update-ref", "-d", "refs/heads/main"], in: repo)
        let limit = OrchestratorIsolation.packedRefsLimit
        #expect(try pack(repo, count: 1000, sha: sha, last: ["refs/heads/main"], padTo: limit) == limit)
        let start = ContinuousClock.now
        #expect((try? OrchestratorIsolation.placement(source: repo.path, assignment: AssignmentID(), directory: storage).get()) != nil)
        print("packed refs at the \(limit)-byte limit, HEAD last: \(milliseconds(ContinuousClock.now - start)) ms")
        #expect(try pack(repo, count: 1000, sha: sha, last: ["refs/heads/main"], padTo: limit + 1) == limit + 1)
        #expect(unavailable(OrchestratorIsolation.placement(source: repo.path, assignment: AssignmentID(), directory: storage)) == .tooLarge)
        #expect(!OrchestratorIsolation.committedHead(repo.path))
    }

    /// Through the owner: an over-limit repository queues with the size reason (never "no committed HEAD") and runs in the
    /// shared checkout once it is free; an ordinary large repository places several pending writers in one dispatch.
    @Test func theOwnerExplainsAnOverLimitRepositoryAndPlacesManyPendingWritersQuickly() throws {
        let f = try Fixture()
        let repo = URL(fileURLWithPath: f.space.path)
        let sha = try commit(repo)
        _ = try pack(repo, count: 10, sha: sha, padTo: OrchestratorIsolation.packedRefsLimit + 1)   // HEAD's branch stays loose
        func assign(_ name: String, in space: Space) throws -> OrchestratorAssignment {
            _ = try f.owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Editing", initiative: nil, spaceID: space.id,
                                         title: name, prompt: "Edit", model: nil), agent: f.lead, spaces: [space])
            return try #require(try f.read().assignments.first { $0.title == name })
        }
        #expect(try assign("Holder", in: f.space).phase == .running)
        let waiting = try assign("Large", in: f.space)
        #expect(waiting.phase == .queued && waiting.isolated == nil)
        let blockers = try #require(try f.read().schedule?.first { $0.id == waiting.id }).blockers
        #expect(blockers.last == "Queued for the shared checkout: " + OrchestratorIsolation.Unavailable.tooLarge.reason)
        #expect(blockers.last?.contains("32 MiB") == true && blockers.last?.contains("no commit") == false)
        let holder = try #require(f.workers.first)
        f.owner.finish(holder.turn.agent, result: .success("Done"))
        let shared = try #require(f.workers.last)
        #expect(shared.turn.assignment == waiting.id && shared.turn.folder == f.space.path && shared.isolation == nil)

        // 200k packed refs; eight writers held by the lead's direct edit, then placed in one dispatch.
        let folder = try scratch.make("direct")
        let head = try commit(folder)
        try git(["update-ref", "-d", "refs/heads/main"], in: folder)
        _ = try pack(folder, count: 200_000, sha: head, last: ["refs/heads/main"])
        let space = Space(name: "Large repo", path: folder.path)
        let call = OrchestratorDirect(agent: f.lead, operation: UUID(), spaceID: space.id, action: .write(path: "new", content: "x"))
        _ = try f.owner.reserveDirect(call, spaces: [space], home: PiSetup.app.files)
        var assignTimes: [Double] = []
        for i in 0..<8 {
            let start = ContinuousClock.now
            #expect(try assign("Many \(i)", in: space).phase == .queued)
            assignTimes.append(milliseconds(ContinuousClock.now - start))
        }
        let before = f.workers.count
        let start = ContinuousClock.now
        #expect(throws: CancellationError.self) { try f.owner.completeDirect(call) { throw CancellationError() } }
        let dispatch = milliseconds(ContinuousClock.now - start)
        let placed = f.workers.dropFirst(before)
        #expect(placed.count == 8)
        #expect(placed.filter { $0.isolation == nil }.count == 1, "the first takes the shared checkout")
        #expect(Set(placed.compactMap { $0.isolation?.worktree.branch }).count == 7)
        // Eight more writers while those hold the checkout: each assignment places at once.
        var placeTimes: [Double] = []
        for i in 0..<8 {
            let start = ContinuousClock.now
            #expect(try assign("Later \(i)", in: space).isolated == true)
            placeTimes.append(milliseconds(ContinuousClock.now - start))
        }
        let inspect = ContinuousClock.now
        _ = try f.read()
        let read = milliseconds(ContinuousClock.now - inspect)
        print("owner, 200k refs: queued assign ms \(assignTimes.map { Int($0.rounded()) }); dispatch of 8 \(dispatch) ms; "
              + "placing assign ms \(placeTimes.map { Int($0.rounded()) }); read with schedule \(read) ms")
        #expect(dispatch < 500 && placeTimes.max()! < 250)
    }
}
