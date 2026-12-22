import AidesCore
import Foundation

/// Operation grants and outbound model grants are checked independently.
/// The host and adapter metadata never enter a tool result. Suppress common
/// credential fields even when an external service reflects a nested object.
enum AgentProjection {
    static func publicResult(_ value: CJ, depth: Int = 0) throws -> CJ {
        guard depth <= 16 else { throw ComponentAdapterError.limit }
        switch value {
        case .array(let values):
            return .array(try values.map { try publicResult($0, depth: depth + 1) })
        case .object(let entries):
            var result = [String:CJ]()
            for (key, item) in entries {
                let normalized = key.lowercased().filter(\.isLetter)
                if ["authorization","cookie","setcookie","token","accesstoken","refreshtoken","password",
                    "secret","apikey","credential","path","directory","deviceid","accountid","headers"].contains(normalized) { continue }
                result[key] = try publicResult(item, depth: depth + 1)
            }
            return .object(result)
        case .string(let text):
            if text.contains("/Users/") || text.contains("/private/") || text.lowercased().contains("bearer ") {
                return .string("[withheld]")
            }
            return value
        default: return value
        }
    }
}
