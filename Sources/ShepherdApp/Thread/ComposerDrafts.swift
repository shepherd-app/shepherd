import AppKit
import Foundation
import os
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// Unsent composer drafts, kept across relaunches: one defaults entry of id → text (a draft past
/// `maxLength` goes to a file instead), written a moment after typing stops, and dropped when a draft
/// is sent or emptied. The id is an agent's, host/agent
/// for a paired Mac's thread, or the New thread page's. Switching agents already keeps a draft (the
/// deck keeps its store); this keeps it through quit, crash and update. Attachments are not kept: only
/// which drafts had some, so their composer can say they are gone.
///
/// A send's words leave the draft when the store captures them; until the host accepts them they
/// are kept here too, as recovery records (`NativeRecoveredSubmission`, text only), written at once
/// and before the emptied draft is. After a relaunch they come back as of unknown outcome, beside
/// whatever draft was typed since, and are never sent again on their own.
@MainActor
final class ComposerDrafts {
    static let key = "shepherd.composerDrafts"
    static let recoveriesKey = "shepherd.composerRecoveries"
    static let attachmentsKey = "shepherd.composerDraftAttachments"
    /// Typing writes nothing; the pause after it does.
    static let delay: Duration = .milliseconds(500)
    /// A draft past this is a document, not a message: it is kept in `longFile`, not in defaults.
    static let maxLength = 64 * 1024
    /// Text kept across the file's drafts; one that would pass it is left out.
    static let longSizeCap = 16 * 1024 * 1024

    private let defaults: UserDefaults
    private var drafts: [String: String]
    /// Where drafts past `maxLength` are kept; nil (tests, previews) keeps none.
    private let longFile: URL?
    /// The ids whose draft was past `maxLength` at the last write.
    private var long: Set<String>
    /// What the file holds, what it was last asked to hold, and what the defaults entry holds: a long
    /// draft leaves defaults only once the file has it.
    private var filed: [String: String]
    private var submitted: [String: String]
    private var saved: [String: String]
    private let queue = DispatchQueue(label: "shepherd.composer-drafts", qos: .utility)
    /// The last finished file write: what it was asked to hold, and whether it did.
    private let written = OSAllocatedUnfairLock<(drafts: [String: String], stored: Bool)?>(initialState: nil)
    /// Ids noted since the last write, whose length has not been checked: counting a draft's
    /// Characters costs its length, so it is done once per write, not on each key.
    private var unchecked: Set<String> = []
    /// The drafts that hold images, files, design pieces or page elements.
    private var attached: Set<String>
    private var recoveries: [String: [NativeRecoveredSubmission]]
    /// The saved records as they were, when some could not be taken in (unreadable, repeated ids, past the budget).
    private let quarantine: Data?
    static let quarantineKey = "shepherd.composerRecoveries.quarantine"
    private var pending: Task<Void, Never>?
    /// Told after each defaults write (tests check that no single write leaves the words nowhere).
    var onWrite: (() -> Void)?

