import Foundation

/// `shepherd-cli loop list | context <loop> [--json] | signal <loop> <file|->`: this Mac's loops for agents and scripts outside
/// Shepherd. Like `fleet-where`, the CLI doesn't answer itself: the app's own executable beside it reads the host over its socket
/// (`LoopCommand`, only the app is trusted there), so what it prints is what an agent's `loop_list` and `loop_read` get.
enum LoopCLI {
    /// The argument the app's executable takes (`LoopCommand.argument`, which this tool doesn't link).
    static let appArgument = "--loop"

    /// What the app's executable is run with for `shepherd-cli loop <arguments>`.
    static func appArguments(_ arguments: [String]) -> [String] { [appArgument] + arguments }

    static func run(_ arguments: [String]) -> Never { FleetWhereCLI.runApp(appArguments(arguments)) }
}
