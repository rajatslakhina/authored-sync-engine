import Foundation

/// An in-memory reference server: the executable specification of the server's half of the
/// protocol (ordered apply, idempotency by key with a content check, the author-aware conflict
/// rule, and a paged, version-ordered change log). It backs the tests and the demo app.
///
/// It is not a production server: everything lives in memory, and its idempotency cache and
/// change log grow without bound. A real server must keep each key's result for at least as long
/// as a client may retry it, and must keep the result of any mutation a later one names as its
/// `predecessor`. It also trusts the `author` each mutation carries; a real server must
/// authenticate which principal (the person or an agent) sent each write.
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

    /// What a key was used for, so a reused key with different content is refused.
    private struct Payload: Hashable {
        let entity: EntityID
        let field: String
        let value: String?
        let author: Author
        let baseVersion: UInt64
        let predecessor: IdempotencyKey?

        init(_ mutation: Mutation) {
            entity = mutation.entity
            field = mutation.field
            value = mutation.value
            author = mutation.author
            baseVersion = mutation.baseVersion
            predecessor = mutation.predecessor
        }
    }

    private struct Answered {
        let payload: Payload
        let result: PushResult
    }

    /// Faults queued beyond this are dropped.
    public static let maxQueuedFaults = 10_000

    private struct Field {
        var value: String?
        var version: UInt64
        var author: Author
        var lastHumanVersion: UInt64
    }

    private var fields: [EntityID: [String: Field]] = [:]
    private var log: [RemoteChange] = []
    private var results: [IdempotencyKey: Answered] = [:]
    private var version: UInt64
    private var faults: [Fault] = []
    private var holdNext = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var heldWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// Number of mutations applied (a duplicate is not applied twice).
    public private(set) var appliedCount = 0
    /// Number of mutations answered from the idempotency cache.
    public private(set) var duplicateCount = 0
    /// Number of push requests received, including failed ones.
    public private(set) var pushCount = 0

    public init() { version = 0 }

    /// For tests of version-space exhaustion.
    init(startingVersion: UInt64) { version = startingVersion }

    // MARK: Fault injection and test control

    /// Queue `times` copies of `fault` (nothing for zero or less; at most `maxQueuedFaults` queued).
    public func inject(_ fault: Fault, times: Int = 1) {
        let room = Self.maxQueuedFaults - faults.count
        let count = min(times, room)
        guard count > 0 else { return }
        faults.append(contentsOf: Array(repeating: fault, count: count))
    }

    public func clearFaults() { faults.removeAll() }

    public var queuedFaultCount: Int { faults.count }

    /// Callers currently suspended in `waitUntilPushIsHeld()` (added in 2.1.0).
    public var waitingCount: Int { heldWaiters.count }

    /// The next push waits, before applying anything, until `releaseHeldPush()`. Later pushes are
    /// not held.
    public func holdNextPush() { holdNext = true }

    /// Returns once a push is being held (immediately if one already is), or when the calling
    /// task is cancelled.
    public func waitUntilPushIsHeld() async {
        if !held.isEmpty { return }
        let id = UUID()
        await withTaskCancellationHandler {
            // If the task is already cancelled, `onCancel` runs first, and its hop onto this actor
            // runs after this body has stored the continuation, so it still resumes it.
            await withCheckedContinuation { continuation in
                heldWaiters[id] = continuation
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    public func releaseHeldPush() {
        holdNext = false
        let waiting = held
        held.removeAll()
        waiting.forEach { $0.resume() }
    }

    private func cancelWaiter(_ id: UUID) {
        heldWaiters.removeValue(forKey: id)?.resume()
    }

    // MARK: Direct writes (another device)

    /// A write arriving from another device, applied immediately. It is treated as based on the
    /// field's current version, so a direct agent write is never refused; use `push` to test an
    /// agent write based on an older read.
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
        if holdNext {
            holdNext = false
            await withCheckedContinuation { continuation in
                held.append(continuation)
                let waiters = heldWaiters.values
                heldWaiters.removeAll()
                waiters.forEach { $0.resume() }
            }
        }
        let fault = nextFault(matching: [.failPush, .dropPushResponse])
        if fault == .failPush { throw TransportError(fault: .failPush) }

        var answers: [IdempotencyKey: PushResult] = [:]
        for mutation in batch.mutations {
            let payload = Payload(mutation)
            guard mutation.key.deviceID == batch.deviceID else {
                answers[mutation.key] = .rejected(.invalidMutation, current: serverField(for: mutation))
                continue
            }
            if let seen = results[mutation.key] {
                if seen.payload == payload {
                    duplicateCount = Saturating.increment(duplicateCount)
                    answers[mutation.key] = seen.result
                } else {
                    answers[mutation.key] = .rejected(.keyReused, current: serverField(for: mutation))
                }
                continue
            }
            let current = fields[mutation.entity]?[mutation.field]
            guard mutation.baseVersion <= (current?.version ?? 0) else {
                answers[mutation.key] = .rejected(.invalidMutation, current: serverField(for: mutation))
                continue
            }
            var predecessorVersion: UInt64?
            if let predecessor = mutation.predecessor, predecessor.deviceID == batch.deviceID,
               let seen = results[predecessor], seen.payload.entity == mutation.entity,
               seen.payload.field == mutation.field, case .applied(let v) = seen.result {
                predecessorVersion = v
            }
            let base = ConflictRule.effectiveBase(base: mutation.baseVersion,
                                                  predecessorVersion: predecessorVersion)
            let decision = ConflictRule.decide(author: mutation.author, effectiveBase: base,
                                               lastHumanVersion: current?.lastHumanVersion ?? 0)
            let result = try apply(decision, value: mutation.value, field: mutation.field,
                                   entity: mutation.entity, author: mutation.author,
                                   deviceID: batch.deviceID)
            results[mutation.key] = Answered(payload: payload, result: result)
            answers[mutation.key] = result
        }
        if fault == .dropPushResponse { throw TransportError(fault: .dropPushResponse) }
        return PushResponse(results: answers)
    }

    public func pull(since cursor: UInt64, limit: Int) async throws -> PullResponse {
        if nextFault(matching: [.failPull]) != nil { throw TransportError(fault: .failPull) }
        // The log is in version order; find the first change after the cursor.
        let start = log.firstIndex { $0.version > cursor } ?? log.endIndex
        let end = log.index(start, offsetBy: max(1, limit), limitedBy: log.endIndex) ?? log.endIndex
        let page = Array(log[start..<end])
        if end < log.endIndex, let last = page.last {
            return PullResponse(changes: page, cursor: last.version, hasMore: true)
        }
        return PullResponse(changes: page, cursor: max(cursor, version))
    }

    // MARK: Private

    private func serverField(for mutation: Mutation) -> ServerField {
        let field = fields[mutation.entity]?[mutation.field]
        return ServerField(value: field?.value ?? nil, version: field?.version ?? 0, author: field?.author)
    }

    private func nextFault(matching kinds: Set<Fault>) -> Fault? {
        guard let index = faults.firstIndex(where: kinds.contains) else { return nil }
        return faults.remove(at: index)
    }

    private func apply(_ decision: ConflictRule.Decision, value: String?, field: String,
                       entity: EntityID, author: Author, deviceID: String) throws -> PushResult {
        let current = fields[entity]?[field]
        switch decision {
        case .reject(let reason):
            let kept = ServerField(value: current?.value ?? nil, version: current?.version ?? 0,
                                   author: current?.author)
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
