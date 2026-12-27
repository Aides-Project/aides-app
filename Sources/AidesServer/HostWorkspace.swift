import AidesCore
import Darwin
import Foundation

/// Host-only maintenance. Project links stored in the database are never followed for deletion.
struct HostWorkspace {
    let directory: URL

    private static let storedFolders = [ArtifactFiles.folderName, "Components", "Context", "Projects", "Toolkit", "credentials", "chatgpt", "invites"]
    private static let persistentFiles = ["aides.sqlite3", "aides.sqlite3-wal", "aides.sqlite3-shm", "aides.sqlite3-journal"]

    func containsUserData(ignoringLocalDevice deviceID: UUID?) -> Bool {
        do {
            return try withDirectory { folder, _ in
                for name in Self.storedFolders {
                    guard let entry = try metadata(for: name, in: folder) else { continue }
                    guard entry.st_mode & S_IFMT == S_IFDIR else { return true }
                    let child = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard child >= 0 else { return true }
                    defer { close(child) }
                    if try names(in: child).contains(where: { name != "chatgpt" || $0 != "host-id" }) {
                        return true
                    }
                }
                guard let database = try metadata(for: "aides.sqlite3", in: folder) else {
                    return try Self.persistentFiles.dropFirst().contains { try metadata(for: $0, in: folder) != nil }
                }
                guard database.st_mode & S_IFMT == S_IFREG,
                      let state = try StateStore<ServerState>.readExisting(directory: directory) else { return true }
                return state.containsUserData(ignoringLocalDevice: deviceID)
            } ?? false
        } catch {
            // Unreadable data must still be covered by the destructive confirmation.
            return true
        }
    }

    func verifyStopped() throws {
        _ = try withDirectory { folder, _ in
            let lock = try Host.acquireProcessLock(in: folder)
            close(lock)
        }
    }

