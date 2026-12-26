import AidesCore
import Darwin
import Foundation

/// The existing owner in a vault envelope is part of the OAuth registration
/// and provider resource namespace. Keep it immutable, even across desktop
/// re-pairing. A server-only pin proves which workspace can use that namespace.
/// Neither a directory path nor an assertion of current trust is decoded.
struct ServerCustody: Codable, Equatable, Sendable {
    let workspace: UUID
    let environment: String
    var principal: UUID?
    var independent = false
    // Only a workspace opened without any prior connection may use the
    // workspace ID for the first registration without a desktop witness.
    var allowsFirstRegistration = false
    private var directory: URL?
    private var device: dev_t?
    private var inode: ino_t?
    private enum CodingKeys: CodingKey { case workspace, environment, principal, independent }

    private static func identity(_ directory: URL) -> stat? {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { return nil }
        return info
    }

    /// A copied database, even alongside copied credential files, is not the
    /// original server vault. Device numbers may change across a reboot.
    init(workspace: UUID, directory: URL, previous: ServerCustody?) {
        self.workspace = previous?.workspace ?? workspace
        principal = previous?.principal
        independent = previous?.independent ?? false
        guard let info = Self.identity(directory),
              let volume = try? directory.resourceValues(forKeys:[.volumeUUIDStringKey]).volumeUUIDString,
              !volume.isEmpty else {
            environment = previous?.environment ?? ""
            return
        }
        let current = Host.digest([workspace.uuidString, volume, String(info.st_ino),
            String(info.st_uid), String(info.st_birthtimespec.tv_sec),
            String(info.st_birthtimespec.tv_nsec)].joined(separator:"/"))
        environment = previous?.environment ?? current
        if environment == current && self.workspace == workspace {
            self.directory = directory
            device = info.st_dev
            inode = info.st_ino
        }
    }

    static func isLegacyKey(_ row: CJ) -> Bool {
        row["owner"] == nil && row["workspace"] == nil && row["method"] == nil &&
        row["httpGeneration"] == nil && row["generation"] == nil
    }

    var available: Bool {
        guard let directory, let info = Self.identity(directory) else { return false }
        return device == info.st_dev && inode == info.st_ino
    }
}

extension ServerState: WorkspaceDirectoryState {
    mutating func verifyWorkspaceDirectory(_ directory: URL) {
        guard let workspaceID, let existing = accounts.custody else { return }
        accounts.custody = ServerCustody(workspace:workspaceID, directory:directory, previous:existing)
    }

    mutating func attachServerCustody(_ host: Host) {
        guard let workspaceID else { return }
        let empty = components.connections.isEmpty && accounts.links.isEmpty
        accounts.custody = ServerCustody(workspace:workspaceID, directory:host.directory,
            previous:empty ? nil : accounts.custody)
        accounts.custody?.allowsFirstRegistration = empty
    }

    /// Called in the publication transaction and on upgrade. A pre-upgrade
    /// owner must be proved by the original verified host, never by a label,
    /// a connection row alone or the pairing that happens to make a request.
    mutating func pinAccountPrincipal() {
        guard accounts.custody != nil, accounts.custody?.principal == nil,
              !components.connections.isEmpty || !accounts.links.isEmpty,
              let owner = try? HostAccount.custodian(in:self) else { return }
        accounts.custody?.principal = owner
        accounts.custody?.independent = owner == workspaceID
    }

    /// Ending a proven desktop pairing is the only transition that can
    /// detach its legacy namespace. Missing or corrupt proof stays restricted.
    mutating func detachCustody(from device: UUID) {
        guard accounts.custody?.principal == device, accounts.custody?.independent == false,
              (try? HostAccount.custodian(in:self)) == device else { return }
        accounts.custody?.independent = true
    }

    func trustsCredential(_ row: CJ) -> Bool {
        guard accounts.custody != nil else { return true } // Legacy in-memory migration before server attachment.
        guard let owner = try? HostAccount.custodian(in:self) else { return false }
        if row["owner"] == nil { return ServerCustody.isLegacyKey(row) }
        return row["workspace"]?.uuid == workspaceID && row["owner"]?.uuid == owner
    }
}
