import ShepherdRemote
import ShepherdUI

extension SHCommitFileRow.Item {
    public init(_ row: ReviewCommitFileRow) {
        self.init(id: row.id, name: row.name, directory: row.directory, status: SHFileStatus(row.status), added: row.added,
                  removed: row.removed, selected: row.selected)
    }
}

extension SHFileStatus {
    public init(_ status: ReviewFileStatus) {
        switch status {
        case .modified: self = .modified
        case .added: self = .added
        case .deleted: self = .deleted
        case .renamed: self = .renamed
        }
    }
}
