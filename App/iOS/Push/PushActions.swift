import Foundation
import UserNotifications
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What a push's buttons do: Reply… and an option answer the question. The buttons themselves
/// are `PushButtons`, shared with the content extension.
enum PushActions {
    /// Runs `action` on `payload`'s host. Throws `GlanceFailure` with the words to show.
    @MainActor
    static func perform(_ action: String, text: String?, payload: PushPayload, hosts: MobileHosts) async throws {
        guard let ref = payload.agentRef else { return }
        switch action {
        case PushButtons.reply:
            try await hosts.withClient(ref.host) { client in
                guard case .snapshot(let thread) = try await client.nativeThread(agentID: ref.agent, request: .snapshot()) else {
                    throw GlanceFailure("Open Shepherd to answer this one.")
                }
                let request: NativeThreadRequest
                do { request = try NotificationAnswer.request(.words(text ?? ""), to: payload.asked, in: thread) }
                catch let refusal as NotificationAnswer.Refusal { throw GlanceFailure(refusal.message) }
                let result = try await client.nativeThread(agentID: ref.agent, request: request)
                if case .failure(_, let message) = result { throw GlanceFailure(message) }
            }
        default:
            return
        }
    }

    /// The alert for an answer that didn't land: why, then the words, so what was typed isn't lost.
    static func failure(_ why: String, text: String?, thread: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Your answer wasn’t sent"
        let words = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        content.body = words.isEmpty ? why : "\(why)\nYour answer: \(words)"
        content.threadIdentifier = thread
        return content
    }
}
