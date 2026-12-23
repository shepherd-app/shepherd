import Foundation
import UserNotifications
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// What a push's buttons do: Reply… and an option answer the question. The buttons themselves
/// are `PushButtons`, shared with the content extension.
enum PushActions {
    /// Answers `payload`'s question on its host. Throws `GlanceFailure` with the words to show.
    @MainActor
    static func answer(_ given: NotificationAnswer.Given, payload: PushPayload, hosts: MobileHosts) async throws {
        guard let ref = payload.agentRef else { return }
        try await hosts.withClient(ref.host) { client in
            guard case .snapshot(let thread) = try await client.nativeThread(agentID: ref.agent, request: .snapshot()) else {
                throw GlanceFailure("Open Shepherd to answer this one.")
            }
            let request: NativeThreadRequest
            do { request = try NotificationAnswer.request(given, to: payload.asked, in: thread) }
            catch let refusal as NotificationAnswer.Refusal { throw GlanceFailure(refusal.message) }
            let result = try await client.nativeThread(agentID: ref.agent, request: request)
            if case .failure(_, let message) = result { throw GlanceFailure(message) }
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
