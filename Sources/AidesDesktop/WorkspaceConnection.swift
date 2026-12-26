import Foundation
import Darwin
import AidesCore
import OSLog

enum WorkspaceServerMode: Codable, Equatable {
    case local
    case remote(String)

    var isLocal: Bool { self == .local }
}

struct SavedWorkspace: Codable, Equatable, Identifiable {
    let identity: WorkspaceIdentity
    var name: String
    let owner: String
    var lastUsed: Date
    var account: UUID?
    var pairedID: UUID?
    var id: UUID { identity.id }
}

struct WorkspaceConnection: Codable, Equatable {
    var mode: WorkspaceServerMode
    var transition: Transition? = nil

    var workspaceID: UUID?
    var account: UUID?
    var active: SavedWorkspace?
    var retained: [SavedWorkspace]?
    var pendingRemoval: SavedWorkspace?
    var saved: [SavedWorkspace] { retained ?? [] }

    func validate() throws {
        let entries = saved + [active,pendingRemoval].compactMap { $0 }
        guard Set(entries.map(\.id)).count == entries.count, Set(entries.map(\.identity.path)).count == entries.count,
              Set(entries.compactMap(\.account)).count == entries.compactMap(\.account).count,
              active == nil || mode.isLocal && active?.id == workspaceID && active?.account == account,
              !saved.contains(where: { $0.account != nil && $0.account == account || $0.id == workspaceID }),
              pendingRemoval == nil || (pendingRemoval?.id != workspaceID && (account == nil || pendingRemoval?.account != account))
        else { throw ConnectionChangeError.invalidProgress }
    }

    struct Transition: Codable, Equatable {
        enum Step: String, Codable {
            case checkingRemote
            case erasingLocal
            case leavingRemote
            case verifying, restoring
        }

        let id: UUID
        let destination: WorkspaceServerMode
        let oldAddress: String
        let localLocation: String?
        var step: Step
        var original: SavedWorkspace?
        var restore: SavedWorkspace?
        var deletionConsent: WorkspaceIdentity?
    }
}

struct WorkspaceConnectionStore {
    private let file: URL
    private static let log = Logger(subsystem:"org.typogalaxy.aides", category:"WorkspaceIdentity")

    init(directory: URL) {
        file = directory.appending(path: "connection.json")
    }

    static var application: Self {
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support", directoryHint: .isDirectory)
        return Self(directory: support.appending(path: "Aides Desktop", directoryHint: .isDirectory))
    }

