import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

// The Mac's Orchestrators: one conversation per lead, and a read-only Work inspector for its team. This model owns what the
// window remembers around the shared `OrchestratorClient` (scroll anchors, the pane's search and folds); the client owns
// the host's data. Nothing here starts an agent: a lead exists on the host after its first message.

@MainActor @Observable
final class OrchestratorsModel {
    let client: OrchestratorClient
    /// The host connection this model reads. A new connection builds a new model that carries this one's memory.
    @ObservationIgnored let host: RemoteHostClient
    /// The Work pane's width, dragged at its divider like a Project's pane.
    @ObservationIgnored let pane = RightPaneState(widthKey: "shepherd.orchestratorPaneWidth",
                                                  defaultWidth: SHLeadMetrics.paneWidth - AppLayout.dividerWidth)
    var paneOpen = true
    var query = ""
    /// Groups the person folded, session-only.
    var folded: Set<OrchestratorWork.Group.ID> = []
    /// A detached reader keeps a separate native bookmark for each conversation, including inspections.
    struct Conversation: Hashable {
        let lead: OrchestratorID
        let assignment: AssignmentID?
    }
    @ObservationIgnored private var bookmarks: [Conversation: ThreadBookmark] = [:]
    /// Unsent conversations aren't in the host's list yet. Keep their sidebar identities until accepted.
    private var drafts: [OrchestratorID] = []
    /// Each lead's composer attachments and capture, kept while another lead is open (its words live in the client's store).
    @ObservationIgnored private var inputs: [OrchestratorID: ThreadInput] = [:]
    @ObservationIgnored private var viewers = 0
    @ObservationIgnored private var pump: Task<Void, Never>?

    init(client: OrchestratorClient, host: RemoteHostClient, carrying old: OrchestratorsModel? = nil) {
        self.client = client
        self.host = host
        if let old {
            paneOpen = old.paneOpen
            query = old.query
            folded = old.folded
            bookmarks = old.bookmarks
            drafts = old.drafts
            // Do not let a late Send on the old connection remove attachments from the restored draft.
            inputs = old.inputs.mapValues { previous in
                let input = ThreadInput()
                input.attachments = previous.attachments
                input.capture = previous.capture
                return input
            }
            client.restoreSession(from: old.client)
        }
    }

    // MARK: Selection

    /// Opens a lead's conversation. The client keeps each lead's unsent text, the one copy a send that is accepted
    /// while another lead is open clears, so a message that was taken never comes back.
    func select(_ id: OrchestratorID) {
        guard client.selected != id else { return }
        rememberDraft()
        client.select(id)
        refreshSelection()
    }

    /// A blank conversation: nothing starts until the first message is sent.
    func newLead() {
        rememberDraft()
        client.newLead()
        refreshSelection()
    }

    /// Opens one assignment's work in the pane: the one inspector, whichever row or link asked.
    func inspect(_ id: AssignmentID) {
        paneOpen = true
        guard client.inspecting != id else { return }
        client.inspect(id)
        refreshSelection()
    }

    func closeInspection() {
        client.inspect(nil)
        refreshSelection()
    }

    func bookmark(for conversation: Conversation) -> ThreadBookmark {
        if let bookmark = bookmarks[conversation] { return bookmark }
        let bookmark = ThreadBookmark()
        bookmarks[conversation] = bookmark
        return bookmark
    }

    private func rememberDraft() {
        guard let lead = client.selected, !client.leads.contains(where: { $0.id == lead }) else { return }
        drafts.removeAll { $0 == lead }
        if hasDraft(lead) { drafts.insert(lead, at: 0) }
    }

    private func hasDraft(_ lead: OrchestratorID) -> Bool {
        client.composerStore(for: lead).hasDraft || inputs[lead]?.attachments.isEmpty == false || inputs[lead]?.capture != nil
    }

    func leadRows(showing: Bool) -> [OrchestratorLeadRow] {
        let listed = OrchestratorLeadRow.rows(leads: client.leads, selected: client.selected, showing: showing)
        let known = Set(listed.map(\.id))
        let unsent = drafts.compactMap { id -> OrchestratorLeadRow? in
            guard !known.contains(id), hasDraft(id) else { return nil }
            let text = client.composerStore(for: id).draft.trimmingCharacters(in: .whitespacesAndNewlines)
            return OrchestratorLeadRow(id: id, name: text.isEmpty ? OrchestratorLeadRow.blankName : String(text.prefix(60)),
                                       summary: "Draft", selected: false, isNew: true)
        }
        return listed.prefix(while: \.isNew) + unsent + listed.drop(while: \.isNew)
    }

    /// The lead's composer input (images, capture): one per lead, so a lead left and returned to keeps what was attached and
    /// another lead never sends it.
    func input(for lead: OrchestratorID) -> ThreadInput {
        if let input = inputs[lead] { return input }
        let input = ThreadInput()
        inputs[lead] = input
        return input
    }

    // MARK: Refresh while visible

    /// Sidebar and page share a bootstrap read. A live host pushes later changes, but opening a different
    /// conversation (or replacing the connection) needs a fresh page even when nothing changed on the host.
    func appear() {
        viewers += 1
        if viewers == 1 { refreshSelection() }
    }

    private func refreshSelection() {
        guard viewers > 0 else { return }
        pump?.cancel()
        pump = Task { [client] in
            while !Task.isCancelled {
                await client.refresh()
                if client.supportsLiveThreads { return }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func disappear() {
        viewers = max(0, viewers - 1)
        guard viewers == 0 else { return }
        pump?.cancel()
        pump = nil
    }
}
