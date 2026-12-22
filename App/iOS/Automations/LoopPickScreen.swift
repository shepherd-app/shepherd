import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A Goal loop's waiting Pick (LoopPickPhone; presented): the suggestion it solves and why, its
/// options with the recommended one chosen, Build, and Answer in my own words. The pick carries the
/// cycle's revision: if the cycle moved on while it was open, the host refuses it, the loop is
/// read again and the sheet says so. Once the cycle no longer waits, the sheet says that instead.
struct LoopPickScreen: View {
    let key: AutomationKey
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @State private var chosen: String?
    @State private var ownWords = false
    @State private var text = ""
    @State private var sending = false
    @State private var notice: String?
    @FocusState private var typing: Bool

    /// The iPad's form sheet, sized to its content (`PresentedSheet`); the phone's sheet is full height.
    private var fitted: Bool { navigator.layout == .pad }

    var body: some View {
        let store = AutomationsStore.of(hosts)
        let cycle = store.loops[key]?.latest
        let pick = cycle.flatMap { $0.phase == .picking ? LoopPickModel.make($0) : nil }
        ScrollView {
            VStack(alignment: .leading, spacing: MobileLayout.sectionSpacing) {
                if let notice {
                    SHBanner(.attention, title: notice) { EmptyView() }
                }
                if let cycle, let pick {
                    options(pick, cycle: cycle)
                    // iPad's form is as tall as what it holds: its buttons follow the options rather than float over them.
                    if fitted { buttons(pick, cycle: cycle, store: store) }
                } else if cycle != nil || store.loops[key] != nil {
                    SettingsFootnote("Nothing waits on a pick now. The loop shows where its cycle stands.")
                } else {
                    Text("Reading the options…").shText(.caption).shShimmer(active: true)
                }
            }
            .padding(MobileLayout.gutter)
            .frame(maxWidth: MobileLayout.homeMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color.sh.bgWindow)
        .safeAreaInset(edge: .bottom) {
            if !fitted, let cycle, let pick { buttons(pick, cycle: cycle, store: store).floatingBarFade() }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark") { navigator.dismissPresented() }
                    .labelStyle(.iconOnly)
            }
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(pick?.title ?? "Pick").font(.sh(.ui, weight: .semibold)).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
                    Text(cycle.map { "Pick an option · cycle \($0.number)" } ?? "Pick an option")
                        .font(.sh(.caption)).foregroundStyle(Color.sh.textSecondary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: key) { await store.loadLoop(key) }
    }

    private func options(_ pick: LoopPickModel, cycle: LoopCycle) -> some View {
        let selected = chosen ?? pick.preselected
        return VStack(alignment: .leading, spacing: SH.Space.l) {
            if let lead = pick.lead, !lead.isEmpty {
                Text(lead).shText(.body).foregroundStyle(Color.sh.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            SettingsCard {
                ForEach(pick.options) { option in
                    LoopOptionRow(letter: option.letter, title: option.title, summary: option.summary, facts: option.facts,
                                  recommended: option.recommended, selected: !ownWords && selected == option.id) {
                        chosen = option.id
                        ownWords = false
                    }
                    .padding(.horizontal, MobileLayout.settingsRowInset)
                }
            }
            if ownWords {
                TextField("What to build instead", text: $text, axis: .vertical)
                    .font(.sh(.body))
                    .lineLimit(3...8)
                    .focused($typing)
                    .padding(SH.Space.l)
                    .background(Color.sh.bgRaised, in: RoundedRectangle(cornerRadius: SHListMetrics.cardRadius))
                    .accessibilityLabel("Your own words")
            }
            SettingsFootnote("Building opens a thread in a new worktree and ends at a pull request. Nothing merges until you review it.")
        }
    }

    /// Build X (or Build what I wrote), and Answer in my own words.
    private func buttons(_ pick: LoopPickModel, cycle: LoopCycle, store: AutomationsStore) -> some View {
        let option = pick.options.first { $0.id == (chosen ?? pick.preselected) }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(spacing: SH.Space.m) {
            Button(ownWords ? "Build what I wrote" : "Build \(option?.letter ?? "")") {
                send(cycle, optionID: ownWords ? nil : option?.id, text: ownWords ? words : nil, store: store)
            }
            .buttonStyle(.settingsPrimary)
            .frame(maxWidth: .infinity)
            .disabled(sending || (ownWords ? words.isEmpty : option == nil))
            Button(ownWords ? "Pick an option instead" : "Answer in my own words") {
                ownWords.toggle()
                typing = ownWords
            }
            .buttonStyle(.settingsLink(.dim))
        }
        .padding(.horizontal, fitted ? 0 : MobileLayout.gutter)
        .padding(.vertical, SH.Space.m)
        .frame(maxWidth: MobileLayout.homeMaxWidth)
        .frame(maxWidth: .infinity)
    }

    private func send(_ cycle: LoopCycle, optionID: String?, text: String?, store: AutomationsStore) {
        sending = true
        notice = nil
        Task {
            defer { sending = false }
            do {
                try await store.pick(key, cycle: cycle, optionID: optionID, text: text)
                navigator.dismissPresented()
            } catch {
                notice = (error as? LoopControlFailure)?.message ?? String(describing: error)
            }
        }
    }
}
