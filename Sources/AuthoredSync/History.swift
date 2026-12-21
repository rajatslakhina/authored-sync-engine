import Foundation

/// One author-tagged entry in the local change history. Every write made through the engine and
/// every change received from the server gets one (except that several remote changes to one
/// field, held back behind an unanswered local write, are recorded as the newest of them), so the app can show who changed what and undo
/// an agent's change. The engine creates entries; they are `Codable` so that `EngineSnapshot` can
/// persist them, and decoding one bypasses nothing the engine relies on.
public struct HistoryEntry: Hashable, Sendable, Codable, Identifiable {
    public struct Change: Hashable, Sendable, Codable {
        public let field: String
        public let oldValue: String?
        public let newValue: String?
    }

    public enum Status: Hashable, Sendable {
        /// At least one of its mutations has not been answered by the server.
        case awaitingServer
        /// Every mutation was applied by the server.
        case confirmed
        /// The server answered every mutation and refused these fields.
        case rejected(fields: [String])
        /// A change received from the server.
        case received
    }

    public let id: UInt64
    public let author: Author
    public let origin: Origin
    public let date: Date
    public let entity: EntityID
    public let changes: [Change]
    /// The history entry this one undoes, if it is an undo.
    public let undoes: UInt64?
    public internal(set) var undoneBy: UInt64?

    let mutationKeys: [IdempotencyKey]
    /// The engine's change counter when this entry was written; undo uses it to check that no
    /// later write touched the same fields.
    let tick: UInt64
    var answeredKeys: Set<IdempotencyKey> = []
    var rejectedFields: [String] = []

    /// True once the server has answered every mutation of this entry (always true for received
    /// changes). Only settled entries are ever pruned.
    public var isSettled: Bool { answeredKeys.count >= mutationKeys.count }

    public var status: Status {
        if origin == .server { return .received }
        if !isSettled { return .awaitingServer }
        return rejectedFields.isEmpty ? .confirmed : .rejected(fields: rejectedFields)
    }
}

/// A record shown to the user when the server refused a write (usually an agent's).
public struct ConflictRecord: Hashable, Sendable, Codable, Identifiable {
    public var id: IdempotencyKey { key }
    public let key: IdempotencyKey
    public let entity: EntityID
    public let field: String
    public let reason: RejectionReason
    /// The value the refused write tried to set.
    public let refusedValue: String?
    /// Who wrote the refused value.
    public let author: Author
    /// The server's value, which stands.
    public let keptValue: String?
    /// Who wrote the value that stands (nil: the field was never written on the server).
    public let keptAuthor: Author?
    public let date: Date

    public init(key: IdempotencyKey, entity: EntityID, field: String, reason: RejectionReason,
                refusedValue: String?, author: Author, keptValue: String?, keptAuthor: Author?,
                date: Date) {
        self.key = key
        self.entity = entity
        self.field = field
        self.reason = reason
        self.refusedValue = refusedValue
        self.author = author
        self.keptValue = keptValue
        self.keptAuthor = keptAuthor
        self.date = date
    }
}

public enum UndoOutcome: Hashable, Sendable {
    /// The compensating write was recorded as this new history entry.
    case recorded(transaction: UInt64)
    case notFound
    /// Only changes written through this engine can be undone.
    case notFromThisDevice
    case alreadyUndone
    /// The server has not answered this entry yet. Undo waits for the answer, because a
    /// compensating write sent now could replace a person's newer edit that the server is about
    /// to protect by refusing the original.
    case awaitingServer
    /// The server refused every field of the entry, so there is nothing left to undo.
    case nothingToUndo
    /// A later write that this device has seen changed this field; undoing would overwrite it.
    case overwrittenSince(field: String)
    case refused(WriteRefusal)
}
