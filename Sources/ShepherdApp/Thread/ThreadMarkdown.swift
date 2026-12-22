import SwiftUI
import AppKit
import ShepherdUI
import ShepherdViews
import ShepherdRemote
import ShepherdSessions

/// A local file link in prose opens in the app its type opens in (Settings ▸ Advanced, or a pick from Open in); its menu offers the others.
extension SHProseFileLinks {
    @MainActor static let app = SHProseFileLinks(
        editorName: { url in EditorOpener.application(for: url, editor: AppSettings.shared.editor(for: url)).map(EditorOpener.name(of:)) ?? "Editor" },
        editors: {
            EditorOpener.installedEditors().compactMap { app in
                Bundle(url: app)?.bundleIdentifier.map { SHFileEditor(id: $0, name: EditorOpener.name(of: app)) }
            }
        },
        open: { url, editor in ShepherdViewModel.openInEditor(url, editor: editor ?? AppSettings.shared.editor(for: url)) },
        reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) })
}

/// Agent prose: the turn's parsed Markdown drawn a chunk at a time (`SHProseChunks`), each by
/// `SHAgentProse` with fenced code highlighted. Blocks are parsed and chunked once per turn
/// (`NativeTurnPresentation`); inline runs are styled once per text (`SHProseInline`). Every chunk
/// is laid out unless the reply is giant (`NativeProse.isGiant`): then only its tail is, and the
/// chunks before it are built as they scroll into view.
struct Prose: View, Equatable {
    let prose: NativeProse
    var maxWidth: CGFloat = AppLayout.proseMaxWidth
    /// A streaming reply is writing the last fenced block (still open): it is colored as it
    /// grows (`CodeHighlightThrottle`), and in full once it is finished.
    var writingFence = false

    static func == (lhs: Prose, rhs: Prose) -> Bool {
        lhs.prose == rhs.prose && lhs.maxWidth == rhs.maxWidth && lhs.writingFence == rhs.writingFence
    }

    init(prose: NativeProse, maxWidth: CGFloat = AppLayout.proseMaxWidth, writingFence: Bool = false) {
        self.prose = prose
        self.maxWidth = maxWidth
        self.writingFence = writingFence
    }

    /// Chunks `blocks` here, on every call: a view that redraws keeps a `NativeProse` and passes that.
    init(blocks: [NativeMarkdownBlock], maxWidth: CGFloat = AppLayout.proseMaxWidth, writingFence: Bool = false) {
        self.init(prose: NativeProse(blocks), maxWidth: maxWidth, writingFence: writingFence)
    }

    /// Parses `text` here, on every call.
    init(text: String, maxWidth: CGFloat = AppLayout.proseMaxWidth) {
        self.init(prose: NativeProse(nativeMarkdownParse(text)), maxWidth: maxWidth)
    }

    var body: some View {
        let last = prose.chunks.last?.id
        SHProseChunks(prose.chunks, id: \.id, continuesList: \.continuesList, estimatedHeight: \.height, eagerTail: prose.eagerTail) { chunk in
            ProseChunk(chunk: chunk, maxWidth: maxWidth, writingFence: writingFence && chunk.id == last).equatable()
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
    }
}

/// One chunk of a reply's prose: the blocks `SHProseChunk` draws, their inline runs gated off the
/// main actor when a large text lands (`ProseInlineGate`). Equatable, so a chunk that did not
/// change is not drawn again.
struct ProseChunk: View, Equatable {
    let chunk: NativeProseChunk
    let maxWidth: CGFloat
    let writingFence: Bool
    /// Large new inline text is parsed off the main actor while the last blocks stay drawn.
    @State private var gate = ProseInlineGate()
    @State private var landed = 0

    static func == (lhs: ProseChunk, rhs: ProseChunk) -> Bool {
        lhs.chunk == rhs.chunk && lhs.maxWidth == rhs.maxWidth && lhs.writingFence == rhs.writingFence
    }

    var body: some View {
        let _ = SHRenderProbe.tick("prose.chunk")
        let _ = landed
        let shown = gate.blocks(for: chunk.blocks) { [$landed] in $landed.wrappedValue &+= 1 }
        SHProseChunk<HighlightedCodeBlock>(Self.parts(of: chunk, drawing: ProseBlocks.styled(shown.blocks, inline: shown.attributed)),
                                           writingFence: writingFence)
            .frame(maxWidth: maxWidth, alignment: .leading)
    }

