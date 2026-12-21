# AuthoredSync: two writers, one store

**An offline-first sync engine for an iOS app in which two kinds of writer edit the same data: the person using the app and the app's own AI agent. Every write is tagged with its author, and the rule for conflicts treats them differently: an agent's write never replaces a person's write that the agent had not seen, as far as the server can tell (scope and exceptions below).**

<p align="center">
  <img src="docs/demo-agent-write-refused.png" width="300" alt="Demo app after the race scenario: the agent read task-1, a person renamed it on the web to Ship sync v2 Friday, and the agent then wrote its own title. Under Agent writes the server refused: Agent wanted Ship sync v2 (agent plan), Kept the person's Ship sync v2 Friday. The history below tags each change Agent planner or Person (web)">
</p>

Most offline-first sync designs assume every writer is a person, and settle conflicts with "last write wins". Put an agent in the app and that assumption breaks. Three things go wrong first:

1. **The agent overwrites what the person just typed.** The agent reads a task, spends 20 seconds thinking, and writes back a new title. In those 20 seconds the person renamed the task on their laptop. Last write wins, so the person's edit is gone, and nothing tells them.
2. **A retry applies a write twice.** The phone sends a batch on a weak connection, the server applies it, and the response is lost. The phone sends it again. Without idempotency the server applies the write a second time; with a counter or a list, that is a real bug.
3. **A late acknowledgement rolls a field back.** A change from another device arrives while this phone still has an unconfirmed write to the same field. If the phone applies the remote change, then its own older confirmation, the field ends up on the wrong value and stays there.

AuthoredSync handles all three, in a core module of about 1,100 lines of Swift (comments included) with no dependencies. It works the same whichever agent writes: an on-device model, a cloud model such as Claude, or a rules engine.

> **Demo app:** (added after the companion repo is pushed)

## Why this matters

An agent that edits user data is a second writer with different rights, and an engineering lead has to decide what those rights are before the first agent feature ships. AuthoredSync writes those decisions into code that every feature goes through:

- **Authorship is data.** Every history entry and every outbox mutation records `.user` or `.agent(AgentID)`. The UI can show who changed what; undo can target the agent's changes.
- **An agent must say what it read.** `agentWrite(_:to:agent:basedOn:)` takes the `EntityRead` the agent worked from, and only `read(_:)` can produce one (it has no public initializer). An agent write without a read does not compile.
- **The conflict rule lives on the server, so no client bug can skip it.** The client also checks locally, so most stale agent writes are refused before they reach the network.
- **Agents get an allowlist of fields.** An agent with no entry can write nothing (`AgentFieldAllowlist` fails closed).

### How it compares

- **CloudKit's `.ifServerRecordUnchanged` save policy** refuses a save if the record changed on the server at all, whoever changed it. AuthoredSync refuses only an agent's write, and only for a field a person changed after the agent's read; a person's write always goes through.
- **Plain last-write-wins** (the default in most sync layers) loses the person's edit in failure 1.
- **What it costs:** one actor on the client, and on the server a result stored per idempotency key plus a "last human version" per field.

## How it works

```
 person ──userWrite──┐                                   ┌── InMemorySyncServer (reference)
                     ▼                                   │    apply in order · dedupe by key ·
 agent ──read──► EntityRead ──agentWrite──► SyncEngine ──push──► conflict rule · version log
                     (fields, versions,     (actor)      │
                      unconfirmed write,     │ history: author-tagged entries
                      change counter)        │ outbox:  one mutation per field, stable key
                                             │ store:   value, server version, last human change
                                             ◄──pull──┘ remote changes, held back per field while
                                                        a local write to that field is unanswered
```

