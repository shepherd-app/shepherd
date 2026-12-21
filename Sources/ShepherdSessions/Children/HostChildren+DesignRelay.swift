import Foundation
import ShepherdCore
import ShepherdProtocol

/// A design agent's helpers use its design tools through it, as pi's children extension relays them (`shepherd-children.ts`,
/// `serveRelay`): a helper has none of its parent's identity, and Shepherd serves a design message only on a connection the
/// design agent's own thread holds, so each call runs in the host as the parent's, on the parent's connection. A pi helper's
/// bridge registers a proxy for each tool its profile lists (`SHEPHERD_CHILD_RELAY`) and asks with an `input` request titled
/// `shepherd-relay:v1:<call>`; a Kestrel helper is offered them as host tools (`register_tools`) and asks with `tool_request`.
/// A picture (board_render) reaches a helper only when its model can view one: a pi helper's bridge drops it for its own
/// model (`pictureForModel`), and the host does the same for a Kestrel helper, by Kestrel's model list.
/// Only `ChildProfiles.designRelayedTools` are ever relayed: comment_reply and markup_propose are the agent's own voice toward
/// the viewer, and checkpoint_restore rewinds every board, siblings' work included.
extension HostChildren {
    /// The parent design agent's relayed tools, as it is offered them, and how one runs on its connection.
    struct DesignRelay {
        var tools: [String: ShepherdTool]
        /// Runs a tool as the parent's agent, on the calling thread (the call's own), cancelled with the call it runs for.
        var run: (_ tool: ShepherdTool, _ arguments: [String: Any]) throws -> [ToolContent]
    }

    static let relayTitle = "shepherd-relay:v1:"
    /// A request or a result: the extension socket's own frame cap, since a board is at most 900,000 bytes.
    static let maxRelayBytes = 1024 * 1024
    static let maxRelayCalls = 8
    static let relayedNote = " (Relayed: your parent draws this design and runs the call for you.)"

    /// What pi's children extension tells a helper whose model can't view images in place of a relayed picture
    /// (`pictureForModel` in `shepherd-children.ts`).
    static let pictureWithheld = "This helper's model can't view images, so the picture is not attached. Read the board's markup instead."

    /// The words pi's design extension gives each relayed tool beside its description (`promptSnippet`), which a pi helper
    /// is handed with it.
    static let relayedSnippets = [
        "design_read": "Read the design's canvas.json, or one board's .dc.html source",
        "board_write": "Write one board's whole .dc.html source; the answer reports tags, root, size, diff and tokens",
        "board_edit": "Change one board with find-and-replace edits; boards_edit for many boards, board_write for a rewrite",
        "boards_edit": "Apply the same find-and-replace edits to many boards as one change, each reported (atomic, dry_run, checkpoint)",
        "board_search": "Search boards for text, elements (tag, attribute, class) or the usages of a piece",
        "board_render": "Render a board to an image to check how it looks",
        "board_interact": "Exercise board controls with click/type steps and inspect the resulting render",
        "design_export": "Export design boards as HTML, PNG, PDF or ZIP",
        "board_extract": "Extract an element into a shared piece board and import it back (copies in other boards too)",
        "checkpoint_create": "Save a named checkpoint of every board and the canvas",
        "checkpoint_list": "List the design's checkpoints",
        "canvas_update": "Place, retitle or remove boards in canvas.json with a JSON merge patch",
        "design_check": "Check boards for colors and sizes the project's design tokens don't name; snap fixes one board",
        "comment_list": "List the viewer's comments pinned to the design's boards",
        "system_read": "List the design systems, or read one system's tokens, components and README",
        "system_write": "Write a design system built from the project, or install one in this design",
    ]

    /// A relayed result for a helper on `model` (`provider/id`, as Kestrel's list names it): pi's `pictureForModel`. A
    /// picture is for a model that can view one; a model `listing` says can't gets the words alone and why. A model the
    /// list doesn't name gets the result as it is.
    static func pictureForModel(_ content: [ToolContent], model: String, listing: ModelListing) -> [ToolContent] {
        guard listing.withoutImages?.contains(model) == true else { return content }
        let words = content.filter { if case .image = $0 { false } else { true } }
        return words.count == content.count ? content : words + [.text(Self.pictureWithheld)]
    }

