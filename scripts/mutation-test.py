#!/usr/bin/env python3
"""Mutation check: break the library one load-bearing change at a time and require the test suite
to fail for every mutant. Run from the package root: python3 scripts/mutation-test.py
(`--check-patterns` only checks that every pattern matches exactly once).

Each mutant is applied to a scratch copy of the package, so the working tree is never modified.
Each mutant must compile; a mutant that does not compile is reported as a setup error, not
counted as killed. Exit status is non-zero if any mutant survives, fails to compile, or is
killed only by the timeout or memory limit.

A test run is stopped when it passes TEST_TIMEOUT seconds or its processes together use more than
MUTATION_MEM_LIMIT_GB of memory (default 6), so a mutant that hangs or grows without bound cannot
take the machine down. Stopping a run kills every process it started, not only its process group,
because `swift test` starts xctest in a group of its own.
"""
import ctypes
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time


SRC = "Sources/AuthoredSync/"
SCRATCH_PREFIX = "as-mutation-"
TEST_TIMEOUT = 120
MEM_LIMIT_BYTES = int(float(os.environ.get("MUTATION_MEM_LIMIT_GB", "6")) * 1024 ** 3)

# (file, exact original text, replacement, what the mutant breaks)
MUTANTS = [
    # Configuration and arithmetic
    ("Configuration.swift", "initialDelay.isFinite && initialDelay > 0 ? initialDelay : 1",
     "initialDelay.isFinite && initialDelay >= 0 ? initialDelay : 1", "a zero initial delay is accepted"),
    ("Configuration.swift", "self.maxDelay = maxDelay.isFinite && maxDelay >= initial ? maxDelay : initial",
     "self.maxDelay = maxDelay", "an infinite or too-small cap is kept"),
    ("Configuration.swift", "self.maxAttempts = max(1, maxAttempts)", "self.maxAttempts = maxAttempts",
     "a retry budget of zero is accepted"),
    ("Configuration.swift", "guard failures > 0 else { return 0 }", "guard failures >= 0 else { return 0 }",
     "no failure still waits"),
    ("Configuration.swift", "while step < failures, delay < maxDelay {", "while step <= failures, delay < maxDelay {",
     "backoff doubles one step too early"),
    ("Configuration.swift", "return min(delay, maxDelay)", "return delay", "backoff ignores its cap"),
    ("Configuration.swift", "self.maxPendingMutations = max(1, maxPendingMutations)",
     "self.maxPendingMutations = maxPendingMutations", "an outbox limit of zero is accepted"),
    ("Configuration.swift", "self.maxBatchSize = max(1, maxBatchSize)", "self.maxBatchSize = maxBatchSize",
     "a negative batch size is accepted"),
    ("Configuration.swift", "self.historyRetention = max(0, historyRetention)",
     "self.historyRetention = historyRetention", "a negative history retention is accepted"),
    ("Configuration.swift", "self.conflictRetention = max(1, conflictRetention)",
     "self.conflictRetention = conflictRetention", "a conflict retention of zero is accepted"),
    ("Configuration.swift", "static func increment(_ value: Int) -> Int { value == .max ? value : value + 1 }",
     "static func increment(_ value: Int) -> Int { value + 1 }", "Int increment traps at the maximum"),
    ("Configuration.swift", "static func increment(_ value: UInt64) -> UInt64 { value == .max ? value : value + 1 }",
     "static func increment(_ value: UInt64) -> UInt64 { value + 1 }", "UInt64 increment traps at the maximum"),
    ("Model.swift", "self.attempts = max(0, attempts)", "self.attempts = attempts",
     "a negative attempt count is accepted"),
    # Conflict rule and policy
    ("Policy.swift", "        if author.isHuman { return .apply }\n", "",
     "a human write can be refused"),
    ("Policy.swift", "return lastHumanVersion > effectiveBase ? .reject", "return lastHumanVersion >= effectiveBase ? .reject",
     "an agent that saw the latest human write is still refused"),
    ("Policy.swift", "return max(base, predecessorVersion)", "return predecessorVersion",
     "the effective base ignores a newer base"),
    ("Policy.swift", "allowedFields[id]?.contains(field) == true ? .allow : .deny",
     "allowedFields[id]?.contains(field) != false ? .allow : .deny", "an unlisted agent may write anything"),
    ("Policy.swift", "case .user: return .allow", "case .user: return .deny", "the user is denied"),
    # Reference server
    ("InMemorySyncServer.swift", "            if let cached = results[mutation.key] {",
     "            if let cached = results[IdempotencyKey(deviceID: \"\", sequence: 0)] {",
     "a retried mutation is applied twice"),
    ("InMemorySyncServer.swift", "            results[mutation.key] = result\n", "",
     "results are not remembered (no dedup, no predecessor lookup)"),
    ("InMemorySyncServer.swift", "                predecessorVersion = v\n", "                predecessorVersion = nil\n                _ = v\n",
     "the predecessor's version is ignored"),
    ("InMemorySyncServer.swift", "let lastHuman = author.isHuman ? version : (current?.lastHumanVersion ?? 0)",
     "let lastHuman = version", "an agent write counts as a human write"),
    ("InMemorySyncServer.swift", "let start = log.firstIndex { $0.version > cursor } ?? log.endIndex",
     "let start = log.firstIndex { $0.version >= cursor } ?? log.endIndex", "pull repeats the change at the cursor"),
    # Engine: sync control
    ("SyncEngine.swift", "        guard !isSyncing else { return .alreadyRunning }\n", "",
     "two syncs run at once"),
    ("SyncEngine.swift", "clock() < notBefore {", "clock() <= notBefore {", "backoff lasts one tick too long"),
    ("SyncEngine.swift", "if !ignoringBackoff, let notBefore", "if let notBefore", "ignoringBackoff is ignored"),
    ("SyncEngine.swift", "        consecutiveFailures = 0\n        retryNotBefore = nil\n        pruneHistory()",
     "        retryNotBefore = nil\n        pruneHistory()", "a success does not reset the failure count"),
    ("SyncEngine.swift", "        consecutiveFailures = 0\n        retryNotBefore = nil\n        pruneHistory()",
     "        consecutiveFailures = 0\n        pruneHistory()", "a success does not clear the backoff"),
    ("SyncEngine.swift", "        retryNotBefore = retryAt\n", "", "a failure sets no backoff"),
    ("SyncEngine.swift", "let parked = bumpAttempts(sent.map(\\.key))", "let parked = bumpAttempts([])",
     "a failed push counts no attempt"),
    ("SyncEngine.swift", "            if outbox[index].attempts >= configuration.retry.maxAttempts {",
     "            if outbox[index].attempts > configuration.retry.maxAttempts {", "parking happens one attempt late"),
    ("SyncEngine.swift", "        if !unanswered.isEmpty { _ = bumpAttempts(unanswered) }\n", "",
     "an unanswered mutation counts no attempt"),
    # Engine: batching and order
    ("SyncEngine.swift", "            if mutation.state == .parked {\n                blocked.insert(mutation.entity)\n",
     "            if mutation.state == .parked {\n", "a parked write does not block its entity"),
    ("SyncEngine.swift", "            if blocked.contains(mutation.entity) { continue }\n", "",
     "blocked entities are still sent"),
    ("SyncEngine.swift", "            if batch.count >= configuration.maxBatchSize { break }",
     "            if batch.count > configuration.maxBatchSize { break }", "batches exceed the batch size"),
    # Engine: reconcile
    ("SyncEngine.swift", "                fieldRecord.serverVersion = version\n", "",
     "a confirmed write does not record its version"),
    ("SyncEngine.swift", "                markAnswered(mutation, rejected: false)\n", "",
     "a confirmed write's history entry never settles"),
    ("SyncEngine.swift", "                conflicts.append(ConflictRecord(", "                _ = (ConflictRecord(",
     "a refused agent write is not reported"),
    ("SyncEngine.swift", "            if conflicts.count > configuration.conflictRetention {",
     "            if false {", "the conflict log grows without bound"),
    ("SyncEngine.swift", "                if hasPending(fieldKey) {\n                    // A later local write stands",
     "                if false {\n                    // A later local write stands",
     "a refused agent write overwrites a later local write"),
    ("SyncEngine.swift", "                    adopt(kept)\n", "", "the refused agent value stays on screen"),
    ("SyncEngine.swift", "                markAnswered(mutation, rejected: true)", "                markAnswered(mutation, rejected: false)",
     "a refused write shows as confirmed"),
    ("SyncEngine.swift", "            if !hasPending(fieldKey) { applyHeldBack(fieldKey) }\n", "",
     "a held-back remote change is never applied (lost update)"),
    # Engine: pull and held-back changes
    ("SyncEngine.swift", "            guard change.version > known else { continue }",
     "            guard change.version >= known else { continue }", "a pulled echo is applied again"),
    ("SyncEngine.swift", "            if hasPending(fieldKey) {\n                holdBack(change)",
     "            if false {\n                holdBack(change)", "a remote change overwrites an unanswered local write"),
    ("SyncEngine.swift", "if (deferred[fieldKey]?.version ?? 0) < change.version { deferred[fieldKey] = change }",
     "deferred[fieldKey] = change", "an out-of-order pull holds back an older change"),
    ("SyncEngine.swift", "        guard change.version > known else { return }\n        adopt(change)",
     "        guard change.version >= known else { return }\n        adopt(change)",
     "a held-back echo of the device's own write is applied again"),
    ("SyncEngine.swift", "        if change.author.isHuman { fieldRecord.lastHumanTick = tick }\n", "",
     "a pulled human change does not make an earlier agent read stale"),
    # Engine: writes
    ("SyncEngine.swift", "            if author.isHuman { fieldRecord.lastHumanTick = tick }\n", "",
     "a local human write does not make an earlier agent read stale"),
    ("SyncEngine.swift", "            where (store[entity]?[change.field]?.lastHumanTick ?? 0) > read.tick {",
     "            where (store[entity]?[change.field]?.lastHumanTick ?? 0) >= read.tick {",
     "a read taken right after a human write counts as stale"),
    ("SyncEngine.swift", "            guard read.entity == entity else { return .refused(.readOfDifferentEntity) }\n", "",
     "a read of another entity is accepted"),
    ("SyncEngine.swift", "        where policy.decide(author: author, entity: entity, field: change.field) == .deny {",
     "        where false {", "the write policy is not consulted"),
    ("SyncEngine.swift", "guard changes.count <= limit - outbox.count else", "guard changes.count < limit - outbox.count else",
     "the outbox refuses a write that exactly fills it"),
    ("SyncEngine.swift", "                predecessor = lastPending(fieldKey)?.key", "                predecessor = nil",
     "a user write does not name the write it stacks on"),
    ("SyncEngine.swift", "                predecessor = snapshot?.pendingKey", "                predecessor = nil",
     "an agent write does not name the unconfirmed write it read"),
    # Engine: undo, retry, pruning
    ("SyncEngine.swift", "        guard entry.origin == .thisDevice else { return .notFromThisDevice }\n", "",
     "a received change can be undone"),
    ("SyncEngine.swift", "        guard entry.undoneBy == nil else { return .alreadyUndone }\n", "",
     "an undone entry reports something other than alreadyUndone"),
    ("SyncEngine.swift", "let live = entry.changes.filter { !entry.rejectedFields.contains($0.field) }",
     "let live = entry.changes", "undo includes fields the server refused"),
    ("SyncEngine.swift", "        where (store[entry.entity]?[change.field]?.lastWriteTick ?? 0) != entry.tick {",
     "        where false {", "undo overwrites a later write"),
    ("SyncEngine.swift", "            history[index].undoneBy = transactionID\n", "",
     "the undone entry is not marked"),
    ("SyncEngine.swift", "            outbox[index].attempts = 0\n", "", "retryParked keeps the spent retry budget"),
    ("SyncEngine.swift", "            outbox[index].state = .pending\n", "", "retryParked does not unpark"),
    ("SyncEngine.swift", "        consecutiveFailures = 0\n        retryNotBefore = nil\n        return count",
     "        retryNotBefore = nil\n        return count", "retryParked keeps the failure count"),
    ("SyncEngine.swift", "        retryNotBefore = nil\n        return count", "        return count",
     "retryParked keeps the backoff"),
    ("SyncEngine.swift", "let settled = history.indices.filter { history[$0].isSettled }",
     "let settled = Array(history.indices)", "pruning drops entries the server has not answered"),
    ("SyncEngine.swift", "let excess = settled.count - configuration.historyRetention",
     "let excess = settled.count - configuration.historyRetention + 1", "pruning keeps one entry too few"),
    ("History.swift", "answeredKeys.count >= mutationKeys.count", "answeredKeys.count > mutationKeys.count",
     "a fully answered entry is not settled"),
]


