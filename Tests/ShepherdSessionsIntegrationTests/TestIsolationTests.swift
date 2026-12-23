import Foundation
import ShepherdSessions
import ShepherdTestSupport
import Testing

/// The isolation every test process gets when it loads (`Tests/ShepherdTestIsolation`), as the
/// login shells the app spawns see it: `pi` and `gh` are the process's stand-ins, never the
/// user's tools, whatever the system startup files do to PATH; the app's pi is a stand-in engine;
/// and the startup files carry decoys a launch line has to win over.
@Suite("Test process isolation", .integrationTimeLimit)
struct TestIsolationTests {
    @Test func gitStartupIsolationRejectsInheritedRepositoryAndConfiguration() throws {
        let dir = try makeScratchDirectory("git-isolation")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ShepherdTestIsolation")
        let main = dir.appendingPathComponent("main.c")
        try "#include <stdlib.h>\n#include <sys/wait.h>\nint main(int argc, char **argv) { int status = system(argv[1]); return WIFEXITED(status) ? WEXITSTATUS(status) : 1; }\n"
            .write(to: main, atomically: true, encoding: .utf8)
        let executable = dir.appendingPathComponent("isolated")
        let compiled = try PiLauncherTests.run("/usr/bin/clang", [source.appendingPathComponent("ShepherdTestIsolation.c").path,
            "-I", source.appendingPathComponent("include").path, main.path, "-o", executable.path],
            environment: ProcessInfo.processInfo.environment)
        try #require(compiled.status == 0, "\(compiled.err)")
        let hook = dir.appendingPathComponent("hooks")
        try FileManager.default.createDirectory(at: hook, withIntermediateDirectories: true)
        let marker = dir.appendingPathComponent("hook-ran")
        let preCommit = hook.appendingPathComponent("pre-commit")
        try "#!/bin/sh\ntouch '\(marker.path)'\nexit 1\n".write(to: preCommit, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: preCommit.path)
        let config = dir.appendingPathComponent("hostile.config")
        let configText = "[core]\n hooksPath = \(hook.path)\n[commit]\n gpgSign = true\n"
        try configText.write(to: config, atomically: true, encoding: .utf8)
        let repo = dir.appendingPathComponent("repo")
        let script = dir.appendingPathComponent("check.sh")
        try """
            set -eu
            test -z "${GIT_DIR-}${GIT_WORK_TREE-}${GIT_INDEX_FILE-}${GIT_CONFIG_COUNT-}${GIT_CONFIG_PARAMETERS-}${GIT_CONFIG_KEY_0-}${GIT_CONFIG_VALUE_0-}"
            /usr/bin/git init -q '\(repo.path)'
            cd '\(repo.path)'
            /usr/bin/git config user.name Test
            /usr/bin/git config user.email test@example.invalid
            printf 'scratch\\n' > kept
            /usr/bin/git add kept
            /usr/bin/git commit -qm scratch
            /usr/bin/git show HEAD:kept
            """.write(to: script, atomically: true, encoding: .utf8)
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"] { environment[key] = dir.appendingPathComponent("must-not-exist").path }
        environment["GIT_CONFIG_GLOBAL"] = config.path
        environment["GIT_CONFIG_SYSTEM"] = config.path
        environment["GIT_TEMPLATE_DIR"] = dir.path
        environment["GIT_CONFIG_COUNT"] = "1"
        environment["GIT_CONFIG_KEY_0"] = "core.hooksPath"
        environment["GIT_CONFIG_VALUE_0"] = hook.path
        environment["GIT_CONFIG_PARAMETERS"] = "'commit.gpgSign=true'"
        let result = try PiLauncherTests.run(executable.path, ["/bin/sh '\(script.path)'"], environment: environment)
        #expect(result.status == 0, "\(result.err)")
        #expect(result.out == ["scratch"])
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("must-not-exist").path))
        #expect(try String(contentsOf: config, encoding: .utf8) == configText)
    }

    /// A scratch folder on the system disk is spelled the short way and has the Data volume's spelling too, both where `TMPDIR` gives
    /// that and where it doesn't (named through the Data volume here, as a second disk is on the CI Mac). Both roots go at exit.
    @Test(arguments: ["/private/tmp", "/System/Volumes/Data/private/tmp"])
    func theSystemDiskRootHasItsOtherSpellingsWhateverTMPDIRIs(temporary: String) throws {
        let dir = try makeScratchDirectory("system-root")
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ShepherdTestIsolation")
        let main = dir.appendingPathComponent("main.c")
        try """
            #include <stdio.h>
            #include <stdlib.h>
            #include <sys/stat.h>
            #include "ShepherdTestIsolation.h"
            int main(void) {
                const char *root = shepherd_test_isolation_system_root();
                char real[1024], data[1100];
                struct stat one, other;
                if (root == NULL || realpath(root, real) == NULL) return 1;
                snprintf(data, sizeof data, "/System/Volumes/Data%s", real);
                if (stat(root, &one) != 0 || stat(data, &other) != 0) return 2;
                if (one.st_dev != other.st_dev || one.st_ino != other.st_ino) return 3;
                printf("%s\\n%s\\n%s\\n", shepherd_test_isolation_root(), root, real);
                return 0;
            }
            """.write(to: main, atomically: true, encoding: .utf8)
        let executable = dir.appendingPathComponent("roots")
        let compiled = try PiLauncherTests.run("/usr/bin/clang", [source.appendingPathComponent("ShepherdTestIsolation.c").path,
            "-I", source.appendingPathComponent("include").path, main.path, "-o", executable.path],
            environment: ProcessInfo.processInfo.environment)
        try #require(compiled.status == 0, "\(compiled.err)")
        var environment = ProcessInfo.processInfo.environment
        environment["TMPDIR"] = temporary
        let result = try PiLauncherTests.run(executable.path, [], environment: environment)
        try #require(result.status == 0 && result.out.count == 3, "\(result)")
        let (root, system, real) = (result.out[0], result.out[1], result.out[2])
        #expect(root.hasPrefix(temporary + "/"))
        #expect(real == "/private" + system)
        #expect((real == root) == (temporary == "/private/tmp"), "the process's own root serves when it has the spellings")
        for path in [root, system] { #expect(!FileManager.default.fileExists(atPath: path), "removed at exit: \(path)") }
    }

    enum Launch: String, CaseIterable, CustomTestStringConvertible {
        /// The environment `swift test` was started with, from a terminal.
        case inherited
        /// What Xcode or launchd hands a process: nix-darwin's /etc/zshenv then rebuilds PATH
        /// from scratch, and macOS's path_helper moves the system directories first.
        case minimal

        var testDescription: String { rawValue }

        var environment: [String: String] {
            let inherited = ProcessInfo.processInfo.environment
            switch self {
            case .inherited:
                return inherited
            case .minimal:
                var env = ["PATH": "\(TestProcess.binDirectory.path):/usr/bin:/bin:/usr/sbin:/sbin"]
                for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "ZDOTDIR"] { env[key] = inherited[key] }
                return env
            }
        }
    }

    @Test(arguments: Launch.allCases)
    func aLoginShellResolvesPiAndGhToTheStandIns(launch: Launch) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-l", "-c", "command -v pi; command -v gh"]
        process.environment = launch.environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let bin = TestProcess.binDirectory
        let resolved = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        #expect(resolved == [bin.appendingPathComponent("pi").path, bin.appendingPathComponent("gh").path])
    }

    /// Run `line` in a login shell with the process's environment, and return its stdout lines.
    private func run(_ line: PiLaunch.Line, cwd: URL? = nil) throws -> (status: Int32, lines: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: line.argv[0])
        process.arguments = Array(line.argv.dropFirst())
        if let cwd { process.currentDirectoryURL = cwd }
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init))
    }

    /// The app's engine in a test process is the stand-in `SHEPHERD_PI_ENGINE` names, which
    /// refuses to run, as a missing command would, until a test installs the stub over it. Its
    /// home is the scratch support folder's, never the process's `PI_CODING_AGENT_DIR`, and "your
    /// pi" is the scratch one.
    @Test func theAppsPiIsTheStandInEngineInTheScratchHome() throws {
        #expect(PiSetup.app.engine.command == [TestProcess.piEngine.path])
        #expect(PiSetup.app.home.path == TestProcess.piHome.standardizedFileURL.path)
        #expect(PiSetup.app.home.path != TestProcess.piAgentDirectory.standardizedFileURL.path)
        let result = try run(PiLaunch.Line(script: "exec '\(TestProcess.binDirectory.appendingPathComponent("pi").path)' --version"))
        #expect(result.status == 127)
    }

    /// The app's hooks catalog reads a scratch home's `.shepherd`, `.claude` and `.codex`, never the
    /// person's; a build that doesn't honour the override reads pi's user home.
    @Test func theAppsHooksHomeIsScratch() {
        let home = HookCatalog.home(fallback: NSHomeDirectory())
        #expect(home == TestProcess.hooksHome.path && home != NSHomeDirectory())
        #expect(FileManager.default.fileExists(atPath: home))
        #expect(HookCatalog.home(fallback: "/Users/x", honoursOverride: false) == "/Users/x")
        #expect(HookCatalog.home(fallback: "/Users/x", environment: [:]) == "/Users/x")
    }

    /// Everything a test starts inherits a scratch HOME, never the person's: no pi, Kestrel, node or hook reads their
    /// `~/.claude`, `~/.codex` or `~/.pi`. Foundation's own home stays the account's.
    @Test func theProcessHomeIsScratch() {
        let home = ProcessInfo.processInfo.environment["HOME"]
        #expect(home == TestProcess.userHome.path && home != NSHomeDirectory())
        #expect(FileManager.default.fileExists(atPath: TestProcess.userHome.path))
        #expect(PiHome.environmentHome == TestProcess.userHome.path, "pi's user home is the stand-in")
    }

    /// A scratch home whose engine prints where it runs, its arguments, and the variables the
    /// launcher decides.
    private func scratchHome(_ dir: URL) throws -> PiHome {
        let engine = dir.appendingPathComponent("pi-engine")
        try """
            #!/bin/sh
            pwd -P
            printf '%s\\n' "$@"
            for name in PI_CODING_AGENT_DIR PI_PACKAGE_DIR PI_OFFLINE NODE_OPTIONS JITI_ALIAS PI_EXPERIMENTAL _SHEPHERD_STASH_NODE_OPTIONS; do
              eval "printf '%s=%s\\n' $name \"\\${$name-unset}\""
            done

            """.write(to: engine, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
        let home = PiHome(directory: dir.appendingPathComponent("support/pi", isDirectory: true),
                          engine: PiEngine(command: [engine.path], packageDirectory: nil, version: nil, node: .onPath("node")))
        try home.install()
        return home
    }

    /// An agent's line starts pi in the agent's folder although the startup files move a shell
    /// that starts Shepherd's pi to `/`, and the launcher's pins win over every decoy: the decoys
    /// are set aside, never seen by pi.
    @Test func anAgentsLineKeepsItsFolderAndHomeDespiteTheStartupFiles() throws {
        let dir = try makeScratchDirectory("engine")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cwd = dir.appendingPathComponent("it's a folder", isDirectory: true)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        let home = try scratchHome(dir)

        let agent = try run(try PiLaunch.agent(home: home, cwd: cwd.path, sessionID: "s-1", model: nil, thinking: nil, extensions: ["/e.ts"]),
                            cwd: cwd)
        #expect(agent.status == 0)
        let real = try #require(realpath(cwd.path, nil))
        defer { free(real) }
        let decoy = TestProcess.piDecoyDirectory.path
        #expect(agent.lines == [
            String(cString: real),
            "--mode", "rpc", "--session-dir", home.sessionDirectory(forCwd: cwd.path).path, "--session-id", "s-1", "--approve",
            "-e", "/e.ts",
            "PI_CODING_AGENT_DIR=\(home.directory.path)", "PI_PACKAGE_DIR=unset", "PI_OFFLINE=1", "NODE_OPTIONS=unset", "JITI_ALIAS=unset",
            "PI_EXPERIMENTAL=unset", "_SHEPHERD_STASH_NODE_OPTIONS=--require=\(decoy)/node-options.cjs",
        ])

        let catalog = try run(PiLaunch.listModels(home: home), cwd: cwd)
        #expect(catalog.status == 0)
        #expect(catalog.lines.prefix(4) == [PiHome.canonical(home.directory.path), "--mode", "rpc", "--no-session"])
    }
}

