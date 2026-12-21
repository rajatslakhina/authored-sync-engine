import Foundation

/// The server-side conflict rule, kept as a pure function so it can be tested on its own and
/// reused by any server implementation.
///
/// - A human write always applies (last arrival wins among humans).
/// - An agent write applies only if the server has received no human write of the field after
///   the version the agent saw. Otherwise it is refused with `.supersededByHuman`.
public enum ConflictRule {
    public enum Decision: Hashable, Sendable {
        case apply
        case reject(RejectionReason)
    }

    public static func decide(author: Author, effectiveBase: UInt64,
                              lastHumanVersion: UInt64) -> Decision {
        if author.isHuman { return .apply }
        return lastHumanVersion > effectiveBase ? .reject(.supersededByHuman) : .apply
    }

    /// The newest version the writer had seen: its base, or the version produced by the earlier
    /// local mutation it was stacked on, whichever is newer.
    public static func effectiveBase(base: UInt64, predecessorVersion: UInt64?) -> UInt64 {
        guard let predecessorVersion else { return base }
        return max(base, predecessorVersion)
    }
}

public enum PolicyDecision: Hashable, Sendable {
    case allow
    case deny
}

/// Decides, before anything is recorded, whether an author may write a field.
public protocol WritePolicy: Sendable {
    func decide(author: Author, entity: EntityID, field: String) -> PolicyDecision
}

/// Users may write any field; each agent may write only the fields listed for it. An agent with
/// no entry may write nothing (fails closed).
public struct AgentFieldAllowlist: WritePolicy {
    public let allowedFields: [AgentID: Set<String>]
    public init(_ allowedFields: [AgentID: Set<String>]) { self.allowedFields = allowedFields }

    public func decide(author: Author, entity: EntityID, field: String) -> PolicyDecision {
        switch author {
        case .user: return .allow
        case .agent(let id): return allowedFields[id]?.contains(field) == true ? .allow : .deny
        }
    }
}
