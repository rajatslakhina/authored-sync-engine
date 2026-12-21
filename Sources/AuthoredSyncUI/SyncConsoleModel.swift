import Foundation
import Observation
import AuthoredSync

/// Drives the console: one `SyncEngine` (this phone), one `InMemorySyncServer` (the backend,
/// in-process), and scripted scenarios that make each guarantee visible. This module is the demo
/// console, not a general UI kit: its field names (`title`, `status`, `owner`) and wording suit
/// the demo, and its look may change in any minor release.
@MainActor
@Observable
public final class SyncConsoleModel {
    public struct Seed: Sendable {
        public let entities: [(EntityID, [String: String])]
        public init(_ entities: [(EntityID, [String: String])]) { self.entities = entities }
    }

    public let engine: SyncEngine
    public let server: InMemorySyncServer
    public let agent: AgentID
    public let seed: Seed
    public private(set) var state: EngineState?
    public private(set) var serverValues: [EntityID: [String: String]] = [:]
    /// Newest first, at most 12 lines.
    public private(set) var events: [String] = []
    public private(set) var isBusy = false
    public private(set) var networkDown = false

    public init(configuration: SyncConfiguration, policy: any WritePolicy, agent: AgentID,
                seed: Seed) {
        let server = InMemorySyncServer()
        self.server = server
        self.agent = agent
        self.seed = seed
        self.engine = SyncEngine(configuration: configuration, transport: server, policy: policy)
    }

    public var entityIDs: [EntityID] { seed.entities.map(\.0) }

    /// Seed the backend as if another device (the web app) had created the tasks, then pull.
    public func start() async {
        for (entity, fields) in seed.entities {
            for (field, value) in fields.sorted(by: { $0.key < $1.key }) {
                _ = try? await server.write(value, to: field, of: entity, by: .user, fromDevice: "web")
            }
        }
        await syncNow()
    }

    // MARK: Actions

    public func syncNow() async {
        await perform {
            let report = await engine.sync(ignoringBackoff: true)
            note(describe(report))
        }
    }

    public func userEdit(_ entity: EntityID, title: String) async {
        await perform {
            note("You: title → “\(title)”: \(describe(await engine.userWrite([FieldChange(field: "title", value: title)], to: entity)))")
        }
    }

    public func agentEdit(_ entity: EntityID, field: String, value: String) async {
        await perform {
            let read = await engine.read(entity)
            let outcome = await engine.agentWrite([FieldChange(field: field, value: value)],
                                                  to: entity, agent: agent, basedOn: read)
            note("Agent: \(field) → “\(value)”: \(describe(outcome))")
        }
    }

    /// The agent reads, a person edits the same field on the web, then the agent writes.
    public func raceOnWeb(_ entity: EntityID, humanTitle: String, agentTitle: String) async {
        await perform {
            let read = await engine.read(entity)
            note("Agent read “\(read.value("title") ?? "")” and starts thinking…")
            _ = try? await server.write(humanTitle, to: "title", of: entity, by: .user, fromDevice: "web")
            note("Meanwhile on the web, a person renames it “\(humanTitle)”")
            let outcome = await engine.agentWrite([FieldChange(field: "title", value: agentTitle)],
                                                  to: entity, agent: agent, basedOn: read)
            note("Agent writes “\(agentTitle)”: \(describe(outcome))")
            note(describe(await engine.sync(ignoringBackoff: true)))
        }
    }

    /// The agent reads, then the person edits the same field on this phone before it writes.
    public func raceOnDevice(_ entity: EntityID, humanTitle: String, agentTitle: String) async {
        await perform {
            let read = await engine.read(entity)
            _ = await engine.userWrite([FieldChange(field: "title", value: humanTitle)], to: entity)
            let outcome = await engine.agentWrite([FieldChange(field: "title", value: agentTitle)],
                                                  to: entity, agent: agent, basedOn: read)
            note("You edited after the agent read; agent write: \(describe(outcome))")
        }
    }

    /// Taking the network down makes every push fail. Bringing it back also returns parked
    /// writes to the queue and syncs, which is what an app should do when connectivity returns.
    public func setNetworkDown(_ down: Bool) async {
        await perform {
            networkDown = down
            await server.clearFaults()
            if down {
                await server.inject(.failPush, times: 1_000)
                note("Network: pushes now fail")
            } else {
                note("Network: restored; \(await engine.retryParked()) parked write(s) re-queued")
                note(describe(await engine.sync(ignoringBackoff: true)))
            }
        }
    }

