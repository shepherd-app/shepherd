import CryptoKit
import Foundation

/// What binds a thread to Codex's own, saved beside its transcript as `<session>.codex.json`.
struct CodexBinding: Codable, Equatable {
    var threadID: String?
    /// Codex has been given something: a turn, or the earlier conversation.
    var written: Bool?
    /// Conversation from elsewhere that Codex's thread doesn't hold yet.
    var pending: String?
    /// The newest message `pending` was built from, so the same handover is never added twice.
    var seeded: Double?
    /// The thread was being given `pending` when the adapter last saved: whether it arrived is unknown.
    var injecting: Bool?
    /// A digest of the launch instructions Codex's thread holds.
    var instructions: String?
    /// The person's messages Codex took and never recorded, oldest first, until one that carries them is read.
    var unread: [Message]?

    struct Message: Codable, Equatable {
        struct Image: Codable, Equatable {
            let mimeType: String
            let data: String
        }

        /// The id it was sent with.
        let id: String
        let text: String
        let images: [Image]
    }

    static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// One thread's conversation as the Codex adapter keeps it: the portable transcript and the binding.
final class CodexConversation {
    let transcript: AdapterTranscript
    private(set) var binding = CodexBinding()
    private let file: URL

    init(home: URL, session: String, seed: URL?) throws {
        transcript = try AdapterTranscript(home: home, session: session)
        file = transcript.directory.appendingPathComponent(session + ".codex.json")
        if FileManager.default.fileExists(atPath: file.path) {
            guard let saved = try? JSONDecoder().decode(CodexBinding.self, from: Data(contentsOf: file)) else {
                throw CodexFailure("Invalid Codex session binding.")
            }
            binding = saved
        }
        if let seed {
            let addition: AdapterTranscript.Addition?
            do { addition = try transcript.addition(from: seed) }
            catch is AdapterTranscript.InvalidSeed { throw CodexFailure("Invalid Codex handoff.") }
            if let addition {
                // The binding first: a crash between the two adds the messages again but not the text.
                if addition.whole {
                    // A new Codex thread takes it: the old one may be what is too long.
                    binding = CodexBinding(pending: addition.quoted, seeded: addition.newest ?? binding.seeded)
                    try save()
                } else if binding.seeded != addition.newest {
                    binding.pending = (binding.pending ?? "") + addition.quoted
                    binding.seeded = addition.newest
                    try save()
                }
                transcript.adopt(addition)
                try transcript.save()
            }
        }
        if !transcript.exists { try transcript.save() }
    }

    func update(_ change: (inout CodexBinding) -> Void) throws {
        var next = binding
        change(&next)
        guard next != binding else { return }
        binding = next
        try save()
    }

    private func save() throws {
        try AdapterTranscript.save(JSONEncoder().encode(binding), at: file)
    }
}
