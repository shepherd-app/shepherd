import Foundation
import KestrelRPC
import Security
import ShepherdKestrelBridge
import ShepherdSessions

@main
struct Runtime {
    static func main() async {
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
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { exit(73) }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { exit(73) }
        if isolated != environment {
            for key in environment.keys where isolated[key] == nil { unsetenv(key) }
            setenv("HOME", path, 1)
            setenv("CFFIXED_USER_HOME", path, 1)
            guard let executable = Bundle.main.executablePath else { exit(78) }
            execv(executable, CommandLine.unsafeArgv)
            exit(71)
        }
        guard NSHomeDirectory() == path, FileManager.default.homeDirectoryForCurrentUser.path == path else { exit(78) }
    }

    /// As in bundled KestrelAccountStore.engineKeys, never pass keys through argv, env or an MCP subprocess.
    static func engineKeys(arguments: [String], service: String) -> [String: String] {
        let known: Set<String> = ["anthropic", "deepseek", "kimi", "openai-api"]
        var providers = known
        if arguments != ["--list-models"] {
            guard let index = arguments.firstIndex(of: "--provider"), index + 1 < arguments.count,
                  !arguments.contains("--base-url"), !arguments.contains("--api-key") else { return [:] }
            providers = [arguments[index + 1]]
            if let model = ProcessInfo.processInfo.environment["SHEPHERD_VISION_MODELS"], model.hasPrefix("kestrel:"),
               let reader = try? KestrelLaunch.model(String(model.dropFirst("kestrel:".count))) {
                providers.insert(reader.provider)
            }
            providers.formIntersection(known)
        }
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
