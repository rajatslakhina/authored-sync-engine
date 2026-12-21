import XCTest
@testable import AuthoredSync

final class WriteTests: XCTestCase {
    func testUserWriteIsAppliedLocallyAndQueuedWithAStableKey() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        let outcome = await engine.userWrite(change("title", "Buy milk"), to: "t1")
        XCTAssertEqual(outcome, .recorded(transaction: 1))
        let state = await engine.state()
        XCTAssertEqual(state.values["t1"]?["title"], "Buy milk")
        XCTAssertEqual(state.outbox.count, 1)
        guard let mutation = state.outbox.first else { return }
        XCTAssertEqual(mutation.key, IdempotencyKey(deviceID: "phone", sequence: 1))
        XCTAssertEqual(mutation.baseVersion, 0)
        XCTAssertNil(mutation.predecessor)
        XCTAssertEqual(state.history.last?.status, .awaitingServer)
        XCTAssertEqual(state.history.last?.author, .user)
    }

    func testEmptyAndDuplicateFieldWritesAreRefusedAndRecordNothing() async {
        let engine = makeEngine(InMemorySyncServer())
        let empty = await engine.userWrite([], to: "t1")
        XCTAssertEqual(empty, .refused(.noChanges))
        let duplicate = await engine.userWrite(change("title", "a") + change("title", "b"), to: "t1")
        XCTAssertEqual(duplicate, .refused(.duplicateField("title")))
        let state = await engine.state()
        XCTAssertTrue(state.outbox.isEmpty)
        XCTAssertTrue(state.history.isEmpty)
        XCTAssertNil(state.values["t1"])
    }

    func testAgentWriteToAFieldOutsideItsAllowlistIsRefusedAndRecordsNothing() async {
        let engine = makeEngine(InMemorySyncServer())
        let read = await engine.read("t1")
        let outcome = await engine.agentWrite(change("status", "done") + change("owner", "agent"),
                                              to: "t1", agent: planner, basedOn: read)
        XCTAssertEqual(outcome, .refused(.policyDenied(field: "owner")))
        let state = await engine.state()
        XCTAssertTrue(state.outbox.isEmpty)
        XCTAssertNil(state.values["t1"]?["status"])
    }

    func testAgentWriteIsRefusedWhenThePersonChangedTheFieldAfterTheRead() async throws {
        let server = InMemorySyncServer()
        let engine = makeEngine(server)
        try await seed(server, engine)
        let read = await engine.read("t1")
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        let outcome = await engine.agentWrite(change("title", "Agent's"), to: "t1", agent: planner,
                                              basedOn: read)
        XCTAssertEqual(outcome, .refused(.staleRead(field: "title")))
        let title = await engine.state().values["t1"]?["title"]
        XCTAssertEqual(title, "Mine")
    }

    func testAgentWriteIsAcceptedWhenThePersonChangedTheFieldJustBeforeTheRead() async throws {
        let engine = makeEngine(InMemorySyncServer())
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        let read = await engine.read("t1")
        let outcome = await engine.agentWrite(change("title", "Agent's"), to: "t1", agent: planner,
                                              basedOn: read)
        XCTAssertNotNil(outcome.transaction)
    }

    func testStaleCheckIsPerFieldSoAnotherFieldCanStillBeWritten() async throws {
        let engine = makeEngine(InMemorySyncServer())
        let read = await engine.read("t1")
        _ = await engine.userWrite(change("title", "Mine"), to: "t1")
        let outcome = await engine.agentWrite(change("status", "doing"), to: "t1", agent: planner,
                                              basedOn: read)
        XCTAssertNotNil(outcome.transaction)
    }

    func testAgentWriteBasedOnAReadOfAnotherEntityIsRefused() async {
        let engine = makeEngine(InMemorySyncServer())
        let read = await engine.read("t2")
        let outcome = await engine.agentWrite(change("title", "x"), to: "t1", agent: planner, basedOn: read)
        XCTAssertEqual(outcome, .refused(.readOfDifferentEntity))
    }

    func testOutboxAcceptsWritesUpToExactlyTheLimitAndRefusesBeyondIt() async {
        let engine = makeEngine(InMemorySyncServer(), maxPending: 3)
        let two = await engine.userWrite(change("title", "a") + change("status", "b"), to: "t1")
        XCTAssertNotNil(two.transaction)
        let atLimit = await engine.userWrite(change("owner", "c"), to: "t1")
        XCTAssertNotNil(atLimit.transaction)
        let over = await engine.userWrite(change("title", "d"), to: "t2")
        XCTAssertEqual(over, .refused(.outboxFull(limit: 3)))
        let count = await engine.state().outbox.count
        XCTAssertEqual(count, 3)
    }

    func testAMultiFieldWriteThatWouldOverflowTheOutboxIsRefusedWhole() async {
        let engine = makeEngine(InMemorySyncServer(), maxPending: 2)
        let outcome = await engine.userWrite(change("a", "1") + change("b", "2") + change("c", "3"), to: "t1")
        XCTAssertEqual(outcome, .refused(.outboxFull(limit: 2)))
        let state = await engine.state()
        XCTAssertTrue(state.outbox.isEmpty)
        XCTAssertNil(state.values["t1"])
    }

    func testWriteStackedOnAnUnconfirmedWriteNamesItAsPredecessor() async {
        let engine = makeEngine(InMemorySyncServer())
        _ = await engine.userWrite(change("title", "one"), to: "t1")
        _ = await engine.userWrite(change("title", "two"), to: "t1")
        _ = await engine.userWrite(change("title", "three"), to: "t1")
        let outbox = await engine.state().outbox
        XCTAssertEqual(outbox.count, 3)
        guard outbox.count == 3 else { return }
        XCTAssertNil(outbox[0].predecessor)
        XCTAssertEqual(outbox[1].predecessor, outbox[0].key)
        XCTAssertEqual(outbox[2].predecessor, outbox[1].key)
    }

    func testAgentReadRecordsTheUnconfirmedLocalWriteItSaw() async {
        let engine = makeEngine(InMemorySyncServer())
        _ = await engine.userWrite(change("title", "one"), to: "t1")
        let read = await engine.read("t1")
        XCTAssertEqual(read.fields["title"]?.pendingKey, IdempotencyKey(deviceID: "phone", sequence: 1))
        XCTAssertEqual(read.value("title"), "one")
    }
}
