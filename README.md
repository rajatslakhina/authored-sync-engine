# AuthoredSync: two writers, one store

**An offline-first sync engine for an iOS app in which two kinds of writer edit the same data: the person using the app and the app's own AI agent. Every write is tagged with its author, and the conflict rule treats them differently: the server refuses an agent's write that would replace a person's edit the agent had not seen (scope and exceptions under [Honest limits](#honest-limits)).**

<p align="center">
  <img src="docs/demo-agent-write-refused.png" width="300" alt="Demo app after the race scenario. The two newest events: Agent: owner to agent: refused (policy: agent may not write owner); Sync: sent 1, confirmed 1, rejected 0, received 0. Under Writes the server refused: Agent planner wanted Ship sync v2 (agent plan); Kept the person's Ship sync v2 Friday. Task 1 shows Ship sync v2 Friday; task 2 shows status in progress and owner Rajat">
</p>

Most offline-first sync layers settle conflicts with "last write wins", which assumes every writer is a person. Put an agent in the app and three things go wrong first:

1. **The agent overwrites what the person just typed.** The agent reads a task, spends 20 seconds on a model call, and writes back a new title. In those 20 seconds the person renamed the task on their laptop. Last write wins, so the person's edit is gone, and nothing tells them.
2. **A retry lands after someone else's write.** The phone sends a batch on a weak connection, the server applies it, and the response is lost. The phone sends it again. Without idempotency the server applies it a second time, after another device's newer write, and rolls that write back.
3. **A late acknowledgement rolls a field back.** A change from another device arrives while this phone still has an unconfirmed write to the same field. If the phone applies the remote change, then its own older confirmation, the field ends up on the wrong value and stays there.

AuthoredSync handles all three, in a core module of about 1,300 lines of Swift (comments included) with no dependencies. The agent can be anything that reads and writes through the engine: an on-device model, a cloud model such as Claude, or a rules engine.

