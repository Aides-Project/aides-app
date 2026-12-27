import AidesCore
import Foundation

/// Server storage only. No migration from ProjectGrant: a script grant never
/// included permission to enumerate or edit a folder on behalf of a model.
struct ProjectEditGrant: Codable, Equatable, Sendable {
    let workspace: UUID
    let area: UUID
    let project: UUID
    let grantor: UUID
    let requester: UUID
    let root: ComponentFilePin
    let binding: ProjectEditBinding
}
