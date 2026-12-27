import Observation
import ShepherdRemote
import ShepherdUI

/// Per-window list focus, independent of the thread displayed beside the list.
@MainActor @Observable
public final class PadSidebarCursor {
    public var engaged = false
    public private(set) var id: SidebarRowID?

    public init() {}

    public func activate(_ row: SidebarListRow, select: () -> Void, toggle: (String) -> Void) {
        id = row.id
        engaged = true
        row.activate(isCurrent: row.selected, select: select, toggle: toggle)
    }

    /// The chevron and named accessibility action don't engage the list or open a thread.
    public func disclosure(_ row: SidebarListRow, cursorParent: SidebarRowID?,
                           toggle: @escaping (String) -> Void) -> SHSidebarRow.Fold? {
        row.disclosure { key in
            if row.fold?.open == true, cursorParent == row.id { self.id = row.id }
            toggle(key)
        }
    }

    /// Handle movement and destructive keys here so both delete paths require a visible cursor.
    public func handle(_ action: ListNavigation.Action, rows: [SidebarListRow],
                       reveal: (SidebarRowID) -> Void, confirmDelete: (SidebarListRow) -> Void) -> Bool {
        switch action {
        case .moveNext, .movePrevious:
            if let next = move(action == .moveNext ? 1 : -1, in: rows) { reveal(next) }
        case .archive, .archiveConfirm:
            if let row = target(in: rows) { confirmDelete(row) }
        default: return false
        }
        return true
    }

    /// A vanished cursor is not permission to act on the displayed thread or the first row.
    public func target(in rows: [SidebarListRow]) -> SidebarListRow? {
        rows.first { $0.id == id }
    }

    private func move(_ delta: Int, in rows: [SidebarListRow]) -> SidebarRowID? {
        let current = rows.firstIndex { $0.id == id }
        guard let next = ListNavigation.movedIndex(count: rows.count, current: current, delta: delta) else { return nil }
        id = rows[next].id
        engaged = true
        return id
    }
}
