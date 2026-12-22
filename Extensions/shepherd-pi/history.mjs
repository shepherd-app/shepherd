import { appendFileSync, closeSync, constants, existsSync, openSync, readSync } from "node:fs";
// Shepherd: image references in RPC history. A long design thread saves hundreds of rendered
// boards; `get_messages` with every image's base64 inline ran past a quarter gigabyte in one
// JSONL record. With `images: "refs"` each image block carries its SHA-256, size and pixel
// dimensions instead of its bytes, and `get_image` returns one image's bytes by that hash.
import { createHash } from "node:crypto";

// Image block → its description. Saved history reuses the same block objects between calls, so
// each image is decoded and hashed once per session load, not on every history read.
const described = new WeakMap();

function dimensions(mimeType, b) {
    try {
        if (mimeType === "image/png" && b.length >= 24 && b.readUInt32BE(0) === 0x89504e47 && b.toString("latin1", 12, 16) === "IHDR")
            return { width: b.readUInt32BE(16), height: b.readUInt32BE(20) };
        if (mimeType === "image/gif" && b.length >= 10 && b.toString("latin1", 0, 4) === "GIF8")
            return { width: b.readUInt16LE(6), height: b.readUInt16LE(8) };
        if (mimeType === "image/webp" && b.length >= 30 && b.toString("latin1", 0, 4) === "RIFF" && b.toString("latin1", 8, 12) === "WEBP") {
            const chunk = b.toString("latin1", 12, 16);
            if (chunk === "VP8 ") return { width: b.readUInt16LE(26) & 0x3fff, height: b.readUInt16LE(28) & 0x3fff };
            if (chunk === "VP8L") return { width: 1 + (((b[22] & 0x3f) << 8) | b[21]), height: 1 + (((b[24] & 0x0f) << 10) | (b[23] << 2) | (b[22] >> 6)) };
            if (chunk === "VP8X") return { width: 1 + b.readUIntLE(24, 3), height: 1 + b.readUIntLE(27, 3) };
            return undefined;
        }
        if (mimeType === "image/jpeg" && b.length >= 4 && b[0] === 0xff && b[1] === 0xd8) {
            for (let i = 2; i + 9 < b.length;) {
                if (b[i] !== 0xff) return undefined;
                const marker = b[i + 1];
                if (marker === 0xff) { i++; continue; }
                if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) { i += 2; continue; }
                // SOF0-SOF15, less DHT (C4), JPG (C8) and DAC (CC).
                if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc)
                    return { width: b.readUInt16BE(i + 7), height: b.readUInt16BE(i + 5) };
                i += 2 + b.readUInt16BE(i + 2);
            }
        }
    } catch { /* a truncated header has no dimensions */ }
    return undefined;
}

function describe(block) {
    let meta = described.get(block);
    if (!meta) {
        const bytes = Buffer.from(block.data, "base64");
        const size = dimensions(block.mimeType, bytes);
        meta = { sha256: createHash("sha256").update(bytes).digest("hex"), byteCount: bytes.length, width: size?.width ?? 0, height: size?.height ?? 0 };
        described.set(block, meta);
    }
    return meta;
}

const isImage = block => block?.type === "image" && typeof block.data === "string";

/** `messages` with every image's bytes replaced by `{ sha256, byteCount, width, height }`. Width and height are 0 when the
 * header is not one of `mimeType`'s. Messages without images are returned as they are. */
export function historyImageRefs(messages) {
    return messages.map(message => {
        if (!Array.isArray(message?.content) || !message.content.some(isImage)) return message;
        return { ...message, content: message.content.map(block => {
            if (!isImage(block)) return block;
            const { data, ...rest } = block;
            return { ...rest, ...describe(block) };
        }) };
    });
}

/** The first image in `messages` whose bytes hash to `sha256`, as `{ mimeType, data }`. */
export function findHistoryImage(messages, sha256) {
    for (const message of messages) {
        if (!Array.isArray(message?.content)) continue;
        for (const block of message.content) {
            if (isImage(block) && describe(block).sha256 === sha256) return { mimeType: block.mimeType, data: block.data };
        }
    }
    return undefined;
}

