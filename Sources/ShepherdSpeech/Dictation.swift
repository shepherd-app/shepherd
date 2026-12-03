import Foundation

// Dictation (Settings ▸ Experiments ▸ Dictation): talk into Shepherd's composer instead of typing, on the Mac, iPhone
// and iPad, the words turned into text on the device. These are its rules as plain values: the settings, where the
// heard words go in the draft, the hold-to-talk key, and what pressing it does when the model isn't there yet.

/// Which engine turns speech into text.
public enum DictationEngineChoice: String, Codable, CaseIterable, Sendable {
    /// Parakeet v3 (FluidAudio): downloaded the first time it's needed.
    case parakeet
    /// Apple's SpeechAnalyzer: built in.
    case apple

    public var title: String {
        switch self {
        case .parakeet: "Parakeet v3"
        case .apple: "Apple Speech"
        }
    }
}

/// What happens to the words when listening stops.
public enum DictationStopAction: String, Codable, CaseIterable, Sendable {
    /// They stay in the composer, to edit and send.
    case insert
    /// They go to the agent at once.
    case insertAndSend

    public var title: String {
        switch self {
        case .insert: "Insert into the message"
        case .insertAndSend: "Insert and send"
        }
    }

    /// The iPhone's row value.
    public var shortTitle: String {
        switch self {
        case .insert: "Insert"
        case .insertAndSend: "Insert and send"
        }
    }
}

/// Dictation's settings on this device. Every field decodes with its default, so settings saved by an older build load.
public struct DictationSettings: Codable, Equatable, Sendable {
    /// The experiment's switch. Off, nothing of dictation shows anywhere.
    public var enabled = false
    public var engine: DictationEngineChoice = .parakeet
    public var whenStopped: DictationStopAction = .insert
    /// A BCP-47 language; nil is Automatic (Parakeet hears it, Apple Speech uses the system's).
    public var language: String?
    /// Words to know, as the person typed them.
    public var vocabulary: [String] = []
    /// Also listen for file, branch and symbol names the thread has touched (the Mac's).
    public var threadNames = true
    /// The vocabulary each host keeps (`RemoteRequest.dictation`), by host id, as last heard: a thread's dictation listens for
    /// its own host's list, offline too.
    public var hostVocabularies: [String: [String]] = [:]
    /// Set while a list edited here hasn't reached every host: the hosts that have it. Nil when nothing is waiting.
    public var vocabularySentTo: [String]?

    public init(enabled: Bool = false, engine: DictationEngineChoice = .parakeet, whenStopped: DictationStopAction = .insert,
                language: String? = nil, vocabulary: [String] = [], threadNames: Bool = true) {
        self.enabled = enabled
        self.engine = engine
        self.whenStopped = whenStopped
        self.language = language
        self.vocabulary = vocabulary
        self.threadNames = threadNames
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, engine, whenStopped, language, vocabulary, threadNames, hostVocabularies, vocabularySentTo
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        engine = (try? c.decodeIfPresent(DictationEngineChoice.self, forKey: .engine)) ?? .parakeet
        whenStopped = (try? c.decodeIfPresent(DictationStopAction.self, forKey: .whenStopped)) ?? .insert
        language = (try? c.decodeIfPresent(String.self, forKey: .language)) ?? nil
        vocabulary = (try? c.decodeIfPresent([String].self, forKey: .vocabulary)) ?? []
        threadNames = (try? c.decodeIfPresent(Bool.self, forKey: .threadNames)) ?? true
        hostVocabularies = (try? c.decodeIfPresent([String: [String]].self, forKey: .hostVocabularies)) ?? [:]
        vocabularySentTo = (try? c.decodeIfPresent([String].self, forKey: .vocabularySentTo)) ?? nil
    }

    /// The words a thread on `host` listens for: that host's list, else this device's.
    public func vocabulary(forHost host: String?) -> [String] {
        host.flatMap { hostVocabularies[$0] } ?? vocabulary
    }

    /// The language to listen in; nil leaves it to the engine.
    public var locale: Locale? { language.map(Locale.init(identifier:)) }