    /// Why a profile's design tools can't be given to a helper of this parent, or nil when they can (`designToolsProblem`).
    func designToolsProblem(_ names: [String]) -> String? {
        guard let relay = host.designRelay() else {
            return "\(names.joined(separator: ", ")): design tools are relayed only to the helpers of a design agent, and this session draws no design. Drop them from the profile's tools."
        }
        let own = names.filter { !ChildProfiles.designRelayedTools.contains($0) }
        if !own.isEmpty {
            return "\(own.joined(separator: ", ")) can't be relayed to a helper: the design agent answers the viewer's comments, proposes their markup and restores checkpoints itself, once its helpers are done. Relayed: \(ChildProfiles.designRelayedTools.joined(separator: ", "))."
        }
        let absent = names.filter { relay.tools[$0] == nil }
        if !absent.isEmpty { return "\(absent.joined(separator: ", ")) isn't available from this design agent's extension." }
        return nil
    }

    /// What a pi helper's bridge registers for each relayed tool (`relaySpecs`): its name, words and schema, as JSON.
    func relaySpecs(_ names: [String]) -> [[String: Any]] {
        guard let relay = host.designRelay() else { return [] }
        return names.compactMap { name in
            guard let tool = relay.tools[name] else { return nil }
            var spec: [String: Any] = ["name": name, "label": name, "description": tool.description + Self.relayedNote,
                                       "parameters": tool.schema]
            if let snippet = Self.relayedSnippets[name] { spec["promptSnippet"] = snippet }
            return spec
        }
    }

    /// The same tools as a Kestrel helper is offered them (`register_tools`).
    func relayDefinitions(_ names: [String]) -> [[String: Any]] {
        relaySpecs(names).map { spec in ["name": spec["name"] ?? "", "description": spec["description"] ?? "", "parameters": spec["parameters"] ?? [:]] }
    }

    /// A pi helper's relayed call (an `input` request titled `shepherd-relay:v1:<call>`, the call as its placeholder), answered
    /// on its stdin with `{"ok":true,"content":[…]}` or `{"ok":false,"error":…}`. Returns at once; the call runs on its own thread.
    func serveRelay(_ run: Run, _ event: [String: Any]) {
        let requestID = event["id"] ?? ""
        let title = event["title"] as? String ?? ""
        let callID = String(title.dropFirst(Self.relayTitle.count))
        let answer: ([String: Any]) -> Void = { [weak run] reply in
            guard let run, let data = try? JSONSerialization.data(withJSONObject: reply, options: [.withoutEscapingSlashes]) else { return }
            _ = run.process?.send(["type": "extension_ui_response", "id": requestID, "value": String(decoding: data, as: UTF8.self)])
        }
        let fail: (String) -> Void = { answer(["ok": false, "error": $0]) }
        guard callID.wholeMatch(of: #/[\w-]{1,64}/#) != nil, lock.withLock({ run.relays[callID] == nil }) else {
            return fail("invalid or repeated relay call id")
        }
        let payload = event["placeholder"] as? String ?? ""
        guard payload.utf8.count <= Self.maxRelayBytes else {
            return fail("the call is larger than the \(Self.maxRelayBytes) byte relay limit; send less at once")
        }
        guard let request = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else {
            return fail("the relayed call is not JSON")
        }
        let arguments = request["params"] as? [String: Any] ?? [:]
        startRelayed(run, callID: callID, name: request["tool"] as? String, arguments: arguments) { result in
            switch result {
            case .failure(let message): fail(message)
            case .success(let content):
                let blocks = content.map(\.json)
                let size = content.reduce(0) { total, part in
                    switch part {
                    case .text(let text): total + text.utf8.count
                    case .image(let data, _): total + data.utf8.count
                    }
                }
                let name = request["tool"] as? String ?? ""
                guard size <= Self.maxRelayBytes else { return fail("\(name)'s result is \(size) bytes; the relay carries at most \(Self.maxRelayBytes)") }
                let reply: [String: Any] = ["ok": true, "content": blocks]
                let whole = (try? JSONSerialization.data(withJSONObject: reply))?.count ?? 0
                guard whole <= Self.maxRelayBytes else { return fail("\(name)'s full result exceeds the \(Self.maxRelayBytes) byte relay limit") }
                answer(reply)
            }
        }
    }