def check_patterns(root: str) -> int:
    """Gate: every mutant pattern must occur exactly once in the working tree. Exit 1 otherwise."""
    bad = 0
    for index, (name, original, _replacement, meaning) in enumerate(MUTANTS, start=1):
        with open(os.path.join(root, SRC, name)) as handle:
            count = handle.read().count(original)
        if count != 1:
            bad += 1
            print(f"BAD [{index:02d}] {name}: found {count} times: {meaning}")
    print(f"{len(MUTANTS)} patterns checked, {bad} bad")
    return 1 if bad else 0



BUILD_TIMEOUT = 900


def builds(root: str) -> bool:
    try:
        result = subprocess.run(["swift", "build", "--build-tests"], cwd=root, capture_output=True, text=True,
                                timeout=BUILD_TIMEOUT)
    except subprocess.TimeoutExpired:
        print(f"     build exceeded {BUILD_TIMEOUT} s")
        return False
    return result.returncode == 0


def process_table():
    """(pid, ppid, command line) for every live process; zombies are skipped, as they hold no
    memory and a kill would always "succeed" on them."""
    out = subprocess.run(["ps", "-axo", "pid=,ppid=,stat=,command="], capture_output=True, text=True).stdout
    rows = []
    for line in out.splitlines():
        parts = line.split(None, 3)
        if len(parts) >= 3 and parts[0].isdigit() and parts[1].isdigit() and not parts[2].startswith("Z"):
            rows.append((int(parts[0]), int(parts[1]), parts[3] if len(parts) > 3 else ""))
    return rows


