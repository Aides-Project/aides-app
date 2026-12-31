import Darwin
import Foundation

/// Unresolved POST identities only. Knowing the request UUID is sufficient
/// to find an exact receipt, never to reconstruct or authorize another POST.
struct ChatSubmissionJournal {
    let directory: URL
    let workspace: UUID
    let device: UUID

    private var name: String { "\(workspace.uuidString)-\(device.uuidString).json" }
    private static let maxBytes = 4 << 20
    enum Failure: Error { case unavailable, changed }

    func load() throws -> [UUID: UUID] {
        try locked { try read(in: $0) }
    }

    /// Compare-and-set under the same lock as the read. A stale window must
    /// neither replace another request nor dismiss one it did not display.
    func replace(chat: UUID, expected: UUID?, with request: UUID?) throws -> [UUID: UUID] {
        try locked { parent in
            var entries = try read(in: parent)
            guard entries[chat] == expected else { throw Failure.changed }
            guard request != expected else { return entries }
            entries[chat] = request
            if entries.isEmpty {
                guard unlinkat(parent, name, 0) == 0 else { throw Failure.unavailable }
            } else {
                let data = try JSONEncoder().encode(entries)
                guard data.count <= Self.maxBytes else { throw Failure.unavailable }
                let staging = ".pending-\(UUID().uuidString)"
                let fd = openat(parent, staging, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Failure.unavailable }
                let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? file.close(); _ = unlinkat(parent, staging, 0) }
                try file.write(contentsOf: data)
                try file.synchronize()
                guard renameat(parent, staging, parent, name) == 0 else { throw Failure.unavailable }
            }
            return entries
        }
    }

    private func read(in parent: Int32) throws -> [UUID: UUID] {
        let fd = openat(parent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0, errno == ENOENT { return [:] }
        guard fd >= 0 else { throw Failure.unavailable }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              info.st_size > 0, info.st_size <= Self.maxBytes,
              let data = try file.read(upToCount: Int(info.st_size)), data.count == info.st_size
        else { throw Failure.unavailable }
        return try JSONDecoder().decode([UUID: UUID].self, from: data)
    }

    private func locked<T>(_ body: (Int32) throws -> T) throws -> T {
        // Use the same application-support root as the workspace connection.
        // Never follow a redirected root, journal directory, lock or data file.
        let path = directory.path
        let realPath = path.hasPrefix("/tmp/") || path.hasPrefix("/var/") ? "/private" + path : path
        let root = open(realPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard root >= 0 else { throw Failure.unavailable }
        defer { close(root) }
        var info = stat()
        guard fstat(root, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0
        else { throw Failure.unavailable }
        let leaf = "Pending Submissions"
        guard mkdirat(root, leaf, 0o700) == 0 || errno == EEXIST else { throw Failure.unavailable }
        let folder = openat(root, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw Failure.unavailable }
        defer { close(folder) }
        guard fstat(folder, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw Failure.unavailable }
        let lock = openat(folder, ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard lock >= 0 else { throw Failure.unavailable }
        defer { close(lock) }
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, flock(lock, LOCK_EX | LOCK_NB) == 0
        else { throw Failure.unavailable }
        return try body(folder)
    }
}
