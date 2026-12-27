import AppKit
import Foundation
import WebKit
import ShepherdCore
import ShepherdRemote
import ShepherdSidebar
import TerminalSurfaceKit

/// Single-key list navigation on the Mac: plain keys while a list has focus (the sidebar's
/// threads, or a Project's task pane), classified by `ListNavigation` in ShepherdRemote and
/// answered only when no text field, terminal or Browser page has focus, so typing keeps every
/// key. VoiceOver and Full Keyboard Access keep theirs, because nothing fires until the person
/// has engaged the list (a row click, or Esc from the thread) or is in one already.

@MainActor
extension ShepherdViewModel {
    /// Engages sidebar list focus on a row (a row click, Esc from the thread): the cursor the
    /// plain keys move, drawn as the selected row while the list holds focus.
    func focusList(on row: SidebarRowID?) {
        listCursorRow = row ?? listCursorRow ?? selectedSidebarRow
        listFocused = true
        projectListFocused = false
        listRevealRequest += 1
    }

    /// A row was clicked: it opens, then the list holds the keys on it. In that order, since
    /// opening anything ends list focus.
    func clickSidebarRow(_ row: SidebarRowID) {
        pickSidebarRow(row)
        focusList(on: row)
    }

    func activateSidebarRow(_ row: SidebarListRow) {
        row.activate(isCurrent: selectedSidebarRow == row.id, select: {
            clickSidebarRow(row.id)
        }, toggle: { key in
            toggleRunGroup(key)
            focusList(on: row.id)
        })
    }

    /// Chevron and VoiceOver leave the displayed thread alone. Move only a cursor
    /// that the collapse hid, without requesting a reveal of the selected child.
    func toggleSentFold(_ key: String, parent: SidebarRowID) {
        let previous = listFocused && collapsedProjects.contains(key) ? visibleListCursor : nil
        toggleRunGroup(key)
        guard let cursor = previous,
              !sidebarWalkRows.contains(where: { $0.id == cursor }) else { return }
        listCursorRow = parent
    }

    /// Something else is on screen now: the sidebar marks that, and the plain keys no longer
    /// act on the row the cursor was left on.
    func leaveSidebarList() {
        if listFocused { listFocused = false }
        if listCursorRow != nil { listCursorRow = nil }
    }

    /// The sidebar row with this id, for the `.` row-menu sheet (AppDialogs).
    func sidebarListRow(_ id: SidebarRowID) -> SidebarListRow? {
        sidebarLists.all.first { $0.id == id }
    }

    /// A Project pane task row was clicked: the pane's list holds focus now.
    func focusProjectList() {
        projectListFocused = true
        listFocused = false
    }

    /// The gate, read off the first responder: a text view (the composer, a field editor), a
    /// terminal surface or a Browser page keeps every plain key, as does anything presented
    /// over the window (a sheet, the palettes, Settings, the help sheet, the row menu).
    func listKeyFocus() -> ListNavigation.Focus {
        let responder = NSApp.keyWindow?.firstResponder
        var terminalFocused = false
        var browserFocused = false
        var view = responder as? NSView
        while let current = view {
            if current is WKWebView { browserFocused = true }
            if TerminalSurfaceView.isSurface(current) { terminalFocused = true }
            view = current.superview
        }
        return .init(
            textFocused: responder is NSTextView,
            terminalFocused: terminalFocused,
            browserFocused: browserFocused,
            modalPresented: NSApp.keyWindow?.attachedSheet != nil || showSettings || showCommandPalette
                || showComponentGallery || showKeyboardShortcutsHelp || listRowMenuRow != nil,
            listEngaged: listFocused || projectListFocused,
            threadVisible: visibleThread != nil,
            listAvailable: isSidebarVisible || selectedLogicalProject != nil,
            paneDetailOpen: logicalProjectPaneTask != nil
        )
    }

