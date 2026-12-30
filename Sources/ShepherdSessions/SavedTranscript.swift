import Foundation
import ShepherdProtocol
import ShepherdRemote

/// Copy Transcript's rows, from any harness's saved messages: what the person and the agent said, with the host's saved record of
/// which user messages were threads' reports. The record names a message by its history entry id and proves its text, so a pasted
/// copy of a report stays the person's.
enum SavedTranscript {
    static func rows(_ messages: [RPCMessage], sessionID: String, origins: ThreadOriginStore?) -> [NativeThreadMessage] {
        var rows = RPCThreadState.shownHistory(messages).compactMap { entryID, message -> NativeThreadMessage? in
            guard message.role == "user" || message.role == "assistant",
                  message.texts.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
            // Whole blocks: the record's proof is over the exact text.
            return NativeThreadMessage(entryID: entryID, role: message.role, blocks: message.texts.map { .init(kind: .text, text: $0) })
        }
        origins?.restoreReports(in: &rows, sessionID: sessionID)
        for index in rows.indices {
            if rows[index].workReports.isEmpty && rows[index].agentMessage == nil {
                rows[index].workReportBatch = nil
                rows[index].blocks = [.init(kind: .text, text: rows[index].blocks.map(\.text).joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines))]
            }
            rows[index].operationID = nil
            rows[index].origin = nil
            // A page's cursor is a place in this file revision, not an entry of the live history.
            rows[index].entryID = String(index)
        }
        return rows
    }

    /// The rows as copied text; nil when nothing was said.
    static func text(_ messages: [RPCMessage], sessionID: String, origins: URL?) -> String? {
        let paragraphs = rows(messages, sessionID: sessionID, origins: origins.map { ThreadOriginStore(directory: $0) }).compactMap(ThreadTranscript.paragraph)
        return paragraphs.isEmpty ? nil : paragraphs.joined(separator: "\n\n")
    }
}
