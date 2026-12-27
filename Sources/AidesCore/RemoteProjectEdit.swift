import Foundation

/// Only the paired workspace can issue a job. The executor resolves the
/// selection in its own store. Neither transport type contains a native pin,
/// directory path, bookmark or the device's private recovery location.
package struct RemoteEditJob: Codable, Equatable, Sendable {
    package let id, workspace, area, project, requester, selection: UUID
    package let binding: ProjectEditBinding
    package let payload: Data

    package init(id: UUID, workspace: UUID, area: UUID, project: UUID, requester: UUID,
                 selection: UUID, binding: ProjectEditBinding, payload: Data) {
        self.id = id
        self.workspace = workspace
        self.area = area
        self.project = project
        self.requester = requester
        self.selection = selection
        self.binding = binding
        self.payload = payload
    }
}

package enum RemoteEditCall: Codable, Equatable, Sendable {
    case poll(UUID)
    case inventory(UUID, [UUID], [UUID])
    case permit(UUID, UUID, String)
    case deliver(UUID, Data?)
    case fetch(UUID, Int)
    case upload(RemoteEditFragment)
}

package enum RemoteEditReply: Codable, Equatable, Sendable {
    case idle
    case revoked([UUID])
    case job(RemoteEditJob)
    case start(RemoteEditJob, RemoteEditFragment)
    case fragment(RemoteEditFragment)
    case progress(UUID, Int)
    case authorized(UUID, UUID, String)
    case accepted(UUID)
}

extension ProjectEditAccess {
    /// A peer may restrict an existing selection. Expanding even one part of
    /// its scope requires a fresh native picker on the target Mac.
    package func permits(_ narrower: ProjectEditAccess) -> Bool {
        guard (try? validate()) != nil, (try? narrower.validate()) != nil,
              recursive || !narrower.recursive,
              mode == .direct || narrower.mode == mode || narrower.mode == .readOnly,
              Set(narrower.operations).isSubset(of: Set(operations)) else { return false }
        // includes accounts for case folding, ancestor exclusions and
        // subtrees that have become unreachable without recursion.
        return exclusions.allSatisfy { !narrower.includes($0) }
    }
}
