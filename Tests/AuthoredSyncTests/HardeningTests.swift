import XCTest
@testable import AuthoredSync

/// Undo timing, key reuse, untrusted inputs, paging, and time read after a suspension.
final class HardeningTests: XCTestCase {
    // MARK: Undo waits for the server's answer

    func testUndoOfAnUnansweredAgentWriteWaitsSoThePersonsNewerEditSurvives() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        let agentOutcome = await engine.agentWrite(change("title", "Agent's"), to: "t1",
                                                   agent: planner, basedOn: read)
        let agentID = try XCTUnwrap(agentOutcome.transaction)
        let early = await engine.undo(agentID)
        XCTAssertEqual(early, .awaitingServer)
        _ = await engine.sync()
        let afterSync = await engine.undo(agentID)
        XCTAssertEqual(afterSync, .nothingToUndo)
        let local = await engine.state().values["t1"]?["title"]
        let onServer = await server.state(of: "title", of: "t1")
        XCTAssertEqual(local, "Person's")
        XCTAssertEqual(onServer?.value, "Person's")
    }

    func testUndoIsRefusedWhenAPulledChangeOverwroteTheField() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        let agentOutcome = await engine.agentWrite(change("status", "doing"), to: "t1",
                                                   agent: planner, basedOn: read)
        let agentID = try XCTUnwrap(agentOutcome.transaction)
        _ = await engine.sync()
        try await server.write("done", to: "status", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.sync()
        let undo = await engine.undo(agentID)
        XCTAssertEqual(undo, .overwrittenSince(field: "status"))
    }

    // MARK: Reused keys

    func testRestoringAnOldSnapshotCannotSilentlyLoseAWrite() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        let old = await engine.snapshot()
        _ = await engine.userWrite(change("title", "First"), to: "t1")
        _ = await engine.sync()
        // The app crashed before saving; the next launch restores the older snapshot.
        let restored = try SyncEngine(configuration: makeConfiguration(), transport: server,
                                      policy: plannerPolicy, restoring: old)
        _ = await restored.userWrite(change("title", "Second"), to: "t1") // reuses phone#1
        let report = await restored.sync()
        XCTAssertEqual(report.summary?.rejected, 1)
        let state = await restored.state()
        XCTAssertEqual(state.conflicts.first?.reason, .keyReused)
        XCTAssertEqual(state.values["t1"]?["title"], "First")
        let applied = await server.appliedCount
        XCTAssertEqual(applied, 1)
    }

    func testIdenticalRetryIsStillDeduplicatedNotRefused() async throws {
        let server = InMemorySyncServer()
        let mutation = Mutation(key: IdempotencyKey(deviceID: "p", sequence: 1), transaction: 1,
                                entity: "t1", field: "title", value: "x", author: .user,
                                baseVersion: 0, predecessor: nil)
        let batch = PushBatch(deviceID: "p", mutations: [mutation])
        let first = try await server.push(batch)
        let second = try await server.push(batch)
        XCTAssertEqual(first, second)
        XCTAssertEqual(second.results[mutation.key], .applied(version: 1))
    }

    func testEmptyDeviceIDIsRejected() {
        XCTAssertThrowsError(try SyncConfiguration(deviceID: "")) {
            XCTAssertEqual($0 as? ConfigurationError, .emptyDeviceID)
        }
        XCTAssertThrowsError(try SyncConfiguration(deviceID: "  \n"))
        XCTAssertNoThrow(try SyncConfiguration(deviceID: "d"))
    }

    // MARK: Untrusted inputs on the server

    func testServerRefusesABaseVersionNewerThanTheField() async throws {
        let server = InMemorySyncServer()
        try await server.write("human", to: "title", of: "t1", by: .user)
        let forged = Mutation(key: IdempotencyKey(deviceID: "p", sequence: 1), transaction: 1,
                              entity: "t1", field: "title", value: "agent", author: .agent(planner),
                              baseVersion: 99, predecessor: nil)
        let response = try await server.push(PushBatch(deviceID: "p", mutations: [forged]))
        XCTAssertEqual(response.results[forged.key],
                       .rejected(.invalidMutation, current: ServerField(value: "human", version: 1, author: .user)))
    }

    func testServerAcceptsABaseVersionEqualToTheField() async throws {
        let server = InMemorySyncServer()
        try await server.write("human", to: "title", of: "t1", by: .user)
        let ok = Mutation(key: IdempotencyKey(deviceID: "p", sequence: 1), transaction: 1,
                          entity: "t1", field: "title", value: "agent", author: .agent(planner),
                          baseVersion: 1, predecessor: nil)
        let response = try await server.push(PushBatch(deviceID: "p", mutations: [ok]))
        XCTAssertEqual(response.results[ok.key], .applied(version: 2))
    }

    func testServerRefusesAKeyFromAnotherDevice() async throws {
        let server = InMemorySyncServer()
        let foreign = Mutation(key: IdempotencyKey(deviceID: "other", sequence: 1), transaction: 1,
                               entity: "t1", field: "title", value: "x", author: .user,
                               baseVersion: 0, predecessor: nil)
        let response = try await server.push(PushBatch(deviceID: "p", mutations: [foreign]))
        XCTAssertEqual(response.results[foreign.key],
                       .rejected(.invalidMutation, current: ServerField(value: nil, version: 0, author: nil)))
    }

    func testPredecessorOfAnotherFieldDoesNotRaiseTheBase() async throws {
        let server = InMemorySyncServer()
        try await server.write("human", to: "title", of: "t1", by: .user)          // v1
        let other = Mutation(key: IdempotencyKey(deviceID: "p", sequence: 1), transaction: 1,
                             entity: "t1", field: "status", value: "x", author: .user,
                             baseVersion: 0, predecessor: nil)
        try await server.write("human 2", to: "title", of: "t1", by: .user)        // v2
        _ = try await server.push(PushBatch(deviceID: "p", mutations: [other]))       // v3 (status)
        let agent = Mutation(key: IdempotencyKey(deviceID: "p", sequence: 2), transaction: 2,
                             entity: "t1", field: "title", value: "agent", author: .agent(planner),
                             baseVersion: 1, predecessor: other.key)
        let response = try await server.push(PushBatch(deviceID: "p", mutations: [agent]))
        guard case .rejected(.supersededByHuman, _)? = response.results[agent.key] else {
            return XCTFail("expected supersededByHuman, got \(String(describing: response.results[agent.key]))")
        }
    }

    func testPredecessorFromAnotherDeviceOrEntityDoesNotRaiseTheBase() async throws {
        let server = InMemorySyncServer()
        try await server.write("human", to: "title", of: "t1", by: .user)            // v1
        let foreign = Mutation(key: IdempotencyKey(deviceID: "q", sequence: 1), transaction: 1,
                               entity: "t1", field: "title", value: "q human", author: .user,
                               baseVersion: 1, predecessor: nil)
        _ = try await server.push(PushBatch(deviceID: "q", mutations: [foreign]))     // v2, human
        let otherEntity = Mutation(key: IdempotencyKey(deviceID: "p", sequence: 1), transaction: 1,
                                   entity: "t9", field: "title", value: "x", author: .user,
                                   baseVersion: 0, predecessor: nil)
        _ = try await server.push(PushBatch(deviceID: "p", mutations: [otherEntity])) // v3
        for (sequence, predecessor) in [(UInt64(2), foreign.key), (UInt64(3), otherEntity.key)] {
            let agent = Mutation(key: IdempotencyKey(deviceID: "p", sequence: sequence), transaction: sequence,
                                 entity: "t1", field: "title", value: "agent", author: .agent(planner),
                                 baseVersion: 1, predecessor: predecessor)
            let response = try await server.push(PushBatch(deviceID: "p", mutations: [agent]))
            guard case .rejected(.supersededByHuman, _)? = response.results[agent.key] else {
                return XCTFail("predecessor \(predecessor) raised the base: \(String(describing: response.results[agent.key]))")
            }
        }
    }

    func testARestoredHumanValueMakesTheOldReadStale() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.agentWrite(change("title", "Agent 1"), to: "t1", agent: planner, basedOn: read)
        _ = await engine.sync() // refused; the person's value is restored
        let again = await engine.agentWrite(change("title", "Agent 2"), to: "t1", agent: planner, basedOn: read)
        XCTAssertEqual(again, .refused(.staleRead(field: "title")))
    }

    func testPullWithAZeroLimitStillReturnsOneChange() async throws {
        let server = InMemorySyncServer()
        try await server.write("a", to: "title", of: "t1", by: .user)
        try await server.write("b", to: "title", of: "t1", by: .user)
        let response = try await server.pull(since: 0, limit: 0)
        XCTAssertEqual(response.changes.map(\.version), [1])
        XCTAssertTrue(response.hasMore)
    }

    func testRefusalCarriesTheCurrentVersionAndAuthor() async throws {
        let server = InMemorySyncServer()
        try await server.write("human", to: "title", of: "t1", by: .user)               // v1
        try await server.write("agent x", to: "title", of: "t1", by: .agent(AgentID("x"))) // v2
        try await server.write("human 2", to: "title", of: "t1", by: .user)             // v3
        try await server.write("agent y", to: "title", of: "t1", by: .agent(AgentID("y"))) // v4
        let stale = Mutation(key: IdempotencyKey(deviceID: "p", sequence: 1), transaction: 1,
                             entity: "t1", field: "title", value: "late", author: .agent(planner),
                             baseVersion: 2, predecessor: nil)
        let response = try await server.push(PushBatch(deviceID: "p", mutations: [stale]))
        XCTAssertEqual(response.results[stale.key],
                       .rejected(.supersededByHuman,
                                 current: ServerField(value: "agent y", version: 4, author: .agent(AgentID("y")))))
    }

    func testConflictRecordNamesWhoWroteTheValueThatStands() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        try await server.write("Other agent", to: "title", of: "t1", by: .agent(AgentID("x")))
        _ = await engine.agentWrite(change("title", "Planner"), to: "t1", agent: planner, basedOn: read)
        _ = await engine.sync()
        let conflict = await engine.state().conflicts.first
        XCTAssertEqual(conflict?.keptValue, "Other agent")
        XCTAssertEqual(conflict?.keptAuthor, .agent(AgentID("x")))
        XCTAssertEqual(conflict?.author, .agent(planner))
        XCTAssertEqual(conflict?.refusedValue, "Planner")
    }

    func testRefusedAgentValueIsReplacedEvenIfThePullFails() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.agentWrite(change("title", "Agent's"), to: "t1", agent: planner, basedOn: read)
        await server.inject(.failPull)
        let report = await engine.sync()
        XCTAssertEqual(report.failure?.stage, .pull)
        let title = await engine.state().values["t1"]?["title"]
        XCTAssertEqual(title, "Person's")
    }

    func testRetryParkedClearsTheBackoffAndFailureCountAtOnce() async throws {
        let server = InMemorySyncServer()
        let clock = TestClock()
        let engine = makeEngine(server, clock: clock,
                                retry: RetryPolicy(initialDelay: 30, maxDelay: 60, maxAttempts: 1))
        _ = await engine.userWrite(change("title", "x"), to: "t1")
        await server.inject(.failPush)
        _ = await engine.sync()
        let parked = await engine.state()
        XCTAssertEqual(parked.consecutiveFailures, 1)
        XCTAssertNotNil(parked.retryNotBefore)
        _ = await engine.retryParked()
        let reset = await engine.state()
        XCTAssertEqual(reset.consecutiveFailures, 0)
        XCTAssertNil(reset.retryNotBefore)
        let report = await engine.sync() // no backoff left, so it runs at once
        XCTAssertEqual(report.summary?.confirmed, 1)
    }

    func testRestoreKeepsHeldBackChangesConflictsAndEveryCounter() async throws {
        let server = InMemorySyncServer()
        let clock = TestClock()
        let engine = makeEngine(server, clock: clock,
                                retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 1))
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.agentWrite(change("title", "Agent's"), to: "t1", agent: planner, basedOn: read)
        _ = await engine.sync() // a conflict
        _ = await engine.userWrite(change("status", "mine"), to: "t1")
        await server.inject(.dropPushResponse)
        _ = await engine.sync(ignoringBackoff: true) // applied, answer lost, parked
        try await server.write("web", to: "status", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.sync(ignoringBackoff: true) // nothing to push; the pull holds "web" back
        let saved = await engine.snapshot()
        XCTAssertFalse(saved.conflicts.isEmpty)
        XCTAssertFalse(saved.deferred.isEmpty)
        let restored = try SyncEngine(configuration: makeConfiguration(), transport: server,
                                      policy: plannerPolicy, restoring: saved, clock: { clock.now })
        let again = await restored.snapshot()
        XCTAssertEqual(again, saved)
        _ = await restored.retryParked()
        _ = await restored.sync()
        let status = await restored.state().values["t1"]?["status"]
        XCTAssertEqual(status, "web") // the held-back change survived the restore and is applied
    }

    func testOnlyTheNextPushIsHeld() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        let write = await engine.userWrite(change("title", "held"), to: "t1")
        _ = try XCTUnwrap(write.transaction)
        await server.holdNextPush()
        let syncing = Task { await engine.sync() }
        try await waitUntilHeld(server)
        let other = Mutation(key: IdempotencyKey(deviceID: "q", sequence: 1), transaction: 1, entity: "t2",
                             field: "title", value: "not held", author: .user, baseVersion: 0, predecessor: nil)
        let second = Task { try await server.push(PushBatch(deviceID: "q", mutations: [other])) }
        let secondFinished = await eventually { await server.appliedCount == 1 }
        XCTAssertTrue(secondFinished, "a second push was held too")
        await server.releaseHeldPush() // also frees a wrongly held second push, so nothing hangs
        let response = try await second.value
        XCTAssertEqual(response.results[other.key], .applied(version: 1))
        let report = try await finished(syncing)
        XCTAssertEqual(report.summary?.confirmed, 1)
        await server.releaseHeldPush() // nothing is held now: a second release must be a no-op
    }

    func testAWaiterRegisteredBeforeThePushIsWokenWhenItIsHeld() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        let write = await engine.userWrite(change("title", "held"), to: "t1")
        _ = try XCTUnwrap(write.transaction)
        let woken = Once()
        Task {
            await server.waitUntilPushIsHeld()
            _ = woken.claim()
        }
        let registered = await eventually { await server.waitingCount == 1 }
        XCTAssertTrue(registered)
        await server.holdNextPush()
        let syncing = Task { await engine.sync() }
        let wasWoken = await eventually { woken.isDone }
        XCTAssertTrue(wasWoken, "a waiter registered before the push was not woken")
        let left = await server.waitingCount
        XCTAssertEqual(left, 0)
        await server.releaseHeldPush()
        _ = try await finished(syncing)
    }

    func testWaitingForAPushThatIsAlreadyHeldReturnsAtOnce() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        let write = await engine.userWrite(change("title", "held"), to: "t1")
        _ = try XCTUnwrap(write.transaction)
        await server.holdNextPush()
        let syncing = Task { await engine.sync() }
        try await waitUntilHeld(server)
        try await waitUntilHeld(server) // already held: must not wait for another push
        await server.releaseHeldPush()
        _ = try await finished(syncing)
    }

    func testCancellingAWaitForAHeldPushReturnsWithoutOne() async throws {
        let server = InMemorySyncServer()
        let waiting = Task { await server.waitUntilPushIsHeld() }
        waiting.cancel()
        let returned = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = Once()
            Task {
                await waiting.value
                if once.claim() { continuation.resume(returning: true) }
            }
            Task {
                try? await Task.sleep(for: .seconds(5))
                if once.claim() { continuation.resume(returning: false) }
            }
        }
        XCTAssertTrue(returned)
    }

    func testAnotherDevicesSeenKeyIsRefusedNotAnsweredFromTheCache() async throws {
        let server = InMemorySyncServer()
        let mutation = Mutation(key: IdempotencyKey(deviceID: "a", sequence: 1), transaction: 1, entity: "t1",
                                field: "title", value: "x", author: .user, baseVersion: 0, predecessor: nil)
        _ = try await server.push(PushBatch(deviceID: "a", mutations: [mutation]))
        let replay = try await server.push(PushBatch(deviceID: "b", mutations: [mutation]))
        XCTAssertEqual(replay.results[mutation.key],
                       .rejected(.invalidMutation, current: ServerField(value: "x", version: 1, author: .user)))
        let duplicates = await server.duplicateCount
        XCTAssertEqual(duplicates, 0)
    }

    func testAPersonsChangeCollapsedBehindALaterAgentChangeStillMakesOldReadsStale() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retry: RetryPolicy(initialDelay: 1, maxDelay: 1, maxAttempts: 1))
        try await seed(server, engine)                                          // v1
        let read = await engine.read("t1")
        _ = await engine.agentWrite(change("title", "A1"), to: "t1", agent: planner, basedOn: read)
        await server.inject(.dropPushResponse)
        _ = await engine.sync(ignoringBackoff: true)                           // A1 applied as v2, answer lost
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")       // v3
        try await server.write("Other agent", to: "title", of: "t1", by: .agent(AgentID("x")))       // v4
        _ = await engine.sync(ignoringBackoff: true)                           // v3 and v4 held back as one
        _ = await engine.retryParked()
        _ = await engine.sync()                                                // v2 answered; v4 applied
        let title = await engine.state().values["t1"]?["title"]
        XCTAssertEqual(title, "Other agent")
        let late = await engine.agentWrite(change("title", "A2"), to: "t1", agent: planner, basedOn: read)
        XCTAssertEqual(late, .refused(.staleRead(field: "title")))
    }

    func testARefusalForAPersonsWriteMarksTheFieldEvenWhenAnAgentsValueStands() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)                                          // v1
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")       // v2
        try await server.write("Other agent", to: "title", of: "t1", by: .agent(AgentID("x")))       // v3
        _ = await engine.agentWrite(change("title", "A1"), to: "t1", agent: planner, basedOn: read)
        let report = await engine.sync()
        XCTAssertEqual(report.summary?.rejected, 1)
        let late = await engine.agentWrite(change("title", "A2"), to: "t1", agent: planner, basedOn: read)
        XCTAssertEqual(late, .refused(.staleRead(field: "title")))
    }

    func testReadFromAnotherEngineIsRefused() async {
        let server = InMemorySyncServer()
        let first = makeEngine(server)
        let second = makeEngine(server)
        let read = await first.read("t1")
        let outcome = await second.agentWrite(change("title", "x"), to: "t1", agent: planner, basedOn: read)
        XCTAssertEqual(outcome, .refused(.readFromAnotherEngine))
    }

    // MARK: Paging, pruning on failure, time after a suspension

    func testServerPagesThePullAndReportsMore() async throws {
        let server = InMemorySyncServer()
        for value in ["a", "b", "c"] { try await server.write(value, to: "title", of: "t1", by: .user) }
        let first = try await server.pull(since: 0, limit: 2)
        XCTAssertEqual(first.changes.map(\.version), [1, 2])
        XCTAssertEqual(first.cursor, 2)
        XCTAssertTrue(first.hasMore)
        let second = try await server.pull(since: first.cursor, limit: 2)
        XCTAssertEqual(second.changes.map(\.version), [3])
        XCTAssertFalse(second.hasMore)
        let exact = try await server.pull(since: 0, limit: 3)
        XCTAssertFalse(exact.hasMore)
        XCTAssertEqual(exact.cursor, 3)
    }

    func testEngineReportsMoreToPullAndCatchesUpOnTheNextSync() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, pullBatch: 1)
        try await server.write("a", to: "title", of: "t1", by: .user)
        try await server.write("b", to: "status", of: "t1", by: .user)
        let first = await engine.sync()
        XCTAssertEqual(first.summary?.received, 1)
        XCTAssertEqual(first.summary?.moreToPull, true)
        let second = await engine.sync()
        XCTAssertEqual(second.summary?.moreToPull, false)
        let values = await engine.state().values["t1"]
        XCTAssertEqual(values, ["title": "a", "status": "b"])
    }

    func testHistoryIsPrunedEvenWhenThePullFails() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, retention: 0)
        _ = await engine.userWrite(change("title", "x"), to: "t1")
        await server.inject(.failPull)
        let report = await engine.sync()
        XCTAssertEqual(report.failure?.stage, .pull)
        let history = await engine.state().history
        XCTAssertTrue(history.isEmpty)
    }

    func testBackoffIsMeasuredFromWhenTheFailedPushReturned() async throws {
        let server = InMemorySyncServer()
        let clock = TestClock()
        let engine = makeEngine(server, clock: clock)
        let write = await engine.userWrite(change("title", "x"), to: "t1")
        _ = try XCTUnwrap(write.transaction)
        await server.inject(.failPush)
        await server.holdNextPush()
        let syncing = Task { await engine.sync() }
        try await waitUntilHeld(server)
        clock.advance(100)
        await server.releaseHeldPush()
        let report = try await finished(syncing)
        XCTAssertEqual(report.failure?.retryAt, clock.now.addingTimeInterval(1))
    }

    // MARK: Server limits

    func testFaultQueueIgnoresNonPositiveCountsAndIsCapped() async {
        let server = InMemorySyncServer()
        await server.inject(.failPush, times: -1)
        await server.inject(.failPush, times: 0)
        let none = await server.queuedFaultCount
        XCTAssertEqual(none, 0)
        await server.inject(.failPull, times: .max)
        let capped = await server.queuedFaultCount
        XCTAssertEqual(capped, InMemorySyncServer.maxQueuedFaults)
    }

    func testServerStopsCleanlyWhenItsVersionSpaceIsExhausted() async throws {
        let server = InMemorySyncServer(startingVersion: .max - 1)
        try await server.write("last", to: "title", of: "t1", by: .user)
        do {
            try await server.write("one more", to: "title", of: "t1", by: .user)
            XCTFail("expected versionSpaceExhausted")
        } catch {
            XCTAssertEqual(error as? InMemorySyncServer.ServerError, .versionSpaceExhausted)
        }
        let version = await server.currentVersion
        XCTAssertEqual(version, .max)
    }

    func testPullKeepsACursorAheadOfTheServer() async throws {
        let server = InMemorySyncServer()
        try await server.write("a", to: "title", of: "t1", by: .user)
        let response = try await server.pull(since: 7, limit: 10)
        XCTAssertTrue(response.changes.isEmpty)
        XCTAssertEqual(response.cursor, 7)
    }
}
