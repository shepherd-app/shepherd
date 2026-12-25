import ShepherdProtocol

/// The header of a thread's background tasks: "3 background tasks", "2 running, 1 failed".
public struct NativeBackgroundTray: Equatable, Sendable {
    public var title: String
    public var tally: String

    public init(_ tasks: [NativeBackgroundTask]) {
        title = nativeCount(tasks.count, "background task")
        tally = [(NativeBackgroundTask.State.running, "running"), (.done, "done"), (.failed, "failed"), (.stopped, "stopped")]
            .compactMap { state, word in
                let count = tasks.count { $0.state == state }
                return count > 0 ? "\(count) \(word)" : nil
            }
            .joined(separator: ", ")
    }
}
