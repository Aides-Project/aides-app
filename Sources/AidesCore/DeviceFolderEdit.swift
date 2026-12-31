import Foundation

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

package struct DeviceFolderEdit: Codable, Sendable {
    package enum Action: String, Codable, Sendable {
        case requestFolder, publishFolder, clearFolder, cancelFolder

        package var requiresOnlineTarget: Bool {
            self == .publishFolder || self == .requestFolder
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