| Type | Role |
|---|---|
| `SyncEngine` | Actor. Local store, author-tagged history, outbox, `sync()` (one push, then one pull), `undo(_:)`, `retryParked()`, `snapshot()` and restore. |
| `EntityRead` | What a reader saw: each field's value, the last server version the device knew, the unconfirmed local write it saw (if any), and the engine's change counter. |
| `Mutation`, `IdempotencyKey` | One field write in the outbox and on the wire. The key is the device ID plus a per-device sequence number, assigned when the write is recorded and kept across retries and app restarts. |
| `ConflictRule` | The server's rule as a pure function: `decide(author:effectiveBase:lastHumanVersion:)` and `effectiveBase(base:predecessorVersion:)`. |
| `SyncTransport` | `push(_:)` and `pull(since:)`. Implement it over your API. |
| `InMemorySyncServer` | A reference server that implements the protocol in memory, with fault injection (`failPush`, `dropPushResponse`, `failPull`) and a latch that holds a push in flight. It backs the tests and the demo. It is part of the public API and covered by semver, but it is not a production server: see the limits. |
| `WritePolicy`, `AgentFieldAllowlist` | Who may write which field, checked before anything is recorded. |
| `RetryPolicy`, `SyncConfiguration` | Backoff (`initialDelay · 2^(n−1)`, capped), retry budget per mutation, outbox limit, batch size, history and conflict retention. Every value is clamped to a safe range. |
| `AuthoredSyncUI` | `SyncConsoleView` and `SyncConsoleModel`: the one-screen console the demo app shows. |

### The rules, in the order they run

**When a write is recorded** (`userWrite`, `agentWrite`, and the user write an `undo` records):

1. Refuse an empty write, or one that names a field twice.
2. Refuse it if the `WritePolicy` denies any field to this author.
3. For an agent: refuse it if the read was of another entity, or if a person changed any of the written fields on this device after the read (`staleRead`). This covers both a local edit and a person's change pulled from the server.
4. Refuse it if it would put more than `maxPendingMutations` mutations in the outbox. A refused write records nothing.
5. Otherwise apply it locally at once, add one history entry, and add one outbox mutation per field with the base version the writer saw and the unconfirmed local write it was stacked on, if there was one (`predecessor`).

**On the server**, for each mutation in batch order:

1. If the key has been seen before, answer with the stored result, without applying it again.
2. The writer's *effective base* is the newer of its base version and the version its predecessor produced.
3. A person's write always applies. An agent's write applies unless the server has received a person's write to that field with a version newer than the effective base; then it is refused with `supersededByHuman`, and the answer carries the server's current value.

**During `sync()`:**

1. Only one sync runs at a time; a second call returns `.alreadyRunning`. After a failure, `sync()` returns `.backingOff` until the retry time, unless called with `ignoringBackoff: true`.
2. Build one batch in write order, up to `maxBatchSize`. Skip every mutation of an entity once one of its mutations is parked, so the server never sees an entity's writes out of order.
3. Push. If the push throws, count an attempt for every mutation in the batch, park those that reach `maxAttempts`, and back off. A mutation the response does not answer also counts an attempt.
4. For each answer: a confirmed write records its server version. A refused agent write is logged as a `ConflictRecord`; the field goes back to the server's value, unless a later local write to the same field is still waiting, in which case that write stands until it is answered.
5. Pull. A remote change to a field with no waiting local write is applied and recorded in history with its author. A remote change to a field that still has a waiting local write is held back (newest version wins), and applied after that write is answered, if it is still newer.
6. Drop the oldest settled history entries beyond `historyRetention`. An entry with an unanswered mutation is never dropped.

## Design decisions and the alternatives I rejected

