import Foundation

public enum SyncReport: Hashable, Sendable {
    /// Another `sync()` call is in progress on this engine; this call did nothing.
    case alreadyRunning
    /// The last attempt failed and the backoff has not elapsed; nothing was sent.
    case backingOff(until: Date)
    case completed(SyncSummary)
    case failed(SyncFailure)
}

public struct SyncSummary: Hashable, Sendable {
    /// Mutations sent in this push.
    public let sent: Int
    /// Mutations the server applied.
    public let confirmed: Int
    /// Mutations the server refused (any reason).
    public let rejected: Int
    /// Remote changes applied to the local store.
    public let received: Int
    /// The server has more changes than one pull returns (`maxPullBatch`); sync again for them.
    public let moreToPull: Bool

    public init(sent: Int, confirmed: Int, rejected: Int, received: Int, moreToPull: Bool = false) {
        self.sent = sent
        self.confirmed = confirmed
        self.rejected = rejected
        self.received = received
        self.moreToPull = moreToPull
    }
}

public struct SyncFailure: Hashable, Sendable {
    public enum Stage: String, Hashable, Sendable { case push, pull }
    public let stage: Stage
    /// Mutations in the failed push (0 when the pull failed).
    public let sent: Int
    /// Mutations that ran out of retries in this attempt.
    public let newlyParked: Int
    /// `sync()` returns `.backingOff` until this time unless called with `ignoringBackoff: true`.
    public let retryAt: Date

    public init(stage: Stage, sent: Int, newlyParked: Int, retryAt: Date) {
        self.stage = stage
        self.sent = sent
        self.newlyParked = newlyParked
        self.retryAt = retryAt
    }
}

/// What the UI shows. A copy, taken at one point in time.
public struct EngineState: Hashable, Sendable {
    /// Current local values (fields set to `nil` are omitted).
    public let values: [EntityID: [String: String]]
    /// Mutations not yet answered by the server, oldest first.
    public let outbox: [Mutation]
    /// Author-tagged history, oldest first.
    public let history: [HistoryEntry]
    /// Writes the server refused, oldest first.
    public let conflicts: [ConflictRecord]
    public let consecutiveFailures: Int
    public let retryNotBefore: Date?
    public let pullCursor: UInt64

    /// For previews and tests of UI that displays engine state.
    public init(values: [EntityID: [String: String]], outbox: [Mutation], history: [HistoryEntry],
                conflicts: [ConflictRecord], consecutiveFailures: Int, retryNotBefore: Date?,
                pullCursor: UInt64) {
        self.values = values
        self.outbox = outbox
        self.history = history
        self.conflicts = conflicts
        self.consecutiveFailures = consecutiveFailures
        self.retryNotBefore = retryNotBefore
        self.pullCursor = pullCursor
    }

    public var parked: [Mutation] { outbox.filter { $0.state == .parked } }
}

struct FieldKey: Hashable, Sendable, Codable {
    let entity: EntityID
    let field: String
}

struct FieldRecord: Hashable, Sendable, Codable {
    var value: String?
    /// Newest server version of this field this device knows about.
    var serverVersion: UInt64 = 0
    /// Change-counter value of the last human write applied locally (local or received).
    var lastHumanTick: UInt64 = 0
    /// Change-counter value of the last write of any kind applied locally.
    var lastWriteTick: UInt64 = 0
}

/// Everything needed to resume after the app is killed. Persist it after each write and each
/// sync; restoring it keeps every mutation's idempotency key, so a push the server applied but
/// whose response was lost is deduplicated rather than applied twice.
public struct EngineSnapshot: Hashable, Sendable, Codable {
    public let deviceID: String
    var store: [EntityID: [String: FieldRecord]]
    var outbox: [Mutation]
    var history: [HistoryEntry]
    var conflicts: [ConflictRecord]
    var deferred: [FieldKey: RemoteChange]
    /// Fields whose held-back changes included a person's write that a newer change replaced
    /// (optional so snapshots from 2.0.0 still decode).
    var deferredHuman: Set<FieldKey>?
    var nextMutationSequence: UInt64
    var nextTransactionID: UInt64
    var tick: UInt64
    var pullCursor: UInt64
    var consecutiveFailures: Int
    var retryNotBefore: Date?
}

