import XCTest
import AuthoredSync
@testable import AuthoredSyncUI

/// Each demo scenario does what the demo README says it does.
@MainActor
final class ScenarioTests: XCTestCase {
    private func makeModel() throws -> SyncConsoleModel {
        let agent = AgentID("planner")
        let configuration = try SyncConfiguration(
            deviceID: "test-iphone", maxPendingMutations: 50, maxBatchSize: 10, historyRetention: 40,
            retry: RetryPolicy(initialDelay: 2, maxDelay: 30, maxAttempts: 3))
        return SyncConsoleModel(
            configuration: configuration, policy: AgentFieldAllowlist([agent: ["title", "status"]]),
            agent: agent,
            seed: SyncConsoleModel.Seed([
                ("task-1", ["title": "Draft", "status": "todo", "owner": "Rajat"]),
                ("task-2", ["title": "Review", "status": "todo", "owner": "Rajat"]),
            ]))
    }

    func testRaceKeepsThePersonsTitleAllowsTheStatusAndRefusesTheOwnerChange() async throws {
        let model = try makeModel()
        await model.start()
        await model.run(scenario: "race")
        let state = try XCTUnwrap(model.state)
        XCTAssertEqual(state.values["task-1"]?["title"], "Ship sync v2 Friday")
        XCTAssertEqual(state.conflicts.map(\.refusedValue), ["Ship sync v2 (agent plan)"])
        XCTAssertEqual(state.values["task-2"]?["status"], "in progress")
        XCTAssertEqual(state.values["task-2"]?["owner"], "Rajat")
        XCTAssertEqual(model.serverValues["task-2"]?["status"], "in progress")
        XCTAssertTrue(model.events.first?.contains("policy: agent may not write owner") == true)
    }

    func testOfflineParksBothEditsAfterThreeFailedPushesAndReconnectingSendsThem() async throws {
        let model = try makeModel()
        await model.start()
        await model.run(scenario: "offline")
        let state = try XCTUnwrap(model.state)
        XCTAssertEqual(state.parked.count, 2)
        XCTAssertEqual(state.consecutiveFailures, 3)
        XCTAssertEqual(model.serverValues["task-1"]?["title"], "Draft")
        await model.setNetworkDown(false)
        let after = try XCTUnwrap(model.state)
        XCTAssertTrue(after.outbox.isEmpty)
        XCTAssertEqual(model.serverValues["task-1"]?["title"], "Offline edit 1")
    }

    func testReconnectRequeuesParkedWritesAndSendsThem() async throws {
        let model = try makeModel()
        await model.start()
        await model.run(scenario: "reconnect")
        let state = try XCTUnwrap(model.state)
        XCTAssertTrue(state.outbox.isEmpty)
        XCTAssertEqual(state.consecutiveFailures, 0)
        XCTAssertEqual(model.serverValues["task-2"]?["title"], "Offline edit 2")
        XCTAssertTrue(model.events.contains { $0.contains("2 parked write(s) re-queued") })
    }

    func testRaceOnDeviceRefusesTheAgentLocally() async throws {
        let model = try makeModel()
        await model.start()
        await model.raceOnDevice("task-1", humanTitle: "Mine", agentTitle: "Agent's")
        XCTAssertEqual(model.state?.values["task-1"]?["title"], "Mine")
        XCTAssertTrue(model.events.first?.contains("stale read") == true)
    }

    func testRetryParkedButtonRequeuesAndSyncs() async throws {
        let model = try makeModel()
        await model.start()
        await model.run(scenario: "offline")
        await model.server.clearFaults()
        await model.retryParked()
        XCTAssertEqual(model.state?.outbox.count, 0)
        XCTAssertTrue(model.events.contains { $0.contains("Returned 2 parked mutation(s)") })
    }

    func testUndoRestoresTheStatusAsThePersonsWrite() async throws {
        let model = try makeModel()
        await model.start()
        await model.run(scenario: "undo")
        let state = try XCTUnwrap(model.state)
        XCTAssertEqual(state.values["task-1"]?["status"], "todo")
        XCTAssertEqual(model.serverValues["task-1"]?["status"], "todo")
        let undo = try XCTUnwrap(state.history.last { $0.undoes != nil })
        XCTAssertEqual(undo.author, .user)
        XCTAssertEqual(undo.status, .confirmed)
    }
}
