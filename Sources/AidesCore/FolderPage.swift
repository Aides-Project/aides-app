import Foundation

/// A request for names, never a path, a new bookmark or an access edit.
package struct FolderPageQuery: Codable, Equatable, Sendable {
    package let workspace: UUID
    package let target: UUID
    package let chat: UUID
    package let area: UUID?
    package let project: UUID?
    package let resource: UUID
    package let generation: UUID
    package let offset: Int

    package init(_ grant: FolderGrant, chat: UUID, offset: Int) {
        workspace = grant.workspace
        target = grant.device
        self.chat = chat
        area = grant.area
        project = grant.project
        resource = grant.id
        generation = grant.version
        self.offset = offset
    }

    package func matches(_ grant: FolderGrant) -> Bool {
        self == Self(grant, chat: chat, offset: offset)
            && (0..<4096).contains(offset) && offset.isMultiple(of: 64)
    }
}

/// The server supplies the nonce and the authenticated requester. Responses
/// are visible only to that requester, never in the shared device board.
package struct FolderPageProbe: Codable, Equatable, Sendable {
    package let id: UUID
    package let requester: UUID
    package let query: FolderPageQuery
    package let rechecking: UUID?
    package init(requester: UUID, query: FolderPageQuery, rechecking: UUID? = nil) {
        id = UUID()
        self.requester = requester
        self.query = query
        self.rechecking = rechecking
    }
}

package struct FolderPage: Codable, Equatable, Sendable {
    package let probe: FolderPageProbe
    package let entries: [FileEntry]
    package let more: Bool

    package init(probe: FolderPageProbe, entries: [FileEntry], more: Bool) {
        self.probe = probe
        self.entries = entries
        self.more = more
    }

    /// Construct a transient inventory for validation and planning only. It
    /// cannot replace the actual authorization or change its identity.
    package func inventory(for grant: FolderGrant) -> FolderGrant? {
        guard probe.query.matches(grant) else { return nil }
        return FolderGrant(id: grant.id, version: grant.version, workspace: grant.workspace, device: grant.device,
                           area: grant.area, project: grant.project, label: grant.label, listing: entries,
                           offset: probe.query.offset, more: more)
    }
}
