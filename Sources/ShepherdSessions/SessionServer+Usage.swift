import Foundation
import ShepherdCore
import ShepherdProtocol

extension SessionServer {
    /// Where one thread's records are, read on the server queue.
    struct UsageSource: Sendable {
        var id: String
        var harness: String
        var space: String?
        var session: String
        var cwd: String?
    }

    /// Server queue: every thread and where its harnesses keep their files.
    struct UsagePlan: Sendable {
        var sources: [UsageSource]
        var kestrelHome: URL?
        var museHome: URL?
    }

    /// The Usage page's answer for this host (`RemoteRequest.usage`): what every thread it holds, and their helpers, spent in the
    /// period. The workspace is read on the server queue; the files off it (`ProjectUsageCache` keeps each file's parse between reads).
    func usageDashboard(_ query: UsageDashboardQuery, now: Date = Date()) async -> UsageDashboard {
        let plan = await enqueueValue { self.usagePlan() }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: self.usageDashboard(plan, query: query, now: now))
            }
        }
    }

    /// Server queue: every thread this host holds, with its harness, space and session. A thread moved to another Mac is that
    /// Mac's to count.
    func usagePlan() -> UsagePlan {
        let state = store.state
        let spaces = Dictionary(state.spaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let tabs = Dictionary(state.tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sources = state.agents.filter { $0.movedTo == nil }.map { agent in
            let space = spaces[agent.spaceID]
            let leaf = agent.paneID.flatMap { tabs[agent.tabID]?.layout.leaf(withID: $0) }
            return UsageSource(id: agent.id.rawValue, harness: (agent.engine ?? .pi).rawValue,
                               space: space.flatMap { $0.name == "No space" && $0.hidden ? nil : $0.name },
                               session: agent.effectivePiSessionID,
                               cwd: leaf.map { AgentLaunch.resolvedCwd($0.cwd) } ?? space?.path)
        }
        return UsagePlan(sources: sources, kestrelHome: kestrelEngine?.home, museHome: (harnesses[.muse] as? MuseHarness)?.home)
    }

    /// Off the server queue: reads each thread's files (pi's session files, its Kestrel transcript, its Muse Code session's runtime
    /// log) and its helpers', and sums them.
    func usageDashboard(_ plan: UsagePlan, query: UsageDashboardQuery, now: Date) -> UsageDashboard {
        let cache = projectUsageCache
        let sources = plan.sources
        let piFiles = cache.sessionFiles(ids: Set(sources.map(\.session)), in: pi.sessionsRoot)
        let kestrelHome = plan.kestrelHome
        let museHome = plan.museHome
        let helpersRoot = URL(fileURLWithPath: socketPath).deletingLastPathComponent().appendingPathComponent("children", isDirectory: true)

        // A helper's folder names the session that started it; a helper's own helpers hang under it in turn.
        var helpersByOwner: [String: [[ProjectUsageReader.Record]]] = [:]
        let helpers = cache.helperFiles(in: helpersRoot)
        var helperOwner: [String: String] = [:]
        for helper in helpers { helperOwner[helper.id] = helper.owner }
        let helperRecords = cache.parsedFiles([helpers.map { ($0.file, $0.format) }])[0]
        for (helper, parsed) in zip(helpers, helperRecords) {
            var owner = helper.owner, hops = 0
            while let next = helperOwner[owner], hops < 8 { owner = next; hops += 1 }
            if let records = parsed?.records { helpersByOwner[owner, default: []].append(records) }
        }

        // Muse Code keeps its own session per thread (`<session>.msp.json`), and every model call in its runtime logs.
        var museByStream: [String: [ProjectUsageReader.Record]] = [:]
        if let museHome {
            let sessions = museHome.appendingPathComponent("sessions", isDirectory: true)
            for log in cache.parsedFiles([cache.museLogs(in: sessions).map { ($0, .muse) }])[0] {
                for record in log?.records ?? [] {
                    if let stream = record.stream { museByStream[stream, default: []].append(record) }
                }
            }
        }
        func museStream(_ session: String) -> String? {
            guard let museHome, MuseHarness.validID(session),
                  let data = try? Data(contentsOf: museHome.appendingPathComponent("sessions/\(session).msp.json")),
                  let binding = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            return binding["sessionId"] as? String
        }

        // Each thread's pi files, then its Kestrel transcript.
        let threadFiles = sources.map { source -> [(url: URL, format: ProjectUsageReader.Format)] in
            var files: [(url: URL, format: ProjectUsageReader.Format)] = (piFiles[source.session] ?? []).map { ($0, .pi) }
            if let kestrelHome, let cwd = source.cwd,
               let transcript = KestrelSessionFile.transcriptFile(sessionID: source.session, cwd: cwd, home: kestrelHome) {
                files.append((transcript, .transcript))
            }
            return files
        }
        let threads = zip(sources, cache.parsedFiles(threadFiles)).map { source, parsed -> UsageDashboardReader.Thread in
            var lists = parsed.compactMap { $0?.records }
            if let stream = museStream(source.session) { lists.append(museByStream[stream] ?? []) }
            lists += helpersByOwner[source.session] ?? []
            return .init(id: source.id, harness: source.harness, space: source.space, records: lists)
        }
        let listPrices = usageListPrices()
        return UsageDashboardReader.dashboard(threads, query: query, now: now, listPrices: listPrices, prices: usagePrices.prices())
    }

    /// `RemoteRequest.usage`: the dashboard, read off the queue and answered on it; or a price set, which answers with them all and
    /// goes to the fleet's other Macs (`FleetUsagePricesSource`).
    func remoteUsage(_ input: RouteInput) {
        guard case .usage(let id, let request) = input.request else { return }
        switch request {
        case .dashboard(let query):
            let plan = usagePlan()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                let dashboard = self.usageDashboard(plan, query: query, now: Date())
                self.queue.async { input.send(.usage(id: id, result: .dashboard(dashboard))) }
            }
        case .setPrice(let model, let price):
            guard !model.isEmpty, model.utf8.count <= 256, price?.isValid ?? true else {
                input.send(.error(id: id, code: "invalid_price", message: "That isn't a price Shepherd can use."))
                return
            }
            do {
                input.send(.usage(id: id, result: .prices(try usagePrices.set(price, for: model))))
                queue.async { [weak self] in self?.fleet?.syncEngine.localChanged() }
            } catch {
                input.send(.error(id: id, code: "write_failed", message: "Couldn't save the price: \(error.localizedDescription)"))
            }
        }
    }
}
