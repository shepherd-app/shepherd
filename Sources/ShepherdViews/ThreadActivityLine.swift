import SwiftUI
#if os(macOS)
import AppKit
#endif
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// One call's full output ("… n more lines", Open Output), or its raw arguments, as an activity line's sheet shows it.
public struct ThreadToolOutput: Identifiable, Sendable {
    public let id = UUID()
    public let title: String
    public let text: String
    public let truncated: Bool
}

/// One burst of tool work as an activity line (SHThread and MobileThread boards), on every platform. Expanding it shows its calls
/// on a rail; an edit or write opens review at its file, any other call expands to its output. The context menu (and ⌥-click on
/// the Mac) shows the raw call. `sheet` draws the full output in the app's own sheet.
public struct ThreadActivityLine<OutputSheet: View>: View, Equatable {
    let burst: NativeActivityBurst
    /// Opens review at a file an edit or write touched.
    let review: ((String) -> Void)?
    /// False while the thread is kept mounted behind the one on screen: it presents nothing.
    let presents: Bool
    private let didPrepareInputs: ((Int) -> Void)?
    /// Renders images returned by computer-use calls inside the expanded activity details.
    private let imageDetails: ((NativeActivityCall) -> AnyView)?
    private let hasImageDetails: Bool
    private let outputSheet: (ThreadToolOutput, @escaping () -> Void) -> OutputSheet
    @State private var expanded: Bool
    @State private var expandedCalls: Set<String>
    @State private var seedScripts = true
    @State private var sheet: ThreadToolOutput?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// `expanded` and `expandedCalls` open the line, and calls in it, from the start. `didPrepareInputs` is an instance-local
    /// diagnostic: how many calls an opened line prepared.
    public init(burst: NativeActivityBurst, review: ((String) -> Void)? = nil, expanded: Bool = false, expandedCalls: Set<String> = [],
                presents: Bool = true, didPrepareInputs: ((Int) -> Void)? = nil,
                imageDetails: ((NativeActivityCall) -> AnyView)? = nil,
                @ViewBuilder sheet: @escaping (ThreadToolOutput, @escaping () -> Void) -> OutputSheet) {
        self.burst = burst
        self.review = review
        self.presents = presents
        self.didPrepareInputs = didPrepareInputs
        self.imageDetails = imageDetails
        hasImageDetails = imageDetails != nil
        outputSheet = sheet
        _expanded = State(initialValue: expanded)
        _expandedCalls = State(initialValue: expandedCalls)
    }

    nonisolated public static func == (lhs: ThreadActivityLine, rhs: ThreadActivityLine) -> Bool {
        lhs.burst == rhs.burst && (lhs.review == nil) == (rhs.review == nil) && lhs.presents == rhs.presents
            && lhs.hasImageDetails == rhs.hasImageDetails
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // A call the model is still writing says how much of its arguments came (ResponseVisibility › A).
            SHActivityLine(kind: kind, label: burst.label, meta: burst.meta, status: status, isExpanded: expanded,
                           accessibilityLabel: burst.accessibilityLabel,
                           action: burst.expandable ? toggle : nil, received: burst.received,
                           headline: burst.state == .done && burst.calls.last?.stopped != true
                               ? SHActivityLine.Headline(diff: burst.diff.map { SHCallDiff(added: $0.added, removed: $0.removed) }, meta: burst.metaRest) : nil)
            if expanded {
                // The mounted disclosure state, not the initializer's seed, owns preparation.
                ActivityCallDetails(calls: burst.calls, steps: burst.steps, review: review, expandedCalls: $expandedCalls,
                                    seedScripts: $seedScripts, sheet: $sheet, didPrepareInputs: didPrepareInputs, imageDetails: imageDetails)
                    .padding(.vertical, SH.Space.xxs)
                    .shTransition(.disclosure)
            }
        }
        .sheet(item: Binding(get: { presents ? sheet : nil }, set: { if presents { sheet = $0 } })) { output in
            outputSheet(output) { sheet = nil }
        }
    }

    private var kind: SHActivityLine.Kind {
        switch burst.kind {
        case .explore: .explore
        case .edit: .edit
        case .run: .run
        case .subagents: .subagents
        case .drew: burst.isBoardUpdate ? .edit : .drew
        case .checked: .checked
        case .lookedAt: .lookedAtDesign
        case .browser: .browser
        case .computer: .computer
        case .other: .other
        }
    }

    private var status: SHActivityLine.Status {
        switch burst.state {
        case .done: .done
        case .failed: .failed
        case .running: .live(since: burst.startedAt.map { Date(timeIntervalSince1970: $0 / 1000) }, tail: burst.tail)
        }
    }

    /// A click on this line: the whole thread eases around the calls as they open, so the
    /// change animates as one transaction rather than from a container.
    private func toggle() {
        SHRenderProbe.scrollEvent("thread.write.L9", "activity.disclosure", kind: "layout")
        withAnimation(SH.Motion.disclosure.animation(reduceMotion: reduceMotion)) {
            if !expanded { seedScripts = true }
            expanded.toggle()
        }
    }
}

