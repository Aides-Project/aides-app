import AidesCore
import Darwin
import Foundation

/// Host-only maintenance. Project links stored in the database are never followed for deletion.
struct HostWorkspace {
    let directory: URL

    private static let storedFolders = ["Components", "Context", "Projects", "Toolkit", "credentials", "chatgpt", "invites"]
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

    func erase() throws {
        _ = try withDirectory { folder, device in
            let lock = try Host.acquireProcessLock(in: folder)
            defer { close(lock) }
            for name in Self.storedFolders + Self.persistentFiles + ["Logs"] {
                try remove(name, from: folder, device: device)
            }
        }
    }

    private func withDirectory<T>(_ operation: (Int32, dev_t) throws -> T) throws -> T? {
        let folder = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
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
        guard fstat(child, &info) == 0, info.st_dev == device else {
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