    /// The vocabulary as typed into its editor: one word or phrase per line, blank lines and repeats dropped.
    public static func vocabulary(from text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let word = line.trimmingCharacters(in: .whitespaces)
            guard !word.isEmpty, seen.insert(word.lowercased()).inserted else { return nil }
            return word
        }
    }

    /// "Shepherd, pi, SwiftUI, Sentry and 8 more" (the iPhone's row); nil while it's empty.
    public static func vocabularySummary(_ words: [String], shown: Int = 4) -> String? {
        guard !words.isEmpty else { return nil }
        let head = words.prefix(shown).joined(separator: ", ")
        return words.count > shown ? "\(head) and \(words.count - shown) more" : head
    }
}

// MARK: The words in the draft

/// Where the heard words go: at the caret (or over the selection) of the draft as it was when listening began. The
/// draft shows the words as they come; the last few, still settling, are `settlingRange`. Cancelling puts the draft
/// back exactly as it was.
public struct DictationInsertion: Equatable, Sendable {
    /// The draft before listening.
    public let original: String
    /// The UTF-16 range of `original` the words take the place of (the selection, or the caret).
    public let range: NSRange
    public private(set) var transcript = SpeechTranscript()

    /// `selection` in UTF-16 offsets of `draft`; nil (or out of range) puts the words at its end.
    public init(draft: String, selection: NSRange?) {
        original = draft
        let length = (draft as NSString).length
        if let selection, selection.location != NSNotFound, NSMaxRange(selection) <= length {
            range = selection
        } else {
            range = NSRange(location: length, length: 0)
        }
    }

    public mutating func update(_ heard: SpeechTranscript) { transcript = heard }

    private var before: String { (original as NSString).substring(to: range.location) }
    private var after: String { (original as NSString).substring(from: NSMaxRange(range)) }

    /// The words with what they need around them: a space after words before them, and before words after them.
    private func placed(_ words: String) -> (lead: String, words: String, trail: String) {
        guard !words.isEmpty else { return ("", "", "") }
        let lead = before.last.map { !$0.isWhitespace } ?? false ? " " : ""
        let trail = after.first.map { !$0.isWhitespace } ?? false ? " " : ""
        return (lead, words, trail)
    }

    /// The draft with `words` in place.
    public func draft(with words: String) -> String {
        let (lead, words, trail) = placed(words.trimmingCharacters(in: .whitespacesAndNewlines))
        return before + lead + words + trail + after
    }

    /// The draft as it shows while listening: settled words, then the settling ones.
    public var draft: String { draft(with: transcript.text) }

    /// Where the settling words are in `draft`, in UTF-16; nil when none are.
    public var settlingRange: NSRange? {
        let settling = transcript.settling.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !settling.isEmpty else { return nil }
        let (lead, words, _) = placed(transcript.text)
        let start = (before as NSString).length + (lead as NSString).length + (words as NSString).length - (settling as NSString).length
        return NSRange(location: start, length: (settling as NSString).length)
    }

    /// The caret after the heard words, in UTF-16.
    public var caret: Int {
        let (lead, words, _) = placed(transcript.text)
        return (before as NSString).length + (lead as NSString).length + (words as NSString).length
    }

    /// The draft once the words are final: `final` when the engine settled on its own words, else all it heard.
    public func committed(final: String? = nil) -> String {
        draft(with: final ?? transcript.text)
    }

    /// The draft as it was: what Esc (or ×) puts back.
    public var restored: String { original }
}

// MARK: Hold to talk

/// A key held alone to talk (Settings ▸ Keyboard ▸ Dictation): one of the right-hand modifiers.
public enum DictationHoldKey: String, Codable, CaseIterable, Sendable {
    case rightCommand, rightOption, rightControl, rightShift

    /// "right ⌘", as the keycap shows it.
    public var display: String {
        switch self {
        case .rightCommand: "right ⌘"
        case .rightOption: "right ⌥"
        case .rightControl: "right ⌃"
        case .rightShift: "right ⇧"
        }
    }

    /// Its device-dependent bit in a Mac event's modifier flags (IOKit's `NX_DEVICER*KEYMASK`).
    public var deviceFlag: UInt64 {
        switch self {
        case .rightCommand: 0x10
        case .rightOption: 0x40
        case .rightControl: 0x2000
        case .rightShift: 0x04
        }
    }

    /// Every modifier's device bit (both sides of ⌘ ⌥ ⌃ ⇧) and Fn. Caps Lock is a state, not a key held with it.
    public static let allModifierFlags: UInt64 = 0x01 | 0x02 | 0x04 | 0x08 | 0x10 | 0x20 | 0x40 | 0x2000 | (1 << 23)