def run_processes(root: str, pid=None) -> set:
    """Processes started for one run: descendants of pid, plus anything whose command line names the
    scratch copy (xctest runs the bundle by path and outlives swift-test if swift-test dies first)."""
    rows = process_table()
    found = {p for p, _, command in rows if root in command and p != os.getpid()}
    if pid is not None:
        if any(p == pid for p, _, _ in rows):
            found.add(pid)
        children = {}
        for p, parent, _ in rows:
            children.setdefault(parent, []).append(p)
        stack = [pid]
        while stack:
            for child in children.get(stack.pop(), []):
                if child not in found:
                    found.add(child)
                    stack.append(child)
    return found


_libproc = ctypes.CDLL("/usr/lib/libproc.dylib") if sys.platform == "darwin" else None


def footprint(pid: int) -> int:
    """Bytes of memory a process holds, counting compressed and swapped pages (resident size does
    not: the 85 GB runaway showed a few hundred MB resident)."""
    if _libproc is not None:
        info = (ctypes.c_uint64 * 32)()
        if _libproc.proc_pid_rusage(pid, 0, ctypes.byref(info)) == 0:
            return info[9]  # rusage_info_v0.ri_phys_footprint (after the 16-byte uuid and 7 fields)
        return 0
    total = 0
    try:
        with open(f"/proc/{pid}/status") as handle:
            for line in handle:
                if line.startswith(("VmRSS:", "VmSwap:")):
                    total += int(line.split()[1]) * 1024
    except OSError:
        pass
    return total


