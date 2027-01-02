import Foundation

extension ShepherdTools {
    /// An Orchestrator's own tools, for a harness other than pi: the same names, words and schemas pi's extension registers
    /// (`shepherd-orchestrator.json`), asked of the host the same way.
    static func orchestrator(_ context: Context) -> [ShepherdTool] {
        if context.environment[OrchestratorExtension.environmentKey] == "worker", !context.child {
            let tool = OrchestratorExtension.spec.worker
            return [ShepherdTool(name: tool.name, description: tool.description, parameters: tool.parameters) { arguments, host in
                do {
                    return replyText(try host.request(["type": "orchestrator", "request": [tool.call: arguments]], timeout: 3605))
                } catch let error as ToolFailure where error.hostMessage != nil {
                    throw error
                } catch {
                    throw ToolFailure("Consultation outcome unknown. Do not repeat it or infer permission. Report internal coordination blockers to the lead in your result. Use your judgment on presentation. Only ask the person for genuine decisions.", code: "outcome_unknown")
                }
            }]
        }
        guard context.orchestrator else { return [] }
        return OrchestratorExtension.spec.tools.map { tool in
            ShepherdTool(name: tool.name, description: tool.description, parameters: tool.parameters) { arguments, host in
                let fast = (arguments["work"] as? [[String: Any]])?.filter { $0["speed"] as? String == "fast" }.count ?? 0
                var fields = arguments
                if tool.call == "dispatch" || tool.call == "objective" { fields["callID"] = ToolCallCancellation.current?.toolCallID }
                // A cold harness discovery can outlast the usual 15-second socket timeout.
                let timeout = tool.call == "models" ? 60 : HostSocket.requestTimeout + 90 * Double(fast)
                return replyText(try host.request(["type": "orchestrator", "request": [tool.call: fields]],
                                                  timeout: timeout))
            }
        }
    }
}