    /// Whether the flags hold this key, and whether they hold any other modifier with it.
    public func reading(deviceFlags flags: UInt64) -> (held: Bool, others: Bool) {
        (flags & deviceFlag != 0, flags & Self.allModifierFlags & ~deviceFlag != 0)
    }

    /// The one held alone among `flags`, if it is a hold key.
    public static func alone(deviceFlags flags: UInt64) -> DictationHoldKey? {
        allCases.first { key in
            let reading = key.reading(deviceFlags: flags)
            return reading.held && !reading.others
        }
    }
}

/// The hold-to-talk key as a gesture: hold it alone to talk and let go to stop; press it twice quickly to keep listening
/// hands-free until it is pressed again. It starts only for the key held alone: another key or modifier joining it
/// (⌘C, ⌘↩, both ⌘ for screen capture) cancels with nothing inserted, and that shortcut proceeds. Esc cancels.
/// Pure: the app feeds it the key's state and the time, and does what it answers.
public struct DictationKeyGesture: Equatable, Sendable {
    /// How long the key is held alone before listening starts: a quick ⌘-shortcut never turns the microphone on.
    public static let holdDelay: TimeInterval = 0.25
    /// The second press of a double-press comes within this of the first one's release.
    public static let doublePressWindow: TimeInterval = 0.35

    public enum Mode: Equatable, Sendable { case hold, handsFree }

    public enum Action: Equatable, Sendable {
        case none
        /// Start listening.
        case start(Mode)
        /// Stop and keep the words.
        case stop
        /// Stop and put the draft back.
        case cancel
    }

    /// Where the key is while listening hands-free.
    public enum HandsFreeKey: Equatable, Sendable {
        /// Up: its next press and release stops.
        case up
        /// Still down from the double-press that started it.
        case starting
        /// Pressed again: letting it go stops.
        case stopping
    }

    public enum Phase: Equatable, Sendable {
        case idle
        /// Held alone since `since`, not listening yet.
        case pressed(since: TimeInterval)
        /// Let go quickly at `at`: a second press then keeps listening.
        case tapped(at: TimeInterval)
        /// Listening while it's held.
        case holding
        /// Listening hands-free.
        case handsFree(HandsFreeKey)
        /// Another key or modifier joined: nothing until every key is let go.
        case spoiled
    }

    public private(set) var phase: Phase = .idle

    public init() {}

    /// Whether it is listening.
    public var listening: Bool {
        switch phase {
        case .holding, .handsFree: true
        default: false
        }
    }

    /// When the app should call `elapsed(at:)`: the hold delay of a press, else nil.
    public var deadline: TimeInterval? {
        if case .pressed(let since) = phase { return since + Self.holdDelay }
        return nil
    }

    /// The modifier keys changed: whether the hold key is down, and whether any other modifier is.
    public mutating func modifiers(held: Bool, others: Bool, at time: TimeInterval) -> Action {
        switch phase {
        case .idle, .tapped:
            guard held else { return .none }
            if others { phase = .spoiled; return .none }
            if case .tapped(let at) = phase, time - at <= Self.doublePressWindow {
                phase = .handsFree(.starting)
                return .start(.handsFree)
            }
            phase = .pressed(since: time)
            return .none
        case .pressed(let since):
            if others { phase = held ? .spoiled : .idle; return .none }
            if !held { phase = time - since < Self.holdDelay ? .tapped(at: time) : .idle }
            return .none
        case .holding:
            if others { phase = held ? .spoiled : .idle; return .cancel }
            if !held { phase = .idle; return .stop }
            return .none
        case .handsFree(let key):
            if others {
                // A shortcut with the key while listening hands-free: it goes, and the words don't. A modifier alone
                // (⇧ for a capital) waits for the key it is typed with.
                guard held else { return .none }
                phase = .spoiled
                return .cancel
            }
            switch (key, held) {
            case (.up, true): phase = .handsFree(.stopping)
            case (.starting, false): phase = .handsFree(.up)
            case (.stopping, false):
                phase = .idle
                return .stop
            default: break
            }
            return .none
        case .spoiled:
            if !held && !others { phase = .idle }
            return .none
        }
    }