def kill_run(root: str, pid=None) -> None:
    """SIGKILL every process of a run until none is left."""
    for _ in range(20):
        victims = run_processes(root, pid)
        if pid is not None:
            try:
                os.killpg(pid, signal.SIGKILL)
            except OSError:
                pass
        alive = False
        for victim in victims:
            try:
                os.kill(victim, signal.SIGKILL)
                alive = True
            except OSError:
                pass
        if not alive:
            return
        time.sleep(0.2)


def reap_abandoned_runs() -> None:
    """Kill test processes left by an earlier run of this script that died without cleaning up."""
    marker = os.path.join(tempfile.gettempdir(), SCRATCH_PREFIX)
    for pid, _, command in process_table():
        if pid == os.getpid():
            continue
        for real in (marker, os.path.realpath(tempfile.gettempdir()) + "/" + SCRATCH_PREFIX):
            at = command.find(real)
            if at < 0:
                continue
            owner = command[at + len(real):].split("-", 1)[0]
            if owner.isdigit() and not pid_alive(int(owner)):
                print(f"killing pid {pid} left over from an earlier run (owner {owner} is gone)")
                try:
                    os.kill(pid, signal.SIGKILL)
                except OSError:
                    pass
            break


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def run_tests(root: str) -> str:
    """"passed", "failed", "timeout" or "memory". A suite that hangs past the timeout, or grows past
    the memory limit, counts as failing: a mutant can make a test hang or let
    memory grow without bound."""
    process = subprocess.Popen(["swift", "test", "--skip-build"], cwd=root, stdout=subprocess.DEVNULL,
                               stderr=subprocess.DEVNULL, start_new_session=True)
    deadline = time.monotonic() + TEST_TIMEOUT
    try:
        while True:
            try:
                code = process.wait(timeout=0.5)
                kill_run(root)  # a passing swift-test can still leave an xctest behind
                return "passed" if code == 0 else "failed"
            except subprocess.TimeoutExpired:
                pass
            used = sum(footprint(p) for p in run_processes(root, process.pid))
            if used > MEM_LIMIT_BYTES:
                print(f"     test run stopped at {used / 1024 ** 3:.1f} GB (limit {MEM_LIMIT_BYTES / 1024 ** 3:.1f} GB)")
                return "memory"
            if time.monotonic() > deadline:
                return "timeout"
    finally:
        # Only signal by pid while swift-test is still ours: once reaped, its pid may be reused.
        kill_run(root, process.pid if process.returncode is None else None)
        process.wait()


