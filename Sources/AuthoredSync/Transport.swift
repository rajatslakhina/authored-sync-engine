import Foundation

/// The boundary between the engine and a server. The engine assumes at-least-once delivery from
/// itself and requires the server to be idempotent by `IdempotencyKey`; together these give
/// effectively-once application of each mutation.
public protocol SyncTransport: Sendable {
    /// Apply the mutations in array order and answer each one. A thrown error means the engine
    /// does not know which mutations were applied; it retries all of them with the same keys.
    func push(_ batch: PushBatch) async throws -> PushResponse
    /// At most `limit` changes with a version greater than `cursor`, in version order.
    func pull(since cursor: UInt64, limit: Int) async throws -> PullResponse
}

// Requirement on implementations: `push` must answer every mutation in the batch, or throw. A
// mutation left unanswered is resent by the next sync, possibly after later mutations of the same
// entity were applied, which breaks the per-entity ordering guarantee.

public struct PushBatch: Hashable, Sendable, Codable {
    public let deviceID: String
    public let mutations: [Mutation]
    public init(deviceID: String, mutations: [Mutation]) {
        self.deviceID = deviceID
        self.mutations = mutations
    }
}

public enum RejectionReason: String, Hashable, Sendable, Codable {
    /// An agent's write would overwrite a human write the agent had not seen.
    case supersededByHuman
    /// The key was already used for a mutation with different content (for example the app
    /// restored an old snapshot, or two installs share a device ID). Nothing was applied.
    case keyReused
    /// The mutation's key belongs to another device than the batch, or its base version is newer
    /// than anything the server has for that field. Nothing was applied.
    case invalidMutation
}

/// The server's current state of one field (`version` 0 and `author` nil: never written).
public struct ServerField: Hashable, Sendable, Codable {
    public let value: String?
    public let version: UInt64
    public let author: Author?
    public init(value: String?, version: UInt64, author: Author?) {
        self.value = value
        self.version = version
        self.author = author
    }
}

public enum PushResult: Hashable, Sendable, Codable {
    case applied(version: UInt64)
    case rejected(RejectionReason, current: ServerField)
}

public struct PushResponse: Hashable, Sendable, Codable {
    public let results: [IdempotencyKey: PushResult]
    public init(results: [IdempotencyKey: PushResult]) { self.results = results }
}

public struct RemoteChange: Hashable, Sendable, Codable {
    public let entity: EntityID
    public let field: String
    public let value: String?
    public let version: UInt64
    public let author: Author
    public let deviceID: String
    public init(entity: EntityID, field: String, value: String?, version: UInt64, author: Author,
                deviceID: String) {
        self.entity = entity
        self.field = field
        self.value = value
        self.version = version
        self.author = author
        self.deviceID = deviceID
    }
}

public struct PullResponse: Hashable, Sendable, Codable {
    public let changes: [RemoteChange]
    /// The cursor to pass to the next pull.
    public let cursor: UInt64
    /// More changes are waiting after `cursor`.
    public let hasMore: Bool
    public init(changes: [RemoteChange], cursor: UInt64, hasMore: Bool = false) {
        self.changes = changes
        self.cursor = cursor
        self.hasMore = hasMore
    }
}