    /// The hold delay passed (`deadline`): a key still held alone starts listening.
    public mutating func elapsed(at time: TimeInterval) -> Action {
        guard case .pressed(let since) = phase, time - since >= Self.holdDelay else { return .none }
        phase = .holding
        return .start(.hold)
    }

    /// A key that isn't a modifier went down (Esc is `escape()`).
    public mutating func key() -> Action {
        switch phase {
        case .pressed:
            phase = .spoiled
            return .none
        case .tapped:
            phase = .idle
            return .none
        case .holding, .handsFree(.starting), .handsFree(.stopping):
            // ⌘C or ⌘↩ typed with the key: the shortcut goes, the words don't.
            phase = .spoiled
            return .cancel
        case .handsFree(.up):
            // Typing while listening hands-free keeps what was heard; the typing follows it.
            phase = .idle
            return .stop
        case .idle, .spoiled:
            return .none
        }
    }

    /// The pointer did something (a click, a drag, a scroll) while keys may be down: with the hold key held it is a
    /// ⌘-click or ⌘-scroll, never talking, so it spoils the press as a key does and cancels a hold. Hands-free with the
    /// key up, a click (in the composer, say) leaves listening alone.
    public mutating func pointer() -> Action {
        switch phase {
        case .pressed:
            phase = .spoiled
            return .none
        case .tapped:
            phase = .idle
            return .none
        case .holding, .handsFree(.starting), .handsFree(.stopping):
            phase = .spoiled
            return .cancel
        case .handsFree(.up), .idle, .spoiled:
            return .none
        }
    }

    /// Esc: cancels while listening.
    public mutating func escape() -> Action {
        switch phase {
        case .holding, .handsFree(.starting), .handsFree(.stopping): phase = .spoiled
        case .handsFree(.up): phase = .idle
        default: return .none
        }
        return .cancel
    }

    /// Listening began some other way (the mic button): the key's next press and release stops it.
    public mutating func listeningHandsFree() {
        phase = .handsFree(.up)
    }

    /// Listening ended some other way (the mic button, an error, the app going to the back, the composer going away). A key
    /// that may still be down keeps the gesture spoiled until every key is let go, so it never starts again (or lets both ⌘
    /// through to screen capture half-pressed) on the way up.
    public mutating func ended() {
        switch phase {
        case .pressed, .holding, .handsFree(.starting), .handsFree(.stopping), .spoiled: phase = .spoiled
        case .idle, .tapped, .handsFree(.up): phase = .idle
        }
    }
}

// MARK: Starting

/// What pressing the shortcut or the mic does.
public enum DictationStart: Equatable, Sendable {
    /// Listen.
    case listen
    /// The model isn't on the device yet: open Settings ▸ Experiments ▸ Dictation, which says so and offers it.
    case openSettings
    /// Dictation is off: nothing.
    case ignore

    /// `appleReady`: whether Apple Speech's model for the language is on this device (nil: not known yet; the start then
    /// finds out and opens Settings if it is missing).
    public static func decide(_ settings: DictationSettings, parakeetInstalled: Bool, appleReady: Bool? = nil) -> DictationStart {
        guard settings.enabled else { return .ignore }
        switch settings.engine {
        case .parakeet: return parakeetInstalled ? .listen : .openSettings
        case .apple: return appleReady == false ? .openSettings : .listen
        }
    }
}

// MARK: Words for Settings

public enum DictationText {
    /// "0:07", "1:12": how long it has listened.
    public static func elapsed(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }

    /// "586 MB", "1.2 GB": whole megabytes, as Settings reads them.
    public static func size(_ bytes: Int64) -> String {
        let megabytes = Double(bytes) / 1_000_000
        if megabytes >= 1000 { return String(format: "%.1f GB", megabytes / 1000) }
        return "\(Int(megabytes.rounded())) MB"
    }

    /// "240 of 586 MB".
    public static func progress(_ done: Int64, of total: Int64) -> String {
        let total = size(total)
        let done = Double(max(0, done)) / 1_000_000
        let doneText = total.hasSuffix("GB") ? String(format: "%.1f", done / 1000) : "\(Int(done.rounded(.down)))"
        return "\(doneText) of \(total)"
    }