- **Field-level last-arrival-wins between people; author-aware between a person and an agent.** Two people editing the same title on two devices is rare and visible; the later arrival wins. Rejected: CRDTs for every field. They solve concurrent text editing, which a task title does not need, and they make "the agent may not override the person" much harder to express.
- **The rule is enforced by the server, and checked early by the client.** The client cannot see a change that has not reached it yet, so only the server can enforce the rule. The local `staleRead` check covers the common case without a round trip. Rejected: client-only enforcement, which a second device or an old app version would bypass.
- **An agent's write carries what it read.** The base version comes from the `EntityRead`, not from the store at write time, because the agent may have spent seconds on a model call between the two. Rejected: optimistic "version at write time", which silently accepts every edit that landed while the agent was thinking.
- **Predecessor keys instead of rebasing.** A write stacked on an unconfirmed local write names that write's key. Without it, a person's quick edit followed by an agent suggestion in the same batch would look stale to the server (the agent "saw" only the old version) and be refused for no reason. Rejected: rewriting base versions in the outbox when an earlier write is confirmed, which does not work when both are in the same batch.
- **Stable keys, one batch in flight.** Idempotency keys come from a per-device sequence number that survives restarts (`snapshot()`), so a retry after a lost response is deduplicated. One batch in flight per engine keeps ordering simple. Rejected: random UUIDs generated at send time (a retry after a crash gets a new key), and pipelined batches (ordering then depends on the transport).
- **A parked mutation blocks its entity.** When a mutation runs out of retries it stays in the outbox and later writes to the same entity wait behind it (head-of-line blocking), while other entities keep syncing. The cost is that one bad mutation holds up its entity until someone calls `retryParked()`. Rejected: skipping it, which would let a later write reach the server before an earlier one.
- **Undo records a new user write.** Undoing an agent change records a compensating `.user` write with the old values, so it syncs like any other edit and other devices see it. Undo is refused if any of those fields has been written since (`overwrittenSince`), so it never wipes a later edit.
- **Backpressure instead of unbounded queues.** The outbox has a hard limit (`maxPendingMutations`); history and the conflict log are pruned. A device that stays offline for a week refuses new writes once the limit is reached, rather than growing without bound.

## Honest limits

- **Scope of the guarantee.** An agent's write is refused when the *server* has already received a person's newer write to that field. A person's edit that is still offline on another device when the agent's write arrives will win later (people always win), but in between, other devices briefly see the agent's value.
- **No SwiftData adapter ships.** The research note that suggested this topic named iOS 27's SwiftData history APIs. This package keeps its own store in memory and persists through `EngineSnapshot` (`Codable`); the app must save a snapshot after each write and each sync. Mapping it onto SwiftData's persistent history is not done here.
- **The reference server is not production.** `InMemorySyncServer` keeps everything in memory, and its idempotency cache and change log grow without bound. A real server must keep each key's result for as long as any client may retry it, and must keep the result of any mutation that a later one names as `predecessor`.
- **Last arrival wins between people**, per field. There is no merge of concurrent text edits.
- **No authentication or transport security.** `SyncTransport` is an interface; who is allowed to push for which device is the server's job.
- **The agent allowlist is enforced on the client.** A real server should check it too, or a modified client could write any field as an agent.
- **Cancellation counts as a failure.** If the task calling `sync()` is cancelled while a push is in flight, that push counts an attempt and the engine backs off; the mutations are retried with the same keys.
- **Linear scans.** The outbox and history are arrays scanned per answer. That is fine at the default limits (500 mutations, 100 entries); much larger limits would want indexes.

## Use it

```swift
.package(url: "https://github.com/rajatslakhina/authored-sync-engine.git", from: "1.0.0")
```

```swift
import AuthoredSync

let planner = AgentID("planner")
let engine = SyncEngine(
    configuration: SyncConfiguration(deviceID: deviceID),
    transport: MyAPITransport(),                       // your SyncTransport
    policy: AgentFieldAllowlist([planner: ["title", "status"]]))

// The person edits.
_ = await engine.userWrite([FieldChange(field: "title", value: "Ship v2")], to: "task-42")

// The agent reads, thinks, and writes back what it read.
let read = await engine.read("task-42")
let suggestion = try await model.suggestStatus(for: read.value("title"))
switch await engine.agentWrite([FieldChange(field: "status", value: suggestion)],
                               to: "task-42", agent: planner, basedOn: read) {
case .recorded: break
case .refused(.staleRead): break   // the person changed it meanwhile; drop the suggestion
case .refused(let other): log(other)
}

// Sync whenever convenient; persist the snapshot afterwards.
_ = await engine.sync()
try save(await engine.snapshot())
```

## Verification

Verification facts are filled in at release from the logs of the run on the released commit.
