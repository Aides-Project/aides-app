import Foundation

/// Private desktop-to-helper pipe only. Never encode this envelope on a
/// network request. The job came from a paired workspace, but every other
/// field must come from the target Mac's stored native folder selection.
package struct RemoteEditDiskRequest: Codable, Sendable {
    package let job: RemoteEditJob
    package let directory: URL
    package let workspace, area, project, target, selection: UUID
    package let root: ComponentFilePin
    package let access: ProjectEditAccess

    package init(job: RemoteEditJob, directory: URL, workspace: UUID, area: UUID,
                 project: UUID, target: UUID, selection: UUID, root: ComponentFilePin,
                 access: ProjectEditAccess) {
        self.job = job
        self.directory = directory
        self.workspace = workspace
        self.area = area
        self.project = project
        self.target = target
        self.selection = selection
        self.root = root
        self.access = access
    }
}

package enum RemoteEditDiskEvent: Codable, Sendable {
    case permit(UUID, UUID, String)
    case result(Data)
    case failed

    package static let lineLimit = 40 << 20
}
