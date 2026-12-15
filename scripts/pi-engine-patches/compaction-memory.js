// Shepherd: compaction-aware payload release for the session manager.
//
// A long-lived pi keeps every entry of a session in memory for the process's life, including the
// entries a compaction has already summarized away from model context: their text, tool output,
// image bytes and thinking signatures are the bulk of the ~1.2 GB a multi-day thread grows to.
// Once a compaction lands (or a saved session with one is loaded), the entries it summarized are
// replaced in memory by a skeleton: identity, tree links, role and the small fields readers
// still consult (provider/model, usage, tool-call ids and names, tool-result status) stay, the
// heavy payload goes. The session file is untouched and stays the source of the full entries:
// readers that need a payload ask the manager for hydrated copies, which are read back from the
// file on demand and never installed in place of the skeletons. Entries a tree navigation makes
// live again are the exception: the manager reinstalls those from disk (see session-manager.js).
import { closeSync, existsSync, openSync, readSync } from "node:fs";
import { StringDecoder } from "node:string_decoder";

// Entry types whose payload a compaction can make dead weight. State entries (custom, labels,
// model/thinking changes, usage, context edits) stay whole: extension restore scans read them
// regardless of compaction, and context edits carry the live replacement for kept entries.
export const payloadEntryTypes = new Set(["message", "custom_message", "branch_summary", "compaction"]);

export function isPayloadEntry(entry) {
    return payloadEntryTypes.has(entry?.type);
}

// Content blocks, reduced to what skeleton readers use: a tool call keeps its id and name (stats
// count them, checkpoint scans match them up), an image keeps its type, everything else is empty.
function contentSkeleton(content) {
    if (typeof content === "string") return "";
    if (!Array.isArray(content)) return [];
    return content.map(block => {
        if (!block || typeof block !== "object" || typeof block.type !== "string") return { type: "text", text: "" };
        switch (block.type) {
            case "toolCall": return { type: "toolCall", id: block.id, name: block.name };
            case "image": return { type: "image", mimeType: block.mimeType };
            case "text": return { type: "text", text: "" };
            case "thinking": return { type: "thinking", thinking: "" };
            default: return { type: block.type };
        }
    });
}

function nestedCallsSkeleton(nestedCalls) {
    if (!nestedCalls || typeof nestedCalls !== "object") return nestedCalls;
    return {
        complete: nestedCalls.complete,
        calls: (Array.isArray(nestedCalls.calls) ? nestedCalls.calls : []).map(call => ({
            id: call?.id, name: call?.name, status: call?.status,
        })),
    };
}

// One message without its payload. Scalar fields a reader can still need (role, stopReason,
// provider/model/api, toolCallId/toolName, isError, timestamps) survive short strings verbatim;
// long strings, details and other objects go, except usage (stats), the tool declarations a
// system message carries (tool restore reads their names) and diagnostics (bug reports).
function messageSkeleton(message) {
    if (!message || typeof message !== "object") return message;
    const kept = {};
    for (const [key, value] of Object.entries(message)) {
        if (key === "content" || key === "details") continue;
        if (key === "usage" || key === "toolsAdded" || key === "toolsRemoved" || key === "diagnostics") { kept[key] = value; continue; }
        if (key === "nestedCalls") { kept[key] = nestedCallsSkeleton(value); continue; }
        if (typeof value === "string") { if (value.length <= 2048) kept[key] = value; continue; }
        if (value === null || typeof value === "number" || typeof value === "boolean") kept[key] = value;
    }
    kept.role = message.role;
    if ("timestamp" in message) kept.timestamp = message.timestamp;
    kept.content = contentSkeleton(message.content);
    return kept;
}

/** The in-memory stand-in for a summarized entry: same identity and tree links, no payload. */
export function payloadSkeleton(entry) {
    if (!isPayloadEntry(entry)) return entry;
    const base = { type: entry.type, id: entry.id, parentId: entry.parentId, timestamp: entry.timestamp };
    switch (entry.type) {
        case "message":
            return { ...base, message: messageSkeleton(entry.message) };
        case "custom_message":
            return { ...base, customType: entry.customType, display: entry.display, content: contentSkeleton(entry.content) };
        case "branch_summary":
            return { ...base, fromId: entry.fromId, summary: "", usage: entry.usage, fromHook: entry.fromHook };
        case "compaction":
            return { ...base, summary: "", firstKeptEntryId: entry.firstKeptEntryId, tokensBefore: entry.tokensBefore, usage: entry.usage, fromHook: entry.fromHook };
        default:
            return entry;
    }
}

/** The latest compaction entry on a root-to-leaf path, or null. */
export function latestCompactionOnPath(path) {
    for (let i = path.length - 1; i >= 0; i--) {
        if (path[i].type === "compaction") return path[i];
    }
    return null;
}

/**
 * Ids of the payload entries `compaction` summarized on `path` (root first, compaction included):
 * the entries before its first kept entry, mirroring buildContextEntries. When the first kept
 * entry is not before the compaction (including the compaction itself), everything before it is
 * summarized, exactly as the context builder drops it.
 */
export function summarizedIdsOnPath(path, compaction) {
    const ids = new Set();
    if (!compaction) return ids;
    const compactionIndex = path.findIndex(entry => entry.id === compaction.id);
    if (compactionIndex < 0) return ids;
    const before = path.slice(0, compactionIndex);
    const keptIndex = before.findIndex(entry => entry.id === compaction.firstKeptEntryId);
    for (const entry of keptIndex >= 0 ? before.slice(0, keptIndex) : before) {
        if (isPayloadEntry(entry)) ids.add(entry.id);
    }
    return ids;
}

/** Parse only the wanted entries out of a session file, in one streaming pass. */
export function loadEntriesById(filePath, ids) {
    const wanted = new Set(ids);
    const found = new Map();
    if (!filePath || wanted.size === 0 || !existsSync(filePath)) return found;
    const fd = openSync(filePath, "r");
    try {
        const decoder = new StringDecoder("utf8");
        const buffer = Buffer.allocUnsafe(1024 * 1024);
        let pending = "";
        outer: while (true) {
            const bytesRead = readSync(fd, buffer, 0, buffer.length, null);
            if (bytesRead === 0) break;
            const text = decoder.write(buffer.subarray(0, bytesRead));
            let lineStart = 0;
            let newlineIndex = text.indexOf("\n", lineStart);
            while (newlineIndex !== -1) {
                const line = pending + text.slice(lineStart, newlineIndex);
                pending = "";
                lineStart = newlineIndex + 1;
                newlineIndex = text.indexOf("\n", lineStart);
                if (!line.trim()) continue;
                let entry;
                try { entry = JSON.parse(line); } catch { continue; }
                if (entry && wanted.has(entry.id)) {
                    found.set(entry.id, entry);
                    wanted.delete(entry.id);
                    if (wanted.size === 0) break outer;
                }
            }
            pending += text.slice(lineStart);
        }
        if (wanted.size) {
            pending += decoder.end();
            if (pending.trim()) {
                try {
                    const entry = JSON.parse(pending);
                    if (entry && wanted.has(entry.id)) found.set(entry.id, entry);
                } catch { /* a truncated final line holds no entry */ }
            }
        }
    } finally {
        closeSync(fd);
    }
    return found;
}