def _exit_on_signal(signum, _frame):
    raise SystemExit(128 + signum)  # unwinds through run_tests and main, which kill the test run


def main() -> int:
    here = os.getcwd()
    head = subprocess.run(["git", "rev-parse", "--verify", "HEAD"], capture_output=True, text=True).stdout.strip()
    if not head:
        print("run this from a git checkout with at least one commit, so the result names the commit it tested")
        return 2
    dirty = subprocess.run(["git", "status", "--porcelain"], capture_output=True, text=True).stdout.strip()
    if dirty:
        print("the working tree has uncommitted changes; commit first so the result describes the commit it names")
        return 2
    version = subprocess.run(["swift", "--version"], capture_output=True, text=True).stdout.strip().splitlines()
    print(f"commit: {head}")
    print(f"toolchain: {version[0] if version else 'unknown'}")
    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, _exit_on_signal)
    reap_abandoned_runs()
    survivors = []
    with tempfile.TemporaryDirectory(prefix=f"{SCRATCH_PREFIX}{os.getpid()}-") as scratch:
        root = os.path.join(scratch, "pkg")
        try:
            return mutate(here, root, survivors)
        finally:
            kill_run(root)


def mutate(here: str, root: str, survivors: list) -> int:
    resource_kills = []
    shutil.copytree(here, root, ignore=shutil.ignore_patterns(".build", ".git", ".swiftpm"))
    if not builds(root):
        print("baseline does not build; fix it before mutating")
        return 2
    baseline = run_tests(root)
    if baseline != "passed":
        print(f"baseline tests did not pass ({baseline}); fix them before mutating")
        return 2
    for index, (name, original, replacement, meaning) in enumerate(MUTANTS, start=1):
        path = os.path.join(root, SRC, name)
        with open(path) as handle:
            source = handle.read()
        if source.count(original) != 1:
            print(f"[{index:02d}] SETUP ERROR: pattern not found exactly once in {name}: {meaning}")
            survivors.append(meaning)
            continue
        with open(path, "w") as handle:
            handle.write(source.replace(original, replacement))
        if not builds(root):
            # A mutant that does not compile proves nothing about the tests.
            with open(path, "w") as handle:
                handle.write(source)
            print(f"[{index:02d}] SETUP ERROR: mutant does not compile: {meaning}")
            survivors.append(meaning)
            continue
        outcome = run_tests(root)
        killed = outcome != "passed"
        if outcome in ("timeout", "memory"):
            resource_kills.append(meaning)
        with open(path, "w") as handle:
            handle.write(source)
        reason = "" if outcome in ("passed", "failed") else f" ({outcome})"
        print(f"[{index:02d}] {'killed  ' if killed else 'SURVIVED'} {meaning}{reason}")
        if not killed:
            survivors.append(meaning)
    print(f"\n{len(MUTANTS) - len(survivors)} of {len(MUTANTS)} mutants killed")
    print(f"timeout/memory kills: {len(resource_kills)}")
    # A kill by timeout or memory limit only shows that something hung or grew; it does not show
    # that a test caught the bug. Treat it as a failure so it is fixed rather than counted.
    return 1 if survivors or resource_kills else 0


if __name__ == "__main__":
    if "--check-patterns" in sys.argv:
        sys.exit(check_patterns(os.getcwd()))
    sys.exit(main())
