import Foundation
import ShepherdCore
import ShepherdProtocol

/// The owner's own wake-ups in a Project coordinator's transcript: the worker events it delivered as user messages. They are the
/// coordinator's input, never the person's words, so a Project conversation draws none of them (Mac and iOS alike).
///
/// A message the coordinator's session marks (`NativeThreadMessage.projectInput`) is known by its mark, with no list to outgrow.
/// One from before the mark (or from an older host) is known by the send the host recorded for it (`operations`), which only
/// reaches back as far as the owner keeps those IDs.
public enum ProjectWakeups {
    /// Every delivery the owner made for `project`'s worker events: each event, its native delivery, and the ones already retired.
    public static func operations(_ project: Project) -> Set<UUID> {
        Set(project.messages.filter(\.isWakeup).flatMap { [$0.id] + [$0.nativeDeliveryID].compactMap { $0 } } + project.retiredWakeups)
    }

    /// Whether `message` is one of those deliveries: by its mark, else by the send the host recorded for it (never by its text).
    public static func contains(_ message: NativeThreadMessage, operations: Set<UUID>) -> Bool {
        guard message.role == "user" else { return false }
        if let input = message.projectInput { return input.isWakeup }
        return message.operationID.map(operations.contains) == true
    }

    /// The person's answer on a decision card, which a Project conversation draws as one quiet line ("You chose …") instead of
    /// the text the coordinator reads; nil for any other message.
    public static func decisionAnswer(_ message: NativeThreadMessage) -> NativeProjectInput? {
        guard message.role == "user", let input = message.projectInput, input.kind == .decision else { return nil }
        return input
    }

    /// The answer line's words, the same on every client: "You chose" an offered option, or "You answered" in their own words.
    public static func decisionLead(_ answer: NativeProjectInput) -> String { answer.option != nil ? "You chose" : "You answered" }

    /// What the person chose or wrote, which the line sets off after `decisionLead`.
    public static func decisionChoice(_ answer: NativeProjectInput) -> String { answer.option ?? answer.words ?? "" }

    /// One piece of a user turn as a Project conversation draws it (`parts`).
    public enum Part: Equatable, Sendable {
        /// The person's own messages, drawn as their bubbles.
        case person(NativeTurn)
        /// Their answer on a decision card, drawn as one quiet line.
        case decision(NativeProjectInput)
    }

    /// A user turn (after `visible`) in order: each run of the person's own messages, and each card answer on its own.
    public static func parts(_ turn: NativeTurn) -> [Part] {
        var result: [Part] = [], person: [NativeThreadMessage] = []
        func flush() {
            if !person.isEmpty { result.append(.person(NativeTurn(id: turn.id, isUser: turn.isUser, messages: person))) }
            person = []
        }
        for message in turn.messages {
            if let answer = decisionAnswer(message) { flush(); result.append(.decision(answer)) } else { person.append(message) }
        }
        flush()
        return result
    }

    /// The one rule every Project conversation draws by (Mac, iPhone, iPad, Duo, and their find bars): `turn` as the person sees it, or
    /// nil when it shows nothing. A user turn keeps only the person's own messages (a worker event or a reminder the owner delivered
    /// drops out, and a turn of only those goes), and a reply the owner accepted `project_no_reply` for goes. Every other turn,
    /// including the coordinator's replies to those wake-ups, is unchanged.
    public static func visible(_ turn: NativeTurn, operations: Set<UUID>) -> NativeTurn? {
        if isSilent(turn) { return nil }
        guard turn.isUser, turn.messages.contains(where: { contains($0, operations: operations) }) else { return turn }
        let kept = turn.messages.filter { !contains($0, operations: operations) }
        guard !kept.isEmpty else { return nil }
        var trimmed = turn
        trimmed.messages = kept
        return trimmed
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