    public func retryParked() async {
        await perform {
            let count = await engine.retryParked()
            note("Returned \(count) parked mutation(s) to the queue")
            note(describe(await engine.sync(ignoringBackoff: true)))
        }
    }

    public func undoLatestAgentChange() async {
        await perform {
            // Only an agent change the server confirmed can be undone.
            guard let entry = await engine.state().history.last(where: {
                if case .agent = $0.author {
                    return $0.origin == .thisDevice && $0.undoneBy == nil && $0.status == .confirmed
                }
                return false
            }) else {
                note("No confirmed agent change to undo")
                return
            }
            note("Undo agent change #\(entry.id): \(describe(await engine.undo(entry.id)))")
        }
    }

    // MARK: Scripted scenarios (launch argument `-scenario <name>`)

    public func run(scenario: String) async {
        guard let first = entityIDs.first else { return }
        let second = entityIDs.dropFirst().first ?? first
        switch scenario {
        case "race":
            await raceOnWeb(first, humanTitle: "Ship sync v2 Friday", agentTitle: "Ship sync v2 (agent plan)")
            await agentEdit(second, field: "status", value: "in progress")
            await syncNow()
            await agentEdit(second, field: "owner", value: "agent")
        case "offline":
            await setNetworkDown(true)
            await userEdit(first, title: "Offline edit 1")
            await userEdit(second, title: "Offline edit 2")
            for _ in 0..<3 { await syncNow() }
        case "reconnect":
            await run(scenario: "offline")
            await setNetworkDown(false)
        case "undo":
            await agentEdit(first, field: "status", value: "done")
            await syncNow()
            await undoLatestAgentChange()
            await syncNow()
        default:
            break
        }
    }

    // MARK: Private

    /// Runs one action at a time; a tap while another action runs is ignored.
    private func perform(_ body: () async -> Void) async {
        guard !isBusy else { return }
        isBusy = true
        await body()
        state = await engine.state()
        serverValues = await server.values()
        isBusy = false
    }

    private func note(_ line: String) {
        events.insert(line, at: 0)
        if events.count > 12 { events.removeLast(events.count - 12) }
    }

    private func describe(_ outcome: WriteOutcome) -> String {
        switch outcome {
        case .recorded(let id): "recorded as #\(id)"
        case .refused(let refusal): "refused (\(describe(refusal)))"
        }
    }

    private func describe(_ refusal: WriteRefusal) -> String {
        switch refusal {
        case .noChanges: "no changes"
        case .duplicateField(let f): "field \(f) twice"
        case .policyDenied(let f): "policy: agent may not write \(f)"
        case .staleRead(let f): "stale read: you changed \(f) after the agent read it"
        case .readOfDifferentEntity: "read of another entity"
        case .readFromAnotherEngine: "read from another engine"
        case .outboxFull(let limit): "outbox full (\(limit))"
        }
    }

    private func describe(_ outcome: UndoOutcome) -> String {
        switch outcome {
        case .recorded(let id): "recorded as your write #\(id)"
        case .notFound: "not found"
        case .notFromThisDevice: "not from this device"
        case .alreadyUndone: "already undone"
        case .awaitingServer: "waiting for the server's answer first"
        case .nothingToUndo: "nothing left to undo"
        case .overwrittenSince(let f): "\(f) was changed since"
        case .refused(let refusal): "refused (\(describe(refusal)))"
        }
    }

    private func describe(_ report: SyncReport) -> String {
        switch report {
        case .alreadyRunning: "Sync: already running"
        case .backingOff(let until): "Sync: backing off until \(until.formatted(date: .omitted, time: .standard))"
        case .completed(let s):
            "Sync: sent \(s.sent), confirmed \(s.confirmed), rejected \(s.rejected), received \(s.received)"
                + (s.moreToPull ? ", more to pull" : "")
        case .failed(let f):
            "Sync failed (\(f.stage.rawValue)): \(f.sent) sent, \(f.newlyParked) parked"
        }
    }
}