/// Exists only while its activity line is open. No input cache survives a collapsed update;
/// every opening receives the current arguments, including an initially-expanded preview.
private struct ActivityCallDetails: View {
    let calls: [NativeActivityCall]
    /// The calls and thoughts in the order they happened.
    let steps: [NativeActivityStep]
    let review: ((String) -> Void)?
    private let inputRows: [String: SHActivityCallRow]
    private let inputTexts: [String: String]
    private let imageDetails: ((NativeActivityCall) -> AnyView)?
    @Binding var expandedCalls: Set<String>
    @Binding var seedScripts: Bool
    @Binding var sheet: ThreadToolOutput?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(calls: [NativeActivityCall], steps: [NativeActivityStep], review: ((String) -> Void)?, expandedCalls: Binding<Set<String>>,
         seedScripts: Binding<Bool>, sheet: Binding<ThreadToolOutput?>, didPrepareInputs: ((Int) -> Void)?,
         imageDetails: ((NativeActivityCall) -> AnyView)?) {
        self.calls = calls
        self.steps = steps
        self.review = review
        _expandedCalls = expandedCalls
        _seedScripts = seedScripts
        _sheet = sheet
        self.imageDetails = imageDetails
        #if DEBUG
        didPrepareInputs?(calls.count)
        #endif
        var inputs: [String: SHActivityCallRow] = [:]
        var texts: [String: String] = [:]
        for call in calls {
            // GXExpanded lists the calls alone: a call's arguments stay one click away (Show Call, or ⌥-click), a script opens in its line.
            guard call.name == "codemode", let data = call.arguments?.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = object["code"] as? String, !text.isEmpty else { continue }
            let id = "\(call.id):input"
            let lines = text.components(separatedBy: "\n")
            inputs[id] = SHActivityCallRow(
                id: id, label: "script", detail: "JavaScript",
                output: Array(lines.prefix(NativeActivityCall.outputHeadLines)),
                moreLines: max(0, lines.count - NativeActivityCall.outputHeadLines),
                accessibilityLabel: "\(call.name) script")
            texts[id] = text
        }
        inputRows = inputs
        inputTexts = texts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.xxs) {
            SHActivityCalls(steps: steps.flatMap { step -> [SHActivityStep] in
                switch step {
                case .thought(let thought):
                    // Built when the line opens; a thought is short.
                    return [.thought(SHActivityThought(id: thought.id, blocks: ProseBlocks.styled(thought.blocks)))]
                case .call(let call):
                    if var input = inputRows["\(call.id):input"] {
                        // Synchronous default for first paint/ImageRenderer; onAppear commits it for
                        // subsequent user toggles, without mutating observable state during rendering.
                        input.isExpanded = expandedCalls.contains(input.id) || (seedScripts && input.label == "script")
                        return [.call(input), .call(row(call))]
                    }
                    return [.call(row(call))]
                }
            }, onSelect: select, onShowAll: showOutput) { row in
                if let call = calls.first(where: { $0.id == row.id }) { menu(call) }
            }
            if let imageDetails {
                ForEach(calls.filter { !$0.observationImages.isEmpty }) { call in
                    imageDetails(call)
                }
            }
        }
        .onAppear(perform: seedInputDisclosure)
    }

    private func seedInputDisclosure() {
        guard seedScripts else { return }
        for input in inputRows.values where input.label == "script" { expandedCalls.insert(input.id) }
        seedScripts = false
    }

    private func row(_ call: NativeActivityCall) -> SHActivityCallRow {
        let open = expandedCalls.contains(call.id)
        return SHActivityCallRow(
            id: call.id, label: call.rowVerb, detail: call.detail, isPath: call.isPath, stat: call.stat,
            diff: call.kind == .edit && !call.failed ? SHCallDiff(added: call.added, removed: call.removed) : nil, failed: call.failed,
            // A failure a later call went on from is drawn like any stat; only one that ends the line is red.
            settled: call.failed && call.id != calls.last?.id,
            output: open ? call.outputHead : [], moreLines: max(0, call.outputLineCount - call.outputHead.count),
            truncated: call.truncated, isExpanded: open,
            // An edit's or write's file, or the one a read read: their rows offer Open in (OpenInD).
            filePath: call.path ?? (call.explore == .read && call.isPath ? call.detail : nil),
            accessibilityLabel: [call.kind == .other || call.kind == .subagents ? call.rowVerb : call.label, call.detail, call.stat, call.failed ? "failed" : nil].compactMap { $0 }.joined(separator: ", "))
    }

    private func select(_ id: String) {
        // Also covers a quick reopen before the outgoing disclosure transition unmounted.
        seedInputDisclosure()
        if inputTexts[id] != nil {
            SHRenderProbe.scrollEvent("thread.write.L9", "activity.inputDisclosure", target: id, kind: "layout")
            withAnimation(SH.Motion.disclosure.animation(reduceMotion: reduceMotion)) {
                if expandedCalls.remove(id) == nil { expandedCalls.insert(id) }
            }
            return
        }
        guard let call = calls.first(where: { $0.id == id }) else { return }
        if Self.wantsRawCall, let arguments = call.arguments {
            sheet = ThreadToolOutput(title: "\(call.name) · call", text: arguments, truncated: false)
            return
        }
        if call.kind == .edit, let path = call.path, let review {
            review(path)
        } else if call.expandable {
            SHRenderProbe.scrollEvent("thread.write.L9", "activity.callDisclosure", target: id, kind: "layout")
            withAnimation(SH.Motion.disclosure.animation(reduceMotion: reduceMotion)) {
                if expandedCalls.remove(id) == nil { expandedCalls.insert(id) }
            }
        }
    }

    /// ⌥-click, on the Mac.
    private static var wantsRawCall: Bool {
        #if os(macOS)
        NSEvent.modifierFlags.contains(.option)
        #else
        false
        #endif
    }

    private func showOutput(_ id: String) {
        if let text = inputTexts[id], let input = inputRows[id] {
            sheet = ThreadToolOutput(title: input.accessibilityLabel, text: text, truncated: false)
            return
        }
        guard let call = calls.first(where: { $0.id == id }) else { return }
        sheet = ThreadToolOutput(title: "\(call.name) · \(call.detail)", text: call.output, truncated: call.truncated)
    }

    @ViewBuilder private func menu(_ call: NativeActivityCall) -> some View {
        if let arguments = call.arguments {
            item("Show Call", "curlybraces") { sheet = ThreadToolOutput(title: "\(call.name) · call", text: arguments, truncated: false) }
        }
        if call.kind == .edit, let path = call.path, let review {
            item("Review \((path as NSString).lastPathComponent)", "doc.text.magnifyingglass") { review(path) }
        }
        if !call.output.isEmpty {
            item("Open Output", "text.alignleft") { showOutput(call.id) }
            item("Copy Output", "doc.on.doc") { copyToClipboard(call.output) }
        }
    }

    /// A menu item, with its icon on iOS, whose menus have them; the Mac's thread menus are words alone.
    private func item(_ title: String, _ systemImage: String, action: @escaping () -> Void) -> some View {
        #if os(iOS)
        Button(title, systemImage: systemImage, action: action)
        #else
        Button(title, action: action)
        #endif
    }
}
