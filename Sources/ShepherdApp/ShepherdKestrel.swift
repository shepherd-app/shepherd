import Foundation
import KestrelRPC
import ShepherdSessions

/// Expose the shared MCP entry point to the launcher, which links ShepherdApp.
public typealias ShepherdToolServer = ShepherdSessions.ShepherdToolServer

/// Kestrel served from Shepherd's own executable, for the launcher shim: `Shepherd --kestrel-rpc <flags>` is one
/// thread's engine on stdin and stdout (`KestrelEngine.app`), and Kestrel's Codemode starts its worker by running
/// this executable again with its own argument. Neither starts anything of the app.
public enum ShepherdKestrel {
    private static var arguments: [String] { Array(CommandLine.arguments.dropFirst()) }

    public static var requested: Bool {
        arguments.first == KestrelEngine.argument || KestrelServer.isWorkerLaunch(arguments)
    }

    public static func main() -> Never {
        let arguments = arguments.first == KestrelEngine.argument ? Array(arguments.dropFirst()) : arguments
        // A helper workflow's script, which the host's child runtime runs through this engine's command (`WorkflowWorker`).
        if arguments == [WorkflowWorker.argument] { WorkflowWorker.run() }
        Task.detached {
            let keys = KestrelAccountStore.engineKeys(arguments: arguments, store: KestrelAccountStore.keychain())
            await KestrelServer.main(arguments: arguments, apiKeys: keys)
        }
        dispatchMain()
    }
}
