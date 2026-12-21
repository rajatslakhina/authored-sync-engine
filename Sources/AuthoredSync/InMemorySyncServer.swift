import Foundation

/// An in-memory reference server: the executable specification of the server's half of the
/// protocol (ordered apply, idempotency by key, the author-aware conflict rule, and a version-
/// ordered change log). It backs the tests and the demo app.
///
/// It is not a production server: everything lives in memory, and its idempotency cache and
/// change log grow without bound. A real server must keep each key's result for at least as long
/// as a client may retry it, and must keep the result of any mutation a later one names as its
/// `predecessor`.
public actor InMemorySyncServer: SyncTransport {
    public enum Fault: Hashable, Sendable {
        /// The next push throws before applying anything (request lost).
        case failPush
        /// The next push applies everything, then throws (response lost).
        case dropPushResponse
        /// The next pull throws.
        case failPull
    }

    public struct TransportError: Error, Hashable, Sendable {
        public let fault: Fault
    }

    public enum ServerError: Error, Hashable, Sendable {
        case versionSpaceExhausted
    }

    private struct Field {
        var value: String?
        var version: UInt64
        var author: Author
        var lastHumanVersion: UInt64
    }

    private var fields: [EntityID: [String: Field]] = [:]
    private var log: [RemoteChange] = []
    private var results: [IdempotencyKey: PushResult] = [:]
    private var version: UInt64 = 0
    private var faults: [Fault] = []
    private var holding = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var heldWaiters: [CheckedContinuation<Void, Never>] = []

    /// Number of mutations applied (a duplicate is not applied twice).
    public private(set) var appliedCount = 0
    /// Number of mutations answered from the idempotency cache.
    public private(set) var duplicateCount = 0
    /// Number of push requests received, including failed ones.
    public private(set) var pushCount = 0

    public init() {}

    // MARK: Fault injection and test control

    public func inject(_ fault: Fault, times: Int = 1) {
        guard times > 0 else { return }
        faults.append(contentsOf: Array(repeating: fault, count: times))
    }

    public func clearFaults() { faults.removeAll() }

    /// From now on, each push waits before applying anything until `releaseHeldPushes()`.
    public func holdPushes() { holding = true }

    /// Returns once a push is being held (immediately if one already is).
    public func waitUntilPushIsHeld() async {
        if !held.isEmpty { return }
        await withCheckedContinuation { heldWaiters.append($0) }
    }

    public func releaseHeldPushes() {
        holding = false
        let waiting = held
        held.removeAll()
        waiting.forEach { $0.resume() }
    }

    // MARK: Direct writes (another device)

    /// A write arriving from another device, applied immediately under the same conflict rule.
    @discardableResult
    public func write(_ value: String?, to field: String, of entity: EntityID, by author: Author,
                      fromDevice deviceID: String = "other-device") throws -> PushResult {
        let current = fields[entity]?[field]
        let decision = ConflictRule.decide(author: author, effectiveBase: current?.version ?? 0,
                                           lastHumanVersion: current?.lastHumanVersion ?? 0)
        return try apply(decision, value: value, field: field, entity: entity, author: author,
                         deviceID: deviceID)
    }

    public func state(of field: String, of entity: EntityID) -> ServerField? {
        guard let current = fields[entity]?[field] else { return nil }
        return ServerField(value: current.value, version: current.version, author: current.author)
    }

    public var currentVersion: UInt64 { version }

    /// Every field's current value (cleared fields omitted).
    public func values() -> [EntityID: [String: String]] {
        fields.mapValues { $0.compactMapValues { $0.value } }
    }

    // MARK: SyncTransport

    public func push(_ batch: PushBatch) async throws -> PushResponse {
        pushCount = Saturating.increment(pushCount)
        if holding {
            await withCheckedContinuation { continuation in
                held.append(continuation)
                let waiters = heldWaiters
                heldWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        let fault = nextFault(matching: [.failPush, .dropPushResponse])
        if fault == .failPush { throw TransportError(fault: .failPush) }

        var answers: [IdempotencyKey: PushResult] = [:]
        for mutation in batch.mutations {
            if let cached = results[mutation.key] {
                duplicateCount = Saturating.increment(duplicateCount)
                answers[mutation.key] = cached
                continue
            }
            let current = fields[mutation.entity]?[mutation.field]
            var predecessorVersion: UInt64?
            if let predecessor = mutation.predecessor, case .applied(let v)? = results[predecessor] {
                predecessorVersion = v
            }
            let base = ConflictRule.effectiveBase(base: mutation.baseVersion,
                                                  predecessorVersion: predecessorVersion)
            let decision = ConflictRule.decide(author: mutation.author, effectiveBase: base,
                                               lastHumanVersion: current?.lastHumanVersion ?? 0)
            let result = try apply(decision, value: mutation.value, field: mutation.field,
                                   entity: mutation.entity, author: mutation.author,
                                   deviceID: batch.deviceID)
            results[mutation.key] = result
            answers[mutation.key] = result
        }
        if fault == .dropPushResponse { throw TransportError(fault: .dropPushResponse) }
        return PushResponse(results: answers)
    }

    public func pull(since cursor: UInt64) async throws -> PullResponse {
        if nextFault(matching: [.failPull]) != nil { throw TransportError(fault: .failPull) }
        // The log is in version order; find the first change after the cursor.
        let start = log.firstIndex { $0.version > cursor } ?? log.endIndex
        return PullResponse(changes: Array(log[start...]), cursor: max(cursor, version))
    }

    // MARK: Private

    private func nextFault(matching kinds: Set<Fault>) -> Fault? {
        guard let index = faults.firstIndex(where: kinds.contains) else { return nil }
        return faults.remove(at: index)
    }

    private func apply(_ decision: ConflictRule.Decision, value: String?, field: String,
                       entity: EntityID, author: Author, deviceID: String) throws -> PushResult {
        let current = fields[entity]?[field]
        switch decision {
        case .reject(let reason):
            // A rejection can only come from an existing human write, so `current` is set.
            let kept = ServerField(value: current?.value ?? nil, version: current?.version ?? 0,
                                   author: current?.author ?? .user)
            return .rejected(reason, current: kept)
        case .apply:
            guard version < .max else { throw ServerError.versionSpaceExhausted }
            version += 1
            let lastHuman = author.isHuman ? version : (current?.lastHumanVersion ?? 0)
            fields[entity, default: [:]][field] = Field(value: value, version: version,
                                                        author: author, lastHumanVersion: lastHuman)
            log.append(RemoteChange(entity: entity, field: field, value: value, version: version,
                                    author: author, deviceID: deviceID))
            appliedCount = Saturating.increment(appliedCount)
            return .applied(version: version)
        }
    }
}
