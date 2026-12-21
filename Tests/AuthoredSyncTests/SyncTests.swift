import XCTest
@testable import AuthoredSync

final class SyncTests: XCTestCase {
    func testSyncDeliversAUserWriteAndConfirmsItsHistoryEntry() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        _ = await engine.userWrite(change("title", "Buy milk"), to: "t1")
        let report = await engine.sync()
        XCTAssertEqual(report.summary, SyncSummary(sent: 1, confirmed: 1, rejected: 0, received: 0))
        let state = await engine.state()
        XCTAssertTrue(state.outbox.isEmpty)
        XCTAssertEqual(state.history.last?.status, .confirmed)
        let onServer = await server.state(of: "title", of: "t1")
        XCTAssertEqual(onServer?.value, "Buy milk")
        XCTAssertEqual(onServer?.author, .user)
    }

    func testPullAppliesARemoteChangeOnceAndTagsItsAuthor() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await server.write("From web", to: "title", of: "t1", by: .user, fromDevice: "web")
        let first = await engine.sync()
        XCTAssertEqual(first.summary?.received, 1)
        let second = await engine.sync()
        XCTAssertEqual(second.summary?.received, 0)
        let state = await engine.state()
        XCTAssertEqual(state.values["t1"]?["title"], "From web")
        XCTAssertEqual(state.history.count, 1)
        XCTAssertEqual(state.history.first?.origin, .server)
        XCTAssertEqual(state.history.first?.status, .received)
        let pushes = await server.pushCount
        XCTAssertEqual(pushes, 0) // nothing to send, so no push request
    }

    func testOwnConfirmedWriteIsNotAppliedAgainWhenItComesBackInThePull() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        let report = await engine.sync()
        XCTAssertEqual(report.summary?.received, 0)
        let state = await engine.state()
        XCTAssertEqual(state.history.count, 1)
        XCTAssertEqual(state.pullCursor, 1)
        try await server.write("web", to: "status", of: "t2", by: .user, fromDevice: "web")
        let next = await engine.sync()
        XCTAssertEqual(next.summary?.received, 1)
        let cursor = await engine.state().pullCursor
        XCTAssertEqual(cursor, 2)
    }

    func testAgentWriteIsRefusedByTheServerWhenAPersonEditedOnAnotherDeviceAfterTheRead() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Person's", to: "title", of: "t1", by: .user, fromDevice: "web")
        let outcome = await engine.agentWrite(change("title", "Agent's"), to: "t1", agent: planner, basedOn: read)
        XCTAssertNotNil(outcome.transaction)
        let report = await engine.sync()
        XCTAssertEqual(report.summary?.rejected, 1)
        let state = await engine.state()
        XCTAssertEqual(state.values["t1"]?["title"], "Person's")
        XCTAssertEqual(state.conflicts.count, 1)
        XCTAssertEqual(state.conflicts.first?.refusedValue, "Agent's")
        XCTAssertEqual(state.conflicts.first?.keptValue, "Person's")
        let entry = state.history.first { $0.id == outcome.transaction }
        XCTAssertEqual(entry?.status, .rejected(fields: ["title"]))
        let onServer = await server.state(of: "title", of: "t1")
        XCTAssertEqual(onServer?.value, "Person's")
    }

    func testAgentWriteAppliesWhenOnlyAnotherAgentWroteAfterTheRead() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("Other agent", to: "title", of: "t1", by: .agent(AgentID("x")))
        _ = await engine.agentWrite(change("title", "Planner"), to: "t1", agent: planner, basedOn: read)
        let report = await engine.sync()
        XCTAssertEqual(report.summary?.confirmed, 1)
        let onServer = await server.state(of: "title", of: "t1")
        XCTAssertEqual(onServer?.value, "Planner")
    }

    func testAgentWriteStackedOnAnUnconfirmedHumanWriteInTheSameBatchIsApplied() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        let read = await engine.read("t1")
        _ = await engine.agentWrite(change("title", "Agent on top"), to: "t1", agent: planner, basedOn: read)
        let report = await engine.sync()
        XCTAssertEqual(report.summary, SyncSummary(sent: 2, confirmed: 2, rejected: 0, received: 0))
        let onServer = await server.state(of: "title", of: "t1")
        XCTAssertEqual(onServer?.value, "Agent on top")
    }

    func testAgentWriteBasedOnAReadTakenBeforeItsPredecessorWasConfirmedIsApplied() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        let read = await engine.read("t1")
        _ = await engine.sync() // confirms the user's write after the agent read it
        let outcome = await engine.agentWrite(change("title", "Agent"), to: "t1", agent: planner, basedOn: read)
        XCTAssertNotNil(outcome.transaction)
        let report = await engine.sync()
        XCTAssertEqual(report.summary?.confirmed, 1)
        XCTAssertEqual(report.summary?.rejected, 0)
    }

    func testAgentWriteToAFieldItHadNotSeenIsRefusedIfAPersonCreatedIt() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        try await server.write("doing", to: "status", of: "t1", by: .user, fromDevice: "web")
        _ = await engine.agentWrite(change("status", "done"), to: "t1", agent: planner, basedOn: read)
        let report = await engine.sync()
        XCTAssertEqual(report.summary?.rejected, 1)
        let status = await engine.state().values["t1"]?["status"]
        XCTAssertEqual(status, "doing")
    }

    func testWritesToOneEntityReachTheServerInWriteOrder() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server, batch: 1)
        _ = await engine.userWrite(change("title", "first"), to: "t1")
        _ = await engine.userWrite(change("title", "second"), to: "t1")
        let firstSync = await engine.sync()
        XCTAssertEqual(firstSync.summary?.sent, 1)
        let afterFirst = await server.state(of: "title", of: "t1")
        XCTAssertEqual(afterFirst?.value, "first")
        _ = await engine.sync()
        let afterSecond = await server.state(of: "title", of: "t1")
        XCTAssertEqual(afterSecond?.value, "second")
        let local = await engine.state().values["t1"]?["title"]
        XCTAssertEqual(local, "second")
    }

    func testPullFailureIsReportedAfterThePushResultsWereApplied() async throws {
        let server = InMemorySyncServer()
        let clock = TestClock()
        let engine = makeEngine(server, clock: clock)
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        await server.inject(.failPull)
        let report = await engine.sync()
        XCTAssertEqual(report.failure?.stage, .pull)
        XCTAssertEqual(report.failure?.sent, 0)
        XCTAssertEqual(report.failure?.retryAt, clock.now.addingTimeInterval(1))
        let state = await engine.state()
        XCTAssertTrue(state.outbox.isEmpty)
        XCTAssertEqual(state.history.last?.status, .confirmed)
        let onServer = await server.state(of: "title", of: "t1")
        XCTAssertEqual(onServer?.value, "Mine")
    }

    func testMutationWithoutAnAnswerStaysQueuedAndCountsAnAttempt() async throws {
        let server = InMemorySyncServer()
        let transport = HookedTransport(server)
        let engine = makeEngine(transport)
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        await transport.dropAnswer(for: IdempotencyKey(deviceID: "phone", sequence: 1))
        let report = await engine.sync()
        XCTAssertEqual(report.summary?.confirmed, 0)
        let outbox = await engine.state().outbox
        XCTAssertEqual(outbox.first?.attempts, 1)
        XCTAssertEqual(outbox.first?.state, .pending)
        _ = await engine.sync()
        let duplicates = await server.duplicateCount
        XCTAssertEqual(duplicates, 1)
        let after = await engine.state().outbox
        XCTAssertTrue(after.isEmpty)
    }
}
