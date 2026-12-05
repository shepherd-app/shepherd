import Foundation
import ShepherdCore

extension RemoteProtocol {
    /// Persisted configuration only, not dispatch, cross-host execution or ownership transfer.
    public static let logicalProjectFilesCapability = Capability.logicalProjectFiles.rawValue
    public static let logicalProjectsCapability = Capability.logicalProjects.rawValue
    public static let logicalProjectAutomationsCapability = Capability.logicalProjectAutomations.rawValue
    /// Archive and Unarchive (`setArchived`): a host without it keeps its Projects unarchivable, so a client offers neither.
    public static let logicalProjectArchiveCapability = Capability.logicalProjectArchive.rawValue
    /// A Project's design system and linked designs (`designs`, `setDesigns`): a host without it offers neither, so a client hides them.
    public static let logicalProjectDesignsCapability = Capability.logicalProjectDesigns.rawValue
}

/// All IDs and revisions are scoped to the host receiving this request. Create's supplied ID
/// is its idempotency key: a retry returns the existing record without overwriting later edits.
public enum LogicalProjectsRequest: Codable, Hashable, Sendable {
    case list
    case get(projectID: ProjectID)
    /// Owner-relative artifact paths; an empty path lists the root. Never a viewer-local URL.
    case files(projectID: ProjectID, path: String)
    case read(projectID: ProjectID, path: String)
    case create(projectID: ProjectID, name: String, goal: String, linkedSpaceIDs: [SpaceID] = [])
    case edit(projectID: ProjectID, expectedRevision: UInt64, name: String, goal: String)
    case settings(projectID: ProjectID, expectedRevision: UInt64, settings: LogicalProjectSettings)
    case setPaused(projectID: ProjectID, expectedRevision: UInt64, paused: Bool)
    /// Archive pauses the Project (as the person's Pause does) and hides it from the list; Unarchive shows it again and resumes it.
    case setArchived(projectID: ProjectID, expectedRevision: UInt64, archived: Bool)
    case addMemory(projectID: ProjectID, expectedRevision: UInt64, memoryID: ProjectMemoryID, text: String, source: String)
    case forgetMemory(projectID: ProjectID, expectedRevision: UInt64, memoryID: ProjectMemoryID)
    /// Host references are relative to the owner; absent means owner-local for older clients.
    case linkSpace(projectID: ProjectID, expectedRevision: UInt64, spaceID: SpaceID, host: ProjectHostReference? = nil)
    case unlinkSpace(projectID: ProjectID, expectedRevision: UInt64, spaceID: SpaceID, host: ProjectHostReference? = nil)
    case delete(projectID: ProjectID, expectedRevision: UInt64)
    /// Settings only: no scheduling or implicit run when enabled, linked, or resumed.
    case automation(projectID: ProjectID, expectedRevision: UInt64, automationID: AutomationID, action: ProjectAutomationAction)
    /// The Project's linked designs and design system as the owner sees them now, with the designs and systems the Add sheet offers.
    case designs(projectID: ProjectID)
    /// Replaces the linked designs and the design system in one revision-fenced change (the Add sheet's one submit). Designs
    /// keep their first link time; each must exist on the owner and not be a system build. A nil system clears it.
    case setDesigns(projectID: ProjectID, expectedRevision: UInt64, designIDs: [DesignID], designSystem: String?)

    public var requiresProjectFiles: Bool {
        switch self { case .files, .read: true; default: false }
    }

    public var requiresProjectAutomations: Bool {
        if case .automation = self { return true }
        return false
    }

    public var requiresProjectArchive: Bool {
        if case .setArchived = self { return true }
        return false
    }

    public var requiresProjectDesigns: Bool {
        switch self { case .designs, .setDesigns: true; default: false }
    }

    public var projectID: ProjectID? {
        switch self {
        case .list: nil
        case .files(let id, _), .read(let id, _), .get(let id), .create(let id, _, _, _), .edit(let id, _, _, _),
             .settings(let id, _, _), .setPaused(let id, _, _), .setArchived(let id, _, _), .addMemory(let id, _, _, _, _),
             .forgetMemory(let id, _, _), .linkSpace(let id, _, _, _), .unlinkSpace(let id, _, _, _),
             .delete(let id, _), .automation(let id, _, _, _), .designs(let id), .setDesigns(let id, _, _, _): id
        }
    }

    public var expectedRevision: UInt64? {
        switch self {
        case .list, .get, .create, .files, .read, .designs: nil
        case .edit(_, let revision, _, _), .settings(_, let revision, _),
             .setPaused(_, let revision, _), .setArchived(_, let revision, _), .addMemory(_, let revision, _, _, _),
             .forgetMemory(_, let revision, _), .linkSpace(_, let revision, _, _),
             .unlinkSpace(_, let revision, _, _), .delete(_, let revision), .automation(_, let revision, _, _),
             .setDesigns(_, let revision, _, _): revision
        }
    }
}

/// Host-owned settings actions. A link accepts only a stopped, currently unscoped automation.
/// Moving or silently detaching an automation from another Project is not supported.
public enum ProjectAutomationAction: Codable, Hashable, Sendable {
    case create(draft: RemoteAutomationDraft)
    case update(draft: RemoteAutomationDraft)
    case setEnabled(Bool)
    case link
    case delete
}

