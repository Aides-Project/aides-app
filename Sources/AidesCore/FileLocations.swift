import Foundation

/// The trusted native picker speaks this protocol. No paths, provider
/// selectors, credentials, bookmarks or source operations cross this boundary.
package enum FileLocationProvider: String, Codable, Sendable, CaseIterable {
    case host, apple, onedrive, webdav, googledrive, dropbox

    package var versionLimit: Int { self == .dropbox ? 100 : 50 }
}

package enum FileLocationAction: String, Codable, Sendable, CaseIterable {
    package static let maximumDeviceDownloadBytes = 512 << 20

    case browse, details, preview, versions, download, reveal, open, grapher, read, create, mkdir, rename, move, select
}

/// A location can suppress impossible actions using just a listing. This
/// never authorizes an open. The Mac rechecks identity, type, bytes and app.
package enum DevicePresentationFormat: Sendable {
    case text, pdf, png, jpeg, grapher

    package init?(name: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        switch name[name.index(after: dot)...].lowercased() {
        case "txt", "md", "csv", "tsv", "log": self = .text
        case "pdf": self = .pdf
        case "png": self = .png
        case "jpg", "jpeg": self = .jpeg
        case "gcx": self = .grapher
        default: return nil
        }
    }

    package var maximumBytes: Int {
        switch self {
        case .text: 2 << 20
        case .jpeg, .png: 24 << 20
        case .pdf, .grapher: 32 << 20
        }
    }

    package var actions: Set<FileLocationAction> {
        self == .grapher ? [.grapher] : [.open, .preview]
    }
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

    /// Cloud status may change without a new filesystem revision. Never
    /// acknowledge stale details or reuse the old set of available actions.
    package func matchesDeviceDetails(_ row: ComponentJSON) -> Bool {
        row["name"] == .string(name) && row["kind"] == .string(kind) &&
            row["version"] == .string(version) && row["size"] == size.map { .number(Double($0)) } &&
            row["status"] == status.map(ComponentJSON.string) && row["issue"] == issue.map(ComponentJSON.string)
    }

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
    // Older clients decode provider as a closed enum. This marker changes
    // presentation only. It cannot authorize an operation or a transfer.
    package let ecosystemVersion: Int?

    package func supports(_ provider: FileLocationProvider) -> Bool {
        provider != .dropbox || ecosystemVersion == HostCapability.ecosystemVersion
    }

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
        self.ecosystemVersion = HostCapability.advertisement[HostCapability.ecosystemServices]?.intValue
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
