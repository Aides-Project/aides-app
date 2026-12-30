import AidesCore
import Foundation

/// Project before excerpt caching or truncation. Local models may use authorized
/// device metadata, but no model may receive a credential from a nested record.
enum AgentProjection {
    static func localResult(_ value: CJ) throws -> CJ {
        try project(value, local: true, depth: 0)
    }

    static func publicResult(_ value: CJ, depth: Int = 0) throws -> CJ {
        try project(value, local: false, depth: depth)
    }

    /// A host-visible title may be sensitive. Cloud eligibility is a separate
    /// decision and must still be checked against the full, untrimmed source.
    static func displayable(_ text: String) -> Bool {
        !text.contains("/Users/") && !text.contains("/private/") &&
            !text.lowercased().contains("bearer ") && CloudBoundary.classify(text) != .credential
    }

    static func allowsCloud(_ row: CJ) -> Bool {
        row["private"] != .bool(true) && row["localOnly"] != .bool(true) && row["sensitive"] != .bool(true) &&
            row["eligible"] != .bool(false) && row["outbound"] != .bool(false)
    }

    private static func project(_ value: CJ, local: Bool, depth: Int) throws -> CJ {
        guard depth <= 16 else { throw ComponentAdapterError.limit }
        switch value {
        case .array(let values):
            return .array(try values.map { try project($0, local: local, depth: depth + 1) })
        case .object(let entries):
            if !local && !allowsCloud(value) { return .string("[withheld]") }
            var result = [String:CJ]()
            for (key, item) in entries {
                let level = CloudBoundary.classify(key, field: key)
                guard level != .credential, local || level == .ordinary else { continue }
                let normalized = key.lowercased().filter(\.isLetter)
                if !local && ["path","directory","deviceid","accountid"].contains(normalized) { continue }
                result[key] = try project(item, local: local, depth: depth + 1)
            }
            return .object(result)
        case .string(let text):
            let level = CloudBoundary.classify(text)
            if level == .credential || (!local && (level != .ordinary || text.contains("/Users/") ||
                text.contains("/private/") || text.lowercased().contains("bearer "))) {
                return .string("[withheld]")
            }
            return value
        default: return value
        }
    }
}
