import XCTest
@testable import AuthoredSync

final class ConflictRuleTests: XCTestCase {
    func testHumanWriteAppliesEvenWhenItsBaseIsOlderThanTheLastHumanWrite() {
        XCTAssertEqual(ConflictRule.decide(author: .user, effectiveBase: 1, lastHumanVersion: 9), .apply)
    }

    func testAgentWriteIsRejectedWhenAHumanWroteAfterItsBase() {
        XCTAssertEqual(ConflictRule.decide(author: .agent(planner), effectiveBase: 4, lastHumanVersion: 5),
                       .reject(.supersededByHuman))
    }

    func testAgentWriteAppliesWhenItsBaseEqualsTheLastHumanVersion() {
        XCTAssertEqual(ConflictRule.decide(author: .agent(planner), effectiveBase: 5, lastHumanVersion: 5),
                       .apply)
    }

    func testAgentWriteAppliesWhenNoHumanEverWroteTheField() {
        XCTAssertEqual(ConflictRule.decide(author: .agent(planner), effectiveBase: 0, lastHumanVersion: 0),
                       .apply)
    }

    func testEffectiveBaseIsTheNewerOfBaseAndPredecessorVersion() {
        XCTAssertEqual(ConflictRule.effectiveBase(base: 3, predecessorVersion: 7), 7)
        XCTAssertEqual(ConflictRule.effectiveBase(base: 8, predecessorVersion: 7), 8)
        XCTAssertEqual(ConflictRule.effectiveBase(base: 3, predecessorVersion: nil), 3)
    }
}

final class ServerTests: XCTestCase {
    func testPullReturnsOnlyChangesAfterTheCursorInVersionOrder() async throws {
        let server = InMemorySyncServer()
        try await server.write("a", to: "title", of: "t1", by: .user)
        try await server.write("b", to: "title", of: "t1", by: .user)
        try await server.write("c", to: "title", of: "t1", by: .user)
        let response = try await server.pull(since: 1, limit: 100)
        XCTAssertEqual(response.changes.map(\.version), [2, 3])
        XCTAssertEqual(response.cursor, 3)
        let empty = try await server.pull(since: 3, limit: 100)
        XCTAssertTrue(empty.changes.isEmpty)
        XCTAssertEqual(empty.cursor, 3)
    }

    func testValuesCurrentVersionAndClearFaultsReflectTheServerState() async throws {
        let server = InMemorySyncServer()
        try await server.write("a", to: "title", of: "t1", by: .user)
        try await server.write(nil, to: "status", of: "t1", by: .user)
        let values = await server.values()
        XCTAssertEqual(values, ["t1": ["title": "a"]])
        let version = await server.currentVersion
        XCTAssertEqual(version, 2)
        await server.inject(.failPull, times: 3)
        await server.clearFaults()
        let pulled = try await server.pull(since: 0, limit: 100)
        XCTAssertEqual(pulled.changes.count, 2)
    }

    func testAnAgentWriteDoesNotMoveTheLastHumanVersion() async throws {
        let server = InMemorySyncServer()
        try await server.write("human", to: "title", of: "t1", by: .user)
        try await server.write("agent", to: "title", of: "t1", by: .agent(planner))
        let stale = Mutation(key: IdempotencyKey(deviceID: "p", sequence: 1), transaction: 1,
                             entity: "t1", field: "title", value: "late agent", author: .agent(planner),
                             baseVersion: 1, predecessor: nil)
        let response = try await server.push(PushBatch(deviceID: "p", mutations: [stale]))
        XCTAssertEqual(response.results[stale.key], .applied(version: 3))
    }
}

final class PolicyTests: XCTestCase {
    func testUserMayWriteAnyField() {
        XCTAssertEqual(plannerPolicy.decide(author: .user, entity: "t1", field: "owner"), .allow)
    }

    func testAgentMayWriteOnlyItsListedFields() {
        XCTAssertEqual(plannerPolicy.decide(author: .agent(planner), entity: "t1", field: "status"), .allow)
        XCTAssertEqual(plannerPolicy.decide(author: .agent(planner), entity: "t1", field: "owner"), .deny)
    }

