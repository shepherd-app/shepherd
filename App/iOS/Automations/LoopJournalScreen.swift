import SwiftUI
import ShepherdUI
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote

/// A Goal loop's journal (LoopPhone's Journal ▸ All; pushed): every entry newest first, by kind
/// (All, Lessons, Picks, Readings), a page at a time. A long press pins an entry into every step's
/// prompt or deletes it; Add note writes one of your own.
struct LoopJournalScreen: View {
    let key: AutomationKey
    @Environment(MobileHosts.self) private var hosts
    @Environment(MobileNavigator.self) private var navigator
    @State private var filter: LoopJournalFilter = .all
    @State private var addingNote = false
    @State private var note = ""
    @State private var loadingOlder = false

    var body: some View {
        let store = AutomationsStore.of(hosts)
        let record = store.visibleLoop(key)
        let kinds = LoopWords.kinds(filter)
        let entries = (record?.journal ?? []).filter { kinds?.contains($0.kind) ?? true }.map { LoopEntryLine.make($0) }
        let canEdit = store.model.row(key)?.abilities.edit ?? false
        ScrollView {
            LazyVStack(alignment: .leading, spacing: MobileLayout.blockSpacing) {
                SHTouchSegments("Show", selection: $filter, options: LoopJournalFilter.allCases.map { ($0, $0.title) })
                if let failure = store.failure {
                    SHBanner(.failed, title: failure.message) {
                        Button("OK") { store.failure = nil }.buttonStyle(.shTouchPill)
                    }
                }
                if let problem = record?.problem {
                    SHBanner(.failed, title: "Part of the journal couldn’t be read", message: problem, stacked: true) { EmptyView() }
                }
                if filter == .all {
                    ForEach(LoopDeliveryReview.history(record?.cycles ?? [], runs: store.details[key]?.runs ?? [])) { attempt in
                        SHBanner(.failed, title: attempt.title, message: attempt.message, stacked: true) {
                            Button("Open original thread") {
                                if let agent = attempt.agent {
                                    navigator.open(.thread(AgentRef(host: key.host, agent: agent)))
                                }
                            }
                            .disabled(attempt.agent == nil)
                            .buttonStyle(.shTouchPill)
                        }
                    }
                }
                if record == nil {
                    Text("Reading the journal…").shText(.caption).shShimmer(active: true)
                } else if entries.isEmpty {
                    SettingsFootnote(filter == .all ? LoopWords.noEntries : "No \(filter.title.lowercased()) yet.")
                } else {
                    SHListCard {
                        ForEach(entries) { entry in
                            LoopJournalRow(leading: entry.day, leadingDetail: entry.time, title: entry.title, detail: entry.detail,
                                           leadingWidth: MobileLayout.loopJournalDayWidth, pinned: entry.pinned,
                                           pin: canEdit ? { store.sendLoopControl(key, .pinEntry(id: entry.id, pinned: !entry.pinned)) } : nil,
                                           delete: canEdit ? { store.sendLoopControl(key, .deleteEntry(id: entry.id)) } : nil)
                                .padding(.horizontal, MobileLayout.settingsRowInset)
                        }
                    }
                }
                if record?.journalHasMore == true {
                    Button(loadingOlder ? "Reading…" : "Show older entries") {
                        loadingOlder = true
                        Task {
                            await store.loadOlderJournal(key)
                            loadingOlder = false
                        }
                    }
                    .buttonStyle(.settingsLink(.dim))
                    .disabled(loadingOlder)
                }
                SettingsFootnote("Every step reads the newest entries, every lesson and what you pin. Long-press an entry to pin or delete it.")
            }
            .padding(MobileLayout.gutter)
            .frame(maxWidth: MobileLayout.automationDetailMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .background(Color.sh.bgWindow)
        .refreshable { await store.loadLoop(key) }
        .navigationTitle("Journal")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if canEdit {
                ToolbarItem(placement: .primaryAction) {
                    Button("Add note", systemImage: "square.and.pencil") { addingNote = true }
                }
            }
        }
        .alert("Add a note", isPresented: $addingNote) {
            TextField("Don’t touch the payment SDK until Q1", text: $note)
            Button("Cancel", role: .cancel) { note = "" }
            Button("Add") {
                let text = note.trimmingCharacters(in: .whitespacesAndNewlines)
                note = ""
                if !text.isEmpty { store.sendLoopControl(key, .addNote(text: text)) }
            }
        } message: {
            Text("Every step of this loop reads it in its journal.")
        }
        .task(id: key) { await store.loadLoop(key) }
    }
}
