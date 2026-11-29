import Foundation

/// The composer's + beside the message box: whether it is drawn, and whether Photos and Files are in its menu. It is decided from what
/// the host is known to offer, so the + is there (or not) from the first frame and stays: what the thread's agent says once it has
/// answered only confirms it. Until then (the first snapshot is on its way, or the agent is still starting and its snapshots say nothing
/// of what it will take) the host's last answer stands in; a host that has never said is taken to be the common one, which takes images.
public struct ComposerAttachPlan: Equatable, Sendable {
    /// Photos and Files are in the menu.
    public var offersImages: Bool
    /// The + is drawn.
    public var drawn: Bool

    /// - settled: the thread's agent has said what it offers (its own snapshot, not the first frames of one that is starting).
    /// - agentTakesImages: what it said (`sendImages`); only read once `settled`.
    /// - hostTakesImages: what the host's agents took the last time one said (`HostFacts.takesImages`); nil when never.
    /// - offersCommands: the thread has slash commands, which the + also opens.
    /// - decidedByThread: the composer is not the host's agent's (a design's chat): only what the thread says counts.
    public static func decide(settled: Bool, agentTakesImages: Bool, hostTakesImages: Bool?, offersCommands: Bool,
                              decidedByThread: Bool = false) -> ComposerAttachPlan {
        let images = settled || decidedByThread ? agentTakesImages : hostTakesImages ?? true
        return ComposerAttachPlan(offersImages: images, drawn: images || offersCommands)
    }
}