public enum SnapshotError: Error, Hashable, Sendable {
    /// The snapshot was taken with another device ID; restoring it would reuse that device's keys.
    case deviceMismatch(expected: String, found: String)
}

/// The client half of an offline-first sync protocol with two kinds of writer, a person and an
/// in-app agent, sharing one local store.
///
/// - Every local write is recorded as an author-tagged history entry and as one outbox mutation
///   per field, each with a stable idempotency key.
/// - `sync()` sends one batch at a time, in write order, never sending a mutation while an earlier
///   mutation of the same entity is parked; then it pulls remote changes.
/// - A remote change to a field with an unanswered local mutation is held back until that
///   mutation is answered, so a late acknowledgement can never roll the field back.
/// - An agent must write `basedOn:` an `EntityRead`. The engine refuses the write if a human
///   changed one of its fields on this device after the read; the server refuses it if a human
///   change the device had not seen yet arrived first.
public actor SyncEngine {
    public let configuration: SyncConfiguration
    /// Identifies this instance, so it accepts only reads it produced.
    private let instanceID = UUID()
    private let transport: any SyncTransport
    private let policy: any WritePolicy
    private let clock: @Sendable () -> Date

    private var store: [EntityID: [String: FieldRecord]] = [:]
    private var outbox: [Mutation] = []
    private var history: [HistoryEntry] = []
    private var conflicts: [ConflictRecord] = []
    private var deferred: [FieldKey: RemoteChange] = [:]
    /// Fields whose held-back changes included a person's write, even if a newer change by an
    /// agent replaced it in `deferred`.
    private var deferredHuman: Set<FieldKey> = []
    private var nextMutationSequence: UInt64 = 1
    private var nextTransactionID: UInt64 = 1
    private var tick: UInt64 = 0
    private var pullCursor: UInt64 = 0
    private var consecutiveFailures = 0
    private var retryNotBefore: Date?
    private var isSyncing = false

    public init(configuration: SyncConfiguration, transport: any SyncTransport,
                policy: any WritePolicy, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.configuration = configuration
        self.transport = transport
        self.policy = policy
        self.clock = clock
    }

    public init(configuration: SyncConfiguration, transport: any SyncTransport,
                policy: any WritePolicy, restoring snapshot: EngineSnapshot,
                clock: @escaping @Sendable () -> Date = { Date() }) throws {
        guard snapshot.deviceID == configuration.deviceID else {
            throw SnapshotError.deviceMismatch(expected: configuration.deviceID,
                                               found: snapshot.deviceID)
        }
        self.configuration = configuration
        self.transport = transport
        self.policy = policy
        self.clock = clock
        store = snapshot.store
        outbox = snapshot.outbox
        history = snapshot.history
        conflicts = snapshot.conflicts
        deferred = snapshot.deferred
        deferredHuman = snapshot.deferredHuman ?? []
        nextMutationSequence = snapshot.nextMutationSequence
        nextTransactionID = snapshot.nextTransactionID
        tick = snapshot.tick
        pullCursor = snapshot.pullCursor
        consecutiveFailures = snapshot.consecutiveFailures
        retryNotBefore = snapshot.retryNotBefore
    }

    // MARK: Reading

    public func read(_ entity: EntityID) -> EntityRead {
        var fields: [String: FieldSnapshot] = [:]
        for (name, record) in store[entity] ?? [:] {
            fields[name] = FieldSnapshot(value: record.value, version: record.serverVersion,
                                         pendingKey: lastPending(FieldKey(entity: entity, field: name))?.key)
        }
        return EntityRead(engineID: instanceID, entity: entity, fields: fields, tick: tick)
    }

    public func state() -> EngineState {
        var values: [EntityID: [String: String]] = [:]
        for (entity, fields) in store {
            values[entity] = fields.compactMapValues { $0.value }
        }
        return EngineState(values: values, outbox: outbox, history: history, conflicts: conflicts,
                           consecutiveFailures: consecutiveFailures, retryNotBefore: retryNotBefore,
                           pullCursor: pullCursor)
    }

    public func snapshot() -> EngineSnapshot {
        EngineSnapshot(deviceID: configuration.deviceID, store: store, outbox: outbox,
                       history: history, conflicts: conflicts, deferred: deferred,
                       deferredHuman: deferredHuman,
                       nextMutationSequence: nextMutationSequence,
                       nextTransactionID: nextTransactionID, tick: tick, pullCursor: pullCursor,
                       consecutiveFailures: consecutiveFailures, retryNotBefore: retryNotBefore)
    }

    // MARK: Writing

    /// A write by the person using the app. It is applied locally at once and queued for sync.
    public func userWrite(_ changes: [FieldChange], to entity: EntityID) -> WriteOutcome {
        record(changes, to: entity, by: .user, basedOn: nil, undoes: nil)
    }

    /// A write by an in-app agent, based on what the agent read. Refused (and nothing recorded)
    /// if the policy denies a field, or if a human changed one of the fields locally after `read`.
    public func agentWrite(_ changes: [FieldChange], to entity: EntityID, agent: AgentID,
                           basedOn read: EntityRead) -> WriteOutcome {
        record(changes, to: entity, by: .agent(agent), basedOn: read, undoes: nil)
    }

    /// Undo one history entry written on this device, by recording a user write that restores
    /// the old values of the fields the server did not refuse. Refused until the server has
    /// answered the entry, and refused if any of those fields was written again since, as far as
    /// this device has seen. An undo is a person's write: an edit from another device that has
    /// not reached this one yet is overwritten (last arrival wins between people).
    public func undo(_ transactionID: UInt64) -> UndoOutcome {
        guard let entry = history.first(where: { $0.id == transactionID }) else { return .notFound }
        guard entry.origin == .thisDevice else { return .notFromThisDevice }
        guard entry.undoneBy == nil else { return .alreadyUndone }
        guard entry.isSettled else { return .awaitingServer }
        let live = entry.changes.filter { !entry.rejectedFields.contains($0.field) }
        guard !live.isEmpty else { return .nothingToUndo }
        for change in live
        where (store[entry.entity]?[change.field]?.lastWriteTick ?? 0) != entry.tick {
            return .overwrittenSince(field: change.field)
        }
        let restore = live.map { FieldChange(field: $0.field, value: $0.oldValue) }
        switch record(restore, to: entry.entity, by: .user, basedOn: nil, undoes: transactionID) {
        case .recorded(let id): return .recorded(transaction: id)
        case .refused(let refusal): return .refused(refusal)
        }
    }

    /// Return every parked mutation to the queue with a fresh retry budget, and clear the backoff.
    @discardableResult
    public func retryParked() -> Int {
        var count = 0
        for index in outbox.indices where outbox[index].state == .parked {
            outbox[index].state = .pending
            outbox[index].attempts = 0
            count += 1
        }
        consecutiveFailures = 0
        retryNotBefore = nil
        return count
    }

    // MARK: Sync

    /// Push one batch, then pull. Only one sync runs at a time per engine; a second concurrent
    /// call returns `.alreadyRunning`. Writes made while a sync is suspended are kept and sent by
    /// the next sync.
    public func sync(ignoringBackoff: Bool = false) async -> SyncReport {
        guard !isSyncing else { return .alreadyRunning }
        if !ignoringBackoff, let notBefore = retryNotBefore, clock() < notBefore {
            return .backingOff(until: notBefore)
        }
        isSyncing = true
        defer { isSyncing = false }

        let batch = nextBatch()
        var confirmed = 0
        var rejected = 0
        if !batch.isEmpty {
            do {
                let response = try await transport.push(
                    PushBatch(deviceID: configuration.deviceID, mutations: batch))
                // Suspension point above: the outbox may have grown, and other mutations may
                // have been parked or retried. `reconcile` looks every mutation up by key.
                (confirmed, rejected) = reconcile(response, sent: batch)
            } catch {
                return .failed(recordFailure(stage: .push, sent: batch))
            }
        }
        let received: Int
        let moreToPull: Bool
        do {
            let response = try await transport.pull(since: pullCursor,
                                                    limit: configuration.maxPullBatch)
            received = applyPull(response)
            moreToPull = response.hasMore
        } catch {
            return .failed(recordFailure(stage: .pull, sent: []))
        }
        consecutiveFailures = 0
        retryNotBefore = nil
        pruneHistory()
        return .completed(SyncSummary(sent: batch.count, confirmed: confirmed, rejected: rejected,
                                      received: received, moreToPull: moreToPull))
    }

    // MARK: Private: writes

    private func record(_ changes: [FieldChange], to entity: EntityID, by author: Author,
                        basedOn read: EntityRead?, undoes: UInt64?) -> WriteOutcome {
        guard !changes.isEmpty else { return .refused(.noChanges) }
        var seen = Set<String>()
        for change in changes where !seen.insert(change.field).inserted {
            return .refused(.duplicateField(change.field))
        }
        for change in changes
        where policy.decide(author: author, entity: entity, field: change.field) == .deny {
            return .refused(.policyDenied(field: change.field))
        }
        if let read {
            guard read.engineID == instanceID else { return .refused(.readFromAnotherEngine) }
            guard read.entity == entity else { return .refused(.readOfDifferentEntity) }
            for change in changes
            where (store[entity]?[change.field]?.lastHumanTick ?? 0) > read.tick {
                return .refused(.staleRead(field: change.field))
            }
        }
        // Both operands are non-negative, so the subtraction cannot overflow.
        let limit = configuration.maxPendingMutations
        guard changes.count <= limit - outbox.count else { return .refused(.outboxFull(limit: limit)) }

        tick = Saturating.increment(tick)
        let transactionID = takeTransactionID()
        var keys: [IdempotencyKey] = []
        var recorded: [HistoryEntry.Change] = []
        for change in changes {
            let fieldKey = FieldKey(entity: entity, field: change.field)
            var fieldRecord = store[entity]?[change.field] ?? FieldRecord()
            let base: UInt64
            let predecessor: IdempotencyKey?
            if let read {
                // The agent's view: the version it read, and the unconfirmed local write it read.
                let snapshot = read.fields[change.field]
                base = snapshot?.version ?? 0
                predecessor = snapshot?.pendingKey
            } else {
                base = fieldRecord.serverVersion
                predecessor = lastPending(fieldKey)?.key
            }
            let key = IdempotencyKey(deviceID: configuration.deviceID, sequence: nextMutationSequence)
            nextMutationSequence = Saturating.increment(nextMutationSequence)
            outbox.append(Mutation(key: key, transaction: transactionID, entity: entity,
                                   field: change.field, value: change.value, author: author,
                                   baseVersion: base, predecessor: predecessor))
            recorded.append(HistoryEntry.Change(field: change.field, oldValue: fieldRecord.value,
                                                newValue: change.value))
            fieldRecord.value = change.value
            fieldRecord.lastWriteTick = tick
            if author.isHuman { fieldRecord.lastHumanTick = tick }
            store[entity, default: [:]][change.field] = fieldRecord
            keys.append(key)
        }
        history.append(HistoryEntry(id: transactionID, author: author, origin: .thisDevice,
                                    date: clock(), entity: entity, changes: recorded,
                                    undoes: undoes, undoneBy: nil, mutationKeys: keys, tick: tick))
        if let undoes, let index = history.firstIndex(where: { $0.id == undoes }) {
            history[index].undoneBy = transactionID
        }
        return .recorded(transaction: transactionID)
    }

    private func takeTransactionID() -> UInt64 {
        let id = nextTransactionID
        nextTransactionID = Saturating.increment(nextTransactionID)
        return id
    }

    private func lastPending(_ key: FieldKey) -> Mutation? {
        outbox.last { $0.entity == key.entity && $0.field == key.field }
    }

    private func hasPending(_ key: FieldKey) -> Bool { lastPending(key) != nil }

    // MARK: Private: sync

    /// Mutations in write order, up to the batch size. Once an entity has a parked mutation, none
    /// of its later mutations are sent, so the server never sees an entity's writes out of order.
    private func nextBatch() -> [Mutation] {
        var blocked = Set<EntityID>()
        var batch: [Mutation] = []
        for mutation in outbox {
            if blocked.contains(mutation.entity) { continue }
            if mutation.state == .parked {
                blocked.insert(mutation.entity)
                continue
            }
            batch.append(mutation)
            if batch.count >= configuration.maxBatchSize { break }
        }
        return batch
    }

    private func reconcile(_ response: PushResponse, sent: [Mutation]) -> (Int, Int) {
        var confirmed = 0
        var rejected = 0
        var unanswered: [IdempotencyKey] = []
        for mutation in sent {
            guard let result = response.results[mutation.key] else {
                unanswered.append(mutation.key)
                continue
            }
            guard let index = outbox.firstIndex(where: { $0.key == mutation.key }) else { continue }
            outbox.remove(at: index)
            let fieldKey = FieldKey(entity: mutation.entity, field: mutation.field)
            switch result {
            case .applied(let version):
                confirmed += 1
                // Nothing newer can have been adopted for this field while this mutation was
                // unanswered: remote changes to it were held back.
                var fieldRecord = store[mutation.entity]?[mutation.field] ?? FieldRecord()
                fieldRecord.serverVersion = version
                store[mutation.entity, default: [:]][mutation.field] = fieldRecord
                markAnswered(mutation, rejected: false)
            case .rejected(let reason, let current):
                rejected += 1
                conflicts.append(ConflictRecord(key: mutation.key, entity: mutation.entity,
                                                field: mutation.field, reason: reason,
                                                refusedValue: mutation.value, author: mutation.author,
                                                keptValue: current.value, keptAuthor: current.author,
                                                date: clock()))
                if conflicts.count > configuration.conflictRetention {
                    conflicts.removeFirst(conflicts.count - configuration.conflictRetention)
                }
                // A never-written field has no author; the restore is then not a human change.
                let kept = RemoteChange(entity: mutation.entity, field: mutation.field,
                                        value: current.value, version: current.version,
                                        author: current.author ?? mutation.author, deviceID: "")
                // `supersededByHuman` means a person wrote the field after the agent's base, even
                // if the value standing now is a later agent's: reads before it are stale.
                let keptIsHuman = current.author?.isHuman == true || reason == .supersededByHuman
                // Restoring a never-written field records no history entry: nobody made that change.
                let keptHasAuthor = current.author != nil
                if hasPending(fieldKey) {
                    // A later local write stands for now; the server's value is applied once that
                    // write is answered, if it is still the newest.
                    holdBack(kept, human: keptIsHuman)
                } else {
                    // The refused value is known to be wrong: restore the server's value even if
                    // this device already recorded that version.
                    adopt(kept, human: keptIsHuman, recordHistory: keptHasAuthor)
                }
                markAnswered(mutation, rejected: true)
            }
            if !hasPending(fieldKey) { applyHeldBack(fieldKey) }
        }
        if !unanswered.isEmpty { _ = bumpAttempts(unanswered) }
        return (confirmed, rejected)
    }

    private func markAnswered(_ mutation: Mutation, rejected: Bool) {
        // Transaction IDs are unique across local and received entries.
        guard let index = history.firstIndex(where: { $0.id == mutation.transaction }) else { return }
        history[index].answeredKeys.insert(mutation.key)
        if rejected { history[index].rejectedFields.append(mutation.field) }
    }

    private func recordFailure(stage: SyncFailure.Stage, sent: [Mutation]) -> SyncFailure {
        consecutiveFailures = Saturating.increment(consecutiveFailures)
        let parked = bumpAttempts(sent.map(\.key))
        // Re-read the clock: the failed call may have been suspended for a long time.
        let retryAt = clock().addingTimeInterval(
            configuration.retry.delay(afterFailures: consecutiveFailures))
        retryNotBefore = retryAt
        // Pruning also runs after failures, so a run of failed pulls cannot grow history.
        pruneHistory()
        return SyncFailure(stage: stage, sent: sent.count, newlyParked: parked, retryAt: retryAt)
    }

    private func bumpAttempts(_ keys: [IdempotencyKey]) -> Int {
        var parked = 0
        for key in keys {
            guard let index = outbox.firstIndex(where: { $0.key == key }) else { continue }
            outbox[index].attempts = Saturating.increment(outbox[index].attempts)
            // Only sent mutations get here, and parked ones are never sent.
            if outbox[index].attempts >= configuration.retry.maxAttempts {
                outbox[index].state = .parked
                parked += 1
            }
        }
        return parked
    }

    private func applyPull(_ response: PullResponse) -> Int {
        var received = 0
        for change in response.changes {
            let fieldKey = FieldKey(entity: change.entity, field: change.field)
            let known = store[change.entity]?[change.field]?.serverVersion ?? 0
            guard change.version > known else { continue }
            if hasPending(fieldKey) {
                holdBack(change, human: change.author.isHuman)
            } else {
                adopt(change, human: change.author.isHuman)
                received += 1
            }
        }
        pullCursor = max(pullCursor, response.cursor)
        return received
    }

    /// Keep the newest change per field, whatever order the transport delivers them in, and
    /// remember whether any held change was a person's, so collapsing never hides one.
    private func holdBack(_ change: RemoteChange, human: Bool) {
        let fieldKey = FieldKey(entity: change.entity, field: change.field)
        if human { deferredHuman.insert(fieldKey) }
        if (deferred[fieldKey]?.version ?? 0) < change.version { deferred[fieldKey] = change }
    }

    private func applyHeldBack(_ fieldKey: FieldKey) {
        let sawHuman = deferredHuman.remove(fieldKey) != nil
        guard let change = deferred.removeValue(forKey: fieldKey) else { return }
        let known = store[fieldKey.entity]?[fieldKey.field]?.serverVersion ?? 0
        guard change.version > known else { return }
        adopt(change, human: sawHuman || change.author.isHuman)
    }

    /// Callers guarantee `change` is newer than what this device holds, or (after a refusal) is
    /// the server's current value, which must replace the refused agent value.
    private func adopt(_ change: RemoteChange, human: Bool, recordHistory: Bool = true) {
        tick = Saturating.increment(tick)
        var fieldRecord = store[change.entity]?[change.field] ?? FieldRecord()
        let old = fieldRecord.value
        fieldRecord.value = change.value
        fieldRecord.serverVersion = change.version
        fieldRecord.lastWriteTick = tick
        if human { fieldRecord.lastHumanTick = tick }
        store[change.entity, default: [:]][change.field] = fieldRecord
        guard recordHistory else { return }
        history.append(HistoryEntry(id: takeTransactionID(), author: change.author,
                                    origin: .server, date: clock(), entity: change.entity,
                                    changes: [HistoryEntry.Change(field: change.field,
                                                                  oldValue: old,
                                                                  newValue: change.value)],
                                    undoes: nil, undoneBy: nil, mutationKeys: [], tick: tick))
    }

    /// Drop the oldest settled entries beyond `historyRetention`. An entry with a mutation the
    /// server has not answered is never dropped, whatever its age.
    private func pruneHistory() {
        let settled = history.indices.filter { history[$0].isSettled }
        let excess = settled.count - configuration.historyRetention
        // Required: `prefix` traps on a negative count.
        guard excess > 0 else { return }
        let drop = Set(settled.prefix(excess))
        history = history.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
    }
}
