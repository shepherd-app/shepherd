import KestrelRPC
import ShepherdSessions

// As the app's executable does (`ShepherdLauncher`): a thread's engine, or Shepherd's tools for one.
if ShepherdToolServer.requested { ShepherdToolServer.main() }
if ThreadMCP.requested { ThreadMCP.main() }
if Array(CommandLine.arguments.dropFirst()) == [WorkflowWorker.argument] { WorkflowWorker.run() }
await KestrelServer.main(arguments: Array(CommandLine.arguments.dropFirst()), hostImageDescriber: PiVision.describe)
