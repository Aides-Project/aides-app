import Foundation

/// Settings can show and revoke a stale grant without successfully opening it.
/// No execution paths or native directory fingerprints cross the wire.
package struct ProjectEditFolderState: Codable, Equatable, Sendable {
    package let project: UUID
    package let area: UUID
    package let binding: ProjectEditBinding?
    package let available: Bool

    package init(project: UUID, area: UUID, binding: ProjectEditBinding?, available: Bool) {
        self.project = project
        self.area = area
        self.binding = binding
        self.available = available
    }
}

package struct ProjectEditFolderChange: Codable, Equatable, Sendable {
    package let area: UUID
    package let target: UUID
    package let previous: UUID?
    package let ticket: UUID?
    package let access: ProjectEditAccess?
    package let remove: Bool

    package init(area: UUID, target: UUID, previous: UUID?, ticket: UUID?, access: ProjectEditAccess?,
                 remove: Bool = false) {
        self.area = area
        self.target = target
        self.previous = previous
        self.ticket = ticket
        self.access = access
        self.remove = remove
    }

    package func validate() throws {
        if remove {
            guard previous != nil, ticket == nil, access == nil else { throw ChatAttachmentFileError.invalidPath }
        } else {
            guard let access, previous != nil || ticket != nil else { throw ChatAttachmentFileError.invalidPath }
            try access.validateForGrant()
        }
    }
}

extension ProjectEditAccess {
    /// A native resource prompt must describe the same rights the requester
    /// intends to save. Reject unknown fields instead of dropping a restriction.
    package static func selection(_ value: ComponentJSON?) throws -> Self {
        guard let value else { throw ChatAttachmentFileError.invalidPath }
        let access = try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
        try access.validateForGrant()
        guard try ComponentJSON.encoding(access) == value else { throw ChatAttachmentFileError.invalidPath }
        return access
    }
}