    func testUnlistedAgentMayWriteNothing() {
        XCTAssertEqual(plannerPolicy.decide(author: .agent(AgentID("other")), entity: "t1", field: "title"),
                       .deny)
    }
}

final class RetryPolicyTests: XCTestCase {
    func testDelayDoublesFromTheInitialDelayAndStopsAtTheCap() {
        let policy = RetryPolicy(initialDelay: 2, maxDelay: 10, maxAttempts: 3)
        XCTAssertEqual(policy.delay(afterFailures: 0), 0)
        XCTAssertEqual(policy.delay(afterFailures: 1), 2)
        XCTAssertEqual(policy.delay(afterFailures: 2), 4)
        XCTAssertEqual(policy.delay(afterFailures: 3), 8)
        XCTAssertEqual(policy.delay(afterFailures: 4), 10)
        XCTAssertEqual(policy.delay(afterFailures: .max), 10)
    }

    func testNegativeFailureCountMeansNoDelay() {
        XCTAssertEqual(RetryPolicy().delay(afterFailures: -3), 0)
    }

    func testInvalidValuesAreClampedToSafeOnes() {
        let nan = RetryPolicy(initialDelay: .nan, maxDelay: .infinity, maxAttempts: 0)
        XCTAssertEqual(nan.initialDelay, 1)
        XCTAssertEqual(nan.maxDelay, 1)
        XCTAssertEqual(nan.maxAttempts, 1)
        let negative = RetryPolicy(initialDelay: -5, maxDelay: 0.5, maxAttempts: -1)
        XCTAssertEqual(negative.initialDelay, 1)
        XCTAssertEqual(negative.maxDelay, 1)
        XCTAssertEqual(negative.maxAttempts, 1)
        let zero = RetryPolicy(initialDelay: 0, maxDelay: 10, maxAttempts: 1)
        XCTAssertEqual(zero.initialDelay, 1)
    }

    func testMaxDelayEqualToInitialDelayIsKept() {
        let policy = RetryPolicy(initialDelay: 3, maxDelay: 3, maxAttempts: 2)
        XCTAssertEqual(policy.maxDelay, 3)
        XCTAssertEqual(policy.delay(afterFailures: 5), 3)
    }

    func testInfiniteInitialDelayIsReplacedByTheDefault() {
        let policy = RetryPolicy(initialDelay: .infinity, maxDelay: 10, maxAttempts: 2)
        XCTAssertEqual(policy.initialDelay, 1)
        XCTAssertEqual(policy.delay(afterFailures: 2), 2)
    }

    func testConfigurationClampsEveryLimit() throws {
        let config = try SyncConfiguration(deviceID: "d", maxPendingMutations: 0, maxBatchSize: -2,
                                           historyRetention: -1, conflictRetention: 0, maxPullBatch: 0)
        XCTAssertEqual(config.maxPullBatch, 1)
        XCTAssertEqual(config.maxPendingMutations, 1)
        XCTAssertEqual(config.maxBatchSize, 1)
        XCTAssertEqual(config.historyRetention, 0)
        XCTAssertEqual(config.conflictRetention, 1)
    }

    func testMutationClampsANegativeAttemptCountToZero() {
        let mutation = Mutation(key: IdempotencyKey(deviceID: "p", sequence: 1), transaction: 1, entity: "t1",
                                field: "title", value: nil, author: .user, baseVersion: 0, predecessor: nil,
                                attempts: -4)
        XCTAssertEqual(mutation.attempts, 0)
    }

    func testSaturatingIncrementStopsAtTheMaximum() {
        XCTAssertEqual(Saturating.increment(Int.max), .max)
        XCTAssertEqual(Saturating.increment(UInt64.max), .max)
        XCTAssertEqual(Saturating.increment(41), 42)
        XCTAssertEqual(Saturating.increment(UInt64(41)), 42)
    }
}
