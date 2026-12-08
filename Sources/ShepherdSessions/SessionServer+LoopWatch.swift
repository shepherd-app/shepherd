import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

extension SessionServer {
    /// What the trigger clock needs to watch Goal loops: readings, journal entries and digests go
    /// to `loopStore` on the server queue; a loop's banner goes to this Mac's app with its kind (or
    /// the app's own notify when none is connected) and to paired phones.
    @MainActor
    func loopTriggerHost() -> AutomationTriggers.LoopHost {
        weak let server = self
        var host = AutomationTriggers.LoopHost(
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
                    guard let server, !server.relayAutomationNotifyToLocalApp(title: title, body: body, kind: kind, automationID: id) else { return }
                    server.automationHosting?.notify(title, body)
                }
                await server?.enqueueValue { server?.pushNotifications.sendLoop(id, kind: kind, title: title, preview: body) }
            })
        host.signal = { id, name, text in
            await server?.enqueueValue {
                do { _ = try server?.loopStore.addSignal(id, name: name, text: text) } catch {
                    ShepherdLog.warning("loop source item not kept: \(error)")
                }
            }
        }
        // The same servers, folder configuration, Keychain values and space sign-ins an agent's pi gets.
        host.mcpContext = { automation in
            guard let server, let environment = await MainActor.run(body: { server.automationHosting?.mcpEnvironment() }) else { return nil }
            let directory = (automation.cwd as NSString).expandingTildeInPath
            let space = await server.projects.mcpSpace(of: directory, state: server.state)
            return LoopMCP.Context(directory: directory, space: space, environment: environment)
        }
        return host
    }
}
