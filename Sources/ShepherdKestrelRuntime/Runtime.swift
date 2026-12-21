import Foundation
import KestrelRPC
import Security
import ShepherdKestrelBridge
import ShepherdSessions

@main
struct Runtime {
    static func main() async {
        #if DEBUG
        if ThreadMCP.requested { ThreadMCP.main() }
        #endif
        var arguments = Array(CommandLine.arguments.dropFirst())
        // These workers run with an empty environment and must never touch accounts.
        if KestrelServer.isWorkerLaunch(arguments) { await KestrelServer.main(arguments: arguments) }
        if arguments == [KestrelEngine.argument, WorkflowWorker.argument] { WorkflowWorker.run() }
        guard let path = ProcessInfo.processInfo.environment[KestrelBridge.homeKey], path.hasPrefix("/") else { exit(64) }
        let home = URL(fileURLWithPath: path, isDirectory: true)
        isolate(home: home)
        if arguments == [KestrelBridge.accountArgument] {
            await Accounts.run()
            return
        }
        guard arguments.first == KestrelEngine.argument else { exit(64) }
        arguments.removeFirst()
        let keys = engineKeys(arguments: arguments, service: KestrelBridge.service(home: home))
        await KestrelServer.main(arguments: arguments, apiKeys: keys, hostImageDescriber: PiVision.describe)
    }

    /// Kestrel 0.1.16 uses *both* Foundation home APIs. Changing HOME after startup isn't enough.
    /// Re-exec without changing the pid or stdio, then fail closed if either API sees the real home.
    static func isolate(home: URL) {
        let environment = ProcessInfo.processInfo.environment
        let isolated = KestrelBridge.isolatedEnvironment(environment, home: home)
        guard let path = isolated["HOME"] else { exit(78) }
        // Don't follow an existing link to a standalone Kestrel or Google Cloud profile.
        privateDirectory(home, allowRead: true)
        let root = URL(fileURLWithPath: path, isDirectory: true)
        privateDirectory(root)
        var directory = root
        for name in ["Library", "Application Support", "Kestrel"] {
            directory.appendPathComponent(name, isDirectory: true)
            privateDirectory(directory)
        }
        for name in ["GoogleCloud", "OpenAI", "Helpers"] {
            privateDirectory(directory.appendingPathComponent(name, isDirectory: true))
        }
        if isolated != environment {
            for key in environment.keys where isolated[key] == nil { unsetenv(key) }
            setenv("HOME", path, 1)
            setenv("CFFIXED_USER_HOME", path, 1)
            guard let executable = Bundle.main.executablePath else { exit(78) }
            execv(executable, CommandLine.unsafeArgv)
            exit(71)
        }
        // Foundation may spell /private/tmp as /tmp. Compare the actual directories.
        let expected = root.resolvingSymlinksInPath().path
        guard URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath().path == expected,
              FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path == expected else { exit(78) }
    }

    private static func privateDirectory(_ url: URL, allowRead: Bool = false) {
        guard mkdir(url.path, 0o700) == 0 || errno == EEXIST else { exit(73) }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & (allowRead ? 0o022 : 0o077) == 0 else { exit(73) }
    }

    /// As in bundled KestrelAccountStore.engineKeys, never pass keys through argv, env or an MCP subprocess.
    static func engineKeys(arguments: [String], service: String) -> [String: String] {
        let providers = KestrelBridge.keyProviders(arguments: arguments,
                                                   visionModel: ProcessInfo.processInfo.environment["SHEPHERD_VISION_MODELS"])
        var keys: [String: String] = [:]
        for provider in providers {
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                        kSecAttrAccount as String: provider, kSecUseDataProtectionKeychain as String: false,
                                        kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
            var value: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess, let data = value as? Data {
                keys[provider] = String(data: data, encoding: .utf8)
            }
        }
        return keys
    }
}
