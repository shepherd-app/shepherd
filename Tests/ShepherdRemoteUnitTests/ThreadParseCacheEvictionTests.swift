import ShepherdProtocol
@testable import ShepherdRemote
import Testing

@Suite("Thread parse-cache eviction")
@MainActor
struct ThreadParseCacheEvictionTests {
    typealias F = Fixture

    /// One turnover's worth: a prompt and a reply with prose, thinking and a tool call.
    private func turn(_ n: Int) -> [NativeThreadMessage] {
        [F.user("Question \(n)", id: "u\(n)"),
         F.assistant("Answer \(n). " + String(repeating: "word ", count: 20), thinking: "Thinking \(n).", id: "a\(n)"),
         F.tool("bash", args: #"{"cmd":"t\#(n)"}"#, output: "out \(n)", id: "t\(n)", callID: "c\(n)")]
    }

    private func proseTexts(_ store: NativeThreadStore) -> [String] {
        store.rows.compactMap(\.presentation).flatMap(\.items).compactMap {
            if case .prose(_, let text, _) = $0 { text } else { nil }
        }
    }

    /// Fixed history length, fresh message IDs each turnover (a host that truncates and grows):
    /// the prose, thinking and call parses of the turns that left go with them, so the caches
    /// stay at one entry per resident source instead of growing per turnover.
    @Test func turnoverWithFreshIDsKeepsTheCachesAtOneEntryPerResidentSource() async {
        let turns = 6, turnovers = 12
        let host = FakeHost(F.snapshot(messages: (0..<turns).flatMap(turn)))
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel(); store.stop() }
        let (calls, thinking, prose) = (store.cachedCallCount, store.cachedThinkingCount, store.cachedProseCount)
        #expect(calls == turns && thinking == turns && prose == turns,
                "one parse per resident source: \(calls) calls, \(thinking) thinking, \(prose) prose")
        let bytes = store.retainedHistoryBytes

        for i in 0..<turnovers {
            host.snapshot.messages.append(contentsOf: turn(turns + i))
            host.snapshot.messages.removeFirst(3)
            host.snapshot.revision += 1
            await store.refresh()
        }
        await store.waitForProse()

        #expect(store.messages.count == turns * 3 && store.rows.count == turns * 2, "the history stayed fixed")
        #expect(store.cachedCallCount == calls, "\(store.cachedCallCount) calls, was \(calls)")
        #expect(store.cachedThinkingCount == thinking, "\(store.cachedThinkingCount) thinking, was \(thinking)")
        #expect(store.cachedProseCount == prose, "\(store.cachedProseCount) prose, was \(prose)")
        #expect(store.retainedHistoryBytes <= bytes + 2_048,
                "retained \(store.retainedHistoryBytes), was \(bytes)")
        let texts = proseTexts(store)
        #expect(texts.count == turns && texts.allSatisfy { $0.hasPrefix("Answer") },
                "the resident replies still read: \(texts.prefix(2))")
        #expect(texts.last?.hasPrefix("Answer \(turns + turnovers - 1).") == true, "the newest reply reads")
    }

    /// A turn rebuilt under the same ID with a replaced tool result sheds the old call entry at once:
    /// overwriting the turn's tracking without dropping would orphan it past the turn's own removal.
    @Test func aRebuiltTurnShedsItsReplacedToolEntries() async {
        let host = FakeHost(F.snapshot(messages: turn(0) + turn(1)))
        let store = manualStore()
        let task = await start(store, host)
        defer { task.cancel(); store.stop() }
        #expect(store.cachedCallCount == 2)

        // The host supersedes turn 0's tool result under the same turn: same opener and reply IDs.
        var rotated = turn(0)
        rotated[2] = F.tool("bash", args: #"{"cmd":"t0b"}"#, output: "out 0b", id: "t0b", callID: "c0b")
        host.snapshot.messages = rotated + turn(1)
        host.snapshot.revision += 1
        await store.refresh()
        #expect(store.rows.map(\.id) == ["u0", "u0/reply", "u1", "u1/reply"], "same turns, same IDs")
        #expect(store.cachedCallCount == 2, "\(store.cachedCallCount) calls after the rotation")
        #expect(store.cachedProseCount == 2 && store.cachedThinkingCount == 2, "the resident parses stay")

        // The turn leaves: nothing orphaned may survive it.
        host.snapshot.messages = turn(2) + turn(3)
        host.snapshot.revision += 1
        await store.refresh()
        #expect(store.cachedCallCount == 2, "\(store.cachedCallCount) calls after the removal")
        let texts = proseTexts(store)
        #expect(texts.count == 2 && texts.last?.hasPrefix("Answer 3.") == true, "the resident replies still read")
    }

    /// A large parse is still in flight when its turn leaves: its cached base goes with the turn,
    /// and the completion that lands after drops instead of reinserting a stale entry.
    @Test(arguments: [false, true])
    func aParseThatLandsAfterItsTurnLeftReinstatesNothing(thinking: Bool) async {
        let short = thinking ? "Brief thought." : "Brief reply."
        // Past the on-main tail budget, so the replacement parses off main rather than advancing in place.
        let long = "Report " + String(repeating: "word ", count: NativeThreadStore.onMainTailBytes / 5 + 1)
        func reply(_ id: String, _ text: String) -> NativeThreadMessage {
            thinking ? F.assistant("Done.", thinking: text, id: id) : F.assistant(text, id: id)
        }
        let store = manualStore()
        let (gate, release) = AsyncStream<Void>.makeStream()
        store.beforeProseParse = { for await _ in gate {} }
        let host = FakeHost(F.snapshot(messages: [F.user("go", id: "u0"), reply("a0", short)]))
        let task = await start(store, host)
        defer { release.finish(); task.cancel(); store.stop() }
        #expect(store.offMainParses == 0, "the short text parsed on the main actor")

        host.snapshot.messages = [F.user("go", id: "u0"), reply("a0", long)]
        host.snapshot.revision += 1
        await store.refresh()
        #expect(store.offMainParses == 1 && store.activeProseTasks == 1, "the long text parses off main")

        host.snapshot.messages = [F.user("go again", id: "u1"), F.assistant("Short.", id: "a1")]
        host.snapshot.revision += 1
        await store.refresh()
        release.finish()
        await store.waitForProse()

        #expect(store.activeProseTasks == 0)
        #expect(store.cachedThinkingCount == 0, "\(store.cachedThinkingCount) thinking entries remain")
        #expect(store.cachedProseCount == 1, "\(store.cachedProseCount) prose entries remain")
        let texts = proseTexts(store)
        #expect(texts == ["Short."], "the resident reply reads: \(texts)")
    }
}
