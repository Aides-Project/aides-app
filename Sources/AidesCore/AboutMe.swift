import Foundation

package enum AboutMeField: String, Codable, Sendable, CaseIterable {
    case preferredName, scheduleTimeZone

    package static func validZone(_ id: String) -> Bool {
        id == "UTC" || (id.utf8.count <= 100 && id.contains("/") &&
            id.wholeMatch(of: /[A-Za-z0-9_+-]+(\/[A-Za-z0-9_+-]+)+/) != nil && TimeZone(identifier: id) != nil)
    }

    /// Foundation can resolve regional aliases omitted from its list.
    package static let zones = (Set(TimeZone.knownTimeZoneIdentifiers.filter(validZone))
        .union(["UTC", "Asia/Kolkata", "Europe/Kyiv", "Asia/Kathmandu"].filter(validZone))).sorted()
}

package struct AboutMeValue: Codable, Equatable, Sendable {
    package let value: String?
    package let revision: Int
    package init(_ value: String? = nil, revision: Int = 0) {
        self.value = value
        self.revision = revision
    }
}

package struct AboutMe: Codable, Sendable {
    package let workspace: UUID
    package var preferredName = AboutMeValue()
    package var scheduleTimeZone = AboutMeValue()
    package init(workspace: UUID) { self.workspace = workspace }
    package subscript(_ field: AboutMeField) -> AboutMeValue {
        get { field == .preferredName ? preferredName : scheduleTimeZone }
        set {
            if field == .preferredName { preferredName = newValue }
            else { scheduleTimeZone = newValue }
        }
    }
}

/// The time zone page can offer management of a legacy value without
/// requesting the value itself. This DTO is never persisted.
package struct WorkspacePreferences: Codable, Sendable {
    package let workspace: UUID
    package let scheduleTimeZone: AboutMeValue
    package let preferredNameRevision: Int
    package let hasSavedName: Bool

    package init(_ settings: AboutMe) {
        workspace = settings.workspace
        scheduleTimeZone = settings.scheduleTimeZone
        preferredNameRevision = settings.preferredName.revision
        hasSavedName = settings.preferredName.value != nil
    }
}

package struct AboutMeEdit: Codable, Sendable {
    package enum Action: Codable, Sendable { case set(String), clear }
    package let workspace: UUID
    package let field: AboutMeField
    package let revision: Int
    package let action: Action
    package init(workspace: UUID, field: AboutMeField, revision: Int, action: Action) {
        self.workspace = workspace
        self.field = field
        self.revision = revision
        self.action = action
    }
}

/// A short-lived reference. The actual name must never enter the selection.
package struct PreferredNameUse: Codable, Sendable, Equatable {
    package let workspace: UUID
    package let device: UUID
    package let chat: UUID
    package let revision: Int
    package let ticket: UUID

    package init(workspace: UUID, device: UUID, chat: UUID, revision: Int, ticket: UUID) {
        self.workspace = workspace
        self.device = device
        self.chat = chat
        self.revision = revision
        self.ticket = ticket
    }
}

package struct PreferredNameRequest: Codable, Sendable {
    package let workspace: UUID
    package let draft: OptionsRequest
    package let model: ChatModelRoute
    package init(workspace: UUID, draft: OptionsRequest, model: ChatModelRoute) {
        self.workspace = workspace
        self.draft = draft
        self.model = model
    }
}

package struct PreferredNamePreview: Codable, Sendable {
    package let name: String?
    package let use: PreferredNameUse?
    package init(name: String?, use: PreferredNameUse?) {
        self.name = name
        self.use = use
    }
}

extension ProviderKind {
    package var supportsPreferredName: Bool {
        #if DEBUG
        if self == .mock { return true }
        #endif
        return self == .mlx
    }
}
