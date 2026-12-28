import Foundation

/// Work Muse Code runs on after its turn: a monitor, a shell command still going, a subagent. Its item stays open until
/// the work ends, and Muse Code then takes a turn of its own to read it, so the run waits, as Claude Code's does.
extension MuseBridge {
    /// How long after the last work ends Muse Code has to begin that turn before the run ends without it.
    static let followUpWait: TimeInterval = 5

    /// Whether an open call can be one that goes on. A monitor's always is; a shell command's only once a turn has
    /// completed without it (`turnEnded`).
    static func isMonitor(_ item: MuseFrame) -> Bool { item["kind"] as? String == "toolCall" && item["tool"] as? String == "monitor" }

    /// The turn is over: keeps what runs on and forgets the rest, whose later news is not a new call.
    func turnEnded(completed: Bool, cancelled: Bool) {
        for (id, item) in items {
            if !cancelled, Self.isMonitor(item) || (completed && item["tool"] as? String == "bash") { outlived.insert(id) }
            if !outlived.contains(id) {
                items.removeValue(forKey: id)
                if item["kind"] as? String == "toolCall" { completedItems.insert(id) }
            }
        }
    }

    var backgroundNames: String? {
        let calls = outlived.compactMap { items[$0] }.map { item -> String in
            let args = Self.decodedArguments(item)
            let text = args["description"] as? String ?? args["command"] as? String ?? item["tool"] as? String ?? ""
            return String(text.prefix { !$0.isNewline })
        }
        let names = (calls + subagents.values.map(\.name)).sorted().joined(separator: ", ")
        return names.isEmpty ? nil : names
    }

    /// Muse Code keeps a subagent's item open for good; `controlStatus` says whether it still works.
    func subagent(_ item: MuseFrame, id: String) throws {
        if item["status"] as? String == "inProgress", ["accepted", "queued", "starting", "running"].contains(item["controlStatus"] as? String) {
            subagents[id] = (item["subagentId"] as? String ?? "", item["objective"] as? String ?? "subagent")
        } else {
            subagents.removeValue(forKey: id)
        }
        try backgroundChanged()
    }

    /// A line a monitor printed, which is what its row shows.
    func monitored(_ params: MuseFrame) throws {
        guard let id = params["taskId"] as? String, params["eventKind"] as? String != "auto_stopped",
              let line = params["body"] as? String, !line.isEmpty else { return }
        let text = String(((watched[id].map { $0 + "\n" } ?? "") + line).suffix(8192))
        watched[id] = text
        guard let call = items[id]?["callId"] as? String else { return }
        try host(["type": "tool_execution_update", "toolName": "watch", "toolCallId": call,
                  "partialResult": ["content": [["type": "text", "text": text]]]])
    }

    func setWaiting(on work: String?) throws {
        guard waitingOn != work else { return }
        waitingOn = work
        var event: MuseFrame = ["type": "background_wait"]
        event["on"] = work
        try host(event)
    }

    /// The reply is over and work goes on: the run stays open and says what it waits for.
    func wait(_ ending: MuseFrame) throws {
        waitingEnding = ending
        followUp = nil
        try setWaiting(on: backgroundNames)
    }

    func stopWaiting() throws -> MuseFrame? {
        defer { waitingEnding = nil; followUp = nil }
        try setWaiting(on: nil)
        return waitingEnding
    }

    /// Work ended, or began, between turns.
    func backgroundChanged() throws {
        guard turn == nil, waitingEnding != nil else { return }
        if let names = backgroundNames {
            followUp = nil
            try setWaiting(on: names)
        } else if followUp == nil {
            followUp = Date().addingTimeInterval(Self.followUpWait)
        }
    }

    /// Muse Code took no turn about the work that ended.
    func followUpDue(now: Date) throws {
        guard let followUp, followUp <= now, turn == nil, let ending = try stopWaiting() else { return }
        // Only a turn that failed carries its messages: a Stop hook must not hear that one completed.
        let stop = ending["messages"] == nil ? "stop" : "error"
        if gates.settle { try askSettle(stop: stop, ending: ending) } else { try endRun(ending) }
    }

    /// Stop ends background work too: `turn/interrupt` leaves it running, and between turns there is nothing to
    /// interrupt. `task/stopAll` doesn't reach subagents, which have a command of their own.
    func stopBackground() throws {
        try command("task/stopAll") { _, _, _ in }
        for agent in subagents.values where !agent.id.isEmpty {
            try command("subagent/stop", ["subagentId": agent.id]) { _, _, _ in }
        }
        stoppedUntil = Date().addingTimeInterval(Self.followUpWait)
        try closeBackground()
    }

    /// The work is over with Muse Code, or with a Stop: each call still open is recorded as stopped.
    func closeBackground() throws {
        for id in outlived.sorted() {
            guard let item = items.removeValue(forKey: id), let call = item["callId"] as? String,
                  let tool = Self.toolName(item) else { continue }
            completedItems.insert(id)
            if let start = callStarts.removeValue(forKey: call) {
                try finish(assistant([["type": "toolCall", "name": tool, "id": call, "arguments": start.args]],
                                     stop: "toolUse", at: start.at))
            }
            try finish(["role": "toolResult", "toolName": tool, "toolCallId": call, "isError": true, "stopReason": "aborted",
                        "content": [["type": "text", "text": watched.removeValue(forKey: id) ?? "Stopped."]],
                        "timestamp": Date().timeIntervalSince1970 * 1000, MuseShellOutput.read: true])
        }
        outlived.removeAll()
        subagents.removeAll()
    }

    /// The adapter is going, and Muse Code and whatever it ran go with it. The thread may have said it would come back.
    func disconnected() throws {
        guard let names = backgroundNames else { return }
        try closeBackground()
        try finish(["role": "custom", "customType": "shepherd.muse.background", "context": false, "display": true,
                    "content": "Stopped with Muse Code, unfinished: \(names)", "timestamp": Date().timeIntervalSince1970 * 1000])
    }
}