    func lock() throws -> Int32 {
        let parent = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at:parent,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let fd = open(parent.appending(path:"switch.lock").path,O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,0o600)
        guard fd >= 0, flock(fd,LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }
            throw ConnectionChangeError.invalidProgress
        }
        return fd
    }

    func load() throws -> WorkspaceConnection? {
        do {
            let record = try JSONDecoder().decode(WorkspaceConnection.self, from: Data(contentsOf: file))
            try record.validate()
            return record
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    func save(_ connection: WorkspaceConnection) throws {
        try connection.validate()
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try JSONEncoder().encode(connection).write(to: file, options: .atomic)
    }

    // Pre-0.7.2 records lack a volume UUID. Anchor app-managed locations to
    // the connection store even if the old device number has been reused.
    private func matchesLegacyVolume(_ disk: WorkspaceIdentity, previous: Int32) -> Bool {
        guard let uuid = disk.volumeUUID else { return false }
        let desktop = file.deletingLastPathComponent()
        let support = desktop.deletingLastPathComponent()
        let leaf = URL(fileURLWithPath:disk.path).lastPathComponent
        guard disk.path == support.appending(path:"Aides").path ||
              (UUID(uuidString:leaf) != nil && disk.path == support.appending(path:"Aides Local Workspaces").appending(path:leaf).path)
        else { return previous == disk.volume }
        let fd = open(desktop.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        return fstat(fd,&info) == 0 && info.st_uid == getuid() && info.st_mode & 0o022 == 0 &&
            info.st_dev == disk.volume && WorkspaceIdentity.persistentVolumeID(of:fd) == uuid
    }

    /// Only at operation boundaries. Mid-operation checks and deletion proofs
    /// must continue to match the exact identity observed at preflight.
    func revalidated(_ item: SavedWorkspace, against disk: WorkspaceIdentity, stage: String) throws -> SavedWorkspace {
        let saved = item.identity
        if saved == disk { return item }
        let changed = [
            saved.id != disk.id ? "id" : nil,
            saved.path != disk.path ? "path" : nil,
            saved.directory != disk.directory ? "directory" : nil,
            saved.database != disk.database ? "database" : nil
        ].compactMap { $0 }
        if !changed.isEmpty {
            Self.log.error("Workspace check failed at \(stage, privacy:.public): \(changed.joined(separator:","), privacy:.public)")
            throw ConnectionChangeError.workspaceChanged
        }
        let verified: Bool
        if let uuid = saved.volumeUUID {
            verified = disk.volumeUUID == uuid
        } else {
            verified = matchesLegacyVolume(disk,previous:saved.volume)
        }
        guard verified else {
            Self.log.error("Workspace check failed at \(stage, privacy:.public): volume or volumeUUID")
            throw ConnectionChangeError.volumeChanged
        }
        return SavedWorkspace(identity:disk, name:item.name, owner:item.owner, lastUsed:item.lastUsed,
                              account:item.account, pairedID:item.pairedID)
    }
}

enum WorkspaceChoice: Equatable {
    case keep
    case delete(WorkspaceIdentity)
}

/// Keep both causes in memory. Never write error details or credentials to the journal.
struct WorkspaceRecoveryError: LocalizedError {
    let original: Error
    let recovery: Error

    @MainActor
    static func propagate(_ original: Error, after recover: () async throws -> Void) async throws -> Never {
        do { try await recover() }
        catch { throw Self(original:original, recovery:error) }
        throw original
    }

    var errorDescription: String? {
        let detail = L10n.lookup("Restoring the previous connection also failed.")
        return "\(L10n.error(original.localizedDescription))\n\(detail) \(L10n.error(recovery.localizedDescription))"
    }
}

/// One atomic record contains both connection and retained workspaces.
/// An interrupted verification always rolls back. No replay can initiate deletion.
@MainActor
struct WorkspaceTransition {
    let save: (WorkspaceConnection) throws -> Void
    let inspect: (String, String) async throws -> WorkspaceIdentity
    let stop: (String?) async throws -> Void
    let start: (SavedWorkspace?, UUID) async throws -> SavedWorkspace
    let verify: (String, UUID) async throws -> UUID
    let discard: (UUID) throws -> Void
    let erase: (WorkspaceIdentity) async throws -> Void
    var clearBookmark: (SavedWorkspace) throws -> Void = { _ in }
    let store: WorkspaceConnectionStore

    func checked(_ item: SavedWorkspace, _ check: String, stage: String) async throws -> SavedWorkspace {
        let disk = try await inspect(item.identity.path,check)
        return try store.revalidated(item,against:disk,stage:stage)
    }

    func switchRemote(_ source: WorkspaceConnection, from address: String, to target: String,
                      choice: WorkspaceChoice = .keep) async throws {
        try source.validate()
        guard source.transition == nil, source.pendingRemoval == nil, !target.isEmpty else { throw ConnectionChangeError.invalidProgress }
        var journal = source
        if source.mode.isLocal {
            guard let active = source.active else { throw ConnectionChangeError.invalidProgress }
            journal.active = try await checked(active,"idle",stage:"pair")
        }
        var original = journal.active
        original?.lastUsed = .now
        let consent: WorkspaceIdentity?
        switch choice {
        case .keep: consent = nil
        case .delete(let identity):
            guard source.active?.identity == identity else { throw ConnectionChangeError.confirmationRequired }
            guard original?.identity == identity else {
                try save(journal)
                throw ConnectionChangeError.confirmationRequired
            }
            consent = identity
        }
        let tx = WorkspaceConnection.Transition(id:UUID(),destination:.remote(target),oldAddress:address,
            localLocation:original?.identity.path,step:.verifying,original:original,deletionConsent:consent)
        journal.transition = tx
        try save(journal)
        var committed: WorkspaceConnection
        do {
            if let original {
                try await stop(original.identity.path)
                guard try await inspect(original.identity.path,"stopped") == original.identity else { throw ConnectionChangeError.invalidProgress }
            }
            let verified = try await verify(target,tx.id)
            guard verified != original?.id else { throw ConnectionChangeError.invalidProgress }
            var next = WorkspaceConnection(mode:tx.destination,workspaceID:verified,account:tx.id,retained:source.saved)
            if let original {
                guard try await inspect(original.identity.path,"stopped") == original.identity else { throw ConnectionChangeError.invalidProgress }
                if consent == nil { next.retained = source.saved + [original] }
                else { next.pendingRemoval = original }
            }
            try next.validate()
            try Task.checkCancellation()
            try save(next)
            committed = next
        } catch {
            try await WorkspaceRecoveryError.propagate(error) { try await resume(journal) }
        }
        if !source.mode.isLocal, let old = source.account { try? discard(old) }
        if let consent { try await remove(committed, confirmed:consent) }
    }

    func remove(_ source: WorkspaceConnection, confirmed: WorkspaceIdentity) async throws {
        try source.validate()
        guard source.transition == nil, source.active?.id != confirmed.id, source.workspaceID != confirmed.id,
              let item = source.pendingRemoval ?? source.saved.first(where: { $0.identity == confirmed }),
              item.identity == confirmed
        else { throw ConnectionChangeError.invalidProgress }
        var pending = source
        let current = try await checked(item,"stopped",stage:"remove")
        guard current.identity == confirmed else {
            // Refresh the displayed record only. Never carry consent across a remount.
            if source.pendingRemoval != nil { pending.pendingRemoval = current }
            else { pending.retained = source.saved.map { $0.id == item.id ? current : $0 } }
            try save(pending)
            throw ConnectionChangeError.confirmationRequired
        }
        pending.retained = source.saved.filter { $0.id != item.id }
        pending.pendingRemoval = item
        if source.pendingRemoval == nil { try save(pending) }
        try Task.checkCancellation()
        try await erase(confirmed)
        try clearBookmark(item)
        if let account = item.account { try discard(account) }
        pending.pendingRemoval = nil
        try save(pending)
    }

    func restore(_ source: WorkspaceConnection, item: SavedWorkspace?) async throws {
        try source.validate()
        guard case .remote(let address) = source.mode, source.transition == nil, source.pendingRemoval == nil else {
            throw ConnectionChangeError.invalidProgress
        }
        var item = item
        if let saved = item {
            guard source.saved.contains(saved) else { throw ConnectionChangeError.invalidProgress }
            item = try await checked(saved,"stopped",stage:"restore")
        }
        var journal = source
        let tx = WorkspaceConnection.Transition(id:UUID(),destination:.local,oldAddress:address,
            localLocation:item?.identity.path,step:.restoring,restore:item)
        journal.transition = tx
        try save(journal)
        do {
            let opened = try await start(item,tx.id)
            guard item == nil || opened.identity == item?.identity else { throw ConnectionChangeError.invalidProgress }
            try Task.checkCancellation()
            try save(.init(mode:.local,workspaceID:opened.id,account:opened.account,active:opened,
                           retained:source.saved.filter { $0.id != item?.id }))
        } catch {
            try await WorkspaceRecoveryError.propagate(error) { try await resume(journal) }
        }
        if let old = source.account { try? discard(old) }
    }

    func resume(_ source: WorkspaceConnection) async throws {
        try source.validate()
        guard let tx = source.transition else { return }
        guard !([source.account] + source.saved.map(\.account)).contains(tx.id) else { throw ConnectionChangeError.invalidProgress }
        var previous = source
        previous.transition = nil
        switch (source.mode,tx.step,tx.destination) {
        case (.local,.verifying,.remote):
            guard let active = source.active, active.identity == tx.original?.identity else { throw ConnectionChangeError.invalidProgress }
            let item = try await checked(active,"inspect",stage:"rollback")
            let reopened = try await start(item, UUID())
            guard reopened.identity == item.identity else { throw ConnectionChangeError.invalidProgress }
            previous.active = reopened
            previous.account = reopened.account
        case (.remote(let address),.verifying,.remote) where address == tx.oldAddress: break
        case (.remote(let address),.restoring,.local) where address == tx.oldAddress:
            try await stop(nil)
        case (.local,.checkingRemote,.remote):
            guard let path = tx.localLocation else { throw ConnectionChangeError.invalidProgress }
            _ = try await inspect(path,"inspect")
        case (.remote(let address),.leavingRemote,_) where address == tx.oldAddress: break
        case (.local,.erasingLocal,.remote): throw ConnectionChangeError.legacyRemoval
        default: throw ConnectionChangeError.invalidProgress
        }
        try discard(tx.id)
        try save(previous)
    }
}

enum ConnectionChangeError: LocalizedError, Equatable {
    case legacyRemoval, legacyAbsent, legacyPartial
    case invalidProgress, workspaceChanged, volumeChanged
    case confirmationRequired
    case enterPairingCode, authorizationRevoked(local: Bool)
    case enterRemoteAddress
    case localServiceStillStarting, localServiceStopping, localServiceStopFailed
    case localServiceUnloaded, localServiceSigning

    var errorDescription: String? {
        switch self {
        case .legacyAbsent: "The old database is missing. Check your backups before reconnecting."
        case .legacyPartial: "Some workspace files remain. Check the folder and backups before reconnecting."
        case .legacyRemoval: "A previous deletion was interrupted. Check the original workspace and backups before continuing."
        case .invalidProgress: "The saved server switch could not be recovered."
        case .workspaceChanged: "The local workspace folder or database has changed. Check the original workspace before retrying."
        case .volumeChanged: "The original workspace volume could not be verified. Check the disk containing the workspace before retrying."
        case .confirmationRequired: "Review the selected workspace before switching."
        case .enterPairingCode: "Enter a pairing code from a device already connected to this workspace."
        case .authorizationRevoked(true): "This Mac has no valid pairing. Retry only checks the saved identity. The local workspace owner can choose Recover access."
        case .authorizationRevoked(false):
            "This device is no longer authorized. Create a new pairing code in Settings → Devices on another connected device, then pair here in Settings → Server."
        case .enterRemoteAddress: "Enter the HTTPS address of another device."
        case .localServiceStillStarting: "The local App Server did not become ready. Try again."
        case .localServiceStopping: "The previous local App Server is still shutting down. Try again shortly."
        case .localServiceStopFailed: "Could not confirm that the local App Server stopped."
        case .localServiceUnloaded: "The local App Server was removed from launchd before it was ready. Check the Aides background service in System Settings."
        case .localServiceSigning: "macOS blocked the local App Server during code signing checks. Verify the installed Aides update."
        }
    }
}
