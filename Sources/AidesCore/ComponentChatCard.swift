import Foundation

/// A minimal, revocable result. Clients fetch it for a visible block only.
/// Never copy the result into messages, context, artifacts or an offline cache.
package struct ComponentChatCard: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package let task: UUID
    package let installation: UUID
    package let binding: UUID
    package let page: UUID?
    package let component: String
    package let operation: String
    package let source: String
    package let layout: String
    package let fields: [String]
    package let rows: [[String: ComponentJSON]]
    package let partial: Bool
    /// A host-recognized result code. Never a provider message, URL or reason.
    /// Omitted on success and by earlier projection versions.
    package let serviceStatus: String?
    package let createdAt: Date
    package let expires: Date?
    package let action: String?
    /// Only present in a negotiated live read, never in a stored summary.
    /// Opaque per-viewer pins let a gesture verify the same row without
    /// retaining its ID, contents or a reusable data fingerprint.
    package struct Reading: Codable, Equatable, Sendable {
        package let labels: ComponentJSON
        package let operation: String?
        package let pins: [String?]

        package init(labels: ComponentJSON, operation: String?, pins: [String?]) {
            self.labels = labels
            self.operation = operation
            self.pins = pins
        }
    }
    package let reading: Reading?

    package init(id: UUID, task: UUID, installation: UUID, binding: UUID, page: UUID?,
                 component: String, operation: String, source: String, layout: String,
                 fields: [String], rows: [[String: ComponentJSON]], partial: Bool,
                 createdAt: Date, expires: Date?, action: String?, serviceStatus: String? = nil,
                 reading: Reading? = nil) {
        self.id = id
        self.task = task
        self.installation = installation
        self.binding = binding
        self.page = page
        self.component = component
        self.operation = operation
        self.source = source
        self.layout = layout
        self.fields = fields
        self.rows = rows
        self.partial = partial || serviceStatus != nil
        self.serviceStatus = serviceStatus
        self.createdAt = createdAt
        self.expires = expires
        self.action = action
        self.reading = reading
    }
}

extension MessageBlock {
    /// The persisted payload is an opaque locator. The server verifies both
    /// the owning message and current authority before returning any fields.
    package var componentChatID: UUID? {
        guard kind == "component", artifact == nil, text == nil, payload?.objectValue?.count == 1,
              let raw = payload?["card"]?.stringValue, let value = UUID(uuidString: raw),
              id == "component-" + value.uuidString else { return nil }
        return value
    }

    package static func componentChat(_ id: UUID) -> MessageBlock {
        MessageBlock(id: "component-" + id.uuidString, kind: "component",
                     fallback: "Component result", payload: .object(["card": .string(id.uuidString)]))
    }
}
