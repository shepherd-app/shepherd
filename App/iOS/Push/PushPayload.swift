import Foundation
import ShepherdCore
import ShepherdRemote

/// The `shepherd` key inside an APNs push payload:
/// `{ "aps": { ... }, "shepherd": { "hostID": "...", "agentID": "...", "eventID": "...", "kind": "...", "detail": { ... } } }`
struct PushPayload: Codable, Hashable, Sendable {
    let hostID: String
    let agentID: String
    let eventID: String
    let kind: String
    /// A question's options (`PushDetail`); one this build can't read is left out.
    let detail: PushDetail?

    /// The alert's words, which stand for the question where the push's id names none; not part of `shepherd`.
    var alert = ""
    /// Where a tap or an action goes; not part of the push.
    var destination = Destination.thread
    /// `automation`: the automation a run that never started names (`automation:<id>`).
    /// `loopPick`: a loop whose Pick waits on you (its push asks, in the loop's group): its pick sheet.
    enum Destination: Hashable, Sendable { case thread, changes, automation(String), loopPick(String) }
    private enum CodingKeys: String, CodingKey { case hostID, agentID, eventID, kind, detail }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostID = try c.decode(String.self, forKey: .hostID)
        agentID = try c.decode(String.self, forKey: .agentID)
        eventID = try c.decode(String.self, forKey: .eventID)
        kind = try c.decode(String.self, forKey: .kind)
        detail = try? c.decodeIfPresent(PushDetail.self, forKey: .detail)
    }

    /// Parses from the raw userInfo dictionary APNs delivers.
    static func from(_ userInfo: [AnyHashable: Any]) -> PushPayload? {
        guard let shepherd = userInfo["shepherd"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: shepherd) else { return nil }
        guard let payload = try? JSONDecoder().decode(PushPayload.self, from: data),
              payload.agentRef != nil, UUID(uuidString: payload.eventID) != nil else { return nil }
        return payload
    }

    /// The question an answer from this push is for.
    var asked: NotificationAnswer.Asked {
        if let id = UUID(uuidString: eventID), NotificationAnswer.namesQuestion(id) { return .push(id) }
        return .words(alert, options: detail?.options)
    }

    /// The agent reference to navigate to, if the host is known.
    var agentRef: AgentRef? {
        guard let uuid = UUID(uuidString: hostID), let agent = UUID(uuidString: agentID) else { return nil }
        return AgentRef(host: uuid, agent: AgentID(rawValue: agent.uuidString.lowercased()))
    }
}
