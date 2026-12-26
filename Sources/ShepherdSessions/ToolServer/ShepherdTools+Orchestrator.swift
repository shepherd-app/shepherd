import Foundation

extension ShepherdTools {
    /// An Orchestrator's own tools, for a harness other than pi: the same names, words and schemas pi's extension registers
    /// (`shepherd-orchestrator.json`), asked of the host the same way.
    static func orchestrator(_ context: Context) -> [ShepherdTool] {
        if context.environment[OrchestratorExtension.environmentKey] == "worker", !context.child {
            let tool = OrchestratorExtension.spec.worker
            return [ShepherdTool(name: tool.name, description: tool.description, parameters: tool.parameters) { arguments, host in
                replyText(try host.request(["type": "orchestrator", "request": [tool.call: arguments]], timeout: 3605))
            }]
        }
        guard context.orchestrator else { return [] }
        return OrchestratorExtension.spec.tools.map { tool in
            ShepherdTool(name: tool.name, description: tool.description, parameters: tool.parameters) { arguments, host in
                let fast = (arguments["work"] as? [[String: Any]])?.filter { $0["speed"] as? String == "fast" }.count ?? 0
                return replyText(try host.request(["type": "orchestrator", "request": [tool.call: arguments]],
                                                  timeout: HostSocket.requestTimeout + 90 * Double(fast)))
            }
        }
    }
}
