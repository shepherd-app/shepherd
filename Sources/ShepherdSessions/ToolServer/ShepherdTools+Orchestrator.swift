import Foundation

extension ShepherdTools {
    /// An Orchestrator's own tools, for a harness other than pi: the same names, words and schemas pi's extension registers
    /// (`shepherd-orchestrator.json`), asked of the host the same way.
    static func orchestrator(_ context: Context) -> [ShepherdTool] {
        guard context.orchestrator else { return [] }
        return OrchestratorExtension.spec.tools.map { tool in
            ShepherdTool(name: tool.name, description: tool.description, parameters: tool.parameters) { arguments, host in
                var fields = arguments
                if tool.call == "dispatch" { fields["callID"] = ToolCallCancellation.current?.toolCallID }
                let fast = (fields["work"] as? [[String: Any]])?.filter { $0["speed"] as? String == "fast" }.count ?? 0
                return replyText(try host.request(["type": "orchestrator", "request": [tool.call: fields]],
                                                  timeout: HostSocket.requestTimeout + 90 * Double(fast)))
            }
        }
    }
}