/// The real engines a test starts (pi from the staged engine, Kestrel from the test build) never reach the person's home:
/// HOME is the process's scratch stand-in, and hooks are read from the catalog's scratch home, never from HOME. Hook files
/// planted in that stand-in, as the person's own `~/.claude`, `~/.codex` and `~/.shepherd` would hold them, never run.
///
///     SHEPHERD_ENGINE_SMOKE=.build/pi-engine scripts/check.py ShepherdSessionsIntegrationTests RealEngineIsolationTests
@Suite("Real engines in tests never reach the person's home", .integrationTimeLimit,
       .enabled(if: EngineSmoke.engine != nil && StagedPiEngine.found != nil, "set SHEPHERD_ENGINE_SMOKE to a staged engine"))
struct RealEngineIsolationTests {
    @Test func aThreadsShellAndHooksSeeOnlyScratchHomes() async throws {
        let home = try #require(ProcessInfo.processInfo.environment["HOME"])
        #expect(home == TestProcess.userHome.path && home != NSHomeDirectory(), "HOME is the scratch stand-in")
        let marks = try makeScratchDirectory("home-hook-marks")
        defer { try? FileManager.default.removeItem(at: marks) }
        func hooks(_ mark: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["hooks": ["UserPromptSubmit": [["hooks": [
                ["type": "command", "command": "echo ran >> '\(marks.appendingPathComponent(mark).path)'"]]]]]])
        }
        // The person's own hook files, as the stand-in home holds them.
        var planted: [URL] = []
        for (file, mark) in [(".claude/settings.json", "claude"), (".codex/hooks.json", "codex"), (".shepherd/hooks.json", "shepherd")] {
            let url = TestProcess.userHome.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try hooks(mark).write(to: url)
            planted.append(url)
        }
        defer { for url in planted { try? FileManager.default.removeItem(at: url) } }

