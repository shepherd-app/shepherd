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

    /// Whether `turn` is a coordinator reply that ended with `project_no_reply` the owner accepted (a refused call is an error result
    /// and the reply stays). The owner refuses it on a turn answering the person, so this only drops replies to worker events; the
    /// event keeps the reason (`ProjectMessage.noReply`) and the native transcript keeps the turn.
    public static func isSilent(_ turn: NativeTurn) -> Bool {
        !turn.isUser && turn.messages.contains {
            $0.role == "toolResult" && $0.toolName == "project_no_reply" && $0.isError != true && $0.status != "error"
        }
    }
}
