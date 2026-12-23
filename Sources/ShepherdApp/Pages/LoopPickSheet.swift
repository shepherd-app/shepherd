import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSidebar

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
        content
            .onChange(of: vm.loopRecords[key]?.latest?.id) { old, _ in
                guard old != nil else { return }
                chosen = nil
                errorText = LoopPickModel.movedOn
            }
    }

    @ViewBuilder private var content: some View {
        if let model {
            LoopPickContent(model: model, chosen: chosen ?? model.preselected, words: $words, sending: sending, errorText: errorText,
                            choose: { chosen = $0 }, notNow: dismiss, build: { build(model) },
                            openDesign: { ref in
                                dismiss()
                                vm.openDesign(DesignID(rawValue: ref))
                            })
        } else {
            VStack(alignment: .leading, spacing: SH.Space.l) {
                Text(LoopPickModel.goneTitle).font(.sh(.headline)).foregroundStyle(Color.sh.textPrimary)
                Text(LoopPickModel.gone)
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
        model.buildTitle(chosen: chosen, ownWords: !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
                                   facts: LoopPickModel.facts(option).map { LoopFact($0.label, $0.value) }, recommended: option.recommended,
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
            Text(errorText ?? (sending ? "Sending your pick…" : LoopPickModel.footnote))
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
