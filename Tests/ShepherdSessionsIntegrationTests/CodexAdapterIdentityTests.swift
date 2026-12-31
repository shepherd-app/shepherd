import Darwin
import Foundation
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

private final class AdapterBundleMarker {}

@Suite("Codex adapter identity", .integrationTimeLimit)
struct CodexAdapterIdentityTests {
    private let scratch = ScratchDirectories()

    @Test func terminatingTheStandaloneAdapterRemovesItsLink() async throws {
        let folder = try scratch.make()
        let executable = folder.appendingPathComponent("adapter")
        let built = Bundle(for: AdapterBundleMarker.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("shepherd-codex-adapter")
        try FileManager.default.copyItem(at: built, to: executable)
        let codex = try StubCodex.install(in: try scratch.make())
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = folder
        process.environment = [
            "HOME": folder.path, "TMPDIR": folder.path, "PATH": "/usr/bin:/bin",
            "SHEPHERD_CODEX_BINARY": codex.binary.path, "SHEPHERD_CODEX_HOME": codex.home.path,
            "SHEPHERD_CODEX_SESSION": "thread", "SHEPHERD_CODEX_ACCESS": "full",
        ]
        process.standardInput = Pipe()
        process.standardOutput = Pipe()
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        func links() -> Int {
            var info = stat()
            return stat(executable.path, &info) == 0 ? Int(info.st_nlink) : -1
        }
        try await eventually("the standalone adapter to start Codex with its link held") {
            links() == 2 && !codex.requests("initialize").isEmpty
        }
        process.terminate()
        try await eventually("SIGTERM to end the adapter") { !process.isRunning }
        #expect(process.terminationReason == .uncaughtSignal)
        #expect(process.terminationStatus == SIGTERM)
        #expect(links() == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix(".shepherd-") })
    }

    @Test(arguments: ["directory", "binary", "plist", "partial", "ordinary"])
    func cleanupOnlyRemovesOwnedEntries(_ kind: String) throws {
        let files = FileManager.default
        let executable = try scratch.make().appendingPathComponent("Fixture.app/Contents/MacOS/Shepherd")
        let info = executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: info)
        if kind != "partial" { try Data("program".utf8).write(to: executable) }
        let temp = try scratch.make()
        let identity = CodexAdapterIdentity()
        identity.prepare(executable, in: temp)
        let roots = try files.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)
        if kind == "partial" {
            #expect(roots.isEmpty)
            #expect(try Data(contentsOf: info) == Data("fixture".utf8))
            return
        }
        let contents = try #require(roots.first).appendingPathComponent("Adapter.app/Contents")
        let macOS = contents.appendingPathComponent("MacOS")
        let binary = macOS.appendingPathComponent("Shepherd")
        #expect(try Data(contentsOf: binary) == Data("program".utf8))
        let unrelated: URL
        switch kind {
        case "directory":
            let other = try scratch.make()
            try files.moveItem(at: macOS, to: contents.appendingPathComponent("retired"))
            try files.createSymbolicLink(at: macOS, withDestinationURL: other)
            unrelated = other.appendingPathComponent("Shepherd")
        case "binary", "plist":
            unrelated = kind == "binary" ? binary : contents.appendingPathComponent("Info.plist")
            try files.removeItem(at: unrelated)
        default:
            identity.remove()
            #expect(try files.contentsOfDirectory(atPath: temp.path).isEmpty)
            return
        }
        try Data("keep".utf8).write(to: unrelated, options: .withoutOverwriting)
        identity.remove()
        identity.remove()
        #expect(try Data(contentsOf: unrelated) == Data("keep".utf8))
        #expect(try Data(contentsOf: executable) == Data("program".utf8))
        #expect(try Data(contentsOf: info) == Data("fixture".utf8))
    }
}
