import Foundation
import ShepherdCore
import ShepherdRemote
import UserNotifications

/// Takes down the delivered pushes that have nothing left to say: a thread's while it is on screen, and a question's once its Mac says
/// the thread no longer waits.
@MainActor
final class DeliveredPushes {
    struct Delivered: Sendable {
        var id: String
        var payload: PushPayload
    }

    private let delivered: () async -> [Delivered]
    private let remove: ([String]) -> Void
    /// The threads each Mac last said were waiting, to notice one that stopped.
    private var asking: [UUID: Set<AgentID>] = [:]

    init(delivered: @escaping () async -> [Delivered] = { await DeliveredPushes.system() },
         remove: @escaping ([String]) -> Void = { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: $0) }) {
        self.delivered = delivered
        self.remove = remove
    }

    nonisolated static func system() async -> [Delivered] {
        await UNUserNotificationCenter.current().deliveredNotifications().compactMap { notification in
            PushPayload.from(notification.request.content.userInfo).map { Delivered(id: notification.request.identifier, payload: $0) }
        }
    }

    /// The thread is on screen: all of its pushes.
    func read(_ ref: AgentRef) async {
        await clear { $0.agentRef == ref }
    }

    /// Runs `shown`, the thread's time on screen, and reads its pushes as it starts and as it ends: one can land while the thread is
    /// watched, since the app shows pushes while it is in front.
    static func read(_ ref: AgentRef, in pushes: DeliveredPushes?, while shown: @MainActor () async -> Void) async {
        if let pushes { Task { await pushes.read(ref) } }
        await shown()
        await pushes?.read(ref)
    }

    /// What a connected Mac says of its threads. A new connection looks at every one; after that, only when one stopped waiting.
    func heard(host: UUID, agents: [Agent], newConnection: Bool) async {
        let now = Set(agents.filter { $0.status == .blocked || $0.waitingOn != nil }.map(\.id))
        let before = asking.updateValue(now, forKey: host)
        guard newConnection || before?.isSubset(of: now) == false else { return }
        // Only threads the Mac names: a loop's pick is a question too, under its automation's id.
        let quiet = Set(agents.map(\.id)).subtracting(now)
        await clear { payload in
            guard payload.kind == "needsAnswer", let ref = payload.agentRef else { return false }
            return ref.host == host && quiet.contains(ref.agent)
        }
    }

    private func clear(_ matches: (PushPayload) -> Bool) async {
        let ids = await delivered().filter { matches($0.payload) }.map(\.id)
        if !ids.isEmpty { remove(ids) }
    }
}
