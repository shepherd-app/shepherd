import Foundation
import ShepherdSessions

/// `Shepherd --loop …`, for the launcher shim: prints what this Mac's loops say, or drops a signal in one's inbox, and exits with no UI
/// (`LoopCommand`). `shepherd-cli loop` runs it.
public enum ShepherdLoopCommand {
    public static var requested: Bool { CommandLine.arguments.dropFirst().first == LoopCommand.argument }

    public static func main() -> Never {
        LoopCommand.main(socket: BackgroundHostClient.socketPath(), arguments: Array(CommandLine.arguments.dropFirst(2)))
    }
}
