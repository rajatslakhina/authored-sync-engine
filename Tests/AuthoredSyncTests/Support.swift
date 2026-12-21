import Foundation
import XCTest
@testable import AuthoredSync

let planner = AgentID("planner")
let plannerPolicy = AgentFieldAllowlist([planner: ["title", "status"]])

/// A settable clock shared between a test and the engine.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
    func set(_ date: Date) { lock.withLock { current = date } }
}

/// Wraps the reference server so a test can act between the push and the pull, or drop answers.
actor HookedTransport: SyncTransport {
    let server: InMemorySyncServer
    private var afterPush: (@Sendable (InMemorySyncServer) async -> Void)?
    private var dropAnswers: Set<IdempotencyKey> = []
    private var reversePulls = false

    init(_ server: InMemorySyncServer) { self.server = server }

    func setAfterPush(_ hook: (@Sendable (InMemorySyncServer) async -> Void)?) { afterPush = hook }
    func dropAnswer(for key: IdempotencyKey) { dropAnswers.insert(key) }
    /// Deliver pulled changes newest first, as a transport that does not preserve order might.
    func reversePullOrder() { reversePulls = true }

    func push(_ batch: PushBatch) async throws -> PushResponse {
        let response = try await server.push(batch)
        if let afterPush { await afterPush(server) }
        afterPush = nil
        let kept = response.results.filter { !dropAnswers.contains($0.key) }
        dropAnswers.removeAll()
        return PushResponse(results: kept)
    }

    func pull(since cursor: UInt64) async throws -> PullResponse {
        let response = try await server.pull(since: cursor)
        guard reversePulls else { return response }
        return PullResponse(changes: response.changes.reversed(), cursor: response.cursor)
    }
}

func makeEngine(_ transport: any SyncTransport, clock: TestClock = TestClock(),
                deviceID: String = "phone", maxPending: Int = 500, batch: Int = 50,
                retention: Int = 100, conflictRetention: Int = 50,
                retry: RetryPolicy = RetryPolicy(initialDelay: 1, maxDelay: 60, maxAttempts: 5))
-> SyncEngine {
    SyncEngine(configuration: SyncConfiguration(deviceID: deviceID, maxPendingMutations: maxPending,
                                                maxBatchSize: batch, historyRetention: retention,
                                                conflictRetention: conflictRetention, retry: retry),
               transport: transport, policy: plannerPolicy, clock: { clock.now })
}

/// Seeds `t1.title = "Draft"` on the server from another device and pulls it into the engine.
func seed(_ server: InMemorySyncServer, _ engine: SyncEngine,
          fields: [String: String] = ["title": "Draft"]) async throws {
    for (field, value) in fields.sorted(by: { $0.key < $1.key }) {
        try await server.write(value, to: field, of: "t1", by: .user, fromDevice: "web")
    }
    _ = await engine.sync()
}

func change(_ field: String, _ value: String?) -> [FieldChange] {
    [FieldChange(field: field, value: value)]
}

extension SyncReport {
    var summary: SyncSummary? {
        if case .completed(let s) = self { return s }
        return nil
    }
    var failure: SyncFailure? {
        if case .failed(let f) = self { return f }
        return nil
    }
}

extension WriteOutcome {
    var transaction: UInt64? {
        if case .recorded(let id) = self { return id }
        return nil
    }
}
