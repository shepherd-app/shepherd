import Foundation
import ShepherdCore
import ShepherdProtocol

extension SessionServer {
    /// What the trigger clock needs to watch Goal loops: readings, journal entries and digests go
    /// to `loopStore` on the server queue; a loop's banner goes to this Mac's app with its kind (or
    /// the app's own notify when none is connected) and to paired phones.
    @MainActor
    func loopTriggerHost() -> AutomationTriggers.LoopHost {
        weak let server = self
        return AutomationTriggers.LoopHost(
            record: { id, reading, entries in
                await server?.enqueueValue {
                    guard let loops = server?.loopStore else { return }
                    loops.appendReading(id, reading)
                    for entry in entries { loops.append(id, entry) }
                }
            },
            cycles: { id in
                await server?.enqueueValue { (try? server?.loopStore.cycles(id)) ?? [] } ?? []
            },
            history: { id, since in
                await server?.enqueueValue {
                    guard let loops = server?.loopStore else { return LoopHistory() }
                    return LoopHistory(journal: loops.journal(id, limit: 200).entries.filter { $0.at >= since }.reversed(),
                                       readings: loops.readings(id, since: since), cycles: (try? loops.cycles(id)) ?? [])
                } ?? LoopHistory()
            },
            saveDigest: { digest in
                await server?.enqueueValue { server?.loopStore.saveDigest(digest) }
            },
            notify: { id, title, body, kind in
                await MainActor.run {
                    guard let server, !server.relayAutomationNotifyToLocalApp(title: title, body: body, kind: kind) else { return }
                    server.automationHosting?.notify(title, body)
                }
                await server?.enqueueValue { server?.pushNotifications.sendLoop(id, kind: kind, title: title, preview: body) }
            })
    }
}
