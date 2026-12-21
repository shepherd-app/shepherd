import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

/// Shepherd's pi home: the launcher's content, what gives an agent's shell commands their
/// environment back, the startup guards, and Shepherd's keys in pi's `settings.json`.
@Suite("Shepherd's pi home")
struct PiHomeTests {
    static let engine = PiEngine(command: ["/Apps/Shepherd.app/Contents/Helpers/node", "/Apps/Shepherd.app/Contents/Resources/pi-engine/dist/bundle/cli.js"],
                                 packageDirectory: "/Apps/Shepherd.app/Contents/Resources/pi-engine", version: "1.0.0",
                                 node: .executable("/Apps/Shepherd.app/Contents/Helpers/node"))
    /// An explicit `userHome`, so no test here reads the environment's HOME.
    static let home = PiHome(directory: URL(fileURLWithPath: "/Users/me/Library/Application Support/Shepherd/pi"), engine: engine,
                             userHome: "/Users/me")

    // MARK: ~/.agents/skills

    /// pi enables `$HOME/.agents/skills` unless a `!` pattern in the global `skills` matches its
    /// absolute path, so Shepherd's settings carry one for the home pi sees, escaped for minimatch.
    @Test(arguments: [
        ("/Users/me", "!/Users/me/.agents/skills/**"),
        ("/Users/me/", "!/Users/me/.agents/skills/**"),
        ("/Users/a[b]*c", #"!/Users/a\[b\]\*c/.agents/skills/**"#),
        ("/Users/x (y)+z@q!", #"!/Users/x \(y\)\+z\@q\!/.agents/skills/**"#),
    ])
    func theUsersAgentsSkillsFolderIsFilteredOut(_ home: String, _ exclusion: String) {
        #expect(PiHome.userSkillsExclusions(home: home).first == exclusion)
    }

    /// Other entries stay, in order; an exclusion written for another home is replaced.
    @Test func theExclusionReplacesAnOldOneAndKeepsOtherSkillsEntries() {
        let entries: [Any] = ["/x/skills", "!/Users/old/.agents/skills/**", "!**/draft-*", 3]
        let kept = PiHome.excludingUserSkills(entries, home: "/Users/me")
        #expect(kept.count == 4)
        #expect(kept.compactMap { $0 as? String } == ["/x/skills", "!**/draft-*", "!/Users/me/.agents/skills/**"])
        #expect(PiHome.excludingUserSkills(nil, home: "/Users/me").compactMap { $0 as? String } == ["!/Users/me/.agents/skills/**"])
    }

    // MARK: pi's built-in extensions

    private static let off = ["-builtin:mcp", "-builtin:codemode", "-builtin:tool-search"]

    /// pi 1.0 loads MCP, codemode and tool search itself; Shepherd's pi turns them off with
    /// `-builtin:<name>` in `extensions`, after whatever else the list holds, and never twice. A
    /// built-in an entry already names, in any form, is theirs: `+builtin:mcp` turns one on.
    @Test(arguments: [
        (nil, off),
        ([], off),
        (["/h/a.ts", "/h/b.ts"], ["/h/a.ts", "/h/b.ts"] + off),
        (["-builtin:mcp", "/h/a.ts"], ["-builtin:mcp", "/h/a.ts", "-builtin:codemode", "-builtin:tool-search"]),
        (["+builtin:mcp"], ["+builtin:mcp", "-builtin:codemode", "-builtin:tool-search"]),
        (["+builtin:codemode", "+builtin:tool-search", "+builtin:mcp"], ["+builtin:codemode", "+builtin:tool-search", "+builtin:mcp"]),
        (["builtin:codemode", " -builtin:tool-search "], ["builtin:codemode", " -builtin:tool-search ", "-builtin:mcp"]),
        (["-builtin:llama.cpp"], ["-builtin:llama.cpp"] + off),
        (off, off),
    ] as [([String]?, [String])])
    func piBuiltInExtensionsAreSwitchedOffUnlessTheListNamesThem(_ entries: [String]?, _ expected: [String]) {
        let result = PiHome.disablingBuiltIns(entries)
        #expect(result.compactMap { $0 as? String } == expected)
        #expect(PiHome.disablingBuiltIns(result).compactMap { $0 as? String } == expected, "a second pass changes nothing")
    }

    /// pi 1.5 warms idle prompt caches by default; Shepherd's pi writes 1.0's "streaming" and never
    /// replaces a value someone set.
    @Test(arguments: [(nil, "streaming"), ("streaming", "streaming"), ("idle", "idle"), ("off", "off")] as [(String?, String)])
    func cacheWarmingDefaultsToStreamingAndKeepsAChosenValue(_ value: String?, _ expected: String) {
        #expect(PiHome.cacheWarming(value) as? String == expected)
    }

    /// A list entry that isn't a string is kept where it is.
    @Test func anEntryThatIsNotAStringStaysInPlace() {
        let result = PiHome.disablingBuiltIns(["/h/a.ts", 3, ["x": 1]] as [Any])
        #expect(result.count == 6 && result[0] as? String == "/h/a.ts" && result[1] as? Int == 3)
        #expect(result[2] as? [String: Int] == ["x": 1], "the object is kept as it was, not dropped or turned into text")
        #expect(result.suffix(3).compactMap { $0 as? String } == Self.off, "the switches come after what was there")
    }

    @Test(arguments: [
        ("builtin:mcp", true), ("-builtin:codemode", true), ("+builtin:tool-search", true), (" -builtin:llama.cpp ", true),
        ("/Users/me/builtin:mcp.ts", false), ("builtin.ts", false), ("npm:@x/builtin:y", false), ("", false),
    ])
    func anEntryNamesABuiltInExtensionOrAFile(_ entry: String, _ names: Bool) {
        #expect(PiHome.namesBuiltIn(entry) == names)
    }

    // MARK: Keychain certificates

    /// PEM export from fixture DER, never from the real keychain: one entry per non-denied
    /// certificate, denied ones left out.
    @Test func keychainCertificatesPEMEncodesEachNonDeniedCertificateAndSkipsDenied() {
        let trusted = Data([0x01, 0x02, 0x03, 0x04, 0x05])
        let denied = Data([0xAA, 0xBB, 0xCC])
        let pem = PiHome.keychainCertificatesPEM(from: [(der: trusted, denied: false), (der: denied, denied: true)])
        let text = String(decoding: pem, as: UTF8.self)
        #expect(text == "-----BEGIN CERTIFICATE-----\n\(trusted.base64EncodedString())\n-----END CERTIFICATE-----\n")
        #expect(!text.contains(denied.base64EncodedString()))
    }

    /// No certificates, or only denied ones, make an empty PEM.
    @Test func noTrustedCertificatesMakeAnEmptyPEM() {
        #expect(PiHome.keychainCertificatesPEM(from: []).isEmpty)
        #expect(PiHome.keychainCertificatesPEM(from: [(der: Data([1, 2, 3]), denied: true)]).isEmpty)
    }

    /// Every thread's start read the system's trust settings again (one call to the trust service per certificate). A host
    /// reads them for its first start, and after that off the start's path, once per interval.
    @Test func trustedRootsAreReadOncePerIntervalAndNeverOnALaterStartsPath() {
        let roots = PiHome.TrustedRoots()
        let file = URL(fileURLWithPath: "/tmp/shepherd-unit-\(UUID().uuidString)/keychain-certificates.pem")
        let reads = Counter()
        let start = ContinuousClock.now
        let read: @Sendable () -> Void = { reads.add() }
        let queued = Queued()
        roots.refresh(for: file, interval: .seconds(300), now: start, later: queued.add, read)
        #expect(reads.value == 1, "the first start has the file when it launches")
        for second in 1..<300 where second % 10 == 0 { roots.refresh(for: file, interval: .seconds(300), now: start.advanced(by: .seconds(second)), later: queued.add, read) }
        #expect(reads.value == 1, "thirty more starts within the interval read nothing")
        roots.refresh(for: file, interval: .seconds(300), now: start.advanced(by: .seconds(301)), later: queued.add, read)
        roots.refresh(for: file, interval: .seconds(300), now: start.advanced(by: .seconds(302)), later: queued.add, read)
        #expect(reads.value == 1 && queued.count == 1, "an old file is asked for again once, and not on the start's own path")
        queued.runAll()
        #expect(reads.value == 2)
        roots.refresh(for: file, interval: .seconds(300), now: start.advanced(by: .seconds(303)), later: queued.add, read)
        #expect(queued.count == 0 && reads.value == 2, "and it is not asked for again once it is made")
        let other = URL(fileURLWithPath: "/tmp/shepherd-unit-\(UUID().uuidString)/keychain-certificates.pem")
        roots.refresh(for: other, interval: .seconds(300), now: start, later: queued.add, read)
        #expect(reads.value == 3, "another home has its own")
    }

    final class Queued: @unchecked Sendable {
        private var work: [@Sendable () -> Void] = []
        var count: Int { work.count }
        func add(_ item: @escaping @Sendable () -> Void) { work.append(item) }
        func runAll() { let items = work; work = []; items.forEach { $0() } }
    }

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

}

/// Skills and subagent profiles move out of pi's home into Shepherd's folders beside it, once.
@Suite("Shepherd's folders beside the pi home")
struct SharedFoldersTests {
    @Test func profilesMoveWithTheirMarkerAndANameAlreadyThereStays() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = PiHome(directory: dir.appendingPathComponent("pi"), engine: PiHomeTests.engine, userHome: dir.path)
        let files = FileManager.default
        let old = home.directory.appendingPathComponent("agents")
        try files.createDirectory(at: old, withIntermediateDirectories: true)
        for name in ["reviewer.md", "scout.md", ".shepherd-defaults-v1"] { try Data(name.utf8).write(to: old.appendingPathComponent(name)) }
        try files.createDirectory(at: home.sharedSubagents, withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: home.sharedSubagents.appendingPathComponent("scout.md"))
        #expect(home.sharedSubagents == dir.appendingPathComponent("agents"))

        #expect(try home.moveSubagentsToShepherd() == ["scout.md"])
        #expect(try String(contentsOf: home.sharedSubagents.appendingPathComponent("scout.md"), encoding: .utf8) == "mine")
        #expect(files.fileExists(atPath: home.sharedSubagents.appendingPathComponent(".shepherd-defaults-v1").path), "the defaults aren't written again")
        #expect(try files.contentsOfDirectory(atPath: old.path) == ["scout.md"])
        try files.removeItem(at: old.appendingPathComponent("scout.md"))
        #expect(try home.moveSubagentsToShepherd().isEmpty)
        #expect(!files.fileExists(atPath: old.path), "an emptied folder is removed")
    }
}

/// pi's settings.json, as Shepherd writes its keys into its own home's copy.
@Suite("Shepherd's pi settings")
struct PiSettingsFileTests {
    @Test func shepherdsKeysAreWrittenAndPiPackagesRemovedWhileEverythingElseStays() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        try Data(#"{"defaultProvider":"anthropic","lastChangelogVersion":"0.87.1","packages":["npm:@x/y"],"shellCommandPrefix":"old"}"#.utf8).write(to: url)

        let notes = try PiSettingsFile(url: url).update { settings in
            settings["shellCommandPrefix"] = "new"
            return settings.removeValue(forKey: "packages") == nil ? [] : ["removed"]
        }

        #expect(notes == ["removed"])
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(written["defaultProvider"] as? String == "anthropic" && written["lastChangelogVersion"] as? String == "0.87.1")
        #expect(written["shellCommandPrefix"] as? String == "new" && written["packages"] == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["settings.json"], "the lock is gone")
    }

