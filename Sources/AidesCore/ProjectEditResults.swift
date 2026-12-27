import Foundation

/// An authenticated projection for one run. These references cannot mint
/// permits and must never be attached to ordinary messages or model context.
package enum ProjectEditDirection: String, Codable, Sendable {
    case apply, undo, redo
}

package struct ProjectEditResults: Codable, Equatable, Sendable {
    package let run: UUID
    package let chat: UUID
    package let area: UUID
    package let project: UUID
    package let target: UUID
    package let binding: UUID
    package let revision: Int
    package let files: [ProjectEditFile]
    package let reviews: [ProjectEditReview]

    package init(run: UUID, chat: UUID, area: UUID, project: UUID, target: UUID, binding: UUID, revision: Int,
                 files: [ProjectEditFile], reviews: [ProjectEditReview]) {
        self.run = run
        self.chat = chat
        self.area = area
        self.project = project
        self.target = target
        self.binding = binding
        self.revision = revision
        self.files = files
        self.reviews = reviews
    }
}

package struct ProjectEditFile: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let operation: UUID
    package let order: Int
    package let kind: ProjectEditKind
    package let name: String
    package let destination: String?
    package let status: ProjectEditStatus
    package let reason: String?
    package let added: Int?
    package let removed: Int?
    package let undone: Bool
    package let canUndo: Bool
    package let canRedo: Bool
    package let expires: Date?
    package let action: ProjectEditDirection
    package let directoryPaths: [String]?

    package init(id: UUID, operation: UUID, order: Int, kind: ProjectEditKind, name: String, destination: String?,
                 status: ProjectEditStatus, reason: String?, added: Int?, removed: Int?, undone: Bool, canUndo: Bool,
                 canRedo: Bool, expires: Date?, action: ProjectEditDirection, directoryPaths: [String]? = nil) {
        self.id = id
        self.operation = operation
        self.order = order
        self.kind = kind
        self.name = name
        self.destination = destination
        self.status = status
        self.reason = reason
        self.added = added
        self.removed = removed
        self.undone = undone
        self.canUndo = canUndo
        self.canRedo = canRedo
        self.expires = expires
        self.action = action
        self.directoryPaths = directoryPaths
    }
}

package struct ProjectEditReview: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package let fingerprint: String
    package let sequence: Int
    package let expires: Date
    package let selected: [UUID]
    package let action: ProjectEditDirection

    package init(id: UUID, fingerprint: String, sequence: Int, expires: Date, selected: [UUID],
                 action: ProjectEditDirection) {
        self.id = id
        self.fingerprint = fingerprint
        self.sequence = sequence
        self.expires = expires
        self.selected = selected
        self.action = action
    }
}

package struct ProjectEditReviewRequest: Codable, Equatable, Sendable {
    package let revision: Int
    package let id: UUID
    package let fingerprint: String
    package let sequence: Int
    package let selected: [UUID]

    package init(revision: Int, id: UUID, fingerprint: String, sequence: Int, selected: [UUID]) {
        self.revision = revision
        self.id = id
        self.fingerprint = fingerprint
        self.sequence = sequence
        self.selected = selected
    }

    package init(from decoder: Decoder) throws {
        let parameters = try decoder.container(keyedBy: EditParameter.self)
        guard Set(parameters.allKeys.map(\.stringValue)) == Set(CodingKeys.allCases.map(\.stringValue))
        else { throw StorageError("Unexpected project edit parameter.") }
        let data = try decoder.container(keyedBy: CodingKeys.self)
        revision = try data.decode(Int.self, forKey: .revision)
        id = try data.decode(UUID.self, forKey: .id)
        fingerprint = try data.decode(String.self, forKey: .fingerprint)
        sequence = try data.decode(Int.self, forKey: .sequence)
        selected = try data.decode([UUID].self, forKey: .selected)
        guard revision > 0, selected.count <= ProjectEditBudget.hardItems, Set(selected).count == selected.count,
              sequence == 1, fingerprint.utf8.count == 64
        else { throw StorageError("Invalid project edit request.") }
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case revision, id, fingerprint, sequence, selected
    }
}

package struct ProjectEditReverseRequest: Codable, Equatable, Sendable {
    package let id: UUID
    package let revision: Int
    package let action: ProjectEditDirection
    package let selected: [UUID]

    package init(id: UUID, revision: Int, action: ProjectEditDirection, selected: [UUID]) {
        self.id = id
        self.revision = revision
        self.action = action
        self.selected = selected
    }

    package init(from decoder: Decoder) throws {
        let parameters = try decoder.container(keyedBy: EditParameter.self)
        guard Set(parameters.allKeys.map(\.stringValue)) == Set(CodingKeys.allCases.map(\.stringValue))
        else { throw StorageError("Unexpected project edit parameter.") }
        let data = try decoder.container(keyedBy: CodingKeys.self)
        id = try data.decode(UUID.self, forKey: .id)
        revision = try data.decode(Int.self, forKey: .revision)
        action = try data.decode(ProjectEditDirection.self, forKey: .action)
        selected = try data.decode([UUID].self, forKey: .selected)
        guard revision > 0, selected.count <= ProjectEditBudget.hardItems, Set(selected).count == selected.count,
              !selected.isEmpty, action != .apply
        else { throw StorageError("Invalid project edit request.") }
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case id, revision, action, selected
    }
}

/// Page offsets are opaque. Discard all pages on a revision or authority change.
package struct ProjectEditPage: Codable, Equatable, Sendable {
    package let revision: Int
    package let file: UUID
    package let offset: Int
    package let next: Int?
    package let rows: [ProjectEditLine]

    package init(revision: Int, file: UUID, offset: Int, next: Int?, rows: [ProjectEditLine]) {
        self.revision = revision
        self.file = file
        self.offset = offset
        self.next = next
        self.rows = rows
    }
}

/// A long logical line may be split across pages. Only the first fragment
/// needs line numbers. "more" is a continuation marker, not a line ending.
package struct ProjectEditLine: Codable, Equatable, Sendable, Identifiable {
    package let id: Int
    package let old: Int?
    package let new: Int?
    package let text: String
    package let ending: String
    package let continued: Bool

    package init(id: Int, old: Int?, new: Int?, text: String, ending: String, continued: Bool) {
        self.id = id
        self.old = old
        self.new = new
        self.text = text
        self.ending = ending
        self.continued = continued
    }
}

private struct EditParameter: CodingKey {
    let stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { nil }
    init?(intValue: Int) { return nil }
}