public enum LogicalProjectsResult: Codable, Hashable, Sendable {
    case projects([Project])
    case project(Project)
    case files(LogicalProjectFileListing)
    case file(LogicalProjectFile)
    /// The project-owned directory is retained; no recursive artifact deletion is defined yet.
    case deleted(projectID: ProjectID)
    case designs(LogicalProjectDesigns)
}

/// One design as a Project's Files tab and Add sheet show it. `available` false: linked, but gone from the owner since.
public struct LogicalProjectDesign: Codable, Hashable, Sendable, Identifiable {
    public var id: DesignID
    public var name: String
    public var boardCount: Int?
    public var systemNamespace: String?
    /// Milliseconds since 1970.
    public var lastActiveAt: Double
    public var available: Bool
    /// The Project made it ("Made here", `Design.projectID`); nil from older owners and for a design made elsewhere.
    public var madeHere: Bool?
    public init(id: DesignID, name: String, boardCount: Int? = nil, systemNamespace: String? = nil, lastActiveAt: Double, available: Bool = true,
                madeHere: Bool? = nil) {
        self.id = id; self.name = name; self.boardCount = boardCount
        self.systemNamespace = systemNamespace; self.lastActiveAt = lastActiveAt; self.available = available
        self.madeHere = madeHere
    }
}

/// A design system a Project can draw in.
public struct LogicalProjectDesignSystem: Codable, Hashable, Sendable, Identifiable {
    public var namespace: String
    public var title: String
    public var colors: Int
    public var components: Int
    public var id: String { namespace }
    public init(namespace: String, title: String, colors: Int = 0, components: Int = 0) {
        self.namespace = namespace; self.title = title; self.colors = colors; self.components = components
    }
}

/// The owner's answer to `designs`: the Project's revision it read, what is linked, and what the Add sheet offers.
public struct LogicalProjectDesigns: Codable, Hashable, Sendable {
    public var projectID: ProjectID
    public var revision: UInt64
    public var designSystem: String?
    /// In link order; one gone from the owner is kept with `available` false.
    public var linked: [LogicalProjectDesign]
    /// Every design on the owner a Project may link (system builds excluded), most recently active first.
    public var candidates: [LogicalProjectDesign]
    public var systems: [LogicalProjectDesignSystem]
    public init(projectID: ProjectID, revision: UInt64, designSystem: String?, linked: [LogicalProjectDesign],
                candidates: [LogicalProjectDesign], systems: [LogicalProjectDesignSystem]) {
        self.projectID = projectID; self.revision = revision; self.designSystem = designSystem
        self.linked = linked; self.candidates = candidates; self.systems = systems
    }
}

/// A single directory, never a recursive tree. Times are milliseconds since the epoch.
public struct LogicalProjectFileEntry: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable { case file, folder }
    public var name: String
    public var relativePath: String
    public var kind: Kind
    public var size: Int64
    public var modifiedAt: Double
    /// Unknown provenance stays nil; file names and timestamps are not receipts.
    public var taskID: ProjectTaskID?
    public init(name: String, relativePath: String, kind: Kind, size: Int64, modifiedAt: Double, taskID: ProjectTaskID? = nil) {
        self.name = name; self.relativePath = relativePath; self.kind = kind
        self.size = size; self.modifiedAt = modifiedAt; self.taskID = taskID
    }
}

public struct LogicalProjectFileListing: Codable, Hashable, Sendable {
    public static let maximumEntries = 256
    public var projectID: ProjectID
    public var path: String
    public var entries: [LogicalProjectFileEntry]
    public var truncated: Bool
    public init(projectID: ProjectID, path: String, entries: [LogicalProjectFileEntry], truncated: Bool) {
        self.projectID = projectID; self.path = path; self.entries = entries; self.truncated = truncated
    }
}

/// Read-only preview bytes. Never execute, open as an application, or treat as instructions.
public struct LogicalProjectFile: Codable, Hashable, Sendable {
    public static let maximumBytes = 256 * 1024
    public var projectID: ProjectID
    public var relativePath: String
    public var mimeType: String
    public var data: Data
    public init(projectID: ProjectID, relativePath: String, mimeType: String, data: Data) {
        self.projectID = projectID; self.relativePath = relativePath; self.mimeType = mimeType; self.data = data
    }
}

public struct LogicalProjectsError: Error, CustomStringConvertible, Sendable {
    public var code: String
    public var description: String
    public init(_ code: String, _ message: String) { self.code = code; description = message }
}

/// How the owner hands a task's designs to its worker: a block after the coordinator's words in the worker's first message, which
/// a client draws as design cards (from the task's `designIDs`, never from the text) instead of prose.
public enum ProjectDesignHandoff {
    public static let marker = "[Designs from the Project]"

    /// The coordinator's own words, without the owner's design block.
    public static func prose(_ text: String) -> String {
        guard let range = text.range(of: "\n\n" + marker + "\n", options: .backwards) else { return text }
        return String(text[..<range.lowerBound])
    }
}