/** One page of the branch transcript (`get_messages` with `maxBytes`): the messages of the branch entries after the entry
 * `after` names (from the start without it), as `prepare` gives them, up to about `maxBytes` of JSON and at least one
 * entry. A long session's history as one answer ran past the host's 256 MiB record limit (encrypted reasoning alone was
 * half of one), so the thread never became ready. `next` names the last entry sent while more remain. The branch only
 * grows at its end, so pages read while pi appends still join up; undefined when `after` is no longer on the branch.
 * `hydrate` (compaction-memory) replaces an entry the loop reaches with its full payload read back from the session
 * file, so entries a compaction summarized still page out byte for byte without ever being kept in memory whole. */
export function historyPage(entries, toMessages, { after, maxBytes, prepare = messages => messages, hydrate }) {
    let start = 0;
    if (typeof after === "string") {
        start = entries.findIndex(entry => entry.id === after) + 1;
        if (start === 0) return undefined;
    }
    const messages = [];
    let bytes = 0, end = start;
    for (; end < entries.length; end++) {
        const page = prepare(toMessages(hydrate ? hydrate(entries[end]) : entries[end]));
        const size = page.reduce((sum, message) => sum + Buffer.byteLength(JSON.stringify(message)), 0);
        if (end > start && bytes + size > maxBytes) break;
        messages.push(...page);
        bytes += size;
    }
    return end < entries.length ? { messages, next: entries[end - 1].id } : { messages };
}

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
// live again are the exception: the manager reinstalls those from disk.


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

// Locate JSONL records once, without keeping any of their payloads. Pi can ask for
// one entry at a time during tree navigation; rescanning a large file for each
// ancestor would make that quadratic. Offsets remain valid across appends.
class Records {
    #offsets = new Map();
    #next = 0;
    constructor(file) { this.file = file; }

    #scan(fd, id) {
        const buffer = Buffer.allocUnsafe(1024 * 1024);
        let start = this.#next;
        let pending = [], match;
        for (;;) {
            const n = readSync(fd, buffer, 0, buffer.length, this.#next);
            let at = 0;
            while (at < n || (!n && pending.length)) {
                const end = n ? buffer.subarray(0, n).indexOf(10, at) : 0;
                if (end < 0) {
                    pending.push(Buffer.from(buffer.subarray(at, n)));
                    break;
                }
                const tail = buffer.subarray(at, end);
                const line = pending.length ? Buffer.concat([...pending, tail]) : tail;
                pending = [];
                let entry;
                try { entry = JSON.parse(line.toString()); } catch { /* skip malformed JSONL, like Pi */ }
                if (entry?.id && entry.type !== "session") this.#offsets.set(entry.id, [start, line.length]);
                at = end + 1;
                start = this.#next + at;
                if (entry?.id === id && entry.type !== "session") match = entry;
            }
            // Index all complete lines from this read. Otherwise a page of
            // small entries would reread a megabyte per entry.
            if (match || !n) {
                this.#next = start;
                return match;
            }
            this.#next += n;
        }
    }
    read(ids) {
        const found = new Map();
        if (!ids.length || !existsSync(this.file)) return found;
        const fd = openSync(this.file, "r");
        try {
            for (const id of ids) {
                const span = this.#offsets.get(id);
                if (!span) {
                    const entry = this.#scan(fd, id);
                    if (entry) found.set(id, entry);
                    continue;
                }
                const [offset, length] = span;
                const line = Buffer.allocUnsafe(length);
                if (readSync(fd, line, 0, length, offset) !== length) continue;
                try {
                    const entry = JSON.parse(line.toString());
                    if (entry.id === id) found.set(id, entry);
                } catch { /* a truncated record has no payload */ }
            }
        } finally { closeSync(fd); }
        return found;
    }
}

// The SDK's entries are immutable. Once a *persisted* compaction makes some
// payloads redundant, release the whole disk manager and use Pi's supported
// inMemory(entries) constructor for a lightweight index. Pi still creates every
// entry, computes projections, maintains labels and chooses IDs. Only persist
// the newly appended record; never rewrite a file from the lightweight index.
// sdk.compact produces Pi-native read/modified-file metadata. Although delivered
// through a hook, it should be eligible for Pi's file tracking on the next cut.
const sdkSummaryDetails = new WeakSet();

