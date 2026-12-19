import Foundation
import Darwin
import AidesCore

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
}

enum WorkspaceChoice: Equatable {
    case keep
    case delete(WorkspaceIdentity)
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

    func switchRemote(_ source: WorkspaceConnection, from address: String, to target: String,
                      choice: WorkspaceChoice = .keep) async throws {
        try source.validate()
        guard source.transition == nil, source.pendingRemoval == nil, !target.isEmpty else { throw ConnectionChangeError.invalidProgress }
        var journal = source
        var original = source.active
        original?.lastUsed = .now
        let consent: WorkspaceIdentity?
        switch choice {
        case .keep: consent = nil
        case .delete(let identity):
            guard original?.identity == identity else { throw ConnectionChangeError.confirmationRequired }
            consent = identity
        }
        if source.mode.isLocal {
            guard let original, try await inspect(original.identity.path,"idle") == original.identity else {
                throw ConnectionChangeError.invalidProgress
            }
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
            try await resume(journal)
            throw error
        }
        if !source.mode.isLocal, let old = source.account { try? discard(old) }
        if let consent { try await remove(committed, confirmed:consent) }
    }

    func remove(_ source: WorkspaceConnection, confirmed: WorkspaceIdentity) async throws {
        try source.validate()
        guard source.transition == nil, source.active?.id != confirmed.id, source.workspaceID != confirmed.id,
              let item = source.pendingRemoval ?? source.saved.first(where: { $0.identity == confirmed }),
              item.identity == confirmed, try await inspect(confirmed.path,"stopped") == confirmed
        else { throw ConnectionChangeError.invalidProgress }
        var pending = source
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
        if let item {
            guard source.saved.contains(item), try await inspect(item.identity.path,"stopped") == item.identity else {
                throw ConnectionChangeError.invalidProgress
            }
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
            try await resume(journal)
            throw error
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
            guard let item = source.active, item.identity == tx.original?.identity,
                  try await inspect(item.identity.path,"inspect") == item.identity else { throw ConnectionChangeError.invalidProgress }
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

enum ConnectionChangeError: LocalizedError {
    case legacyRemoval, legacyAbsent, legacyPartial
    case invalidProgress
    case confirmationRequired
    case enterPairingCode
    case enterRemoteAddress
    case localServiceStillStarting

    var errorDescription: String? {
        switch self {
        case .legacyAbsent: "The old database is missing. Check your backups before reconnecting."
        case .legacyPartial: "Some workspace files remain. Check the folder and backups before reconnecting."
        case .legacyRemoval: "A previous deletion was interrupted. Check the original workspace and backups before continuing."
        case .invalidProgress: "The saved server switch could not be recovered."
        case .confirmationRequired: "Review the selected workspace before switching."
        case .enterPairingCode: "Enter a pairing code from the server Mac."
        case .enterRemoteAddress: "Enter the HTTPS address of another device."
        case .localServiceStillStarting: "The local App Server did not become ready. Try again."
        }
    }
}