    /// "about a minute left"; nil until there is a rate to go by.
    public static func timeLeft(_ seconds: TimeInterval?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        switch seconds {
        case ..<45: return "less than a minute left"
        case ..<90: return "about a minute left"
        default: return "about \(Int((seconds / 60).rounded())) minutes left"
        }
    }
}

// MARK: Names from the thread

/// The names a thread has touched, for "Names from the thread": the files its tools read and wrote (the name and its
/// stem), the branches its commands switched to, and the code names in backticks in its replies. Newest first, at
/// most `limit`.
public enum DictationThreadNames {
    public static let limit = 60
    /// What `bounded` keeps: the newest messages, each cut to a length, so working out the names costs the same however
    /// long the thread is.
    public static let messageLimit = 200
    public static let textLimit = 8_192

    /// What `words` reads, already bounded.
    public struct Input: Sendable, Equatable {
        public var toolArguments: [String]
        public var prose: [String]

        public init(toolArguments: [String] = [], prose: [String] = []) {
            self.toolArguments = toolArguments
            self.prose = prose
        }

        public var words: [String] { DictationThreadNames.words(toolArguments: toolArguments, prose: prose) }
    }

    /// The newest `messageLimit` messages (given newest first: a tool call's arguments, or a reply's prose), each cut to
    /// `textLimit` characters, oldest first. A tool call's JSON cut short reads as no names.
    public static func bounded<Messages: Sequence>(newestFirst messages: Messages) -> Input
    where Messages.Element == (arguments: String?, prose: [String]) {
        var arguments: [String] = []
        var prose: [String] = []
        for (index, message) in messages.enumerated() {
            guard index < messageLimit else { break }
            if let text = message.arguments {
                arguments.append(String(text.prefix(textLimit)))
            } else {
                prose += message.prose.map { String($0.prefix(textLimit)) }
            }
        }
        return Input(toolArguments: arguments.reversed(), prose: prose.reversed())
    }

    /// `toolArguments`: each tool call's arguments as JSON; `prose`: the agent's replies; both oldest first.
    public static func words(toolArguments: [String], prose: [String], limit: Int = limit) -> [String] {
        var found: [String] = []
        for arguments in toolArguments {
            found += paths(in: arguments).flatMap(fileWords)
            found += branches(in: arguments)
        }
        for text in prose { found += codeNames(in: text) }
        var seen = Set<String>()
        var newestFirst: [String] = []
        for word in found.reversed() where word.count >= 3 && word.count <= 48 && seen.insert(word.lowercased()).inserted {
            newestFirst.append(word)
            if newestFirst.count == limit { break }
        }
        return newestFirst
    }

    /// "Sources/App/WebhookRetry.swift" → "WebhookRetry.swift", "WebhookRetry".
    static func fileWords(_ path: String) -> [String] {
        let name = (path as NSString).lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        return stem.isEmpty || stem == name ? [name] : [name, stem]
    }

    /// The values of path-like keys in a tool call's JSON arguments.
    static func paths(in arguments: String) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else { return [] }
        return ["path", "file_path", "filePath", "file"].compactMap { object[$0] as? String }.filter { !$0.isEmpty }
    }

    /// Branches a command switched to or made: `git checkout -b name`, `git switch -c name`, `git switch name`.
    static func branches(in arguments: String) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any],
              let command = object["command"] as? String else { return [] }
        let pattern = #"git\s+(?:checkout|switch)\s+(?:-[bcB]\s+|-C\s+)?([A-Za-z0-9._/-]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(command.startIndex..., in: command)
        return regex.matches(in: command, range: range).compactMap { match in
            Range(match.range(at: 1), in: command).map { String(command[$0]) }
        }.filter { !$0.hasPrefix("-") }
    }

    /// Code spans that are names: `webhook_retry`, `RetryPolicy.next`, `checkout.swift`.
    static func codeNames(in text: String) -> [String] {
        var names: [String] = []
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "`") {
            let after = rest[rest.index(after: open)...]
            guard let close = after.firstIndex(of: "`") else { break }
            let span = String(after[..<close])
            if span.range(of: #"^[A-Za-z_][A-Za-z0-9_.\-/]*$"#, options: .regularExpression) != nil {
                names.append(span.contains("/") ? (span as NSString).lastPathComponent : span)
            }
            rest = after[after.index(after: close)...]
        }
        return names
    }
}
