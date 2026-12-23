import Foundation

/// The trusted native picker speaks this protocol. No paths, provider
/// selectors, credentials, bookmarks or source operations cross this boundary.
package enum FileLocationProvider: String, Codable, Sendable, CaseIterable {
    case host, apple, onedrive, webdav, googledrive
}

package enum FileLocationAction: String, Codable, Sendable, CaseIterable {
    case browse, details, preview, versions, download, reveal, open, read, create, mkdir, rename, move, select
}

package enum FileLocationStatus: String, Codable, Sendable, CaseIterable {
    case available, offline, paused, expired, unavailable, locked, denied, partial, conflict, waiting, unknown, empty, failed
}

package struct FileLocationReference: Codable, Hashable, Sendable {
    package let workspace, area: UUID
    package let project: UUID?
    package let page, binding: UUID
    package let revision: String

    package init(workspace: UUID, area: UUID, project: UUID? = nil, page: UUID, binding: UUID, revision: String) {
        self.workspace = workspace
        self.area = area
        self.project = project
        self.page = page
        self.binding = binding
        self.revision = revision
    }
}

package struct FileLocation: Codable, Identifiable, Equatable, Sendable {
    package let reference: FileLocationReference
    package var id: FileLocationReference { reference }
    package let provider: FileLocationProvider
    package let name: String
    package let account: String?
    package let device: UUID?
    package let root: String
    package let outputRoot: String?
    package let status: FileLocationStatus
    package let actions: Set<FileLocationAction>

    package init(reference: FileLocationReference, provider: FileLocationProvider, name: String, account: String? = nil,
                 device: UUID? = nil, root: String, status: FileLocationStatus, actions: Set<FileLocationAction>,
                 outputRoot: String? = nil) {
        self.reference = reference
        self.provider = provider
        self.name = name
        self.account = account
        self.device = device
        self.root = root
        self.outputRoot = outputRoot
        self.status = status
        self.actions = actions
    }
}

package struct FileLocationItem: Codable, Identifiable, Equatable, Sendable {
    /// A short-lived host ticket valid only for this reference and paired device.
    package let id, name, kind, version: String
    package let size: Int?
    package let status: String?
    package let issue: String?
    package let actions: Set<FileLocationAction>

    package init(id: String, name: String, kind: String, version: String, size: Int? = nil,
                 status: String? = nil, actions: Set<FileLocationAction>, issue: String? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.version = version
        self.size = size
        self.issue = issue
        self.status = status
        self.actions = actions
    }
}

package struct FileLocationRequest: Codable, Equatable, Sendable {
    package let workspace, area: UUID
    package let project: UUID?
    package let reference: FileLocationReference?
    package let action: FileLocationAction?
    package let item: String?
    package let offset: Int
    package let query: String
    package let name, destination: String?
    package let requestID: UUID

    package init(workspace: UUID, area: UUID, project: UUID? = nil, reference: FileLocationReference? = nil,
                 action: FileLocationAction? = nil, item: String? = nil, offset: Int = 0, query: String = "",
                 name: String? = nil, destination: String? = nil, requestID: UUID = UUID()) {
        self.workspace = workspace
        self.area = area
        self.project = project
        self.reference = reference
        self.action = action
        self.item = item
        self.offset = offset
        self.query = query
        self.name = name
        self.destination = destination
        self.requestID = requestID
    }
}

package struct FileLocationReply: Codable, Equatable, Sendable {
    package let status: FileLocationStatus
    package let locations: [FileLocation]
    package let items: [FileLocationItem]
    package let next: Int?
    package let preview: ComponentJSON?
    package let approval, approvalPage: UUID?
    package let summary, selection: String?

    package init(status: FileLocationStatus, locations: [FileLocation] = [], items: [FileLocationItem] = [],
                 next: Int? = nil, preview: ComponentJSON? = nil, approval: UUID? = nil,
                 approvalPage: UUID? = nil, summary: String? = nil, selection: String? = nil) {
        self.status = status
        self.locations = locations
        self.items = items
        self.next = next
        self.preview = preview
        self.approval = approval
        self.approvalPage = approvalPage
        self.summary = summary
        self.selection = selection
    }
}