        let host = try await HandOff.hostWithPi()
        defer { host.stop() }
        // The thread's own space: its hooks run, so the ones above not running means something.
        let space = host.project.appendingPathComponent(".shepherd/hooks.json")
        try FileManager.default.createDirectory(at: space.deletingLastPathComponent(), withIntermediateDirectories: true)
        try hooks("space").write(to: space)

        let ask = #"call bash {"command":"printf 'home=%s' \"$HOME\""}"#
        let pi = try await host.startThread(model: "fixture/fixture")
        _ = try await pi.send(ask, from: try await pi.ready())
        let onPi = try await pi.settled("pi's shell saying its HOME") { $0.messages.last?.blocks.last?.text.contains("home=") == true }
        #expect(onPi.messages.last?.blocks.last?.text.contains("home=\(home)") == true, "\(String(describing: onPi.messages.last?.blocks.last?.text))")

        let kestrel = try await host.startThread()
        _ = try await kestrel.send(ask.replacingOccurrences(of: "call bash", with: "call shell"), from: try await kestrel.ready())
        let onKestrel = try await kestrel.settled("Kestrel's shell saying its HOME") { $0.messages.last?.blocks.last?.text.contains("home=") == true }
        let kestrelHome = try #require(host.engine.environment["HOME"])
        #expect(onKestrel.messages.last?.blocks.last?.text.contains("home=\(kestrelHome)") == true)

        try await eventually("the space's hook to run on both threads") {
            ((try? String(contentsOf: marks.appendingPathComponent("space"), encoding: .utf8)) ?? "").split(separator: "\n").count >= 2
        }
        for mark in ["claude", "codex", "shepherd"] {
            #expect(!FileManager.default.fileExists(atPath: marks.appendingPathComponent(mark).path), "the home's \(mark) hooks never ran")
        }
    }
}