    /// `blocks` under the chunk's part ids, by position, so each block keeps its view while the reply grows at its end. Blocks past
    /// the chunk's last part (a longer text an inline parse still pending keeps drawn) take the ordinals after it.
    static func parts(of chunk: NativeProseChunk, drawing blocks: [SHProseBlock]) -> [SHProsePart] {
        let ids = chunk.parts.map(\.id)
        return blocks.enumerated().map { offset, block in
            let id = ids.indices.contains(offset)
                ? SHProsePart.ID(block: ids[offset].block, stretch: ids[offset].stretch)
                : SHProsePart.ID(block: (ids.last?.block ?? -1) + offset - ids.count + 1, stretch: 0)
            return SHProsePart(id: id, block: block)
        }
    }
}

/// A fenced block, plain on its first frame and syntax colored once tree-sitter has run off the
/// main actor in the block's task. Results are cached, so a block that scrolls back in is
/// colored at once. A block a reply is still writing (`writing`) is colored again at most every
/// 250 ms and only up to its last complete line (`CodeHighlightThrottle`), by a stream that gives
/// tree-sitter the lines added since: the block keeps its colors, with the new text plain after
/// them, and draws by changing the end of its text. A finished block is colored once, in full.
struct HighlightedCodeBlock: SHProseCode {
    let code: String
    let language: String?
    var writing = false
    /// The colors of the finished block, with the code they color: the block keeps its identity
    /// while a reply streams into it.
    @State private var rendered: CodeHighlightCache.Rendered?
    /// When the block was last colored, while it is being written. A reference: noting it
    /// never redraws the block.
    @State private var lastRender = CodeHighlightThrottle.Last()
    /// The colors of the lines written so far.
    @State private var stream = CodeHighlightStream()
    /// The renders of `stream` that have landed: reading it draws the block again.
    @State private var landed = 0

    /// The state and the throttle are not inputs: a retained block redraws only when its code, language or writing flag changes.
    nonisolated static func == (lhs: HighlightedCodeBlock, rhs: HighlightedCodeBlock) -> Bool {
        lhs.code == rhs.code && lhs.language == rhs.language && lhs.writing == rhs.writing
    }

    private var key: CodeHighlightCache.Key { CodeHighlightCache.Key(fence: code, language: language) }

    private struct TaskKey: Equatable {
        let key: CodeHighlightCache.Key
        let writing: Bool
    }

    var body: some View {
        let _ = SHRenderProbe.tick("code.highlighted")
        let _ = landed
        let key = key
        // A fence being colored line by line is in no cache until it is done.
        let highlighted = writing && stream.isColoring ? nil
            : CodeHighlightCache.colors(for: key, last: rendered, cached: CodeHighlightCache.cached(key))
        SHCodeBlock(key.code, language: language, highlighted: highlighted,
                    colors: highlighted == nil && (writing || stream.isColoring) ? stream.colors(for: key.code) : nil)
            .task(id: TaskKey(key: key, writing: writing)) {
                guard let path = CodeHighlight.path(forFenceLanguage: key.language) else { return }
                if !(stream.isColoring && writing), CodeHighlightCache.cached(key) != nil { return }
                var decision = CodeHighlightThrottle.decide(code: key.code, writing: writing, last: lastRender.value, now: .now)
                if case .wait(let delay) = decision {
                    // A newer chunk cancels this and decides again, with less of the wait left.
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled else { return }
                    decision = CodeHighlightThrottle.decide(code: key.code, writing: writing, last: lastRender.value, now: .now)
                }
                guard case .render(let lines) = decision else { return }
                if let lines {
                    lastRender.value = CodeHighlightThrottle.Render(at: .now, lines: lines)
                    SHRenderProbe.tick("highlight.render")
                    stream.request(code: key.code, lines: lines, path: path) { [$landed] in $landed.wrappedValue &+= 1 }
                    return
                }
                lastRender.inFlight?.cancel()
                SHRenderProbe.tick("highlight.render")
                let style = CodeHighlight.Style.theme
                let work = Task.detached(priority: .userInitiated) { CodeHighlightCache.render(key, style: style) }
                lastRender.inFlight = work
                let value = await work.value
                guard lastRender.inFlight == work, let value else { return }
                lastRender.inFlight = nil
                CodeHighlightCache.store(value, for: key)
                rendered = CodeHighlightCache.Rendered(key: key, value: value)
                stream.finish()
            }
    }
}

/// When a fenced block a reply is still writing is colored again. A pure function of the last
/// render (its time and how many lines it colored) and the code now, so it is tested with
/// injected values.
enum CodeHighlightThrottle {
    static let interval: Duration = .milliseconds(250)

    struct Render: Equatable {
        let at: ContinuousClock.Instant
        let lines: Int
    }

