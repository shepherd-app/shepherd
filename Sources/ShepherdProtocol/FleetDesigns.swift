import Foundation
import ShepherdCore

// The designs and design systems of every Mac in a fleet, for the agents on any of them
// (`RemoteProtocol.fleetDesignsCapability`). Designs stay on the Mac that made them: a Mac asks the
// one that holds a design, over its link to it, when one of its threads' agents lists or reads it,
// or when a thread here is sent a piece of it. Members only (`RemoteRequest.fleetDesign`); the
// owner answers from its own store with the same reads its own agents get, and writes nothing.

extension RemoteProtocol {
    /// A Mac answers `RemoteRequest.fleetDesign` from another Mac of its fleet, over the connection either one
    /// opened. Listed by a Mac in its link's `hello` (`fleetLinkClientCapabilities`) and offered to members.
    public static let fleetDesignsCapability = Capability.fleetDesigns.rawValue
    /// The host takes a thread send whose design references name a design on another Mac of its fleet
    /// (`DesignReferenceHost.remote` with that Mac's fleet id): it asks that Mac for the piece's copy and keeps
    /// it with the message, as for its own designs. Offered to every client while the host serves designs.
    public static let designFleetReferencesCapability = Capability.designFleetReferences.rawValue
}

/// What one Mac asks another about its designs, for an agent of its own.
public enum FleetDesignRequest: Codable, Hashable, Sendable {
    /// Its designs (no system builds) and design systems.
    case list
    /// A design's canvas (no path) or one board's source, as `design_read` reads them.
    case read(designID: DesignID, path: String?)
    /// The design systems it keeps and the design's installed ones, as `system_read` lists them.
    case systems(designID: DesignID)
    /// One design system's tokens, components and README.
    case system(namespace: String)
    /// Pins a piece of one of its designs for a composer on the asking Mac (the reference named as that Mac sees it, `local`).
    case pin(DesignReference)
    /// Keeps the copy of a piece of one of its designs a thread is sent (the reference named as that Mac
    /// sees it, `local`, pinned): resolved and drawn there, kept until `referenceDone`, its files read with
    /// `referenceFile`.
    case referenceCopy(DesignReference)
    /// A piece of one file of a copy from `offset` (`RemoteProtocol.designChunkBytes` at most).
    case referenceFile(copyID: UUID, name: String, offset: Int)
    /// The asking Mac holds the copy: the one that made it lets it go.
    case referenceDone(copyID: UUID)
}

/// A design another Mac holds, as its agents' `design_list` names it.
public struct FleetDesignSummary: Codable, Hashable, Sendable {
    public var id: DesignID
    public var name: String
    public var boardCount: Int?
    /// The design system it is drawn in (`Design.systemNamespace`), one of that Mac's.
    public var system: String?
    /// The Mac that holds it: its name and fleet id.
    public var mac: String
    public var macID: UUID

    public init(id: DesignID, name: String, boardCount: Int?, system: String? = nil, mac: String, macID: UUID) {
        self.id = id
        self.name = name
        self.boardCount = boardCount
        self.system = system
        self.mac = mac
        self.macID = macID
    }
}

/// The designs of the other Macs of the fleet, and why a Mac's are missing (asleep, an older Shepherd, its
/// Design tool off): the words go to the agent as they are.
public struct FleetDesignsListing: Codable, Hashable, Sendable {
    public var designs: [FleetDesignSummary]
    public var notes: [String]

    public init(designs: [FleetDesignSummary] = [], notes: [String] = []) {
        self.designs = designs
        self.notes = notes
    }
}

/// A Mac's answer to `FleetDesignRequest`.
public enum FleetDesignResult: Codable, Hashable, Sendable {
    case listing(designs: [Design], systems: [DesignSystemSummary])
    case design(DesignSnapshot)
    case board(DesignBoardSource)
    case systems(DesignSystemListing)
    case system(DesignSystemRead)
    case pinned(RemoteDesignReferencePin)
    /// The copy it keeps: its manifest (named as that Mac sees it) and the files to read, by name.
    case referenceCopy(copyID: UUID, payload: DesignReferencePayload, files: [String])
    case chunk(RemoteDesignChunk)
    case ok
}
