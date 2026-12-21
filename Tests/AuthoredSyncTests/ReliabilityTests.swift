import XCTest
@testable import AuthoredSync

final class ReliabilityTests: XCTestCase {
    // MARK: Idempotency and crash recovery

    func testRetryAfterALostResponseIsDeduplicatedNotAppliedTwice() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        _ = await engine.userWrite(change("title", "Once"), to: "t1")
        await server.inject(.dropPushResponse)
        let failed = await engine.sync()
        XCTAssertEqual(failed.failure?.stage, .push)
        let appliedAfterFailure = await server.appliedCount
        XCTAssertEqual(appliedAfterFailure, 1)
        let retried = await engine.sync(ignoringBackoff: true)
        XCTAssertEqual(retried.summary?.confirmed, 1)
        let applied = await server.appliedCount
        let duplicates = await server.duplicateCount
        XCTAssertEqual(applied, 1)
        XCTAssertEqual(duplicates, 1)
    }

    func testRestoredEngineResendsWithTheSameKeysAfterTheAppWasKilled() async throws {
        let server = InMemorySyncServer()
        let config = makeConfiguration()
        let clock = TestClock()
        let engine = makeEngine(server, clock: clock)
        _ = await engine.userWrite(change("title", "Once"), to: "t1")
        await server.inject(.dropPushResponse)
        _ = await engine.sync()
        let saved = await engine.snapshot()
        // The app is killed here; a new process restores the snapshot.
        let restored = try SyncEngine(configuration: config, transport: server, policy: plannerPolicy,
                                      restoring: saved, clock: { clock.now })
        let restoredSnapshot = await restored.snapshot()
        XCTAssertEqual(restoredSnapshot, saved)
        let early = await restored.sync()
        XCTAssertEqual(early, .backingOff(until: clock.now.addingTimeInterval(1)))
        clock.advance(1)
        let report = await restored.sync()
        XCTAssertEqual(report.summary?.confirmed, 1)
        let applied = await server.appliedCount
        XCTAssertEqual(applied, 1)
        let next = await restored.userWrite(change("title", "Twice"), to: "t1")
        XCTAssertNotNil(next.transaction)
        let key = await restored.state().outbox.first?.key
        XCTAssertEqual(key, IdempotencyKey(deviceID: "phone", sequence: 2))
    }

    func testSnapshotFromAnotherDeviceIsRefused() async throws {
        let engine = makeEngine(InMemorySyncServer(), deviceID: "phone-a")
        let saved = await engine.snapshot()
        XCTAssertThrowsError(try SyncEngine(configuration: makeConfiguration(deviceID: "phone-b"),
                                            transport: InMemorySyncServer(), policy: plannerPolicy,
                                            restoring: saved)) { error in
            XCTAssertEqual(error as? SnapshotError, .deviceMismatch(expected: "phone-b", found: "phone-a"))
        }
    }

    func testSnapshotSurvivesAJSONRoundTrip() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        _ = await engine.agentWrite(change("status", "doing"), to: "t1", agent: planner, basedOn: read)
        let saved = await engine.snapshot()
        let data = try JSONEncoder().encode(saved)
        let decoded = try JSONDecoder().decode(EngineSnapshot.self, from: data)
        XCTAssertEqual(decoded, saved)
    }

    // MARK: Backoff and parking

    func testFailedPushBacksOffUntilExactlyTheRetryTime() async throws {
        let server = InMemorySyncServer()
        let clock = TestClock()
        let engine = makeEngine(server, clock: clock)
        _ = await engine.userWrite(change("title", "x"), to: "t1")
        await server.inject(.failPush)
        let failed = await engine.sync()
        let retryAt = clock.now.addingTimeInterval(1)
        XCTAssertEqual(failed.failure?.retryAt, retryAt)
        let early = await engine.sync()
        XCTAssertEqual(early, .backingOff(until: retryAt))
        clock.advance(0.5)
        let stillEarly = await engine.sync()
        XCTAssertEqual(stillEarly, .backingOff(until: retryAt))
        clock.set(retryAt)
        let onTime = await engine.sync()
        XCTAssertEqual(onTime.summary?.confirmed, 1)
    }

    func testConsecutiveFailuresDoubleTheBackoffAndASuccessResetsIt() async throws {
        let server = InMemorySyncServer()
        let clock = TestClock()
        let engine = makeEngine(server, clock: clock)
        _ = await engine.userWrite(change("title", "x"), to: "t1")
        await server.inject(.failPush, times: 2)
        _ = await engine.sync()
        let second = await engine.sync(ignoringBackoff: true)
        XCTAssertEqual(second.failure?.retryAt, clock.now.addingTimeInterval(2))
        _ = await engine.sync(ignoringBackoff: true)
        let state = await engine.state()
        XCTAssertEqual(state.consecutiveFailures, 0)
        XCTAssertNil(state.retryNotBefore)
    }

    func testMutationIsParkedExactlyWhenItsAttemptsReachTheLimit() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 2))
        _ = await engine.userWrite(change("title", "x"), to: "t1")
        await server.inject(.failPush, times: 2)
        let first = await engine.sync(ignoringBackoff: true)
        XCTAssertEqual(first.failure?.newlyParked, 0)
        let afterOne = await engine.state().outbox.first?.state
        XCTAssertEqual(afterOne, .pending)
        let second = await engine.sync(ignoringBackoff: true)
        XCTAssertEqual(second.failure?.newlyParked, 1)
        let parked = await engine.state().parked
        XCTAssertEqual(parked.count, 1)
        XCTAssertEqual(parked.first?.attempts, 2)
    }

    func testParkedMutationBlocksLaterWritesToItsEntityButNotToOthers() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 1))
        _ = await engine.userWrite(change("title", "first"), to: "t1")
        await server.inject(.failPush)
        _ = await engine.sync(ignoringBackoff: true)
        _ = await engine.userWrite(change("title", "second"), to: "t1")
        _ = await engine.userWrite(change("title", "other"), to: "t2")
        let report = await engine.sync(ignoringBackoff: true)
        XCTAssertEqual(report.summary?.sent, 1)
        let t1 = await server.state(of: "title", of: "t1")
        let t2 = await server.state(of: "title", of: "t2")
        XCTAssertNil(t1)
        XCTAssertEqual(t2?.value, "other")
        let retried = await engine.retryParked()
        XCTAssertEqual(retried, 1)
        let reset = await engine.state()
        XCTAssertEqual(reset.outbox.first?.attempts, 0)
        XCTAssertEqual(reset.consecutiveFailures, 0)
        XCTAssertNil(reset.retryNotBefore)
        let after = await engine.sync()
        XCTAssertEqual(after.summary?.sent, 2)
        let final = await server.state(of: "title", of: "t1")
        XCTAssertEqual(final?.value, "second")
    }

    // MARK: Held-back remote changes

    func testRemoteChangeHeldBackBehindAnUnansweredWriteIsAppliedOnceThatWriteIsAnswered() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 1))
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        await server.inject(.dropPushResponse)
        _ = await engine.sync(ignoringBackoff: true) // applied as v1, answer lost, parked
        try await server.write("Newer from web", to: "title", of: "t1", by: .user, fromDevice: "web")
        let pullOnly = await engine.sync(ignoringBackoff: true)
        XCTAssertEqual(pullOnly.summary?.received, 0)
        let stillMine = await engine.state().values["t1"]?["title"]
        XCTAssertEqual(stillMine, "Mine")
        _ = await engine.retryParked()
        _ = await engine.sync()
        let title = await engine.state().values["t1"]?["title"]
        XCTAssertEqual(title, "Newer from web")
    }

    func testOwnWriteHeldBackFromThePullIsNotAppliedTwice() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 1))
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        await server.inject(.dropPushResponse)
        _ = await engine.sync(ignoringBackoff: true) // applied as v1, answer lost, parked
        _ = await engine.sync(ignoringBackoff: true) // the pull sees its own v1 and holds it back
        _ = await engine.retryParked()
        _ = await engine.sync()
        let state = await engine.state()
        XCTAssertEqual(state.values["t1"]?["title"], "Mine")
        XCTAssertEqual(state.history.count, 1)
        XCTAssertEqual(state.history.first?.status, .confirmed)
    }

    func testOutOfOrderPullHoldsBackTheNewestChangeNotTheLastDelivered() async throws {
        let server = InMemorySyncServer()
        let transport = HookedTransport(server)
        await transport.reversePullOrder()
        let engine = makeEngine(transport, retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 1))
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        await server.inject(.dropPushResponse)
        _ = await engine.sync(ignoringBackoff: true) // applied as v1, answer lost, parked
        try await server.write("older", to: "title", of: "t1", by: .user, fromDevice: "web")
        try await server.write("newest", to: "title", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.sync(ignoringBackoff: true) // delivered v3, v2, v1: all held back
        _ = await engine.retryParked()
        _ = await engine.sync() // the lost answer (v1) arrives; the held v3 is newer
        let title = await engine.state().values["t1"]?["title"]
        XCTAssertEqual(title, "newest")
    }

    func testRefusedAgentWriteDoesNotOverwriteALaterLocalUserWrite() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, batch: 1)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.agentWrite(change("title", "Agent's"), to: "t1", agent: planner, basedOn: read)
        _ = await engine.userWrite(change("title", "Mine, later"), to: "t1")
        let report = await engine.sync() // sends only the agent write, which is refused
        XCTAssertEqual(report.summary?.rejected, 1)
        let held = await engine.state().values["t1"]?["title"]
        XCTAssertEqual(held, "Mine, later")
        _ = await engine.sync()
        let onServer = await server.state(of: "title", of: "t1")
        XCTAssertEqual(onServer?.value, "Mine, later")
    }

    func testAgentWriteIsRefusedLocallyWhenAPulledHumanChangeArrivedAfterTheRead() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.sync()
        let outcome = await engine.agentWrite(change("title", "Agent's"), to: "t1", agent: planner, basedOn: read)
        XCTAssertEqual(outcome, .refused(.staleRead(field: "title")))
    }

    func testHeldBackRemoteChangeOlderThanTheLocalWriteIsDropped() async throws {
        let server = InMemorySyncServer()
        let transport = HookedTransport(server)
        let engine = makeEngine(transport, batch: 1)
        _ = await engine.userWrite(change("title", "one"), to: "t1")
        _ = await engine.userWrite(change("title", "two"), to: "t1")
        await transport.setAfterPush { server in
            _ = try? await server.write("web", to: "title", of: "t1", by: .user, fromDevice: "web")
        }
        _ = await engine.sync() // sends "one"; the web write lands; "two" is still queued
        let held = await engine.state().values["t1"]?["title"]
        XCTAssertEqual(held, "two")
        _ = await engine.sync()
        let title = await engine.state().values["t1"]?["title"]
        let onServer = await server.state(of: "title", of: "t1")
        XCTAssertEqual(title, "two")
        XCTAssertEqual(onServer?.value, "two")
    }

    // MARK: Writes while a sync is suspended

    func testWritesMadeWhileAPushIsInFlightAreKeptAndSentNextTime() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        let first = await engine.userWrite(change("title", "first"), to: "t1")
        _ = try XCTUnwrap(first.transaction)
        await server.holdNextPush()
        let syncing = Task { await engine.sync() }
        try await waitUntilHeld(server)
        _ = await engine.userWrite(change("title", "second"), to: "t1")
        let concurrent = await engine.sync()
        XCTAssertEqual(concurrent, .alreadyRunning)
        await server.releaseHeldPush()
        let report = try await finished(syncing)
        XCTAssertEqual(report.summary?.confirmed, 1)
        let local = await engine.state()
        XCTAssertEqual(local.values["t1"]?["title"], "second")
        XCTAssertEqual(local.outbox.count, 1)
        _ = await engine.sync()
        let onServer = await server.state(of: "title", of: "t1")
        XCTAssertEqual(onServer?.value, "second")
    }

    func testAgentWriteInFlightIsRefusedIfAPersonEditsBeforeTheServerAppliesIt() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        let agentOutcome = await engine.agentWrite(change("title", "Agent's"), to: "t1", agent: planner,
                                                   basedOn: read)
        _ = try XCTUnwrap(agentOutcome.transaction)
        await server.holdNextPush()
        let syncing = Task { await engine.sync() }
        try await waitUntilHeld(server)
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        await server.releaseHeldPush()
        let report = try await finished(syncing)
        XCTAssertEqual(report.summary?.rejected, 1)
        let title = await engine.state().values["t1"]?["title"]
        XCTAssertEqual(title, "Person's")
    }

    // MARK: Undo

    func testUndoRestoresTheOldValueAsAUserWriteAndSyncsIt() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        let agentOutcome = await engine.agentWrite(change("title", "Agent's"), to: "t1",
                                                             agent: planner, basedOn: read)
        let agentID = try XCTUnwrap(agentOutcome.transaction)
        _ = await engine.sync()
        let undo = await engine.undo(agentID)
        guard case .recorded(let undoID) = undo else { return XCTFail("undo not recorded: \(undo)") }
        let state = await engine.state()
        XCTAssertEqual(state.values["t1"]?["title"], "Draft")
        XCTAssertEqual(state.history.first { $0.id == agentID }?.undoneBy, undoID)
        XCTAssertEqual(state.history.first { $0.id == undoID }?.author, .user)
        XCTAssertEqual(state.history.first { $0.id == undoID }?.undoes, agentID)
        _ = await engine.sync()
        let onServer = await server.state(of: "title", of: "t1")
        XCTAssertEqual(onServer?.value, "Draft")
        let again = await engine.undo(agentID)
        XCTAssertEqual(again, .alreadyUndone)
    }

    func testUndoIsRefusedWhenTheFieldWasWrittenAgainSince() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        let agentOutcome = await engine.agentWrite(change("title", "Agent's"), to: "t1",
                                                             agent: planner, basedOn: read)
        let agentID = try XCTUnwrap(agentOutcome.transaction)
        _ = await engine.sync()
        _ = await engine.userWrite(change("title", "Agent's"), to: "t1") // same value, later write
        let undo = await engine.undo(agentID)
        XCTAssertEqual(undo, .overwrittenSince(field: "title"))
    }

    func testUndoOfAWriteTheServerRefusedHasNothingToUndo() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        let agentOutcome = await engine.agentWrite(change("title", "Agent's"), to: "t1",
                                                             agent: planner, basedOn: read)
        let agentID = try XCTUnwrap(agentOutcome.transaction)
        _ = await engine.sync()
        let undo = await engine.undo(agentID)
        XCTAssertEqual(undo, .nothingToUndo)
    }

    func testUndoOfAReceivedChangeOrUnknownEntryIsRefused() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let firstEntry = await engine.state().history.first
        let receivedID = try XCTUnwrap(firstEntry?.id)
        let received = await engine.undo(receivedID)
        XCTAssertEqual(received, .notFromThisDevice)
        let unknown = await engine.undo(999)
        XCTAssertEqual(unknown, .notFound)
    }

    // MARK: Bounded growth

    func testPruningKeepsTheNewestSettledEntriesAndEveryUnansweredOne() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retention: 2,
                                retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 1))
        _ = await engine.userWrite(change("title", "parked"), to: "t0")
        await server.inject(.failPush)
        _ = await engine.sync(ignoringBackoff: true)
        for index in 1...4 {
            _ = await engine.userWrite(change("title", "w\(index)"), to: EntityID("t\(index)"))
        }
        _ = await engine.sync(ignoringBackoff: true)
        let history = await engine.state().history
        XCTAssertEqual(history.map(\.entity), ["t0", "t3", "t4"])
        XCTAssertEqual(history.first?.status, .awaitingServer)
    }

    func testRetentionOfExactlyTheSettledCountPrunesNothing() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retention: 2)
        _ = await engine.userWrite(change("title", "a"), to: "t1")
        _ = await engine.userWrite(change("title", "b"), to: "t2")
        _ = await engine.sync()
        let history = await engine.state().history
        XCTAssertEqual(history.count, 2)
    }

    func testConflictLogKeepsOnlyTheNewestRecords() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, conflictRetention: 1)
        try await seed(server, engine, fields: ["title": "Draft", "status": "todo"])
        let read = await engine.read("t1")
        try await server.write("P1", to: "title", of: "t1", by: .user, fromDevice: "web")
        try await server.write("P2", to: "status", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.agentWrite(change("title", "A1") + change("status", "A2"), to: "t1",
                                    agent: planner, basedOn: read)
        _ = await engine.sync()
        let conflicts = await engine.state().conflicts
        XCTAssertEqual(conflicts.map(\.field), ["status"])
    }
}
