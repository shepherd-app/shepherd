import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

/// Installs into a scratch pi home and checks the copy is private and byte-identical to `Extensions/<source>`.
private func withInstall(of source: String, _ install: (PiHome) throws -> URL,
                         check: (_ installed: URL, _ home: PiHome, _ canonical: String) throws -> Void) throws {
    let directory = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let engine = PiEngine(command: ["/tmp/pi-engine"], packageDirectory: nil, version: nil, node: .onPath("node"))
    let home = PiHome(directory: directory.appendingPathComponent("pi"), engine: engine)
    try FileManager.default.createDirectory(at: home.directory, withIntermediateDirectories: true)
    let installed = try install(home)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let canonical = try String(contentsOf: root.appendingPathComponent("Extensions/\(source)"), encoding: .utf8)
    #expect(try posixPermissions(installed) == 0o600)
    #expect(try String(contentsOf: installed, encoding: .utf8) == canonical)
    try check(installed, home, canonical)
}

@Suite("Goal extension")
struct GoalExtensionTests {
    @Test func theInstalledExtensionIsPrivateAndByteIdenticalToItsCanonicalSource() throws {
        try withInstall(of: "shepherd-goal.ts", { try GoalExtension.install(in: $0) }) { installed, home, canonical in
            #expect(GoalExtension.environmentKey == "SHEPHERD_EXT_GOAL")
            #expect(GoalExtension.path(in: home) == installed.path)
            #expect(installed.lastPathComponent == "shepherd-goal.ts")
            #expect(GoalExtension.extensionSource == canonical)
        }
    }

    @Test func goalStopClearsInsteadOfSettingAGoalNamedStop() {
        #expect(GoalExtension.command("/goal stop") == ["action": "clear"])
        #expect(GoalExtension.command("/goal off") == ["action": "clear"])
        #expect(GoalExtension.command("/goal clear") == ["action": "clear"])
        #expect(GoalExtension.command("/goal stop the flaky test") == ["action": "set", "text": "stop the flaky test"])
    }
}

@Suite("Ask extension")
struct AskExtensionTests {
    @Test func theInstalledExtensionIsPrivateAndByteIdenticalToItsCanonicalSource() throws {
        try withInstall(of: "shepherd-ask.ts", { try AskExtension.install(in: $0) }) { installed, home, _ in
            #expect(AskExtension.environmentKey == "SHEPHERD_EXT_ASK")
            #expect(AskExtension.path(in: home) == installed.path)
            #expect(installed.lastPathComponent == "shepherd-ask.ts")
        }
    }
}

@Suite("Hooks extension")
struct HooksExtensionTests {
    @Test func theInstalledRuntimeIsPrivateByteIdenticalAndItsTrustFolderExistsBesideThePiHome() throws {
        try withInstall(of: "shepherd-hooks.ts", { try HooksExtension.install(in: $0) }) { installed, home, _ in
            #expect(HooksExtension.environmentKey == "SHEPHERD_HOOKS_DIR")
            #expect(HooksExtension.path(in: home) == installed.path)
            let hooks = HooksExtension.directory(in: home)
            let beside = home.directory.deletingLastPathComponent().appendingPathComponent("hooks")
            #expect(hooks.standardizedFileURL.path == beside.standardizedFileURL.path)
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: hooks.path, isDirectory: &isDirectory) && isDirectory.boolValue)
        }
    }
}
