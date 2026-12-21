import Foundation

/// Identifies one in-app agent (for example the app's own Claude planning agent).
public struct AgentID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

/// Who made a change. Every write, local or remote, carries its author, and the conflict rule
/// treats the two kinds differently: a human write always applies, an agent write applies only if
/// no human has written the field since the agent read it.
public enum Author: Hashable, Sendable, Codable, CustomStringConvertible {
    case user
    case agent(AgentID)

    public var isHuman: Bool {
        if case .user = self { return true }
        return false
    }

    public var description: String {
        switch self {
        case .user: "user"
        case .agent(let id): "agent:\(id)"
        }
    }
}

/// Where a history entry came from.
public enum Origin: String, Hashable, Sendable, Codable {
    /// Written through this engine.
    case thisDevice
    /// Received from the server (another device, or this device's own write seen in a pull).
    case server
}

public struct EntityID: Hashable, Sendable, Codable, Comparable, CustomStringConvertible,
    ExpressibleByStringLiteral {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }
    public static func < (lhs: EntityID, rhs: EntityID) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// One field set to one value. `nil` clears the field.
public struct FieldChange: Hashable, Sendable, Codable {
    public var field: String
    public var value: String?
    public init(field: String, value: String?) {
        self.field = field
        self.value = value
    }
}

/// Stable identity of one mutation. It is derived from the device and a per-device sequence
/// number, never generated at send time, so a retry — including a retry after the app was killed
/// and restored from a snapshot — carries the same key and the server can deduplicate it.
public struct IdempotencyKey: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    public let deviceID: String
    public let sequence: UInt64
    public init(deviceID: String, sequence: UInt64) {
        self.deviceID = deviceID
        self.sequence = sequence
    }
    public var description: String { "\(deviceID)#\(sequence)" }
    public static func < (lhs: IdempotencyKey, rhs: IdempotencyKey) -> Bool {
        (lhs.deviceID, lhs.sequence) < (rhs.deviceID, rhs.sequence)
    }
}

public enum MutationState: String, Hashable, Sendable, Codable {
    /// Waiting to be sent, or sent and not yet answered.
    case pending
    /// Retry budget exhausted. It stays in the outbox, and it blocks every later mutation of the
    /// same entity, until `retryParked()` is called.
    case parked
}

/// One field write waiting in the outbox. This is also the wire format sent to the server.
public struct Mutation: Hashable, Sendable, Codable, Identifiable {
    public var id: IdempotencyKey { key }
    public let key: IdempotencyKey
    /// The history entry this mutation belongs to.
    public let transaction: UInt64
    public let entity: EntityID
    public let field: String
    public let value: String?
    public let author: Author
    /// The server version of the field the writer saw (0: the field had never been confirmed).
    public let baseVersion: UInt64
    /// The writer also saw this earlier local mutation of the same field, which had not been
    /// confirmed yet. The server counts that mutation's version as seen, so a write stacked on an
    /// unconfirmed local write is not mistaken for a stale one.
    public let predecessor: IdempotencyKey?
    public internal(set) var attempts: Int
    public internal(set) var state: MutationState

    public init(key: IdempotencyKey, transaction: UInt64, entity: EntityID, field: String,
                value: String?, author: Author, baseVersion: UInt64,
                predecessor: IdempotencyKey?, attempts: Int = 0, state: MutationState = .pending) {
        self.key = key
        self.transaction = transaction
        self.entity = entity
        self.field = field
        self.value = value
        self.author = author
        self.baseVersion = baseVersion
        self.predecessor = predecessor
        self.attempts = max(0, attempts)
        self.state = state
    }
}

/// What a reader saw of one field.
public struct FieldSnapshot: Hashable, Sendable {
    public let value: String?
    /// Last server version of this field known to this device when it was read.
    public let version: UInt64
    /// The newest local mutation of this field still waiting for the server when it was read.
    public let pendingKey: IdempotencyKey?
}

/// A consistent read of one entity. An agent must write `basedOn:` a read, which is how the
/// engine and the server know what the agent saw. It has no public initializer and is not
/// `Codable`, so only `SyncEngine.read(_:)` produces one, and an engine accepts only reads it
/// produced itself: an agent cannot present a read claiming a newer version than it saw.
public struct EntityRead: Hashable, Sendable {
    /// The engine instance that produced this read.
    let engineID: UUID
    public let entity: EntityID
    public let fields: [String: FieldSnapshot]
    /// The engine's change counter at the moment of the read.
    public let tick: UInt64

    public func value(_ field: String) -> String? { fields[field]?.value ?? nil }
}

/// Why the engine refused a write. Nothing is recorded when a write is refused.
public enum WriteRefusal: Hashable, Sendable {
    case noChanges
    case duplicateField(String)
    /// The write policy does not let this author write this field.
    case policyDenied(field: String)
    /// A human changed this field on this device after the agent's read.
    case staleRead(field: String)
    /// The read passed to `agentWrite` is of a different entity.
    case readOfDifferentEntity
    /// The read passed to `agentWrite` was produced by another engine instance (for example one
    /// from before the app restored a snapshot); its versions and counter cannot be trusted here.
    case readFromAnotherEngine
    /// Accepting the write would put more than `limit` mutations in the outbox (backpressure).
    case outboxFull(limit: Int)
}

public enum WriteOutcome: Hashable, Sendable {
    case recorded(transaction: UInt64)
    case refused(WriteRefusal)
}