    /// Only the process that initialized a brand-new database may offer
    /// automatic pairing. An empty device list (even after revoking the last
    /// device), missing desktop preferences or an interrupted setup never
    /// constitutes evidence of first use.
    func initializeIfNew() throws -> WorkspaceIdentity? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return try withDirectory(rejectLinkedParents: true) { folder, _ -> WorkspaceIdentity? in
            guard try names(in: folder).isEmpty else { return nil }
            let lock = try Host.acquireProcessLock(in: folder)
            defer { close(lock) }
            guard try metadata(for: "aides.sqlite3", in: folder) == nil else { return nil }
            let id = UUID()
            _ = try StateStore(directory: directory, defaultState: ServerState.newWorkspace(id: id))
            let created = try inspect(folder, idle: false)
            guard created.id == id else { throw StorageError("Local workspace changed during setup.") }
            return created
        } ?? nil
    }

    /// Local maintenance only. Match both the selected path and the database
    /// seen by the owner before handing out a one-time pairing code.
    func localInvitation(host: Host, proof: String) throws -> String {
        let target = try identity()
        // Foundation can shorten /private/tmp to /tmp when resolving the
        // host URL. Compare the pinned directory, not the URL spelling.
        var info = stat()
        guard target.proof == proof, stat(host.directory.path, &info) == 0,
              info.st_dev == target.volume, info.st_ino == target.directory else {
            throw StorageError("Local workspace changed before pairing.")
        }
        return try host.createInvite()
    }

    func identity(stopped: Bool = false, idle: Bool = false) throws -> WorkspaceIdentity {
        guard let identity = try withDirectory({ folder, _ in
            let lock = stopped ? try Host.acquireProcessLock(in: folder) : -1
            defer { if lock >= 0 { close(lock) } }
            return try inspect(folder, idle: idle)
        }) else { throw StorageError("Local workspace is missing.") }
        return identity
    }

    private func inspect(_ folder: Int32, idle: Bool) throws -> WorkspaceIdentity {
        var root = stat(), current = stat()
        guard directory.path != "/", !directory.path.split(separator:"/").contains(".."),
              fstat(folder, &root) == 0,
              let db = try metadata(for:"aides.sqlite3", in:folder),
              db.st_mode & S_IFMT == S_IFREG, db.st_uid == getuid(), db.st_nlink == 1, db.st_dev == root.st_dev,
              db.st_size > 0 else { throw StorageError("Unsafe workspace or database directory.") }
        let pinned = open(directory.path,O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard pinned >= 0 else { throw StorageError("Linked workspace directory.") }
        defer { close(pinned) }
        guard fstat(pinned,&current) == 0, current.st_dev == root.st_dev, current.st_ino == root.st_ino,
              let state = try StateStore<ServerState>.readExisting(directory:directory),
              let id = state.workspaceID,
              state.schemaVersion == ServerState.currentSchema || state.schemaVersion == ServerState.editSchema ||
                  state.schemaVersion == ServerState.componentSchema || state.schemaVersion == ServerState.componentEditSchema,
              !idle || (!state.runs.contains(where: { $0.status == .running }) &&
                        !state.components.rules.values.contains(where:{ $0["status"]?.text == "running" }) &&
                        !state.components.receipts.values.contains(where:{ $0["status"]?.text == "dispatching" }) &&
                        state.devices?.tickets.contains(where:{ [.approved,.dispatched].contains($0.status) && $0.basis.expires > .now }) != true),
              lstat(directory.path, &current) == 0, current.st_dev == root.st_dev, current.st_ino == root.st_ino,
              let checked = try metadata(for:"aides.sqlite3", in:folder),
              checked.st_dev == db.st_dev, checked.st_ino == db.st_ino,
              checked.st_uid == getuid(), checked.st_nlink == 1, checked.st_mode & S_IFMT == S_IFREG
        else { throw StorageError("The workspace is busy or its identity cannot be verified.") }
        return WorkspaceIdentity(id:id, path:directory.path, volume:root.st_dev, directory:root.st_ino,
                                 database:db.st_ino, volumeUUID:WorkspaceIdentity.persistentVolumeID(of:folder))
    }

    /// Inspection only. An old journal has no database proof and cannot authorize removal.
    func residue() throws -> String {
        try withDirectory { folder,_ in
            if (try? inspect(folder,idle:false)) != nil { return "database" }
            for name in Self.storedFolders + Self.persistentFiles + ["Logs"] {
                if try metadata(for:name,in:folder) != nil { return "partial" }
            }
            return "empty"
        } ?? "missing"
    }

    func erase(matching proof: String) throws {
        let removed = try withDirectory { folder, device in
            let lock = try Host.acquireProcessLock(in: folder)
            defer { close(lock) }
            guard try inspect(folder, idle:true).proof == proof else { throw StorageError("Workspace identity changed.") }
            for name in Self.storedFolders + ["Logs"] + Self.persistentFiles.reversed() {
                try remove(name, from: folder, device: device)
            }
            return true
        }
        if removed != true { throw StorageError("Workspace no longer exists.") }
    }

    private func withDirectory<T>(rejectLinkedParents: Bool = false, _ operation: (Int32, dev_t) throws -> T) throws -> T? {
        let links = rejectLinkedParents ? O_NOFOLLOW_ANY : O_NOFOLLOW
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | links | O_CLOEXEC)
        if folder < 0 && errno == ENOENT { return nil }
        guard folder >= 0 else { throw StorageError("Cannot open local workspace directory safely") }
        defer { close(folder) }
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw StorageError("Local workspace directory must be owned by this Mac user")
        }
        return try operation(folder, info.st_dev)
    }

    private func metadata(for name: String, in folder: Int32) throws -> stat? {
        var info = stat()
        if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        if errno == ENOENT { return nil }
        throw StorageError("Cannot inspect local workspace data")
    }

    private func names(in folder: Int32) throws -> [String] {
        let duplicate = dup(folder)
        guard duplicate >= 0 else { throw StorageError("Cannot inspect local workspace directory") }
        guard let stream = fdopendir(duplicate) else {
            close(duplicate)
            throw StorageError("Cannot inspect local workspace directory")
        }
        defer { closedir(stream) }
        var entries: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw StorageError("Cannot inspect local workspace directory") }
                return entries
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
            if name != "." && name != ".." { entries.append(name) }
        }
    }

    private func remove(_ name: String, from folder: Int32, device: dev_t) throws {
        guard let entry = try metadata(for: name, in: folder) else { return }
        if entry.st_mode & S_IFMT != S_IFDIR {
            // For symlinks, unlinkat removes the reference itself, even if the target is a directory.
            guard unlinkat(folder, name, 0) == 0 || errno == ENOENT else {
                throw StorageError("Could not remove local workspace files")
            }
            return
        }
        let child = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw StorageError("Cannot open local workspace folder safely") }
        defer { close(child) }
        var info = stat()
        guard fstat(child, &info) == 0, info.st_dev == device, info.st_uid == getuid(), info.st_ino == entry.st_ino else {
            throw StorageError("A mounted volume was found inside the local workspace")
        }
        for entry in try names(in: child) {
            try remove(entry, from: child, device: device)
        }
        guard unlinkat(folder, name, AT_REMOVEDIR) == 0 || errno == ENOENT else {
            throw StorageError("Could not remove local workspace folder")
        }
    }
}
