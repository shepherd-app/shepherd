import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Exercise the mobile picker's actual owner and native action paths, without launching a host.
@main
struct ProjectConversationModelCheck {
    @MainActor static func main() async {
        let first = "sample/first", second = "sample/second", plain = "sample/plain", other = "kestrel:sample/third"
        let source = ModelListing(models: [first, second, plain], defaultModel: first, withoutThinking: [plain],
                                  thinkingLevels: [second: ["off", "low", "xhigh"], other: ["off", "low"]],
                                  serviceTiers: [other: ["standard", "fast"]], contexts: [second: "128K", other: "256K"],
                                  newThreadModels: [first, second, plain, other, "kestrel:\(first)"], enabledHarnesses: ["pi", "kestrel"])
        let (listing, picker) = ProjectConversationModel.picker(source, lead: nil)
        precondition(picker.tabs == [.recent, .harness(.pi), .harness(.kestrel)])
        let rows = picker.sections(tab: .recent, recent: [other, second], current: other).flatMap(\.rows)
        precondition(rows.map(\.id) == [other, second] && rows[0].isCurrent && rows[0].fast && rows[0].context == "256K")
        precondition(picker.sections(tab: .harness(.pi), query: "third", current: first).flatMap(\.rows).map(\.id) == [other])
        var restricted = source
        restricted.newThreadModels = [other]
        restricted.enabledHarnesses = ["kestrel"]
        precondition(ProjectConversationModel.picker(restricted, lead: nil).models.tabs == [.recent, .harness(.kestrel)])
        let spark = "muse:meta/muse-spark-1.3"
        let unavailable = ModelListing(models: [], defaultModel: nil, newThreadModels: [],
                                       enabledHarnesses: ["muse"], failedHarnesses: ["muse"])
        let running = ProjectConversationModel.picker(unavailable, lead: nil, current: spark)
        precondition(running.listing.models == [spark] && running.models.failedBeside(.muse))
        precondition(running.models.rail().last?.signIn == false && unavailable.forNewThreads.models.isEmpty)
        var signedOut = unavailable
        signedOut.failedHarnesses = nil
        signedOut.museEmptyReason = .loggedOut
        let logout = ProjectConversationModel.picker(signedOut, lead: nil, current: spark)
        precondition(logout.listing.models.isEmpty && logout.models.rail().last?.signIn == true)
        let legacy = ModelListing(models: [first], defaultModel: first)
        precondition(ProjectConversationModel.picker(legacy, lead: nil).listing == legacy)
        precondition(ProjectConversationModel.engine(agent: nil, saved: other) == .kestrel)
        precondition(ProjectConversationModel.engine(agent: nil, saved: nil) == .pi)
        var agent = Agent(id: AgentID(), name: "Owner", spaceID: SpaceID(), tabID: TabID(), status: .working)
        precondition(ProjectConversationModel.engine(agent: agent, saved: other) == .pi)
        agent.engine = .kestrel
        precondition(ProjectConversationModel.engine(agent: agent, saved: first) == .kestrel)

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
        func pick(_ id: String, _ conversation: ProjectConversationModel?, on engine: AgentEngine = .pi) async {
            let catalog = ProjectConversationModel.picker(source, lead: conversation?.lead)
            await ProjectConversationModel.pickModel(id, conversation: conversation, store: store, engine: engine,
                                                     listing: catalog.listing, allLevels: true)
        }
        precondition(project.modelID(store, engine: .pi) == second && project.shownThinking(store) == "xhigh")
        precondition(project.levels(store, engine: .pi, listing: listing, allLevels: true).map(\.id) == ["off", "low", "xhigh"])
        precondition(project.levels(store, engine: .pi, listing: listing, allLevels: false).map(\.id) == ["off", "low"])
        await pick(first, project)
        await pick(plain, project)
        await pick(other, project)
        await pick("unlisted", project)
        project.current = other
        precondition(project.modelID(store, engine: .kestrel) == other)
        precondition(project.shownHarness(store, engine: .pi) == .kestrel)
        precondition(project.levels(store, engine: .kestrel, listing: listing, allLevels: true).map(\.id) == ["off", "low"])
        precondition(project.levels(store, engine: .kestrel, listing: nil, allLevels: true) == NativeThinkingLevel.fallback)
        await project.pickThinking("low", store: store)
        precondition(events == ["save \(first) high", "save \(plain) unchanged", "save \(other) low", "save low"], "Only the owner changes before launch")
        var older = project
        older.chooseThinking = nil
        precondition(older.levels(store, engine: .pi, listing: listing, allLevels: true).isEmpty)

        let snapshot = NativeThreadSnapshot(piSessionID: "test", generation: "generation", revision: 1, running: true,
                                            model: first, thinking: "medium", thinkingLevels: ["off", "medium", "high"],
                                            supportedActions: ["setModel", "setThinking", "setServiceTier"], dialogsSupported: false,
                                            dialogs: [], messages: [], provisional: [], clipped: false,
                                            serviceTier: "standard", serviceTiers: ["standard", "fast"])
        let run = Task {
            await store.run { request in
                switch request {
                case .snapshot: return .snapshot(value: snapshot)
                case .setModel(_, _, let operation, let id): events.append("live \(id)"); return .accepted(operationID: operation)
                case .setThinking(_, _, let operation, let level): events.append("live \(level)"); return .accepted(operationID: operation)
                case .setServiceTier(_, _, let operation, let tier): events.append("live \(tier)"); return .accepted(operationID: operation)
                default: preconditionFailure("Unexpected native action")
                }
            }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while !store.ready && ContinuousClock.now < deadline { await Task.yield() }
        precondition(store.ready && project.modelID(store, engine: .pi) == first && project.shownThinking(store) == "medium")
        precondition(project.levels(store, engine: .pi, listing: listing, allLevels: true).map(\.id) == snapshot.thinkingLevels)
        for allowed in [false, true] {
            accept = allowed
            events = []
            await pick(second, project)
            await project.pickThinking("high", store: store)
            precondition(events == (allowed ? ["save \(second) xhigh", "live \(second)", "save high", "live high"]
                                             : ["save \(second) xhigh", "save high"]), "Only accepted settings reach the coordinator, in order")
        }
        events = []
        await pick(second, older)
        await older.pickThinking("high", store: store)
        precondition(events == ["save \(second) unchanged", "live \(second)", "live high"], "Old owners leave levels to the live thread")

        events = []
        let live = ProjectConversationModel.liveModel(store, engine: .kestrel)
        precondition(live == "kestrel:\(first)" && picker.openingTab(current: live) == .harness(.kestrel))
        precondition(project.modelID(store, engine: .kestrel) == live)
        precondition(project.shownHarness(store, engine: .kestrel) == .kestrel)
        let matches = picker.sections(tab: .recent, query: "first", current: live).flatMap(\.rows)
        precondition(matches.count == 2 && matches.filter(\.isCurrent).map(\.id) == ["kestrel:\(first)"], "Only the serving harness is checked")
        await pick(other, project)
        await pick(second, project, on: .kestrel)
        precondition(events == ["save \(other) low", "live \(other)", "save \(second) xhigh", "live pi:\(second)"])
        events = []
        await pick(other, nil)
        await pick(other, nil, on: .kestrel)
        await pick(first, nil, on: .kestrel)
        precondition(store.offersServiceTier)
        await store.setServiceTier(.fast)
        precondition(events == ["live \(other)", "live sample/third", "live pi:\(first)", "live fast"], "Workers change directly, even mid-turn")

        project.lead = .init(catalog: source, levels: [], serviceTier: .standard, tiers: [], chooseServiceTier: { _ in false }, load: { source })
        let lead = ProjectConversationModel.picker(source, lead: project.lead).models
        precondition(lead.tabs == [.recent, .harness(.pi)], "A lead offers only its own catalog, including sign-in tabs")
        let recent = lead.sections(tab: .recent, recent: [other, second], current: second).flatMap(\.rows)
        precondition(recent.map(\.id) == [second] && recent[0].isCurrent && recent[0].context == "128K")
        precondition(lead.sections(tab: .harness(.pi), query: "third", current: first).isEmpty)
        events = []
        await pick(other, project)
        await pick(second, project)
        await project.pickThinking("high", store: store)
        precondition(events == ["save \(second) unchanged", "save high"], "The lead's client alone clamps and applies its pending choices")
        run.cancel()
        await run.value
        let unset = NativeThreadSnapshot(piSessionID: "unset", generation: "unset", revision: 1, running: true,
                                         model: "meta/spark", thinking: nil, thinkingLevels: ["low"],
                                         supportedActions: ["setModel", "setThinking"], dialogsSupported: false,
                                         dialogs: [], messages: [], provisional: [], clipped: false)
        let muse = NativeThreadStore()
        let session = Task {
            await muse.run { request in
                switch request {
                case .snapshot: return .snapshot(value: unset)
                case .setThinking(_, _, let operation, let level):
                    events.append("unset " + level)
                    return .accepted(operationID: operation)
                default: preconditionFailure("Unexpected action")
                }
            }
        }
        let until = ContinuousClock.now + .seconds(5)
        while !muse.ready && ContinuousClock.now < until { await Task.yield() }
        project.lead = nil
        precondition(muse.ready && muse.thinking == nil)
        precondition(project.levels(muse, engine: .muse, listing: nil, allLevels: true).map(\.id) == ["low"])
        await muse.setThinking("low")
        precondition(events.last == "unset low")
        session.cancel()
        await session.value
        print("PASS: Project picker catalogs, saved and live settings, refusal, compatibility and lead ownership")
    }
}
