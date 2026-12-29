import Foundation
import Testing
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite(.integrationTimeLimit)
struct WorkerOutputsTests {
    @Test func dependencyFreeBuildAndOptimizedCache() throws {
        let fm = FileManager.default
        let root = try makeScratchDirectory("worker-build")
        defer { try? fm.removeItem(at: root) }
        let start = Date()
        func file(_ name: String) -> URL { root.appendingPathComponent(name) }
        func write(_ path: String, _ text: String) throws {
            try text.write(to: file(path), atomically: true, encoding: .utf8)
        }
        func run(_ tool: String, _ arguments: [String]) throws {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: tool)
            task.arguments = arguments
            task.currentDirectoryURL = root
            try task.run()
            task.waitUntilExit()
            try #require(task.terminationStatus == 0)
        }
        try write("Package.swift", """
            // swift-tools-version: 6.0
            import PackageDescription
            let package = Package(name: "Probe", targets: [.executableTarget(name: "Probe")])
            """)
        try fm.createDirectory(at: file("Sources"), withIntermediateDirectories: false)
        try write("Sources/main.swift", "print(1)")
        try write("probe.py", "x = 1")
        try run("/usr/bin/python3", ["-E", "-S", "-O", "-c", "import sys; sys.pycache_prefix = None; sys.dont_write_bytecode = False; import probe"])
        try run("/usr/bin/swift", ["build"])
        func capture() throws -> WorkerOutputs {
            try WorkerOutputs(path: root.path, ignored: ".build/\0__pycache__/\0",
                              tracked: ["Package.swift", "Sources/main.swift", "probe.py"], lifetime: start...Date())
        }
        let pyc = try #require(fm.contentsOfDirectory(atPath: file("__pycache__").path).first)
        #expect(pyc.hasSuffix(".opt-1.pyc"))
        let cache = try WorkerOutputs(path: root.path, ignored: "__pycache__/\0__pycache__/\(pyc)\0",
                                      tracked: ["probe.py"], lifetime: start...Date())
        #expect(cache.directories == ["__pycache__"])
        let proof = try capture()
        #expect(proof.directories == [".build", "__pycache__"])
        #expect(try capture() == proof)
        let link = file(".build/debug")
        func publish(_ target: String = "out/Products/Debug") throws {
            try fm.removeItem(at: link)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        }
        for path in ["__pycache__/probe.cpython-311.opt-2.pyc", ".build/checkouts/private",
                     ".build/out/Products/Debug/extra.o", ".build/out/Products/Debug/notes"] {
            try write(path, "unique")
            // Also reject files that predate publication of the debug link.
            try publish()
            #expect(throws: GitWorktree.Failure.self) { try capture() }
            #expect(try String(contentsOf: file(path), encoding: .utf8) == "unique")
            try fm.removeItem(at: file(path))
        }
        try publish("../Sources")
        #expect(throws: GitWorktree.Failure.self) { try capture() }
        try publish()
        let nested = file(".build/out/Products/Debug/other")
        try fm.createSymbolicLink(at: nested, withDestinationURL: file("Sources"))
        try publish()
        #expect(throws: GitWorktree.Failure.self) { try capture() }
        try fm.removeItem(at: nested)
        try publish()
        let state = file(".build/workspace-state.json")
        let clean = try Data(contentsOf: state)
        try write(".build/workspace-state.json", #"{"version":7,"object":{"dependencies":[{}],"artifacts":[]}}"#)
        #expect(throws: GitWorktree.Failure.self) { try capture() }
        try clean.write(to: state)
        _ = try capture()
        // Preserve the Mach-O header and republish the link. A real product edited
        // since the build database was committed must still block retirement.
        let product = file(".build/out/Products/Debug/Probe")
        var edited = try Data(contentsOf: product)
        edited.append(Data("user edit".utf8))
        try edited.write(to: product)
        try publish()
        #expect(throws: GitWorktree.Failure.self) { try capture() }
        #expect(try Data(contentsOf: product) == edited)
    }
}