    @Test func aFileThatIsNotAnObjectIsLeftAlone() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        try Data("[1, 2".utf8).write(to: url)
        let notes = try PiSettingsFile(url: url).update { settings in
            settings["shellCommandPrefix"] = "new"
            return []
        }
        #expect(notes.count == 1)
        #expect(try String(contentsOf: url, encoding: .utf8) == "[1, 2")
    }

    /// Unchanged keys write nothing: pi's own writes aren't raced for nothing.
    @Test func unchangedSettingsAreNotRewritten() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        let text = #"{"shellCommandPrefix":"same"}"#
        try Data(text.utf8).write(to: url)
        _ = try PiSettingsFile(url: url).update { settings in
            settings["shellCommandPrefix"] = "same"
            return []
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == text)
    }

    /// A lock pi left behind long ago is taken over; a fresh one is waited for, up to a limit.
    @Test func aStaleLockIsTakenOverAndAFreshOneWaitedFor() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        let lock = PiHome.canonical(dir.path) + "/settings.json.lock"
        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: lock)
        _ = try PiSettingsFile(url: url).update { settings in settings["a"] = 1; return [] }
        #expect(!FileManager.default.fileExists(atPath: lock))

        try FileManager.default.createDirectory(atPath: lock, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) {
            _ = try PiSettingsFile(url: url, patience: 0).update { settings in settings["a"] = 2; return [] }
        }
        #expect(FileManager.default.fileExists(atPath: lock), "someone else's lock stays")
    }
}
