import XCTest
@testable import AuthoredSync

/// Cursor regressions, refusal restores, counters and latch edge cases.
final class EdgeCaseTests: XCTestCase {
    func testAPullCursorThatGoesBackwardsIsIgnored() async throws {
        let server = InMemorySyncServer()
        let transport = HookedTransport(server)
        let engine = makeEngine(transport)
        try await server.write("a", to: "title", of: "t1", by: .user)
        try await server.write("b", to: "status", of: "t1", by: .user)
        _ = await engine.sync()
        let before = await engine.state().pullCursor
        XCTAssertEqual(before, 2)
        await transport.overridePullCursor(0)
        _ = await engine.sync()
        let after = await engine.state().pullCursor
        XCTAssertEqual(after, 2)
        let since = await transport.lastPullSince
        XCTAssertEqual(since, 2) // the second pull asked only for changes after the cursor
    }

    func testADirectAgentWriteOnTheServerIsBasedOnTheCurrentVersion() async throws {
        let server = InMemorySyncServer()
        try await server.write("human", to: "title", of: "t1", by: .user)
        let result = try await server.write("agent", to: "title", of: "t1", by: .agent(planner))
        XCTAssertEqual(result, .applied(version: 2))
    }

    func testRetryParkedLeavesWaitingMutationsAttemptsAlone() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 3))
        _ = await engine.userWrite(change("title", "x"), to: "t1")
        await server.inject(.failPush)
        _ = await engine.sync()
        let returned = await engine.retryParked()
        XCTAssertEqual(returned, 0)
        let attempts = await engine.state().outbox.first?.attempts
        XCTAssertEqual(attempts, 1)
    }

    func testKeysAndEntitiesSortByDeviceThenSequenceAndByName() {
        let keys = [IdempotencyKey(deviceID: "b", sequence: 1), IdempotencyKey(deviceID: "a", sequence: 2),
                    IdempotencyKey(deviceID: "a", sequence: 1)]
        XCTAssertEqual(keys.sorted().map(\.description), ["a#1", "a#2", "b#1"])
        XCTAssertEqual([EntityID("t2"), EntityID("t1")].sorted(), [EntityID("t1"), EntityID("t2")])
    }

    func testSnapshotsSavedBefore2_0_1WithoutTheDeferredHumanKeyStillDecode() async throws {
        let engine = makeEngine(InMemorySyncServer())
        _ = await engine.userWrite(change("title", "x"), to: "t1")
        let data = try JSONEncoder().encode(await engine.snapshot())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "deferredHuman")
        let old = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(EngineSnapshot.self, from: old)
        XCTAssertNil(decoded.deferredHuman)
        let restored = try SyncEngine(configuration: makeConfiguration(), transport: InMemorySyncServer(),
                                      policy: plannerPolicy, restoring: decoded)
        let title = await restored.state().values["t1"]?["title"]
        XCTAssertEqual(title, "x")
    }

    func testACollapsedPersonsChangeSurvivesASnapshotRestore() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 1))
        try await seed(server, engine)
        let readBeforeRestore = await engine.read("t1")
        _ = await engine.agentWrite(change("title", "A1"), to: "t1", agent: planner, basedOn: readBeforeRestore)
        await server.inject(.dropPushResponse)
        _ = await engine.sync(ignoringBackoff: true)
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        try await server.write("Other agent", to: "title", of: "t1", by: .agent(AgentID("x")))
        _ = await engine.sync(ignoringBackoff: true) // both held back as one, flagged human
        let restored = try SyncEngine(configuration: makeConfiguration(), transport: server,
                                      policy: plannerPolicy, restoring: await engine.snapshot())
        let read = await restored.read("t1") // taken before the held-back change is applied
        _ = await restored.retryParked()
        _ = await restored.sync()
        let late = await restored.agentWrite(change("title", "A2"), to: "t1", agent: planner, basedOn: read)
        XCTAssertEqual(late, .refused(.staleRead(field: "title")))
    }

    func testARefusalRestoresTheServersValueAndVersionSoThePullDoesNotRepeatIt() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.agentWrite(change("title", "Agent's"), to: "t1", agent: planner, basedOn: read)
        let report = await engine.sync()
        XCTAssertEqual(report.summary?.rejected, 1)
        XCTAssertEqual(report.summary?.received, 0) // restored at v2 by the refusal, so the pull skips v2
        let state = await engine.state()
        XCTAssertEqual(state.values["t1"]?["title"], "Person's")
        XCTAssertEqual(state.history.filter { $0.origin == .server }.count, 2) // seed + restore
        let restore = try XCTUnwrap(state.history.last)
        XCTAssertEqual(restore.author, .user)
        XCTAssertEqual(restore.origin, .server)
    }

    func testRestoringANeverWrittenFieldRecordsNoHistoryEntry() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        let old = await engine.snapshot()
        _ = await engine.userWrite(change("status", "x"), to: "t1")
        _ = await engine.sync()                                             // phone#1 used
        let restored = try SyncEngine(configuration: makeConfiguration(), transport: server,
                                      policy: plannerPolicy, restoring: old)
        _ = await restored.userWrite(change("title", "reused"), to: "t5")  // phone#1 again
        let report = await restored.sync()
        XCTAssertEqual(report.summary?.rejected, 1)
        let state = await restored.state()
        XCTAssertNil(state.values["t5"]?["title"])
        XCTAssertTrue(state.history.filter { $0.origin == .server && $0.entity == "t5" }.isEmpty)
        let conflict = try XCTUnwrap(state.conflicts.first)
        XCTAssertNil(conflict.keptAuthor)
        XCTAssertEqual(conflict.reason, .keyReused)
    }

    func testAnAgentWriteAfterARefusalWithAnAgentsValueStillCarriesTheVersionItRead() async throws {
        let server = InMemorySyncServer()
        let first = makeEngine(server)
        try await seed(server, first)                                       // title v1
        let old = await first.snapshot()
        _ = await first.userWrite(change("status", "x"), to: "t1")
        _ = await first.sync()                                              // phone#1 applied (v2)
        let engine = try SyncEngine(configuration: makeConfiguration(), transport: server,
                                    policy: plannerPolicy, restoring: old)
        let read = await engine.read("t1")                                  // title at v1
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")       // v3
        try await server.write("Other agent", to: "title", of: "t1", by: .agent(AgentID("x")))       // v4
        _ = await engine.agentWrite(change("title", "A1"), to: "t1", agent: planner, basedOn: read)  // phone#1: reused
        let reused = await engine.sync()
        XCTAssertEqual(reused.summary?.rejected, 1)
        let outcome = await engine.agentWrite(change("title", "A2"), to: "t1", agent: planner, basedOn: read)
        XCTAssertNotNil(outcome.transaction) // the local check cannot see v3 here
        let report = await engine.sync()
        XCTAssertEqual(report.summary?.rejected, 1) // the server can: the read was at v1
        let conflict = await engine.state().conflicts.last
        XCTAssertEqual(conflict?.reason, .supersededByHuman)
    }

    func testCountersReportEachPushAndEachNewlyParkedMutation() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 1))
        _ = await engine.userWrite(change("title", "a"), to: "t1")
        _ = await engine.userWrite(change("title", "b"), to: "t2")
        await server.inject(.failPush)
        let failed = await engine.sync()
        XCTAssertEqual(failed.failure?.newlyParked, 2)
        let pushes = await server.pushCount
        XCTAssertEqual(pushes, 1)
        let retried = await engine.retryParked()
        XCTAssertEqual(retried, 2)
    }

    func testReleasingWithoutAHeldPushClearsTheHold() async throws {
        let server = InMemorySyncServer()
        await server.holdNextPush()
        await server.releaseHeldPush()
        let mutation = Mutation(key: IdempotencyKey(deviceID: "p", sequence: 1), transaction: 1, entity: "t1",
                                field: "title", value: "x", author: .user, baseVersion: 0, predecessor: nil)
        let push = Task { try await server.push(PushBatch(deviceID: "p", mutations: [mutation])) }
        let finished = await eventually { await server.appliedCount == 1 }
        XCTAssertTrue(finished, "the push was held after releaseHeldPush()")
        await server.releaseHeldPush()
        _ = try await push.value
    }

    func testCancellingARegisteredWaiterWakesIt() async throws {
        let server = InMemorySyncServer()
        let woken = Once()
        let waiting = Task {
            await server.waitUntilPushIsHeld()
            _ = woken.claim()
        }
        let registered = await eventually { await server.waitingCount == 1 }
        XCTAssertTrue(registered)
        waiting.cancel()
        let wasWoken = await eventually { woken.isDone }
        XCTAssertTrue(wasWoken, "a cancelled waiter was not resumed")
        let left = await server.waitingCount
        XCTAssertEqual(left, 0)
    }
}
