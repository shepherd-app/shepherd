import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

/// What the pick sheet shows of a cycle waiting on its Pick (LoopPick).
struct LoopPickModel: Equatable {
    /// "Pick how to cache tax rates per region".
    var title: String
    /// "Checkout latency · cycle 7 · suggestion 1 of 3. The tax service is called on every cart update."
    var subtitle: String
    var options: [LoopOption]
    /// The option chosen when the sheet opens: the recommended one.
    var preselected: String?
    /// The cycle the pick answers, and the revision it was read at.
    var cycle: LoopCycle

    /// Nil unless the cycle waits on a pick with options.
    static func make(loop name: String, cycle: LoopCycle?) -> LoopPickModel? {
        guard let cycle, cycle.phase == .picking, !cycle.options.isEmpty else { return nil }
        let solved = cycle.suggestions.filter { suggestion in cycle.options.contains { $0.suggestionID == suggestion.id } }
        let options = cycle.options.sorted { a, b in
            let ia = solved.firstIndex { $0.id == a.suggestionID } ?? .max, ib = solved.firstIndex { $0.id == b.suggestionID } ?? .max
            return ia != ib ? ia < ib : a.letter < b.letter
        }
        let title: String
        var subtitle = "\(name) · cycle \(cycle.number)"
        if solved.count == 1, let suggestion = solved.first {
            title = "Pick how to " + suggestion.title.prefix(1).lowercased() + suggestion.title.dropFirst()
            let index = (cycle.suggestions.firstIndex { $0.id == suggestion.id } ?? 0) + 1
            subtitle += " · suggestion \(index) of \(cycle.suggestions.count)."
            if !suggestion.impact.isEmpty { subtitle += " " + suggestion.impact }
        } else {
            title = "Pick what to build"
            subtitle += " · \(solved.count) suggestions solved."
        }
        return LoopPickModel(title: title, subtitle: subtitle, options: options,
                             preselected: options.first(where: \.recommended)?.id, cycle: cycle)
    }
}

/// The pick (LoopPick): the cycle's options side by side, the recommended one chosen, your own
/// words instead, Not now, and Build. The pick carries the cycle's revision; a cycle that moved
/// on is read again and the sheet says so.
struct LoopPickSheet: View {
    var vm: ShepherdViewModel
    let key: AutomationKey
    let dismiss: () -> Void

    @State private var chosen: String?
    @State private var words = ""
    @State private var sending = false
    @State private var errorText: String?
    @State private var started = false

    private var model: LoopPickModel? {
        LoopPickModel.make(loop: vm.savedAutomation(key)?.name ?? "Loop", cycle: vm.loopRecords[key]?.latest)
    }

    var body: some View {
        if let model {
            LoopPickContent(model: model, chosen: chosen ?? model.preselected, words: $words, sending: sending, errorText: errorText,
                            choose: { chosen = $0 }, notNow: dismiss, build: { build(model) },
                            openDesign: { ref in
                                dismiss()
                                vm.openDesign(DesignID(rawValue: ref))
                            })
        } else {
            VStack(alignment: .leading, spacing: SH.Space.l) {
                Text("Nothing to pick").font(.sh(.headline)).foregroundStyle(Color.sh.textPrimary)
                Text(errorText ?? "This cycle isn't waiting on a pick any more.")
                    .font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary)
                HStack {
                    Spacer()
                    Button("Close", action: dismiss).buttonStyle(.sh(.secondary)).keyboardShortcut(.defaultAction)
                }
            }
            .padding(SHDialogMetrics.inset)
            .frame(width: SHDialogMetrics.width)
        }
    }

    private func build(_ model: LoopPickModel) {
        guard !sending else { return }
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        let option = text.isEmpty ? chosen ?? model.preselected : nil
        guard option != nil || !text.isEmpty else { return }
        sending = true
        errorText = nil
        Task { @MainActor in
            do {
                try await vm.pickLoopOption(key, cycle: model.cycle, optionID: option, text: text.isEmpty ? nil : text)
                sending = false
                dismiss()
            } catch {
                sending = false
                errorText = String(describing: error)
            }
        }
    }
}

/// The pick sheet's content, with no view model: the previews draw it from fixtures.
struct LoopPickContent: View {
    let model: LoopPickModel
    let chosen: String?
    @Binding var words: String
    var sending = false
    var errorText: String?
    let choose: (String) -> Void
    let notNow: () -> Void
    let build: () -> Void
    let openDesign: (String) -> Void

    private var buildTitle: String {
        if !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Build this" }
        let letter = model.options.first { $0.id == chosen }?.letter
        return letter.map { "Build \($0)" } ?? "Build"
    }

    /// Scope, Risk and Expect, where the option says them.
    static func facts(_ option: LoopOption) -> [LoopFact] {
        [("Scope", option.scope), ("Risk", option.risk), ("Expect", option.expect)].filter { !$0.1.isEmpty }.map { LoopFact($0.0, $0.1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SH.Space.l) {
            VStack(alignment: .leading, spacing: SH.Space.xs) {
                Text(model.title).font(.sh(.headline)).foregroundStyle(Color.sh.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text(model.subtitle).font(.sh(.ui, weight: .regular)).foregroundStyle(Color.sh.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .top, spacing: SH.Space.l) {
                ForEach(model.options) { option in
                    LoopOptionCard(letter: option.letter, title: option.title, summary: option.summary, pros: option.pros, cons: option.cons,
                                   facts: Self.facts(option), recommended: option.recommended,
                                   selected: chosen == option.id && words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                   mockup: option.designRef == nil ? nil : "A design for this option",
                                   openMockup: option.designRef.map { ref in { openDesign(ref) } },
                                   select: { choose(option.id) })
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: SH.Space.l) {
                TextField("Or answer in your own words", text: $words,
                          prompt: Text("Or answer in your own words…").foregroundStyle(Color.sh.textTertiary))
                    .textFieldStyle(.sh)
                    .accessibilityLabel("Your own words")
                Button("Not now", action: notNow)
                    .buttonStyle(.sh(.ghost))
                    .keyboardShortcut(.cancelAction)
                Button(buildTitle, action: build)
                    .buttonStyle(.sh(.primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(sending || (chosen == nil && words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
            Text(errorText ?? (sending ? "Sending your pick…" : "Building opens a thread in a new worktree and ends at a pull request. Nothing merges until you review it."))
                .font(.sh(.caption))
                .foregroundStyle(errorText == nil ? Color.sh.textTertiary : Color.sh.failed)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(SHDialogMetrics.inset)
        .frame(width: LoopPickMetrics.width)
    }
}

enum LoopPickMetrics {
    /// Three option cards side by side (LoopPick).
    static let width: CGFloat = 940
}