    /// The block's last render, kept by reference, and the full render still running.
    @MainActor final class Last {
        var value: Render?
        var inFlight: Task<AttributedString?, Never>?
    }

    enum Decision: Equatable {
        /// Color it now: its first `lines` lines, or all of it when nil.
        case render(lines: Int?)
        /// A line has been completed since, but the last render was too recent.
        case wait(Duration)
        /// Nothing to color yet: the text grew within its last line.
        case keep
    }

    static func decide(code: String, writing: Bool, last: Render?, now: ContinuousClock.Instant) -> Decision {
        // A finished block is colored once, in full.
        guard writing else { return .render(lines: nil) }
        // The last line is still being written: only the lines before it are complete.
        let complete = code.utf8.count { $0 == UInt8(ascii: "\n") }
        guard complete > (last?.lines ?? 0) else { return .keep }
        guard let last else { return .render(lines: complete) }
        let since = now - last.at
        return since >= interval ? .render(lines: complete) : .wait(interval - since)
    }
}

/// Colored fenced blocks by code and language: rendered anywhere, cached on the main actor.
enum CodeHighlightCache {
    struct Key: Hashable, Sendable {
        var code: String
        var language: String?

        init(code: String, language: String?) {
            self.code = code
            self.language = language
        }

        /// A fence's code as the block draws it: without its leading and trailing newlines.
        init(fence code: String, language: String?) {
            // A fence being written almost never starts or ends with one: then it is the code itself, not a copy.
            let newlines = CharacterSet.newlines
            let trimmed = (code.unicodeScalars.first.map(newlines.contains) ?? false) || (code.unicodeScalars.last.map(newlines.contains) ?? false)
            self.init(code: trimmed ? code.trimmingCharacters(in: newlines) : code, language: language)
        }
    }

    /// A block's colors and the code they color.
    struct Rendered {
        var key: Key
        var value: AttributedString
    }

    /// The colors to draw `key` with: its own once rendered or cached. While a block that grew
    /// (a streaming reply) is colored again, its last colors with the new text plain after
    /// them; colors for other code are never drawn. nil draws the block plain.
    static func colors(for key: Key, last: Rendered?, cached: AttributedString?) -> AttributedString? {
        if let last, last.key == key { return last.value }
        if let cached { return cached }
        guard let last, last.key.language == key.language, key.code.hasPrefix(last.key.code) else { return nil }
        return last.value + AttributedString(String(key.code.dropFirst(last.key.code.count)))
    }

    private final class Entry {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    /// What the cache may hold, by `cost(of:_:)`.
    static let costLimit = 16 * 1024 * 1024

    /// What a run of a colored `AttributedString` holds, measured on a 3,000-line fence: 15,750 runs took 5.7 MB.
    static let runCost = 384

    /// What an entry holds: its code twice (the key and the colored text) and its runs.
    static func cost(of key: Key, _ value: AttributedString) -> Int {
        key.code.utf8.count * 2 + value.runs.count * runCost
    }

    /// Bounded by cost, and by count so that the oldest go first, never everything.
    @MainActor private static let values: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 256
        cache.totalCostLimit = costLimit
        return cache
    }()

    @MainActor private static func name(_ key: Key) -> NSString { "\(key.language ?? "")\n\(key.code)" as NSString }

    @MainActor static func cached(_ key: Key) -> AttributedString? { values.object(forKey: name(key))?.value }

    @MainActor static func store(_ value: AttributedString, for key: Key) {
        // One entry larger than the whole budget would have NSCache evict the others to hold it.
        let cost = cost(of: key, value)
        if cost <= costLimit { values.setObject(Entry(value), forKey: name(key), cost: cost) }
    }

    /// The block's colors, nil when the language has no grammar (the block stays plain) or the
    /// render was cancelled (a newer chunk superseded it). Parses with tree-sitter, so callers
    /// run it off the main actor.
    static func render(_ key: Key, style: CodeHighlight.Style,
                       isCancelled: @Sendable () -> Bool = { Task.isCancelled }) -> AttributedString? {
        guard let path = CodeHighlight.path(forFenceLanguage: key.language), !isCancelled() else { return nil }
        SHRenderProbe.add("highlight.units", key.code.utf16.count)
        let lines = key.code.components(separatedBy: "\n")
        let colored = CodeHighlight.highlightLines(lines, path: path, style: style, isCancelled: isCancelled)
        guard colored.count == lines.count, !isCancelled() else { return nil }
        var joined = AttributedString()
        for (index, line) in colored.enumerated() {
            if isCancelled() { return nil }
            if index > 0 { joined += AttributedString("\n") }
            joined += line
        }
        return joined
    }
}
