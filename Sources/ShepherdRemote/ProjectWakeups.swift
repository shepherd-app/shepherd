import Foundation
import ShepherdCore
import ShepherdProtocol

/// The owner's own wake-ups in a Project coordinator's transcript: the worker events it delivered as user messages. They are the
/// coordinator's input, never the person's words, so a Project conversation draws none of them (Mac and iOS alike).
public enum ProjectWakeups {
    /// Every delivery the owner made for `project`'s worker events: each event, its native delivery, and the ones already retired.
    public static func operations(_ project: Project) -> Set<UUID> {
        Set(project.messages.filter { $0.source != nil }.flatMap { [$0.id] + [$0.nativeDeliveryID].compactMap { $0 } } + project.retiredWakeups)
    }

    /// Whether `message` is one of those deliveries, by the send the host recorded for it (never by its text).
    public static func contains(_ message: NativeThreadMessage, operations: Set<UUID>) -> Bool {
        message.role == "user" && message.operationID.map(operations.contains) == true
    }
}
