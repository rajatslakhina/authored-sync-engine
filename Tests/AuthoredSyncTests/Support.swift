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
    private var cursorOverride: UInt64?
    /// The cursor the engine passed to the latest pull.
    private(set) var lastPullSince: UInt64?

    init(_ server: InMemorySyncServer) { self.server = server }

    func setAfterPush(_ hook: (@Sendable (InMemorySyncServer) async -> Void)?) { afterPush = hook }
    func dropAnswer(for key: IdempotencyKey) { dropAnswers.insert(key) }
    /// Deliver pulled changes newest first, as a transport that does not preserve order might.
    func reversePullOrder() { reversePulls = true }
    /// Answer pulls with this cursor instead of the server's (a transport that goes backwards).
    func overridePullCursor(_ cursor: UInt64) { cursorOverride = cursor }

    func push(_ batch: PushBatch) async throws -> PushResponse {
        let response = try await server.push(batch)
        if let afterPush { await afterPush(server) }
        afterPush = nil
        let kept = response.results.filter { !dropAnswers.contains($0.key) }
        dropAnswers.removeAll()
        return PushResponse(results: kept)
    }

    func pull(since cursor: UInt64, limit: Int) async throws -> PullResponse {
        lastPullSince = cursor
        var response = try await server.pull(since: cursor, limit: limit)
        if let cursorOverride {
            response = PullResponse(changes: response.changes, cursor: cursorOverride, hasMore: response.hasMore)
        }
        guard reversePulls else { return response }
        return PullResponse(changes: response.changes.reversed(), cursor: response.cursor,
                            hasMore: response.hasMore)
    }
}

func makeConfiguration(deviceID: String = "phone", maxPending: Int = 500, batch: Int = 50,
                       retention: Int = 100, conflictRetention: Int = 50, pullBatch: Int = 500,
                       retry: RetryPolicy = RetryPolicy(initialDelay: 1, maxDelay: 60, maxAttempts: 5))
-> SyncConfiguration {
    // Safe: every caller passes a non-empty device ID, the only thing the initializer rejects.
    try! SyncConfiguration(deviceID: deviceID, maxPendingMutations: maxPending, maxBatchSize: batch,
                           historyRetention: retention, conflictRetention: conflictRetention,
                           maxPullBatch: pullBatch, retry: retry)
}

func makeEngine(_ transport: any SyncTransport, clock: TestClock = TestClock(),
                deviceID: String = "phone", maxPending: Int = 500, batch: Int = 50,
                retention: Int = 100, conflictRetention: Int = 50, pullBatch: Int = 500,
                retry: RetryPolicy = RetryPolicy(initialDelay: 1, maxDelay: 60, maxAttempts: 5))
-> SyncEngine {
    SyncEngine(configuration: makeConfiguration(deviceID: deviceID, maxPending: maxPending, batch: batch,
                                                retention: retention, conflictRetention: conflictRetention,
                                                pullBatch: pullBatch, retry: retry),
               transport: transport, policy: plannerPolicy, clock: { clock.now })
}

struct NoPushHeld: Error {}
struct TaskDidNotFinish: Error {}

/// The task's value, or a test failure (instead of a hang) after 5 seconds.
func finished<T: Sendable>(_ task: Task<T, Never>, file: StaticString = #filePath, line: UInt = #line)
async throws -> T {
    let box = ResultBox<T>()
    let finished = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let once = Once()
        Task {
            box.value = await task.value
            if once.claim() { continuation.resume(returning: true) }
        }
        Task {
            try? await Task.sleep(for: .seconds(5))
            if once.claim() { continuation.resume(returning: false) }
        }
    }
    guard finished, let result = box.value else {
        XCTFail("task did not finish within 5 s", file: file, line: line)
        throw TaskDidNotFinish()
    }
    return result
}

final class ResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    var value: T? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// Polls `condition` until it holds or `seconds` pass. Used only to observe that something did
/// NOT block (where no latch exists to wait on); returns whether the condition held.
func eventually(within seconds: Double = 5, _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// Resolves a continuation once, whichever of several racing tasks gets there first.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    var isDone: Bool { lock.withLock { done } }
}

/// Waits until the server holds a push, failing the test (instead of hanging) after 5 seconds.
/// The sleep is only a bound; the wait itself is the server's latch. Neither racing task is
/// awaited, so a waiter the server never resumes cannot block the test.
func waitUntilHeld(_ server: InMemorySyncServer, file: StaticString = #filePath,
                   line: UInt = #line) async throws {
    let held = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        let once = Once()
        Task {
            await server.waitUntilPushIsHeld()
            if once.claim() { continuation.resume(returning: true) }
        }
        Task {
            try? await Task.sleep(for: .seconds(5))
            if once.claim() { continuation.resume(returning: false) }
        }
    }
    if !held {
        XCTFail("no push was held within 5 s", file: file, line: line)
        throw NoPushHeld()
    }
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
