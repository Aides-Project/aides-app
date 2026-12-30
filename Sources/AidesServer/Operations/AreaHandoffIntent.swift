import AidesCore
import Foundation

/// The only durable action arguments. Never copy a user's instruction, file
/// name, query, search result, or model-generated parameters into the journal.
enum AreaHandoffAction: Codable, Equatable, Sendable {
    case shiftEvent(minutes: Int)
    case addTravelEvent(reference: String)

    case markRead
    case rename(nameDigest: String)
    case pauseRule

    var calendar: Bool {
        switch self {
        case .shiftEvent, .addTravelEvent: true
        default: false
        }
    }

    var kind: WorkspaceSourceKind {
        switch self {
        case .shiftEvent, .addTravelEvent: .record
        case .markRead: .external
        case .rename: .file
        case .pauseRule: .rule
        }
    }
}
