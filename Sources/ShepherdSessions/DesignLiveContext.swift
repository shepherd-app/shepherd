import CryptoKit
import Foundation
import ShepherdCore
import ShepherdProtocol

/// What a design's agent on a harness other than pi is told before each run, as pi's design extension tells pi's in its
/// `before_agent_start` (`shepherd-design.ts`, `designFacts`, whose words `ShepherdTools.designFacts` keeps): who it is, the
/// skill to read, how it works on its design, and the design's title, systems and boards as they are now. The host reads the
/// design and hands the block to the harness (`RPCCommand.setInstructions`) before each prompt (`SessionServer.designLiveContext`).
enum DesignLiveContext {
    /// Its section of the thread's instructions (`RPCCommand.setInstructions`), beside a Project's and the thread's own.
    static let instructionsSection = "design"
    /// How long the design's facts wait for its canvas: past it, they go without the board list, as the extension's do.
    static let snapshotWait: Duration = .seconds(3)

    /// The block for `designID`, with the design's canvas when it was read. Its data markers are named by a digest of the
    /// thread's conversation id and the block itself: nothing in the design's files can name them, and the same canvas makes
    /// the same block, so the thread's prompt stays byte-stable from run to run (prompt caching) until the canvas changes.
    static func block(_ snapshot: DesignSnapshot?, designID: DesignID, sessionID: String, skillFile: String?) -> String {
        let canvas = snapshot.flatMap { value -> [String: Any]? in
            guard let data = try? JSONEncoder().encode(value) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        let draft = ShepherdTools.designFacts(canvas, designID: designID.rawValue, skillFile: skillFile, nonce: "")
        let digest = SHA256.hash(data: Data((sessionID + "\n" + draft).utf8)).map { String(format: "%02x", $0) }.joined()
        return ShepherdTools.designFacts(canvas, designID: designID.rawValue, skillFile: skillFile, nonce: String(digest.prefix(12)))
    }

    /// The design skill's `SKILL.md`, as a harness that reads folders of skills is given it (`DesignExtension.installedSkillFolder`).
    static var skillFile: String {
        DesignExtension.skillFolder.appendingPathComponent(DesignExtension.skillName, isDirectory: true).appendingPathComponent("SKILL.md").path
    }
}

extension SessionServer {
    /// Server queue: the facts block for `agentID`'s next run (`DesignLiveContext`); nil, at once, for a thread that draws no
    /// design or one on pi, whose design extension adds its own.
    func designLiveContext(agentID: AgentID, completion: @escaping (String?) -> Void) {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }), !agent.runsOnPi,
              let designID = agent.designID else { completion(nil); return }
        let sessionID = agent.effectivePiSessionID
        let known = store.state.designs.contains { $0.id == designID }
        let designs = self.designs
        Task {
            // The canvas, or nothing once the wait is over: the facts are never worth a held turn.
            let snapshot: DesignSnapshot? = !known ? nil : await withTaskGroup(of: DesignSnapshot?.self) { group in
                group.addTask { try? await designs.snapshot(designID) }
                group.addTask {
                    try? await Task.sleep(for: DesignLiveContext.snapshotWait)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            let block = DesignLiveContext.block(snapshot, designID: designID, sessionID: sessionID, skillFile: DesignLiveContext.skillFile)
            self.queue.async { completion(block) }
        }
    }
}
