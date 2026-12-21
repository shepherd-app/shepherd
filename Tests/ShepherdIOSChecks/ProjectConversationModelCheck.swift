import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Exercise the mobile picker's actual owner and native action paths, without launching a host.
@main
struct ProjectConversationModelCheck {
    @MainActor static func main() async {
        let first = "sample/first", second = "sample/second", plain = "sample/plain", other = "kestrel:sample/third"
        let listing = ModelListing(models: [first, second, plain], defaultModel: first, withoutThinking: [plain],
                                   thinkingLevels: [second: ["off", "low", "xhigh"]], contexts: [second: "128K"],
                                   newThreadModels: [first, other], enabledHarnesses: ["pi", "kestrel"])
        let picker = ProjectConversationModel.picker(listing)
        precondition(picker.tabs == [.recent, .harness(.pi)], "Project pickers have no switch or sign-in tab for another harness")
        let rows = picker.sections(tab: .recent, recent: [other, second], current: second).flatMap(\.rows)
        precondition(rows.map(\.id) == [second] && rows[0].isCurrent && rows[0].context == "128K")
        precondition(picker.sections(tab: .harness(.pi), query: "third", current: first).isEmpty)

        let store = NativeThreadStore()
        var events: [String] = []
        var accept = true
        var project = ProjectConversationModel(current: second, thinking: "xhigh", choose: { id, level in
            events.append("save \(id) \(level ?? "unchanged")")
            return accept
        }, chooseThinking: { level in
            events.append("save \(level)")
            return accept
        })
        precondition(project.modelID(store) == second && project.shownThinking(store) == "xhigh")
        precondition(project.levels(store, listing: listing, allLevels: true).map(\.id) == ["off", "low", "xhigh"])
        precondition(project.levels(store, listing: listing, allLevels: false).map(\.id) == ["off", "low"])
        await project.pickModel(first, store: store, listing: listing, allLevels: true)
        await project.pickModel(plain, store: store, listing: listing, allLevels: true)
        await project.pickModel(other, store: store, listing: listing, allLevels: true)
        await project.pickThinking("low", store: store)
        precondition(events == ["save \(first) high", "save \(plain) unchanged", "save low"], "Only the owner changes before launch")
        var older = project
        older.chooseThinking = nil
        precondition(older.levels(store, listing: listing, allLevels: true).isEmpty)

        let snapshot = NativeThreadSnapshot(piSessionID: "test", generation: "generation", revision: 1, running: false,
                                            model: first, thinking: "medium", thinkingLevels: ["off", "medium", "high"],
                                            supportedActions: ["setModel", "setThinking"], dialogsSupported: false,
                                            dialogs: [], messages: [], provisional: [], clipped: false)
        let run = Task {
            await store.run { request in
                switch request {
                case .snapshot: return .snapshot(value: snapshot)
                case .setModel(_, _, let operation, let id): events.append("live \(id)"); return .accepted(operationID: operation)
                case .setThinking(_, _, let operation, let level): events.append("live \(level)"); return .accepted(operationID: operation)
                default: preconditionFailure("Unexpected native action")
                }
            }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !store.ready && ContinuousClock.now < deadline { await Task.yield() }
        precondition(store.ready && project.modelID(store) == first && project.shownThinking(store) == "medium")
        precondition(project.levels(store, listing: listing, allLevels: true).map(\.id) == snapshot.thinkingLevels)
        for allowed in [false, true] {
            accept = allowed
            events = []
            await project.pickModel(second, store: store, listing: listing, allLevels: true)
            await project.pickThinking("high", store: store)
            precondition(events == (allowed ? ["save \(second) xhigh", "live \(second)", "save high", "live high"]
                                             : ["save \(second) xhigh", "save high"]), "Only accepted settings reach the coordinator, in order")
        }
        events = []
        await older.pickModel(second, store: store, listing: listing, allLevels: true)
        await older.pickThinking("high", store: store)
        precondition(events == ["save \(second) unchanged", "live \(second)", "live high"], "Old owners leave levels to the live thread")

        project.lead = .init(catalog: listing, levels: [], serviceTier: .standard, tiers: [], chooseServiceTier: { _ in false }, load: { listing })
        events = []
        await project.pickModel(second, store: store, listing: listing, allLevels: true)
        await project.pickThinking("high", store: store)
        precondition(events == ["save \(second) unchanged", "save high"], "The lead's client alone clamps and applies its pending choices")
        run.cancel()
        await run.value
        print("PASS: Project picker catalogs, saved and live settings, refusal, compatibility and lead ownership")
    }
}
