import Foundation
import ShepherdCore
import ShepherdProtocol

/// A model selected for short, out-of-conversation replies. Bare settings predate harnesses and belong to Pi.
/// Automatic stays at the call site: the thread's own namer, or the commit draft's environment/Haiku default.
struct TextGeneration: Sendable {
    let engine: AgentEngine
    let model: String

    init?(_ setting: String?) {
        guard let first = setting?.split(separator: ",").first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !first.isEmpty else { return nil }
        (engine, model) = AgentEngine.parse(first)
    }

    /// Where a Kestrel thread's short reply runs: its own connection on `own` (nil for the thread's model) when the setting is
    /// Automatic or names the thread's provider, else `external`.
    static func route(_ setting: String, threadModel: String?) -> (own: String?, external: TextGeneration?) {
        let choice = TextGeneration(setting)
        guard let choice, choice.engine == .kestrel, let slash = choice.model.firstIndex(of: "/"),
              threadModel?.hasPrefix(choice.model[...slash]) == true else { return (nil, choice) }
        return (String(choice.model[choice.model.index(after: slash)...]), nil)
    }

    /// A fresh Kestrel RPC connection for a draft or a title outside the thread's provider. `complete` never
    /// starts an agent turn, runs a tool or adds the prompt to history. Keep the prompt off the command line.
    func nativeReply(prompt: String, system: String = "", title: Bool, kestrel: KestrelEngine?, cwd: String) async -> String? {
        guard engine == .kestrel, let kestrel, !kestrel.command.isEmpty,
              let selected = try? KestrelLaunch.model(model, endpointProviders: kestrel.endpointProviders) else { return nil }
        let argv = kestrel.command + ["--no-session", "--provider", selected.provider, "--provider-label", selected.label,
                                      "--model", selected.id, "--cwd", cwd]
        let line = PiLaunch.Line(script: "exec " + argv.map(PiLaunch.quoted).joined(separator: " "))
        let params = CreateSessionParams(cwd: cwd, command: line.argv, env: kestrel.environment, runtime: .rpc)
        let queue = DispatchQueue(label: "shepherd.text-generation", qos: .utility)
        return await withCheckedContinuation { continuation in
            queue.async {
                guard let session = try? RPCSession(params: params, queue: queue) else { continuation.resume(returning: nil); return }
                session.start()
                KestrelFeatures.complete(session: session, prompt: prompt, systemPrompt: title ? KestrelNamer.systemPrompt(tool: true) : system,
                                         model: nil, tools: title ? [KestrelNamer.titleTool] : [], timeout: 45) { reply in
                    let result = title ? KestrelNamer.title(from: reply) : reply?["text"]?.stringValue
                    queue.async { session.shutdown() }
                    continuation.resume(returning: result)
                }
            }
        }
    }

    /// A Kestrel thread with a Pi title model uses the same tool-free Pi print path as a commit draft.
    func title(prompt: String, pi: PiSetup, kestrel: KestrelEngine?, cwd: String) async -> String? {
        if engine == .kestrel { return await nativeReply(prompt: prompt, title: true, kestrel: kestrel, cwd: cwd) }
        let text = await reply(prompt: prompt, system: KestrelNamer.systemPrompt(tool: false), pi: pi, kestrel: kestrel, cwd: cwd)
        return KestrelNamer.sanitize(text?.split(whereSeparator: \.isNewline).first.map(String.init))
    }

    /// One plain reply on the chosen harness, outside any conversation; nil when it gave none.
    func reply(prompt: String, system: String, pi: PiSetup, kestrel: KestrelEngine?, cwd: String) async -> String? {
        if engine == .kestrel { return await nativeReply(prompt: prompt, system: system, title: false, kestrel: kestrel, cwd: cwd) }
        guard engine == .pi, !model.isEmpty, pi.prepare() == nil else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("shepherd-draft-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: Data((system + "\n\n" + prompt).utf8), attributes: [.posixPermissions: 0o600])
        else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        let result = await LoginShell.run(PiLaunch.draft(home: pi.files, model: model, promptFile: file).script, cwd: cwd, timeout: 45)
        return result.status == 0 ? result.stdout : nil
    }
}
