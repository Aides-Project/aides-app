import Foundation

/// Managed by the workspace. File and monitoring grants have separate versions so
/// an edit to one cannot overwrite (or invalidate) a concurrent edit to the other.
package struct DeviceAccess: Codable, Sendable {
    package var managed: Bool
    package var monitorVersion = UUID()
    package var fileVersion = UUID()
    package var monitorEditor: UUID?
    package var fileEditor: UUID?
    package var pending: FolderRequest?

    package init(managed: Bool) { self.managed = managed }
}

/// The target Mac owns the bookmark. A request carries only the frozen chat
/// scope and the requesting device, never a path or a bookmark from a peer.
package struct FolderRequest: Codable, Sendable {
    package let requester: UUID
    package let chat: UUID
    package let area: UUID?
    package let project: UUID?
    package let expires: Date

    package init(requester: UUID, chat: Chat, expires: Date = .now.addingTimeInterval(600)) {
        self.requester = requester
        self.chat = chat.id
        self.area = chat.areaID
        self.project = chat.projectID
        self.expires = expires
    }

    package func matches(_ value: Chat) -> Bool {
        value.id == chat && value.archivedAt == nil && value.areaID == area && value.projectID == project
    }
}

package struct DeviceAccessEdit: Codable, Sendable {
    package enum Action: String, Codable, Sendable {
        case monitorOn, monitorOff, filesOn, filesOff, clearFolder, requestFolder, cancelFolder, publishFolder

        package var monitoring: Bool { self == .monitorOn || self == .monitorOff }
        package var requiresOnlineTarget: Bool {
            self == .monitorOn || self == .filesOn || self == .publishFolder || self == .requestFolder
        }
    }

    package let action: Action
    package let target: UUID
    package let revision: UUID
    package let chat: UUID?
    package let area: UUID?
    package let project: UUID?
    package let folder: FolderGrant?

    package init(_ action: Action, target: UUID, revision: UUID, chat: Chat? = nil, folder: FolderGrant? = nil) {
        self.action = action
        self.target = target
        self.revision = revision
        self.chat = chat?.id
        self.area = chat?.areaID
        self.project = chat?.projectID
        self.folder = folder
    }
}
