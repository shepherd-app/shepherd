import Foundation

/// Another agent's message to this thread, as the host delivered it: who sent it and their own
/// words, without the host's framing. Only the host sets it, only on user rows and queued items
/// its own delivery operation produced, and only while the framed text still proves it, so a
/// pasted copy of the same words stays the person's. Display only, never a grant: `senderID`
/// names a thread for the card to open when accessible, and grants nothing by itself.
public struct NativeAgentMessage: Codable, Hashable, Sendable {
    /// The sender's thread, when the host knows it (a local agent's id, a Fleet result's remote
    /// thread). Nil for a host notice framed as an agent's words. Display only.
    public let senderID: String?
    /// The sender's name as the host framed it.
    public let senderName: String
    /// The sender's own words, without the host's envelope.
    public let body: String
    /// Whether the host delivered it as a steer into a running turn, from the delivery kind
    /// alone. Nil from older hosts; either reads as a note.
    public var isSteer: Bool?
    /// The sender's short work reference as the host knows it ("W3"), only when the
    /// receiving lead's own record verifies the sender as its worker. Display only.
    public var reference: String?

    public init(senderID: String?, senderName: String, body: String) {
        self.senderID = senderID
        self.senderName = senderName
        self.body = body
    }
}