    /// The navigation fast path's list keys: classified by `ListNavigation`, acted on here.
    /// Consumes the event only when the classifier answers, so a gated key falls through to
    /// typing (or the terminal, or the page) unchanged.
    func handleListKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard let action = ListNavigation.action(
            keyCode: event.keyCode, characters: event.characters,
            command: flags.contains(.command), shift: flags.contains(.shift),
            option: flags.contains(.option), control: flags.contains(.control),
            focus: listKeyFocus()
        ) else { return false }
        performListAction(action)
        return true
    }

    private func performListAction(_ action: ListNavigation.Action) {
        switch action {
        case .returnToList:
            returnFocusToList()
        case .moveNext:
            projectListFocused ? moveProjectTask(1) : moveListCursor(1)
        case .movePrevious:
            projectListFocused ? moveProjectTask(-1) : moveListCursor(-1)
        case .open:
            projectListFocused ? openProjectTask() : openListCursor()
        case .focusFilter:
            // The sidebar's search is the Go to palette (⌘P): threads, Projects, Spaces, files.
            toggleQuickOpen()
        case .archive:
            projectListFocused ? archiveProjectTask() : archiveListRow(confirming: false)
        case .archiveConfirm:
            // The pane has no resolve confirmation to show, so ⌫ archives there like x does.
            projectListFocused ? archiveProjectTask() : archiveListRow(confirming: true)
        case .rename:
            projectListFocused ? renameProjectTask() : renameListRow()
        case .pin:
            projectListFocused ? () : pinListRow()
        case .contextMenu:
            // Pane rows have no context menu today; the sidebar row's menu opens as a sheet.
            if !projectListFocused { listRowMenuRow = visibleListCursor }
        }
    }

    /// ⎋: out of the list hands the keys back to the thread; into it, from the thread (or from
    /// a Project task's detail, back to the pane's list).
    private func returnFocusToList() {
        if projectListFocused { projectListFocused = false; return }
        if listFocused { listFocused = false; return }
        if logicalProjectPaneTask != nil, selectedLogicalProject != nil {
            logicalProjectPaneTask = nil
            focusProjectList()
            return
        }
        focusList(on: selectedSidebarRow)
    }

    /// The row ⇩/j and ⇧/k draw and act on (the open thread's row until the cursor moves).
    private var listCursor: SidebarRowID? { listCursorRow ?? selectedSidebarRow }

    /// A disclosure can hide the cursor while its thread stays on screen. Neither a stale
    /// cursor nor a hidden selection fallback is a target for a row command.
    private var visibleListCursor: SidebarRowID? {
        guard let cursor = listCursor, sidebarWalkRows.contains(where: { $0.id == cursor }) else { return nil }
        return cursor
    }

    /// Cursor movement walks visible rows. Only explicit navigation reveals hidden selections.
    var listScrollTarget: SidebarRowID? {
        guard listFocused, let cursor = listCursorRow,
              sidebarWalkRows.contains(where: { $0.id == cursor }) else { return nil }
        return cursor
    }

    private func moveListCursor(_ delta: Int) {
        let rows = sidebarWalkRows.map(\.id)
        let current = listCursor.flatMap { rows.firstIndex(of: $0) }
        guard let next = ListNavigation.movedIndex(count: rows.count, current: current, delta: delta) else { return }
        listCursorRow = rows[next]
        listFocused = true
        listRevealRequest += 1
    }

    private func openListCursor() {
        guard let row = visibleListCursor else { return }
        listFocused = false
        pickSidebarRow(row)
    }

    /// x archives through Delete's own flow (its confirmation, or the remembered skip);
    /// ⌫ always asks, even when Delete was remembered. The cursor steps to the row the
    /// archived one occupied, so x x x walks down the list.
    private func archiveListRow(confirming: Bool) {
        guard let row = listCursor else { return }
        let rows = sidebarWalkRows.map(\.id)
        // A snapshot or disclosure can remove a cursor target before the key arrives.
        guard let index = rows.firstIndex(of: row) else { return }
        switch row {
        case .local(let id):
            if confirming { forceDeleteAgent(id) } else { requestDeleteAgent(id) }
        case .remote(let ref):
            if confirming { forceRemoteDelete(ref) } else { requestRemoteDelete(ref) }
        default:
            return
        }
        let remaining = rows.filter { $0 != row }
        listCursorRow = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
        listFocused = true
    }

    /// ⌫ on a local thread: the delete dialog even when Delete's "Don't ask again" is set.
    private func forceDeleteAgent(_ id: AgentID) {
        guard let agent = agent(id: id) else { return }
        if agent.worktreeBranch != nil { worktreeDeleteTarget = id } else { agentDeleteTarget = id }
    }

    /// ⌫ on a remote thread, as `forceDeleteAgent` on the remote side.
    private func forceRemoteDelete(_ target: RemoteAgentRef) {
        guard let agent = remoteAgent(target) else { return }
        if agent.worktreeBranch != nil { remoteWorktreeSheet = target } else { remoteDeleteTarget = target }
    }

    private func renameListRow() {
        switch visibleListCursor {
        case .local(let id): agentRenameTarget = id
        case .remote(let ref): remoteRenameTarget = ref
        default: break
        }
    }

    private func pinListRow() {
        guard let row = visibleListCursor, canPin(row) else { return }
        togglePin(row)
    }

    // MARK: Project pane

    /// The pane's shown task rows, as the pane lists them (its query and group filter, every
    /// group open): the order j/k walk.
    private func projectTaskRows() -> [ProjectTaskRow] {
        guard let ref = selectedLogicalProject, let project = logicalProjects.project(ref) else { return [] }
        return ProjectPagePresentation.memoized(project)
            .paneItems(query: logicalProjectPaneQuery, groups: logicalProjectPaneFilter, folded: [])
            .compactMap { item in
                if case .row(let row) = item { return row }
                return nil
            }
    }

    private func currentProjectRow() -> ProjectTaskRow? {
        guard let task = logicalProjectPaneTask else { return nil }
        return projectTaskRows().first { $0.id == task }
    }

    /// The pane has no highlight-only cursor: moving selects the task in the pane, as a click
    /// does, and Return opens its worker's thread.
    private func moveProjectTask(_ delta: Int) {
        let rows = projectTaskRows()
        let current = logicalProjectPaneTask.flatMap { id in rows.firstIndex { $0.id == id } }
        guard let next = ListNavigation.movedIndex(count: rows.count, current: current, delta: delta) else { return }
        logicalProjectPaneTask = rows[next].id
        projectListFocused = true
    }

    private func openProjectTask() {
        guard let ref = selectedLogicalProject, let task = logicalProjectPaneTask else { return }
        projectListFocused = false
        openProjectWorkerThread(ref, task: task)
    }

    /// x on a task archives it the pane's way: Resolve (its button in the detail, once the
    /// worker's turn has stopped).
    private func archiveProjectTask() {
        guard let ref = selectedLogicalProject, let row = currentProjectRow(), row.canResolve else { return }
        Task { _ = await logicalProjects.resolve(ref, task: row.id) }
    }

    private func renameProjectTask() {
        guard let ref = selectedLogicalProject, let row = currentProjectRow() else { return }
        switch ref.home {
        case .local: agentRenameTarget = row.workerAgentID
        case .host(let hostID): remoteRenameTarget = RemoteAgentRef(hostID: hostID, agentID: row.workerAgentID)
        }
    }
}