    init(defaults: UserDefaults = .standard, longFile: URL? = nil) {
        self.defaults = defaults
        self.longFile = longFile
        let short = defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:]
        let onFile = longFile.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        // The file's is the newer: a long draft leaves defaults only after it is filed.
        drafts = short.merging(onFile) { _, filed in filed }
        saved = short
        long = Set(onFile.keys)
        filed = onFile
        submitted = onFile
        attached = Set(defaults.stringArray(forKey: Self.attachmentsKey) ?? [])
        let loaded = Self.load(defaults.data(forKey: Self.recoveriesKey))
        recoveries = loaded.0
        quarantine = loaded.1
        // What could not be taken in whole is kept as it was, beside the records, never truncated away.
        // Before anything rewrites the records key.
        if let quarantine {
            var kept = defaults.array(forKey: Self.quarantineKey) as? [Data] ?? []
            if !kept.contains(quarantine) { kept.append(quarantine) }
            defaults.set(kept, forKey: Self.quarantineKey)
        }
        // A quit does not wait for the pause.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushAndWait() }
        }
    }

    /// Keeps everything typed in the app. One instance for all of it: each write replaces the whole saved
    /// dictionary with this instance's copy. Called before the first remote store is made.
    func keep(local: NativeThreadStores<AgentID>, remote: NativeThreadStores<RemoteAgentRef>, newThread: NewThreadState) {
        local.drafts = self
        remote.drafts = self
        remote.draftID = { "\($0.hostID.uuidString)/\($0.agentID.rawValue)" }
        newThread.keepPrompt(in: self)
    }

    /// What `id` had typed when the app last ran, if anything.
    func restore(_ id: String) -> String? { drafts[id] }

    /// The draft as it is now; written after `delay`.
    func note(_ id: String, draft: String) {
        if draft.isEmpty { drafts.removeValue(forKey: id); unchecked.remove(id) } else { drafts[id] = draft; unchecked.insert(id) }
        flushSoon()
    }

    /// Whether `id`'s draft had attachments when the app last ran, or has them now.
    func hadAttachments(_ id: String) -> Bool { attached.contains(id) }

    /// Whether `id`'s draft has attachments now; written after `delay`.
    func note(_ id: String, hasAttachments: Bool) {
        let changed = hasAttachments ? attached.insert(id).inserted : attached.remove(id) != nil
        if changed { flushSoon() }
    }

    private func flushSoon() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.delay)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// The saved records, each agent's within the store's own bounds (`NativeThreadStore.maximumRetainedSubmissions`
    /// and bytes, one record per id, first kept). The whole saved value is returned for quarantine when anything was
    /// left out or it could not be read.
    static func load(_ data: Data?) -> ([String: [NativeRecoveredSubmission]], Data?) {
        guard let data else { return ([:], nil) }
        // Record by record: one that cannot be read is left out here, and the whole saved value kept.
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([:], data) }
        var kept: [String: [NativeRecoveredSubmission]] = [:]
        var dropped = false
        for (id, value) in object {
            guard let raw = value as? [Any] else { dropped = true; continue }
            var seen = Set<UUID>(), bytes = 0, list: [NativeRecoveredSubmission] = []
            for item in raw {
                guard let object = item as? [String: Any],
                      let itemData = try? JSONSerialization.data(withJSONObject: object),
                      let record = try? JSONDecoder().decode(NativeRecoveredSubmission.self, from: itemData) else { dropped = true; continue }
                let cost = record.typed.utf8.count + 128
                guard !seen.contains(record.id), list.count < NativeThreadStore.maximumRetainedSubmissions,
                      bytes + cost <= NativeThreadStore.maximumRetainedSubmissionBytes else { dropped = true; continue }
                seen.insert(record.id)
                bytes += cost
                list.append(record)
            }
            if !list.isEmpty { kept[id] = list }
        }
        return (kept, dropped ? data : nil)
    }

    /// The sends `id` had captured but not seen accepted when the app last ran.
    func recovered(_ id: String) -> [NativeRecoveredSubmission] { recoveries[id] ?? [] }

    /// `id`'s captured sends now, written at once. A new record whose words are the saved draft
    /// takes them out of the draft (they are kept once, as the record).
    /// Ordered so no single write loses the words: a capture writes its record before the draft without
    /// them; a record leaving (restored into the draft, accepted, discarded) writes the draft first.
    func saveRecoveries(_ id: String, _ records: [NativeRecoveredSubmission]) {
        let known = Set(recoveries[id]?.map(\.id) ?? [])
        let captured = records.contains { !known.contains($0.id) }
        for record in records where !known.contains(record.id) && drafts[id] == record.typed { drafts.removeValue(forKey: id) }
        if records.isEmpty { recoveries.removeValue(forKey: id) } else { recoveries[id] = records }
        flush(recordsFirst: captured)
    }

    /// Writes now. `recordsFirst` writes the recovery records before the drafts (a capture); otherwise the
    /// drafts go first (words restored into a draft are saved before their record is dropped).
    /// UserDefaults order, not a durability guarantee: the system persists defaults on its own schedule.
    func flush(recordsFirst: Bool = true) {
        pending?.cancel()
        pending = nil
        for id in unchecked {
            if (drafts[id]?.count ?? 0) > Self.maxLength { long.insert(id) } else { long.remove(id) }
        }
        unchecked.removeAll()
        long.formIntersection(drafts.keys)
        func writeRecords() {
            if recoveries.isEmpty { defaults.removeObject(forKey: Self.recoveriesKey) }
            else if let data = try? JSONEncoder().encode(recoveries) { defaults.set(data, forKey: Self.recoveriesKey) }
            onWrite?()
        }
        func writeDrafts() {
            writeShort()
            if attached.isEmpty { defaults.removeObject(forKey: Self.attachmentsKey) }
            else { defaults.set(attached.sorted(), forKey: Self.attachmentsKey) }
            onWrite?()
        }
        if recordsFirst {
            writeRecords(); writeLong(); writeDrafts()
        } else {
            writeLong(); writeDrafts()
            // Words restored into a draft too long for defaults are filed before their record is dropped.
            settle()
            writeRecords()
        }
    }

    /// `flush`, returning once the file is written too.
    func flushAndWait() {
        flush()
        settle()
    }

    /// The defaults entry: every short draft, and for a long one the file does not have yet, the last
    /// shorter version saved.
    private func writeShort() {
        var entry = drafts
        for id in long { entry[id] = filed[id] == nil ? saved[id] : nil }
        saved = entry
        if entry.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(entry, forKey: Self.key) }
    }

    /// Writes the long drafts off the main thread, when they changed or the last write failed.
    private func writeLong() {
        guard let longFile else { return }
        var size = 0
        var next: [String: String] = [:]
        for id in long.sorted() {
            guard let draft = drafts[id], size + draft.utf8.count <= Self.longSizeCap else { continue }
            size += draft.utf8.count
            next[id] = draft
        }
        let failed = written.withLock { $0?.stored == false }
        guard next != submitted || failed else { return }
        let content = next
        submitted = content
        written.withLock { $0 = nil }
        queue.async { [written, weak self] in
            let stored: Bool
            do {
                try UnsavedFiles.replace(longFile, with: content.isEmpty ? nil : JSONEncoder().encode(content))
                stored = true
            } catch {
                stored = false
                ShepherdLog.error("couldn't keep long drafts: \(error)")
            }
            written.withLock { $0 = (content, stored) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                takeWritten()
                writeShort()
                onWrite?()
            }
        }
    }

    private func takeWritten() {
        if let last = written.withLock({ $0 }), last.stored { filed = last.drafts }
    }

    /// Waits for the file write under way, then drops from defaults what the file now holds.
    private func settle() {
        queue.sync {}
        takeWritten()
        writeShort()
        onWrite?()
    }
}
