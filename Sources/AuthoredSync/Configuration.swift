import Foundation

/// Exponential backoff between failed sync attempts, and the per-mutation retry budget.
public struct RetryPolicy: Hashable, Sendable {
    /// Seconds to wait after the first failure. Clamped to a finite value above zero (default 1).
    public let initialDelay: TimeInterval
    /// Upper bound on the wait. Clamped to a finite value no smaller than `initialDelay`.
    public let maxDelay: TimeInterval
    /// A mutation is parked after this many failed sends. Clamped to at least 1.
    public let maxAttempts: Int

    public init(initialDelay: TimeInterval = 1, maxDelay: TimeInterval = 300, maxAttempts: Int = 5) {
        let initial = initialDelay.isFinite && initialDelay > 0 ? initialDelay : 1
        self.initialDelay = initial
        self.maxDelay = maxDelay.isFinite ? max(maxDelay, initial) : initial
        self.maxAttempts = max(1, maxAttempts)
    }

    /// The wait after `failures` consecutive failures: `initialDelay * 2^(failures-1)`, capped at
    /// `maxDelay`; 0 when there has been no failure. Computed in floating point with no loop: a
    /// huge exponent gives infinity, which the cap turns back into `maxDelay`.
    public func delay(afterFailures failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        let exponent = Double(min(failures - 1, 4096))
        return min(initialDelay * pow(2, exponent), maxDelay)
    }
}

public enum ConfigurationError: Error, Hashable, Sendable {
    /// The device ID is empty or only whitespace.
    case emptyDeviceID
}

public struct SyncConfiguration: Hashable, Sendable {
    /// Generate one per install and keep it with the snapshot. Never share it between installs or
    /// devices: idempotency keys are derived from it.
    public let deviceID: String
    /// Writes that would put more mutations than this in the outbox are refused. At least 1.
    public let maxPendingMutations: Int
    /// Mutations sent per push. At least 1.
    public let maxBatchSize: Int
    /// Settled history entries kept for display and undo. Entries still waiting for the server
    /// are never pruned, whatever this says. At least 0.
    public let historyRetention: Int
    /// Conflict records kept for display (oldest dropped first). At least 1.
    public let conflictRetention: Int
    /// Remote changes requested per pull. At least 1.
    public let maxPullBatch: Int
    public let retry: RetryPolicy

    /// Throws `ConfigurationError.emptyDeviceID` for an empty or whitespace-only device ID.
    public init(deviceID: String, maxPendingMutations: Int = 500, maxBatchSize: Int = 50,
                historyRetention: Int = 100, conflictRetention: Int = 50, maxPullBatch: Int = 500,
                retry: RetryPolicy = RetryPolicy()) throws {
        guard !deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConfigurationError.emptyDeviceID
        }
        self.deviceID = deviceID
        self.maxPullBatch = max(1, maxPullBatch)
        self.maxPendingMutations = max(1, maxPendingMutations)
        self.maxBatchSize = max(1, maxBatchSize)
        self.historyRetention = max(0, historyRetention)
        self.conflictRetention = max(1, conflictRetention)
        self.retry = retry
    }
}

/// Integer helpers that stop at the bound instead of trapping.
enum Saturating {
    static func increment(_ value: Int) -> Int { value == .max ? value : value + 1 }
    static func increment(_ value: UInt64) -> UInt64 { value == .max ? value : value + 1 }
}
