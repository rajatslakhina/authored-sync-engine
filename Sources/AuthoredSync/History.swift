import Foundation

/// One author-tagged entry in the local change history. Every write made through the engine and
/// every change received from the server gets one, so the app can show who changed what and undo
/// an agent's change. Only the engine creates entries: their settlement bookkeeping is internal.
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

/// A record shown to the user when the server refused an agent's write.
public struct ConflictRecord: Hashable, Sendable, Codable, Identifiable {
    public var id: IdempotencyKey { key }
    public let key: IdempotencyKey
    public let entity: EntityID
    public let field: String
    public let agentValue: String?
    /// The value that stands, written by a human after the agent read the field.
    public let keptValue: String?
    public let author: Author
    public let date: Date

    public init(key: IdempotencyKey, entity: EntityID, field: String, agentValue: String?,
                keptValue: String?, author: Author, date: Date) {
        self.key = key
        self.entity = entity
        self.field = field
        self.agentValue = agentValue
        self.keptValue = keptValue
        self.author = author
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
    /// The server refused every field of the entry, so there is nothing left to undo.
    case nothingToUndo
    /// A later write changed this field; undoing would overwrite it.
    case overwrittenSince(field: String)
    case refused(WriteRefusal)
}
