import AppKit
import Foundation
import WebKit
import ShepherdCore
import ShepherdRemote
import ShepherdSidebar
import TerminalSurfaceKit

/// Single-key list navigation (Lists in the registry): while a list has keyboard focus — the
/// sidebar's threads, or a Project's task pane — plain keys move, open and act on rows. They are
/// answered only when no text field, terminal or Browser page has focus, so typing keeps every
/// key; VoiceOver and Full Keyboard Access keep theirs, because nothing here fires until the
/// person has engaged the list (a row click, or Esc from the thread) or is in one already.
enum ListNavigation {
    enum Action: Equatable {
        case moveNext, movePrevious, open, focusFilter, archive, archiveConfirm, rename, pin, contextMenu, returnToList
    }

    /// Where the keyboard is, as the gate reads it. `listEngaged` is the view model's list-focus
    /// flags; the rest is the first responder and what is presented over the window.
    struct Focus {
        var textFocused = false
        var terminalFocused = false
        var browserFocused = false
        var modalPresented = false
        var listEngaged = false
        var threadVisible = false
        var listAvailable = false
        var paneDetailOpen = false
    }

    /// Key event → list action, or nil to let the event fall through. Pure, so the gating — the
    /// part that could swallow a keystroke meant for typing — is directly testable. Plain keys
    /// only: any ⌘/⌥/⌃ chord is the app's or the text field's; ⇧ is allowed on letters (caps),
    /// never on arrows, Return or ⌫.
    static func action(
        keyCode: UInt16, characters: String?,
        command: Bool, shift: Bool, option: Bool, control: Bool,
        focus: Focus
    ) -> Action? {
        guard !focus.textFocused, !focus.terminalFocused, !focus.browserFocused, !focus.modalPresented else { return nil }
        if keyCode == 53 { // ⎋: into the list from the thread, back out again from the list.
            guard !command, !shift, !option, !control else { return nil }
            if focus.listEngaged { return .returnToList }
            guard focus.listAvailable, focus.threadVisible || focus.paneDetailOpen else { return nil }
            return .returnToList
        }
        guard focus.listEngaged, !command, !option, !control else { return nil }
        if keyCode == 51 { return shift ? nil : .archiveConfirm } // ⌫
        guard let token = KeyChord.token(keyCode: keyCode, characters: characters) else { return nil }
        switch token {
        case "down": return shift ? nil : .moveNext
        case "up": return shift ? nil : .movePrevious
        case "j": return .moveNext
        case "k": return .movePrevious
        case "return": return shift ? nil : .open
        case "/": return .focusFilter
        case "x": return .archive
        case "r": return .rename
        case "p": return .pin
        case ".": return .contextMenu
        default: return nil
        }
    }

    /// Cursor motion: clamped at both ends (a list is not a ring), entering at the near end
    /// when nothing is current yet.
    static func movedIndex(count: Int, current: Int?, delta: Int) -> Int? {
        guard count > 0 else { return nil }
        let start = current ?? (delta > 0 ? -1 : count)
        return min(max(start + delta, 0), count - 1)
    }
}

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
            if !projectListFocused { listRowMenuRow = listCursorRow ?? selectedSidebarRow }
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

    private func moveListCursor(_ delta: Int) {
        let rows = sidebarWalkRows.map(\.id)
        let current = listCursor.flatMap { rows.firstIndex(of: $0) }
        guard let next = ListNavigation.movedIndex(count: rows.count, current: current, delta: delta) else { return }
        listCursorRow = rows[next]
        listFocused = true
        listRevealRequest += 1
    }

    private func openListCursor() {
        guard let row = listCursor else { return }
        listFocused = false
        selectSidebarRow(row)
    }

    /// x archives through Delete's own flow (its confirmation, or the remembered skip);
    /// ⌫ always asks, even when Delete was remembered. The cursor steps to the row the
    /// archived one occupied, so x x x walks down the list.
    private func archiveListRow(confirming: Bool) {
        guard let row = listCursor else { return }
        let rows = sidebarWalkRows.map(\.id)
        let index = rows.firstIndex(of: row)
        switch row {
        case .local(let id):
            if confirming { forceDeleteAgent(id) } else { requestDeleteAgent(id) }
        case .remote(let ref):
            if confirming { forceRemoteDelete(ref) } else { requestRemoteDelete(ref) }
        default:
            return
        }
        let remaining = rows.filter { $0 != row }
        if let index {
            listCursorRow = remaining.isEmpty ? nil : remaining[min(index, remaining.count - 1)]
        }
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
        switch listCursor {
        case .local(let id): agentRenameTarget = id
        case .remote(let ref): remoteRenameTarget = ref
        default: break
        }
    }

    private func pinListRow() {
        guard let row = listCursor, canPin(row) else { return }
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
