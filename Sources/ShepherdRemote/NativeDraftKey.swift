import Foundation
import ShepherdCore

/// Device-local drafts never cross host or agent boundaries.
public enum NativeDraftKey {
    public static func prefix(host: UUID) -> String { "shepherd.ios.draft.\(host.uuidString)/" }
    public static func text(host: UUID, agent: AgentID) -> String { prefix(host: host) + agent.rawValue + "/text" }
    public static func images(host: UUID, agent: AgentID) -> String { prefix(host: host) + agent.rawValue + "/images" }

    /// The New thread form's prompt. Under no host: the form can change host while it is typed.
    static let newThread = "shepherd.ios.newThreadDraft"
    public static func newThreadPrompt(in defaults: UserDefaults) -> String { defaults.string(forKey: newThread) ?? "" }
    public static func saveNewThreadPrompt(_ prompt: String, in defaults: UserDefaults) {
        if prompt.isEmpty { defaults.removeObject(forKey: newThread) } else { defaults.set(prompt, forKey: newThread) }
    }
}

/// One New thread form's copy of the prompt on disk, which every form shares.
@MainActor
public struct NewThreadPromptDraft {
    /// Prompts on their way to a thread, from any form, by the form that sent each.
    private static var sending: [UUID: String] = [:]
    private let id = UUID()
    private let defaults: UserDefaults
    private var sent: String?
    /// A thread took the prompt: the form still writes to it as it goes (dictation's last words), which must not save it again.
    private var taken = false

    public init(defaults: UserDefaults) { self.defaults = defaults }

    private var saved: String { NativeDraftKey.newThreadPrompt(in: defaults) }

    /// What a form starts with: nothing while the saved prompt is on its way to a thread.
    public var restored: String { Self.sending.values.contains(saved) ? "" : saved }

    /// The form's prompt changed from `old`. An unchanged write (a new form's empty field) must not erase the copy
    /// another form is sending.
    public func save(_ prompt: String, replacing old: String) {
        if !taken, prompt != old { NativeDraftKey.saveNewThreadPrompt(prompt, in: defaults) }
    }

    /// Send. The prompt stays saved until the thread opens, in case the app goes first.
    public mutating func send(_ prompt: String) {
        sent = prompt
        Self.sending[id] = prompt
    }

    /// This form's thread opened. What another form has saved since stays.
    public mutating func opened() {
        taken = true
        Self.sending[id] = nil
        if saved == sent { NativeDraftKey.saveNewThreadPrompt("", in: defaults) }
    }

    /// The thread did not start: the form's prompt is unsent again. It does not replace another form's newer one.
    public mutating func failed(_ prompt: String) {
        taken = false
        Self.sending[id] = nil
        if saved.isEmpty || saved == sent { NativeDraftKey.saveNewThreadPrompt(prompt, in: defaults) }
    }
}