    /// A pi helper cancelled a relayed call of its own (`{"shepherdRelayCancel":<call>}`, as a notice): the call is dropped.
    /// False when the notice is not one.
    func relayCancel(_ run: Run, _ message: String) -> Bool {
        guard let data = (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any],
              let callID = data["shepherdRelayCancel"] as? String else { return false }
        lock.withLock { run.relays.removeValue(forKey: callID) }?.cancel()
        return true
    }

    /// A Kestrel helper's call to a relayed tool (`tool_request`), answered with `tool_response`.
    func serveRelayedTool(_ run: Run, _ event: [String: Any]) {
        guard let id = event["id"] as? String, !id.isEmpty else { return }
        let arguments = event["arguments"] as? [String: Any] ?? [:]
        let model = AgentEngine.parse(lock.withLock { run.model }).model
        startRelayed(run, callID: "tool-" + id, name: event["toolName"] as? String, arguments: arguments) { [weak self, weak run] result in
            let (content, isError): ([[String: Any]], Bool) = switch result {
            case .success(let content): ((self?.forKestrelHelper(content, model: model) ?? content).map(\.json), false)
            case .failure(let message): ([["type": "text", "text": message]], true)
            }
            _ = run?.process?.send(["type": "tool_response", "id": id, "content": content, "isError": isError])
        }
    }

    /// A relayed result as a Kestrel helper on `model` gets it (`pictureForModel`). Kestrel's list is asked only when a
    /// picture came back: it may start a process.
    private func forKestrelHelper(_ content: [ToolContent], model: String) -> [ToolContent] {
        guard content.contains(where: { if case .image = $0 { true } else { false } }) else { return content }
        return Self.pictureForModel(content, model: model, listing: host.kestrelModels())
    }

    /// Kestrel stopped waiting for a relayed call (`tool_cancel`): it is dropped.
    func cancelRelayedTool(_ run: Run, _ event: [String: Any]) {
        guard let id = event["id"] as? String else { return }
        lock.withLock { run.relays.removeValue(forKey: "tool-" + id) }?.cancel()
    }

    private enum RelayResult {
        case success([ToolContent])
        case failure(String)
    }

    /// Runs one relayed call on its own thread, as the parent's, once it is one the helper's profile listed and this parent
    /// still relays; `done` hears how, unless the call was cancelled first.
    private func startRelayed(_ run: Run, callID: String, name: String?, arguments: [String: Any], done: @escaping (RelayResult) -> Void) {
        let listed = lock.withLock { run.relayTools }
        guard let name, listed.contains(name), ChildProfiles.designRelayedTools.contains(name) else {
            return done(.failure("\(name ?? "that tool") is not relayed to this helper (its profile's design tools: \(listed.isEmpty ? "none" : listed.joined(separator: ", ")))"))
        }
        guard let relay = host.designRelay(), let tool = relay.tools[name] else {
            return done(.failure("this session no longer draws a design, so its design tools can't be relayed"))
        }
        let cancellation = ToolCallCancellation()
        let admitted: String? = lock.withLock {
            guard run.relays[callID] == nil else { return "invalid or repeated relay call id" }
            guard run.relays.count < Self.maxRelayCalls else {
                return "\(Self.maxRelayCalls) design calls are already in flight for this helper; wait for one to finish"
            }
            run.relays[callID] = cancellation
            return nil
        }
        if let admitted { return done(.failure(admitted)) }
        let thread = Thread { [weak self] in
            let result: RelayResult
            do { result = .success(try cancellation.run { try relay.run(tool, arguments) }) }
            catch { result = .failure(Self.clip(String(describing: error), 4000)) }
            // A cancelled call has no one left to answer.
            let current = self?.lock.withLock { run.relays.removeValue(forKey: callID) } === cancellation
            guard current, !cancellation.isCancelled else { return }
            done(result)
        }
        thread.name = "shepherd.child-relay"
        thread.start()
    }

}