class HistoryManager {
    #sdk;
    #index;
    #records;
    #stripped = new WeakSet();
    #exporting = false;
    #dir;
    #customDir;
    constructor(sdk, manager) {
        this.#sdk = sdk;
        this.#adopt(manager);
    }
    #adopt(manager) {
        this.#index = manager;
        this.#records = undefined;
        this.#dir = manager.getSessionDir();
        this.#customDir = manager.getCustomSessionDir();
        this.#release();
    }
    #replace(entries, leaf) {
        const next = this.#sdk.SessionManager.inMemory(this.getCwd(), undefined, [this.getHeader(), ...entries]);
        if (leaf === null) next.resetLeaf();
        else if (next.getLeafId() !== leaf) next.branch(leaf);
        this.#index = next;
    }
    #release() {
        const file = this.getSessionFile();
        if (!file || !existsSync(file)) return;
        const branch = this.getBranch();
        const summarized = summarizedIdsOnPath(branch, latestCompactionOnPath(branch));
        if (!summarized.size) return;
        const entries = this.getEntries().map(entry => {
            if (!summarized.has(entry.id) || this.#stripped.has(entry)) return entry;
            const skeleton = payloadSkeleton(entry);
            this.#stripped.add(skeleton);
            return skeleton;
        });
        this.#replace(entries, this.getLeafId());
        this.#records ??= new Records(file);
    }
    getHydratedEntries(entries, strict = false) {
        const ids = entries.filter(e => this.#stripped.has(e)).map(e => e.id);
        if (!ids.length) return entries;
        const loaded = this.#records.read(ids);
        if (strict) for (const id of ids) {
            if (!loaded.has(id)) throw new Error(`Entry ${id} payload is unavailable in ${this.getSessionFile()}`);
        }
        return entries.map(entry => loaded.get(entry.id) ?? entry);
    }
    getHydratedBranch(fromId) { return this.getHydratedEntries(this.getBranch(fromId)); }
    hydratedEntryResolver() { return entry => this.#stripped.has(entry) ? this.getHydratedEntries([entry])[0] : entry; }
    #restore(leaf) {
        if (!this.#records) return;
        const path = leaf === null ? this.getBranch() : this.getBranch(leaf);
        const summarized = summarizedIdsOnPath(path, leaf === null ? null : latestCompactionOnPath(path));
        const restore = path.filter(entry => this.#stripped.has(entry) && !summarized.has(entry.id));
        if (!restore.length) return;
        const full = new Map(this.getHydratedEntries(restore, true).map(entry => [entry.id, entry]));
        this.#replace(this.getEntries().map(entry => full.get(entry.id) ?? entry), this.getLeafId());
    }
    #append(method, args) {
        if (!this.#records) return this.#index[method](...args);
        const leaf = this.getLeafId();
        const result = this.#index[method](...args);
        const entry = this.getLeafEntry();
        try { appendFileSync(this.getSessionFile(), `${JSON.stringify(entry)}\n`, { flag: constants.O_APPEND | constants.O_WRONLY }); }
        catch (error) {
            this.#replace(this.getEntries().slice(0, -1), leaf);
            throw error;
        }
        return result;
    }
    appendMessage(...args) { return this.#append("appendMessage", args); }
    appendThinkingLevelChange(...args) { return this.#append("appendThinkingLevelChange", args); }
    appendModelChange(...args) { return this.#append("appendModelChange", args); }
    appendUsage(...args) { return this.#append("appendUsage", args); }
    appendCustomEntry(...args) { return this.#append("appendCustomEntry", args); }
    appendSessionInfo(...args) { return this.#append("appendSessionInfo", args); }
    appendCustomMessageEntry(...args) { return this.#append("appendCustomMessageEntry", args); }
    appendContextEdit(...args) { return this.#append("appendContextEdit", args); }
    appendLabelChange(...args) { return this.#append("appendLabelChange", args); }
    appendCompaction(summary, kept, tokens, details, fromHook, usage) {
        const external = sdkSummaryDetails.has(details) ? false : fromHook;
        const id = this.#append("appendCompaction", [summary, kept, tokens, details, external, usage]);
        this.#release();
        return id;
    }
    branch(id) {
        this.#restore(id);
        this.#index.branch(id);
        this.#release();
    }
    branchWithSummary(id, ...args) {
        this.#restore(id);
        const entry = this.#append("branchWithSummary", [id, ...args]);
        this.#release();
        return entry;
    }
    resetLeaf() { this.#restore(null); this.#index.resetLeaf(); }
    createBranchedSession(id) {
        let source = this.#index;
        if (this.#records) {
            this.getHydratedEntries(this.getBranch(id), true);
            source = this.#sdk.SessionManager.open(this.getSessionFile(), this.#customDir, this.getCwd());
        }
        const file = source.createBranchedSession(id);
        this.#adopt(source);
        return file;
    }
    newSession(options) {
        if (!this.#records) return this.#index.newSession(options);
        this.#adopt(this.#sdk.SessionManager.create(this.getCwd(), this.#customDir, options));
        return this.getSessionFile();
    }
    setSessionFile(file) {
        if (!this.#records) this.#index.setSessionFile(file);
        else this.#index = this.#sdk.SessionManager.open(file, this.#customDir, this.getCwd());
        this.#adopt(this.#index);
    }
    isPersisted() { return !!this.#records || this.#index.isPersisted(); }
    getSessionFile() { return this.#records?.file ?? this.#index.getSessionFile(); }
    getSessionDir() { return this.#dir; }
    getCustomSessionDir() { return this.#customDir; }
    usesDefaultSessionDir() { return this.#customDir === undefined; }
    getCwd() { return this.#index.getCwd(); }
    getSessionId() { return this.#index.getSessionId(); }
    getSessionName() { return this.#index.getSessionName(); }
    getHeader() { return this.#index.getHeader(); }
    getLeafId() { return this.#index.getLeafId(); }
    getLeafEntry() { return this.#index.getLeafEntry(); }
    getEntry(id) { return this.#index.getEntry(id); }
    getEntryCount() { return this.#index.getEntryCount(); }
    getEntries() { return this.#index.getEntries(); }
    getChildren(id) { return this.#index.getChildren(id); }
    getLabel(id) { return this.#index.getLabel(id); }
    getBranch(id) { return this.#index.getBranch(id); }
    buildContextEntries() { return this.#index.buildContextEntries(); }
    buildSessionProjection() { return this.#index.buildSessionProjection(); }
    buildSessionContext() { return this.#index.buildSessionContext(); }
    getTree() {
        if (!this.#records) return this.#index.getTree();
        return this.#sdk.SessionManager.inMemory(this.getCwd(), undefined,
            [this.getHeader(), ...this.getHydratedEntries(this.getEntries())]).getTree();
    }
    // Pi's synchronous JSONL exporter reads getBranch(), also used in hot
    // context paths. Hydrate that read only for the duration of this export.
    exportToJsonl(session, outputPath) {
        this.#exporting = true;
        try { return session.exportToJsonl(outputPath); }
        finally { this.#exporting = false; }
    }
    forSession() {
        // Pi's navigation and export APIs expect full payloads. Keep ordinary
        // active projections on the lightweight index; hydrate only explicit reads.
        const view = { history: this };
        for (const key of Object.getOwnPropertyNames(HistoryManager.prototype)) {
            if (key !== "constructor") view[key] = this[key].bind(this);
        }
        view.getBranch = id => this.#exporting ? this.getHydratedEntries(this.getBranch(id), true) : this.getBranch(id);
        view.getEntry = id => this.hydratedEntryResolver()(this.getEntry(id));
        view.getEntries = () => this.getHydratedEntries(this.getEntries());
        return view;
    }
}

export function historyManager(sdk, manager) {
    return manager instanceof HistoryManager ? manager : manager.history ?? new HistoryManager(sdk, manager);
}

export function historyCommand(sdk, session, command) {
    const manager = session.sessionManager.history ?? session.sessionManager;
    const toMessages = sdk.sessionEntryToContextMessages;
    const branch = () => manager.getHydratedBranch?.() ?? manager.getBranch();
    if (command.type === "get_entries") {
        let entries = manager.getEntries();
        if (command.since !== undefined) {
            const start = entries.findIndex(e => e.id === command.since);
            if (start < 0) throw new Error(`Entry not found: ${command.since}`);
            entries = entries.slice(start + 1);
        }
        return { entries: manager.getHydratedEntries?.(entries) ?? entries, leafId: manager.getLeafId() };
    }
    if (command.type === "get_image") {
        if (typeof command.sha256 === "string") {
            const hit = findHistoryImage(manager.getBranch().flatMap(toMessages), command.sha256)
                ?? findHistoryImage(branch().flatMap(toMessages), command.sha256);
            if (hit) return hit;
        }
        throw new Error("image_not_found");
    }
    if (command.type !== "get_messages") throw new Error(`Unknown history command: ${command.type}`);
    const prepare = command.images === "refs" ? historyImageRefs : messages => messages;
    if (command.history === true && typeof command.maxBytes === "number") {
        const page = historyPage(manager.getBranch(), toMessages, {
            after: command.after, maxBytes: command.maxBytes, prepare, hydrate: manager.hydratedEntryResolver?.(),
        });
        if (!page) throw new Error("history_changed");
        return page;
    }
    return { messages: prepare(command.history === true ? branch().flatMap(toMessages) : session.messages) };
}

// A separate settings view for createAgentSession. Keep the stock settings
// instance as the sole reader/writer: the retention adjustment is per-request,
// never a persisted preference or a change to Pi's SettingsManager.
export function historySettings(sdk, currentManager, settings) {
    const view = {
        getCompactionSettings(model) {
            return historyCompactionSettings(sdk, currentManager(), settings.getCompactionSettings(model));
        },
    };
    for (const key of Object.getOwnPropertyNames(sdk.SettingsManager.prototype)) {
        if (key !== "constructor" && key !== "getCompactionSettings" && typeof settings[key] === "function") {
            view[key] = settings[key].bind(settings);
        }
    }
    return view;
}

// If the entry crossing Pi's retention target is itself larger than that
// target, ask Pi to keep just the following complete turns. This adjustment
// must happen before preparation (which could otherwise find nothing to cut).
export function historyCompactionSettings(sdk, manager, settings) {
    if (!manager || !settings.keepRecentTokens) return settings;
    const { entries } = manager.buildSessionProjection();
    let tokens = 0, newerTurnTokens;
    for (let i = entries.length - 1; i >= 0; i--) {
        const { sourceEntry, messages } = entries[i];
        if (sourceEntry.type === "compaction") continue;
        const size = messages.reduce((sum, m) => sum + sdk.estimateTokens(m), 0);
        tokens += size;
        if (tokens >= settings.keepRecentTokens) {
            if (size > settings.keepRecentTokens && newerTurnTokens) return { ...settings, keepRecentTokens: newerTurnTokens };
            break;
        }
        if (messages.some(m => ["user", "bashExecution", "custom", "branchSummary"].includes(m.role))) newerTurnTokens = tokens;
    }
    return settings;
}

function combineUsage(first, second) {
    const sum = (a, b) => Object.fromEntries([...new Set([...Object.keys(a), ...Object.keys(b)])]
        .filter(key => typeof a[key] === "number" || typeof b[key] === "number")
        .map(key => [key, (a[key] ?? 0) + (b[key] ?? 0)]));
    return { ...sum(first, second), cost: { ...sum(first.cost, second.cost),
        totalFromProvider: first.cost.totalFromProvider === true && second.cost.totalFromProvider === true } };
}

// A switch can leave even one tool result larger than the new window. Split the
// serialized conversation, never the session entries. Only the final response
// reaches pi's checkpoint writer.
async function windowedSummary(ai, model, conversation, previous, render, complete, signal) {
    const window = model.contextWindow;
    const reserve = Math.min(model.maxTokens || 16384, 16384, Math.floor(window / 4));
    let usage;
    let offset = 0;
    do {
        signal?.throwIfAborted();
        const overhead = Buffer.byteLength(render("", previous));
        // Estimate two UTF-8 bytes per token, charging the prompt and running
        // summary at one per byte. Provider tokenization can still be denser.
        const budget = window - reserve - 1024 - overhead;
        if (budget <= 0) throw new Error("Compaction instructions and prior summary exceed the model window");
        let size = Math.min(conversation.length - offset, budget * 2);
        while (true) {
            let end = offset + size;
            if (end < conversation.length && /[\uD800-\uDBFF]/.test(conversation[end - 1])) end--;
            if (end === offset && offset < conversation.length) throw new Error("Model window too small for compaction");
            const part = conversation.slice(offset, end);
            if (Buffer.byteLength(part) > budget * 2) {
                size = Math.floor(size / 2);
                continue;
            }
            const response = await complete(render(part, previous), offset || end < conversation.length ? reserve : undefined);
            signal?.throwIfAborted();
            if (response.stopReason === "error" && ai.isContextOverflow(response, window) && size > 1) {
                size = Math.floor(size / 2);
                continue;
            }
            if (response.stopReason !== "stop" || response.content.some(block => block.type === "toolCall")) {
                if (response.stopReason === "aborted") throw new Error("Compaction aborted");
                return response; // pi reports provider, length and tool-call failures
            }
            previous = response.content.filter(block => block.type === "text").map(block => block.text).join("\n");
            if (!previous.trim()) throw new Error("Compaction returned an empty summary");
            usage = usage ? combineUsage(usage, response.usage) : response.usage;
            offset = end;
            if (offset === conversation.length) return { ...response, usage };
            break;
        }
    } while (offset < conversation.length);
}

// Use Pi's compaction API for prompt construction, retries, split turns, file
// lists and result validation. Its stream argument is local to this request;
// provider traffic for other tasks is never intercepted. Locate the exact
// serialized input rather than looking for end delimiters in untrusted text.
export function windowedCompact(sdk, ai, preparation, model, apiKey, headers, instructions, signal, thinking,
    stream = ai.streamSimple, env, retry, callbacks, sessionId) {
    const summaryStream = (target, context, options) => ({ result: async () => {
        const user = context.messages.find(message => message.role === "user");
        const prompt = user.content[0].text;
        const prefix = prompt.startsWith("# Conversation\n");
        const messages = prefix ? preparation.turnPrefixMessages : preparation.messagesToSummarize;
        const conversation = sdk.serializeConversation(sdk.convertToLlm(messages));
        const start = (prefix ? "# Conversation\n" : "<conversation>\n").length;
        if (!prompt.startsWith(conversation, start)) throw new Error("Pi summary does not contain the prepared conversation");
        const before = prompt.slice(0, start);
        const after = prompt.slice(start + conversation.length);
        const render = (part, progress) => before + part + after + (progress
            ? `\n\nUpdate this running summary with the next portion above. Retain prior progress:\n${progress}` : "");
        const complete = (text, maxTokens) => {
            const request = { ...context, messages: context.messages.map(m => m === user
                ? { ...m, content: [{ type: "text", text }] } : m) };
            // Retry just this slice. Retrying sdk.compact itself would repeat
            // completed provider calls and lose their accumulated usage.
            return ai.retryAssistantCall(async () => {
                const response = await stream(target, request, maxTokens ? { ...options, maxTokens } : options);
                return response.result();
            }, retry, signal, callbacks);
        };
        return windowedSummary(ai, target, conversation, undefined, render, complete, signal);
    } });
    return sdk.compact(preparation, model, apiKey, headers, instructions, signal, thinking,
        summaryStream, env, undefined, undefined, sessionId);
}

// Register after context trimming: compact exactly the preparation extensions
// agreed on. Pi owns the one durable compaction and all context refreshes.
export function historyExtension(sdk, ai, currentSession) {
    return pi => {
        pi.on("session_before_compact", async (event, ctx) => {
            const session = currentSession();
            if (!session?.model) return;
            try {
                let { model, thinkingLevel } = session;
                if (model.api === "pi-virtual") {
                    ({ model, thinkingLevel } = await session.modelRuntime.resolveModel(model, sdk.convertToLlm(session.messages),
                        { reason: "direct", thinkingLevel, signal: event.signal }));
                }
                const compaction = await windowedCompact(sdk, ai, event.preparation, model, undefined, undefined,
                    event.customInstructions, event.signal, thinkingLevel, session.agent.streamFunction,
                    undefined, session.settingsManager.getRetrySettings());
                sdkSummaryDetails.add(compaction.details);
                return { compaction };
            } catch (error) {
                // A thrown handler falls through to Pi's single-request compactor.
                // Never retry a failed chunk as a new, unbounded request.
                if (!event.signal.aborted) ctx.ui.notify(error.message, "error");
                return { cancel: true };
            }
        });
    };
}
