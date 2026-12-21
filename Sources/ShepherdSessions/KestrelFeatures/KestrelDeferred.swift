import Foundation
import ShepherdProtocol

/// Settings ▸ Agents ▸ Load rarely used tools on demand, for a Kestrel thread: the families pi defers (other threads,
/// apps, automations, loops, spaces, Fleet, the browser, review, computer use, designs, hooks) stay out of every request,
/// and the agent calls them from Codemode scripts, as pi's agents do with codemode on: Kestrel's Codemode is always on.
/// One line of its instructions says which exist, and `describe_tool` gives a script one's arguments.
enum KestrelDeferred {
    struct Family: Equatable {
        var name: String
        var description: String
    }

    static let describeTool = RPCHostTool(
        name: "describe_tool",
        description: "A deferred Shepherd tool's description and arguments, before a script's first call to it.",
        parameters: .object(["type": .string("object"), "required": .array([.string("name")]),
                             "properties": .object(["name": .object(["type": .string("string"), "description": .string("The tool's name")])])]),
        codemode: true, parallelRead: true)

    static let peers = Family(name: "shepherd_agents", description: "other agent threads, only when the user explicitly asks you to")
    static let apps = Family(name: "shepherd_apps", description: "the space's apps (dev servers): add, change, run, stop, logs")
    static let automations = Family(name: "shepherd_automations", description: "Shepherd automations, the saved watch tasks")
    static let loops = Family(name: "shepherd_loops", description: "Shepherd loops: saved goals and watch tasks Shepherd runs in cycles")
    static let projects = Family(name: "shepherd_projects", description: "register, edit, remove, and refresh local Shepherd spaces")
    static let fleet = Family(name: "shepherd_fleet", description: "send separate work to another Mac")
    static let browser = Family(name: "shepherd_browser", description: "this thread's Browser page: open, read, click, type, screenshot")
    static let review = Family(name: "shepherd_review", description: "a diff review of the changes, readied in the Changes tab")
    static let computer = Family(name: "shepherd_computer", description: "this Mac's apps: see windows, click, type")
    static let designs = Family(name: "shepherd_designs", description: "list, read, edit, render and check Shepherd designs")
    static let hooks = Family(name: "shepherd_hooks", description: "proposing hooks")

    /// The family pi defers `tool` in, for a thread with `environment`; nil for a tool it offers directly.
    static func family(of tool: String, environment: [String: String]) -> Family? {
        let automation = environment["SHEPHERD_AUTOMATION"] == "1"
        if tool == KestrelHooks.proposeTool.name { return hooks }
        if tool.hasPrefix("agent_") { return automation ? nil : peers }
        if tool.hasPrefix("fleet_") { return automation ? nil : fleet }
        if tool.hasPrefix("app_") { return apps }
        if tool.hasPrefix("automation_") { return automations }
        // A loop's step thread works from its own step's tools.
        if tool.hasPrefix("loop_") { return environment["SHEPHERD_LOOP_STEP"].map { $0.isEmpty } ?? true ? loops : nil }
        if tool.hasPrefix("project_") { return projects }
        if tool.hasPrefix("browser_") { return browser }
        if tool.hasPrefix("review_") { return review }
        return contributed(environment)[tool]
    }

    /// The tools an extension's switch adds (computer use, designs), by what the list loses without it.
    private static func contributed(_ environment: [String: String]) -> [String: Family] {
        var families: [String: Family] = [:]
        let all = Set(ShepherdTools.available(environment: environment, computerUseTools: []).map(\.name))
        if environment["SHEPHERD_DESIGN_TOOLS"] != nil {
            var without = environment
            without["SHEPHERD_DESIGN_TOOLS"] = nil
            for name in all.subtracting(ShepherdTools.available(environment: without, computerUseTools: []).map(\.name)) { families[name] = designs }
        }
        return families
    }

    /// Whether a Codemode script can call it by name (`tools.<name>`).
    static func scriptable(_ name: String) -> Bool {
        name.range(of: "^[a-zA-Z_][a-zA-Z_0-9]{0,63}$", options: .regularExpression) != nil
            && !["shell", "codemode", "read", "edit", "write", "search", "read_output", "then", "__proto__"].contains(name)
    }

    /// The one line of the model's instructions that says which deferred tools exist; "" when none is.
    static func line(_ deferred: [String: Family]) -> String {
        guard !deferred.isEmpty else { return "" }
        var families: [(family: Family, names: [String])] = []
        for (name, family) in deferred.sorted(by: { $0.key < $1.key }) {
            if let index = families.firstIndex(where: { $0.family == family }) { families[index].names.append(name) }
            else { families.append((family, [name])) }
        }
        func label(_ names: [String]) -> String {
            let prefix = names[0].split(separator: "_").first.map(String.init) ?? names[0]
            return names.count > 1 && names.allSatisfy({ $0.hasPrefix(prefix + "_") }) ? "\(prefix)_*" : names.joined(separator: ", ")
        }
        let parts = families.map { "\(label($0.names)) [\($0.family.name)] (\($0.family.description))" }
        return "Shepherd tools you call from codemode scripts, with no loading: \(parts.joined(separator: "; ")). "
            + "Before a tool's first call, read its arguments with await tools.describe_tool({name})."
    }
}
