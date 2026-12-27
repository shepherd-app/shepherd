import Foundation
#if !SHEPHERD_MANAGED_ENGINES
import KestrelRPC
#endif
import ShepherdSessions

/// Expose the shared MCP entry point to the launcher, which links ShepherdApp.
public typealias ShepherdToolServer = ShepherdSessions.ShepherdToolServer
public typealias ShepherdClaude = ShepherdSessions.ClaudeHarness
public typealias ThreadMCP = ShepherdSessions.ThreadMCP
public typealias MCPBridge = ShepherdSessions.MCPBridge
public typealias ShepherdToolHook = ShepherdSessions.ShepherdToolHook

public enum ShepherdAntigravity {
    public static func main() -> Never {
        runAdapter(fallback: "Couldn’t start Antigravity. Check it in Settings ▸ Antigravity.") { try AntigravityAdapter.run() }
    }
}

public enum ShepherdMuse {
    public static func main() -> Never {
        runAdapter(fallback: "Couldn’t start Muse Code. Check installation and sign-in in Settings.") { try MuseAdapter.runManaged() }
    }
}

public enum ShepherdCodex {
    public static func main() -> Never {
        runAdapter(fallback: "Couldn’t start Codex. Check installation and sign-in in Settings.") { try CodexAdapter.runManaged() }
    }
}

/// Kestrel served from Shepherd's own executable, for the launcher shim: `Shepherd --kestrel-rpc <flags>` is one
/// thread's engine on stdin and stdout (`KestrelEngine.app`), and Kestrel's Codemode starts its worker by running
/// this executable again with its own argument. Neither starts anything of the app.
public enum ShepherdKestrel {
    #if SHEPHERD_MANAGED_ENGINES
    // Keep the launcher shim source-compatible without embedding any server or worker.
    public static var requested: Bool { CommandLine.arguments.dropFirst().first == KestrelEngine.argument }
    public static func main() -> Never { exit(69) }
    #else
    private static var arguments: [String] { Array(CommandLine.arguments.dropFirst()) }

    public static var requested: Bool {
        arguments.first == KestrelEngine.argument || KestrelServer.isWorkerLaunch(arguments)
    }

    public static func main() -> Never {
        let arguments = arguments.first == KestrelEngine.argument ? Array(arguments.dropFirst()) : arguments
        // A helper workflow's script, which the host's child runtime runs through this engine's command (`WorkflowWorker`).
        if arguments == [WorkflowWorker.argument] { WorkflowWorker.run() }
        Task.detached {
            let keys = KestrelAccountStore.engineKeys(arguments: arguments, store: KestrelAccountStore.keychain(),
                                                      visionModel: ProcessInfo.processInfo.environment["SHEPHERD_VISION_MODELS"])
            await KestrelServer.main(arguments: arguments, apiKeys: keys, hostImageDescriber: PiVision.describe)
        }
        dispatchMain()
    }
    #endif
}

private func runAdapter(fallback: String, _ run: () throws -> Void) -> Never {
    do {
        try run()
        exit(0)
    } catch {
        let message = (error as? LocalizedError)?.errorDescription ?? fallback
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(69)
    }
}
