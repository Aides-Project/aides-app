import AidesCore
import Foundation

/// A single host-only commitment to ordered, authorized matches. It neither
/// identifies undisplayed rows nor lets the next turn skip a permission check.
struct HomeOverviewScope: Codable, Equatable, Sendable {
    let digest: String
    let partial: Bool
}

/// Keep old stored predicates decodable without reinterpreting their prompts.
enum HomeExclusion: Codable, Equatable, Sendable {
    case status(WorkStatus)
    case origin(UUID)
    case target(UUID)
    case task(UUID)
}

/// Indexes into the device's own committed turns. This cannot authorize a
/// read. The host reconstructs the exact search and verifies the complete
/// ordered scope before treating an offset as a continuation.
struct HomeOverviewAnchor: Codable, Equatable, Sendable {
    let scope: HomeOverviewScope
    let cursor: HomeOverviewCursor
    // A role alone can complete an already named, still paired device.
    // Retain no name or new task data. Recheck both the typed label in
    // the user's original turn and the device identity after reconnect.
    struct Device: Codable, Equatable, Sendable {
        let turn: Int
        let id: UUID
    }
    var awaitingRole: Device?
}

/// A stored device is a constraint, never a substitute for a live grant.
struct HomeSearchRestrictions: Codable, Equatable, Sendable {
    enum DeviceRole: String, Codable, Equatable, Sendable { case origin, target, execution }
    let states: [WorkStatus]
    let recent: Bool
    let role: DeviceRole?
    let device: UUID?
    let assignedTarget: UUID?
    var exclusion: HomeExclusion?

    var origin: UUID? { role == .origin ? device : nil }

    // This editor can display exactly one status and two optional devices.
    // Other saved searches are readable history only.
    var editable: Bool {
        guard !recent, exclusion == nil, states.count == 1,
              let status = states.first, [.failed, .queued, .completed].contains(status) else { return false }
        switch role {
        case .origin: return device != nil
        case .target: return assignedTarget != nil && assignedTarget == device
        case nil: return device == nil && assignedTarget == nil
        case .execution: return false
        }
    }

    func accepts(_ run: Run, request: ContextRequest?) -> Bool {
        guard states.contains(run.status) else { return false }
        if let origin, request?.deviceID != origin { return false }
        if let assignedTarget, request?.deviceTurn?.target != assignedTarget { return false }
        return true
    }
}

struct HomeOverviewCursor: Codable, Equatable, Sendable {
    let search: Int
    var page: Int
    var shown: Int
    var exceptions: Bool
    var targetFilter: Int?
    var originFilter: Int?
    var statusFilter: Int?
    var restrictions: HomeSearchRestrictions?
    // Only new, explicitly selected lists can be paged. Never infer that a
    // legacy query used just the predicates that its old cursor retained.
    var explicitList: Bool?
}