> **Demo app:** [authored-sync-engine-demo-app](https://github.com/rajatslakhina/authored-sync-engine-demo-app), an iPhone app that runs the race, offline, reconnect and undo scenarios on this package, with screenshots from a Simulator run.

## Why this matters

An agent that edits user data is a second writer with different rights, and an engineering lead has to decide what those rights are before the first agent feature ships. AuthoredSync writes those decisions into code that every feature goes through:

- **Authorship is data.** Every history entry and every outbox mutation records `.user` or `.agent(AgentID)`. The UI can show who changed what; undo can target the agent's changes.
- **An agent must say what it read.** `agentWrite(_:to:agent:basedOn:)` takes the `EntityRead` the agent worked from. `EntityRead` has no public initializer and is not `Codable`, and an engine accepts only reads it produced itself, so a read cannot be forged or carried across a restore. The guarantee depends on your code passing the same read it gave the model: taking a fresh read after the model call defeats it.
- **The server makes the final decision**, based on the author, base version and predecessor the client sends, so a second device or an older app version cannot skip the rule. The client also checks locally, so most stale agent writes are refused before they reach the network.
- **Agents get an allowlist of fields.** An agent with no entry can write nothing (`AgentFieldAllowlist` fails closed).

### How it compares

- **CloudKit's `.ifServerRecordUnchanged` save policy** refuses a save if the record changed on the server at all, whoever changed it. AuthoredSync refuses only an agent's write, and only for a field a person changed after the agent's read; a person's write goes through.
- **Replicache and similar push/pull sync** use client mutation IDs and a server that is the authority, as this package does; they leave the conflict policy to your server code. AuthoredSync's contribution is that policy: authorship on every write, and a rule keyed on it.
- **Plain last-write-wins** (the default in most sync layers) loses the person's edit in failure 1.
- **What it costs:** one actor on the client; on the server, a stored result and payload per idempotency key and a "last human version" per field.

## How it works

```
 person ──userWrite──┐                                   ┌── InMemorySyncServer (reference)
                     ▼                                   │    apply in order · dedupe by key
 agent ──read──► EntityRead ──agentWrite──► SyncEngine ──push──► (refuse a reused key with new
                     (fields, versions,     (actor)      │    content) · conflict rule · paged log
                      unconfirmed write,     │ history: author-tagged entries
                      change counter)        │ outbox:  one mutation per field, stable key
                                             │ store:   value, server version, last human change
                                             ◄──pull──┘ remote changes, held back per field while
                                                        a local write to that field is unanswered
```

| Type | Role |
|---|---|
| `SyncEngine` | Actor. Local store, author-tagged history, outbox, `sync()` (one push, then one pull page), `undo(_:)`, `retryParked()`, `snapshot()` and restore. |
| `EntityRead` | What a reader saw: each field's value, the last server version the device knew, the unconfirmed local write it saw (if any), and the engine's change counter. Only the engine that produced it accepts it. |
| `Mutation`, `IdempotencyKey` | One field write in the outbox and on the wire. The key is the device ID plus a per-device sequence number, assigned when the write is recorded and kept across retries and app restarts. |
| `ConflictRule` | The server's rule as a pure function: `decide(author:effectiveBase:lastHumanVersion:)` and `effectiveBase(base:predecessorVersion:)`. |
| `SyncTransport` | `push(_:)` and `pull(since:limit:)`. Implement it over your API. `push` must answer every mutation in the batch or throw. |
| `InMemorySyncServer` | A reference server that implements the protocol in memory, with fault injection (`failPush`, `dropPushResponse`, `failPull`) and a one-shot latch that holds a push in flight. It backs the tests and the demo, and it is not a production server: see the limits. |
| `WritePolicy`, `AgentFieldAllowlist` | Who may write which field, checked before anything is recorded. |
| `RetryPolicy`, `SyncConfiguration` | Backoff (`initialDelay · 2^(n−1)`, capped), retry budget per mutation, outbox limit, batch and pull sizes, history and conflict retention. Numeric values are clamped to a safe range; an empty device ID is refused. |
| `AuthoredSyncUI` | `SyncConsoleView` and `SyncConsoleModel`: the one-screen console the demo app shows. It is the demo console, not a general UI kit: its field names and wording suit the demo, and its look may change in any minor release. |

### The rules, in the order they run

**When a write is recorded** (`userWrite`, `agentWrite`, and the user write an `undo` records):

1. Refuse an empty write, or one that names a field twice.
2. Refuse it if the `WritePolicy` denies any field to this author.
3. For an agent: refuse it if the read came from another engine instance, if it was of another entity, or if a person changed any of the written fields on this device after the read (`staleRead`). This covers a local edit, a person's change pulled from the server (including one held back and then replaced by a newer agent change), and a refusal showing that a person wrote the field after the agent's base.
4. Refuse it if it would put more than `maxPendingMutations` mutations in the outbox. A refused write records nothing.
5. Otherwise apply it locally at once, add one history entry, and add one outbox mutation per field with the base version the writer saw and the unconfirmed local write it was stacked on, if there was one (`predecessor`).

**On the server** (`InMemorySyncServer.push`), for each mutation in batch order:

1. Refuse it (`invalidMutation`) if its key belongs to another device than the batch.
2. If the key has been seen with the same content, answer with the stored result without applying it again. If it was seen with different content, refuse it (`keyReused`).
3. Refuse it (`invalidMutation`) if its base version is newer than the server's version of that field.
4. The writer's *effective base* is the newer of its base version and the version its predecessor produced, counting the predecessor only if it came from the same device, wrote the same entity and field, and was applied.
5. A person's write applies. An agent's write applies unless the server has received a person's write to that field with a version newer than the effective base; then it is refused (`supersededByHuman`). Every refusal carries the server's value, version and author at the time of the decision (a replayed refusal repeats the stored one).

**During `sync()`:**

1. Only one sync runs at a time; a second call returns `.alreadyRunning`. After a failure, `sync()` returns `.backingOff` until the retry time, unless called with `ignoringBackoff: true`.
2. Build one batch in write order, up to `maxBatchSize`. Skip every mutation of an entity once one of its mutations is parked, so the server does not see an entity's writes out of order (given a transport that answers every mutation or throws).
3. Push. If the push throws, count an attempt for every mutation in the batch, park those that reach `maxAttempts`, back off from the time the failure returned, and skip the pull. A mutation the response does not answer also counts an attempt, and can park the same way; a sync that otherwise completes does not report that in its summary (check `state().parked`).
4. For each answer: a confirmed write records its server version. A refused write is logged as a `ConflictRecord` (with the reason, and who wrote the value that stands); the field goes back to the server's value, unless a later local write to the same field is still waiting, in which case that write stands until it is answered.
5. Pull one page of up to `maxPullBatch` changes; the summary says whether more are waiting. A remote change no newer than the version this device already knows is skipped (for example the echo of its own confirmed write). A newer one to a field with no waiting local write is applied and recorded in history with its author. A remote change to a field that still has a waiting local write is held back (newest version wins), and applied after that write is answered, if it is still newer.
6. After every attempt, successful or not, drop the oldest settled history entries beyond `historyRetention`. An entry with an unanswered mutation is never dropped.

**Undo** records a `.user` write with the old values of the fields the server did not refuse. It waits for the server's answer first (`awaitingServer`): a compensating write sent before the answer could replace a person's newer edit that the server is about to protect by refusing the original. It is refused if any of those fields was written since (`overwrittenSince`), so it does not wipe a later edit this device has already received. An undo is a person's write, so an edit made on another device that has not reached this phone yet is overwritten by it (last arrival wins between people).

## Design decisions and the alternatives I rejected

- **Field-level last-arrival-wins between people; author-aware between a person and an agent.** Two people editing the same title on two devices is rare and visible; the later arrival wins. Rejected: CRDTs for every field. They solve concurrent text editing, which a task title does not need, and they make "the agent may not override the person" much harder to express.
- **The server decides, and the client checks early.** The client cannot see a change that has not reached it yet, so only the server can enforce the rule. The local `staleRead` check covers the common case without a round trip. Rejected: client-only enforcement, which a second device or an old app version would bypass.
- **An agent's write carries what it read.** The base version comes from the `EntityRead`, not from the store at write time, because the agent may have spent seconds on a model call between the two. Rejected: "version at write time", which accepts every edit that landed while the agent was thinking.
- **Predecessor keys instead of rebasing.** A write stacked on an unconfirmed local write names that write's key. Without it, a person's quick edit followed by an agent suggestion in the same batch would look stale to the server (the agent "saw" only the old version) and be refused for no reason. Rejected: rewriting base versions in the outbox when an earlier write is confirmed, which does not work when both are in the same batch.
- **Stable keys, checked content, one batch in flight.** Keys come from a per-device sequence number that survives restarts (`snapshot()`), so a retry after a lost response is deduplicated. The server also stores what each key was used for, so a key reused for different content (an old snapshot restored, two installs sharing a device ID) is refused rather than silently answered from the cache. One batch in flight per engine keeps ordering simple. Rejected: random UUIDs generated at send time (a retry after a crash gets a new key), and pipelined batches (ordering then depends on the transport).
- **A parked mutation blocks its entity.** When a mutation runs out of retries it stays in the outbox and later writes to the same entity wait behind it (head-of-line blocking), while other entities keep syncing. Rejected: skipping it, which would let a later write reach the server before an earlier one.
- **Undo records a new user write, and only after the server's answer.** It syncs like any other edit, so other devices see it. Rejected: rewinding history, which other devices cannot see, and undoing before the server's answer, which can erase a person's edit that the server was about to protect (see the rule above).
- **Backpressure and paging instead of unbounded queues.** The outbox has a hard limit (`maxPendingMutations`), pulls are paged (`maxPullBatch`), and history and the conflict log are pruned. A device that stays offline for a week refuses new writes once the limit is reached, rather than growing without bound.

## Honest limits

- **The read must be the one the agent saw.** The engine cannot tell whether the `EntityRead` passed to `agentWrite` is the one the model was given. Take the read once, give it to the model, and pass that same value; a fresh read taken after the model call carries a current base and defeats the check.
- **Undo follows last-arrival-wins between people.** It refuses to overwrite a later write this device knows about, but an edit made on another device and not yet pulled is overwritten.
- **Scope of the guarantee.** An agent's write is refused when the *server* has already received a person's newer write to that field. A person's edit that is still offline on another device when the agent's write arrives wins later (a person's write always applies), but in between, other devices briefly see the agent's value.
- **The server trusts what the client asserts.** `author`, base version and predecessor come from the client. The reference server checks that keys and predecessors belong to the batch's device and that a base version is not newer than the field, but a real server must authenticate which principal (the person or an agent) sent each write; otherwise a modified client can label an agent's write as the person's.
- **The agent allowlist is enforced on the client.** A real server should check it too.
- **Device IDs must be unique per install, and the snapshot saved after every write.** If the app restores an older snapshot (or two installs share a device ID), sequence numbers repeat. The server then refuses the reused keys (`keyReused`) and the phone shows the server's value, so the write is reported rather than lost silently, but it is not applied, and every later write from this install is refused the same way until its sequence passes the old one; there is no automatic recovery. Save `snapshot()` after every write and every sync.
- **A multi-field agent write is not atomic.** The server decides each field separately, so an agent setting title and status together can see one applied and one refused (`HistoryEntry.Status.rejected(fields:)`).
- **Transport failures spend the retry budget.** With the defaults (5 attempts; backoff 1, 2, 4 and 8 s) five failed pushes in a row park every write that was sent in all five of those pushes (a batch holds up to `maxBatchSize`, 50 by default), which is about 15 seconds of outage if the app syncs as soon as the backoff allows; a write that joined later parks once its own attempts reach five. Parked writes are not retried automatically; remote changes to their fields stay held back meanwhile. Call `retryParked()` when connectivity returns (the demo does this when the network comes back).
- **No SwiftData adapter ships.** SwiftData's history API (iOS 18 and later) could back this store in an app that targets it; this package keeps its own store in memory and persists through `EngineSnapshot` (`Codable`).
- **The reference server is not production.** `InMemorySyncServer` keeps everything in memory, and its idempotency cache and change log grow without bound. A real server must keep each key's result and payload for as long as any client may retry it (at least the longest offline window you support), must keep the result of any mutation that a later one names as `predecessor`, and needs log compaction for devices that come back after the log was trimmed (a full resync).
- **Last arrival wins between people**, per field. There is no merge of concurrent text edits.
- **No transport security.** `SyncTransport` is an interface; authentication and encryption in transit belong to your implementation.
- **Cancellation.** If the task calling `sync()` is cancelled while a push is in flight, the push counts as failed only if your transport throws on cancellation (`URLSession` does); the mutations are then retried with the same keys.
- **Linear scans.** The outbox and history are arrays scanned per answer. That is fine at the default limits (500 mutations, 100 entries); much larger limits would want indexes.

## Privacy

Whatever the agent reads goes wherever the agent runs: with a cloud model, the fields passed to it leave the device. Send only the fields the task needs. `EngineSnapshot` is the user's data in plain `Codable` form; store it with Data Protection (for example a file written with `.completeFileProtection`), not in `UserDefaults`.

## Use it

```swift
.package(url: "https://github.com/rajatslakhina/authored-sync-engine.git", from: "2.1.0")
```

```swift
import AuthoredSync

let planner = AgentID("planner")
let engine = SyncEngine(
    configuration: try SyncConfiguration(deviceID: installID),   // generated once per install
    transport: MyAPITransport(),                                  // your SyncTransport
    policy: AgentFieldAllowlist([planner: ["title", "status"]]))

// The person edits. Save the snapshot after every write.
_ = await engine.userWrite([FieldChange(field: "title", value: "Ship v2")], to: "task-42")
try save(await engine.snapshot())

// The agent reads, thinks, and writes back based on what it read.
let read = await engine.read("task-42")
let suggestion = try await model.suggestStatus(for: read.value("title"))
switch await engine.agentWrite([FieldChange(field: "status", value: suggestion)],
                               to: "task-42", agent: planner, basedOn: read) {
case .recorded: try save(await engine.snapshot())
case .refused(.staleRead): break   // the person changed it meanwhile; drop the suggestion
case .refused(let other): log(other)
}

// Sync whenever convenient, and save again.
_ = await engine.sync()
try save(await engine.snapshot())
```

## Verification

Each release's [GitHub Release notes](https://github.com/rajatslakhina/authored-sync-engine/releases) record how that exact commit was verified: a clean build with warnings as errors, the test run, the mutation run (`scripts/mutation-test.py`, which breaks the library one load-bearing line at a time and requires a test to fail for every mutant), and the demo app's Simulator run. CI ([Actions](https://github.com/rajatslakhina/authored-sync-engine/actions)) runs the macOS build and tests, the iOS Simulator build of both modules, and the full mutation check on every push to `main`.
