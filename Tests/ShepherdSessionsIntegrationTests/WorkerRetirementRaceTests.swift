import Foundation
import Testing
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite(.integrationTimeLimit)
struct WorkerRetirementRaceTests {
    @Test(arguments: ["clean", "link", "unknown"])
    func nestedBuildRetiresWithItsOriginalRegistration(kind: String) async throws {
        let fm = FileManager.default
        let repo = try makeScratchRepo(files: [
            ".gitignore": ".build/\n",
            "Nested/Package.swift": """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Probe", targets: [.executableTarget(name: "Probe")])
            """,
            "Nested/Sources/main.swift": "print(1)"
        ])
        defer { try? fm.removeItem(at: repo) }
        let root = try makeScratchDirectory("worker-build-retirement")
        defer { try? fm.removeItem(at: root) }
        let path = root.appendingPathComponent("worker")
        let saved = root.appendingPathComponent("saved")
        try git(["worktree", "add", "-b", "worker", path.path], in: repo)
        let identity = try GitWorktree.AutomaticClose.creationIdentity(repo: repo.path, path: path.path, branch: "worker")
        let build = Process()
        build.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        build.arguments = ["build"]
        build.currentDirectoryURL = path.appendingPathComponent("Nested")
        try build.run()
        build.waitUntilExit()
        try #require(build.terminationStatus == 0)
        let proof = try GitWorktree.AutomaticClose(repo: repo.path, path: path.path, branch: "worker", pushedHead: "",
                                                  policy: .orchestrator, createdBefore: Date(), workerIdentity: identity)
        let trash: ChangesService.Trash = { try FileManager.default.moveItem(at: $0, to: saved) }
        let target = root.appendingPathComponent("private.txt")
        try "keep".write(to: target, atomically: true, encoding: .utf8)
        let unexpected = path.appendingPathComponent("Nested/.build/out/Products/Debug/extra")
        // Insert after the final in-place check. The staged check must put
        // the checkout back, preserving the new entry and any external target.
        if kind != "clean" {
            let link = kind == "link"
            let visits = Locked(0)
            await #expect(throws: GitWorktree.Failure.self) {
                try await proof.remove(trash: trash) {
                    if visits.withValue({ $0 += 1; return $0 == 2 }) {
                        if link { try FileManager.default.createSymbolicLink(at: unexpected, withDestinationURL: target) }
                        else { try "keep".write(to: unexpected, atomically: true, encoding: .utf8) }
                    }
                }
            }
            #expect(try GitWorktree.identity(at: path.path).branch == "worker")
            #expect(try String(contentsOf: target, encoding: .utf8) == "keep")
            if link { #expect(try fm.destinationOfSymbolicLink(atPath: unexpected.path) == target.path) }
            else { #expect(try String(contentsOf: unexpected, encoding: .utf8) == "keep") }
            return
        }
        let kept = try await proof.remove(trash: trash) {}
        #expect(kept == "worker" && !fm.fileExists(atPath: path.path))
        #expect(fm.fileExists(atPath: saved.appendingPathComponent("registration/HEAD").path))
        let output = saved.appendingPathComponent("checkout/Nested/.build")
        #expect(fm.fileExists(atPath: output.appendingPathComponent("out/Products/Debug/Probe").path))
        #expect(try fm.destinationOfSymbolicLink(atPath: output.appendingPathComponent("debug").path) == "out/Products/Debug")
    }

    @Test(arguments: ["legacy", "replaced", "late", "afterLastCheck", "rollback", "newTip", "sameTip", "otherCheckout", "success"])
    func checkoutAndRefOwnership(kind: String) async throws {
        let repo = try makeScratchRepo(files: ["README": "initial", ".gitignore": "private.txt\n"])
        defer { try? FileManager.default.removeItem(at: repo) }
        let root = try makeScratchDirectory("retire-worker")
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("worker")
        let saved = root.appendingPathComponent("preserved")
        let other = root.appendingPathComponent("other")
        try git(["worktree", "add", "-b", "worker", path.path], in: repo)
        let original = try git(["rev-parse", "HEAD"], in: path)
        let identity = try GitWorktree.AutomaticClose.creationIdentity(repo: repo.path, path: path.path, branch: "worker")
        if kind == "replaced" {
            // A new checkout already occupies the same path AND branch when
            // the worker reports. Both dates fall within the assignment.
            try git(["worktree", "remove", path.path], in: repo)
            try git(["worktree", "add", path.path, "worker"], in: repo)
        }
        func capture() throws -> GitWorktree.AutomaticClose {
            try .init(repo: repo.path, path: path.path, branch: "worker", pushedHead: "", policy: .orchestrator,
                      createdBefore: Date(), createdAfter: .distantPast, workerIdentity: kind == "legacy" ? nil : identity)
        }
        if kind == "legacy" || kind == "replaced" {
            #expect(throws: GitWorktree.Failure.self) { try capture() }
            #expect(try git(["rev-parse", "HEAD"], in: path) == original)
            return
        }
        let proof = try capture()
        let trash: ChangesService.Trash = { bundle in
            if kind == "rollback" { throw GitWorktree.Failure(message: "Scratch Trash unavailable") }
            if kind == "afterLastCheck" {
                // A writer with an open directory can still create an ignored
                // file after the last inventory. Everything must survive.
                try "keep".write(to: bundle.appendingPathComponent("checkout/private.txt"), atomically: true, encoding: .utf8)
            }
            try FileManager.default.moveItem(at: bundle, to: saved)
            if ["newTip", "sameTip", "otherCheckout"].contains(kind) {
                // Reassign the name immediately after unregistration, when
                // an ordinary tip check followed by branch -d would race.
                try git(["branch", "-m", "worker", "prior"], in: repo)
                if kind == "newTip" { try git(["commit", "--allow-empty", "-qm", "new work"], in: repo) }
                try git(["branch", "worker", "HEAD"], in: repo)
                if kind == "otherCheckout" { try git(["worktree", "add", other.path, "worker"], in: repo) }
            }
        }
        if kind == "late" || kind == "rollback" {
            let visits = Locked(0)
            await #expect(throws: GitWorktree.Failure.self) {
                try await proof.remove(trash: trash) {
                    let last = visits.withValue { $0 += 1; return $0 == 2 }
                    if kind == "late", last {
                        try "keep".write(to: path.appendingPathComponent("private.txt"), atomically: true, encoding: .utf8)
                    }
                }
            }
            #expect(try git(["rev-parse", "HEAD"], in: path) == original)
            #expect(try git(["worktree", "list", "--porcelain"], in: repo).contains("refs/heads/worker"))
            if kind == "late" {
                #expect(try String(contentsOf: path.appendingPathComponent("private.txt"), encoding: .utf8) == "keep")
            }
            return
        }
        let kept = try await proof.remove(trash: trash) {}
        #expect(kept == "worker")
        #expect(!FileManager.default.fileExists(atPath: path.path))
        #expect(try String(contentsOf: saved.appendingPathComponent("checkout/README"), encoding: .utf8) == "initial")
        #expect(FileManager.default.fileExists(atPath: saved.appendingPathComponent("registration/HEAD").path))
        if kind == "afterLastCheck" {
            #expect(try String(contentsOf: saved.appendingPathComponent("checkout/private.txt"), encoding: .utf8) == "keep")
        }
        let head = try git(["rev-parse", "HEAD"], in: repo)
        #expect(try git(["rev-parse", "refs/heads/worker"], in: repo) == head)
        #expect((head != original) == (kind == "newTip"))
        if kind == "otherCheckout" {
            #expect(try GitWorktree.identity(at: other.path).branch == "worker")
        } else {
            #expect(try !git(["worktree", "list", "--porcelain"], in: repo).contains("refs/heads/worker"))
        }
    }
}
