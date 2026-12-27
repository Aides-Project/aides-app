import AidesCore
import Darwin
import Foundation

/// A shared lock follows the inode through rename. Keep this value alive
/// until StateStore.update returns. A crashed writer releases its lock too.
struct PreparedArtifact: Sendable {
    let record: ArtifactRecord
    fileprivate let base: ArtifactRecord?
    fileprivate let store: ArtifactFiles
    fileprivate let lease: FileHandle
    fileprivate let stamp: ArtifactStamp

    /// Invoke inside the same StateStore mutation as the owning message.
    /// Check the immutable base, not just a revision number supplied by a peer.
    func insert(into index: inout [UUID: ArtifactRecord]) throws {
        try record.checkLifetime()
        if let base {
            guard index[base.blobID] == base else { throw ArtifactFileError.conflict }
        }
        guard index[record.blobID] == nil, !index.values.contains(where: {
            $0.ref.id == record.ref.id && $0.ref.revision >= record.ref.revision
        }) else { throw ArtifactFileError.conflict }

        let valid = try store.withFolder(record.workspaceID) { folder in
            try ArtifactStamp(folder, record.leaf, lease.fileDescriptor) == stamp
        }
        guard valid == true else { throw ArtifactFileError.unavailable }
        index[record.blobID] = record
    }
}

private extension ArtifactRecord {
    var leaf: String { blobID.uuidString + ".blob" }
}

/// Bind the bytes checked outside the state transaction to the same unmodified
/// regular file in the controlled directory, including across directory swaps.
fileprivate struct ArtifactStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let seconds: Int
    let nanos: Int

    init(_ folder: Int32, _ leaf: String, _ file: Int32) throws {
        var entry = stat(), opened = stat(), parent = stat()
        guard fstatat(folder, leaf, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              fstat(file, &opened) == 0, fstat(folder, &parent) == 0,
              entry.st_dev == parent.st_dev, entry.st_dev == opened.st_dev, entry.st_ino == opened.st_ino,
              opened.st_mode & S_IFMT == S_IFREG, opened.st_mode & 0o077 == 0,
              opened.st_nlink == 1, opened.st_uid == getuid() else { throw ArtifactFileError.unavailable }
        device = opened.st_dev
        inode = opened.st_ino
        size = opened.st_size
        seconds = opened.st_ctimespec.tv_sec
        nanos = opened.st_ctimespec.tv_nsec
    }
}

struct ArtifactFiles: Sendable {
    static let folderName = ".aides-artifacts"
    let directory: URL

    /// Workspace directory is host configuration. No caller supplies a filename.
    fileprivate func withFolder<T>(_ workspaceID: UUID, create: Bool = false,
                                   _ body: (Int32) throws -> T) throws -> T? {
        var path = directory.path
        guard directory.isFileURL, path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              !path.split(separator: "/").contains("..") else { throw ArtifactFileError.unavailable }
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        var folder = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard folder >= 0 else { throw ArtifactFileError.unavailable }
        defer { close(folder) }
        var root = stat()
        guard fstat(folder, &root) == 0, root.st_uid == getuid(), root.st_mode & 0o022 == 0 else {
            throw ArtifactFileError.unavailable
        }
        for name in [Self.folderName, workspaceID.uuidString] {
            if create {
                if mkdirat(folder, name, 0o700) == 0 {
                    guard fsync(folder) == 0 else { throw ArtifactFileError.unavailable }
                } else if errno != EEXIST { throw ArtifactFileError.unavailable }
            }
            let next = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0 && !create && errno == ENOENT { return nil }
            guard next >= 0 else { throw ArtifactFileError.unavailable }
            close(folder)
            folder = next
            var info = stat()
            guard fstat(folder, &info) == 0, info.st_uid == root.st_uid, info.st_dev == root.st_dev,
                  info.st_mode & 0o077 == 0 else { throw ArtifactFileError.unavailable }
        }
        return try body(folder)
    }

    func prepare(data: Data, format: ArtifactFormat, workspaceID: UUID, chatID: UUID, messageID: UUID,
                 areaID: UUID?, projectID: UUID?, source: ArtifactSource, expiresAt: Date? = nil,
                 replacing base: ArtifactRecord? = nil, reportReceipt: WeeklyReportReceipt? = nil) throws -> PreparedArtifact {
        try Task.checkCancellation()
        if let base {
            try base.checkLifetime()
            guard base.workspaceID == workspaceID, base.chatID == chatID, base.areaID == areaID,
                  base.projectID == projectID, base.source == source, base.format == format,
                  (1..<Int.max).contains(base.ref.revision) else {
                throw ArtifactFileError.conflict
            }
            if let expiresAt, let deadline = base.expiresAt, expiresAt > deadline {
                throw ArtifactFileError.conflict
            }
        }
        guard format.accepts(data) else { throw ArtifactFileError.invalid }
        let previous: Int
        if let reportReceipt {
            guard let base, base.format == .markdown, base.reportReceipt == nil, base.ref.revision == 1,
                  reportReceipt.request.report.reference == base.ref,
                  reportReceipt.request.expectedDigest == ArtifactFormat.digest(data),
                  (1..<Int.max).contains(base.lastReportRevision ?? 1) else { throw ArtifactFileError.invalid }
            previous = base.lastReportRevision ?? 1
        } else {
            previous = base?.ref.revision ?? 0
        }
        let ref = ArtifactRef(id: base?.ref.id ?? UUID(), revision: previous + 1)
        let record = ArtifactRecord(blobID: UUID(), ref: ref, workspaceID: workspaceID, chatID: chatID,
                                    messageID: messageID, areaID: areaID, projectID: projectID,
                                    format: format, byteCount: data.count, sha256: ArtifactFormat.digest(data),
                                    createdAt: .now, source: source, expiresAt: expiresAt ?? base?.expiresAt,
                                    reportReceipt: reportReceipt)
        try record.checkLifetime()
        guard let result = try withFolder(workspaceID, create: true, { folder in
            try publish(data, record: record, base: base, folder: folder)
        }) else { throw ArtifactFileError.unavailable }
        return result
    }

    private func publish(_ data: Data, record: ArtifactRecord, base: ArtifactRecord?,
                         folder: Int32) throws -> PreparedArtifact {
        let temp = record.blobID.uuidString + ".tmp"
        let fd = openat(folder, temp, O_CREAT | O_EXCL | O_RDWR | O_SHLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ArtifactFileError.unavailable }
        let lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var renamed = false
        defer {
            if !renamed, (try? ArtifactStamp(folder, temp, lease.fileDescriptor)) != nil {
                _ = unlinkat(folder, temp, 0)
            }
        }
        do { try lease.write(contentsOf: data) } catch { throw ArtifactFileError.unavailable }
        guard fchmod(fd, 0o400) == 0, fsync(fd) == 0 else { throw ArtifactFileError.unavailable }
        _ = try verifiedBytes(record, folder: folder, leaf: temp, fd: fd)
        try Task.checkCancellation()
        guard renameatx_np(folder, temp, folder, record.leaf, UInt32(RENAME_EXCL)) == 0 else {
            throw ArtifactFileError.unavailable
        }
        renamed = true
        guard fsync(folder) == 0 else { throw ArtifactFileError.unavailable }
        let stamp = try ArtifactStamp(folder, record.leaf, fd)
        return PreparedArtifact(record: record, base: base, store: self, lease: lease, stamp: stamp)
    }

    /// Call only with a freshly authorized row from this workspace. The route
    /// checks authorization again after I/O and before returning any bytes.
    func read(_ record: ArtifactRecord) throws -> Data {
        try record.checkLifetime()
        let result = try withFolder(record.workspaceID) { folder in
            let fd = openat(folder, record.leaf, O_RDONLY | O_SHLOCK | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw ArtifactFileError.unavailable }
            defer { close(fd) }
            let data = try verifiedBytes(record, folder: folder, leaf: record.leaf, fd: fd)
            guard record.format.accepts(data) else { throw ArtifactFileError.invalid }
            return data
        }
        guard let result else { throw ArtifactFileError.unavailable }
        try record.checkLifetime()
        return result
    }

    private func verifiedBytes(_ record: ArtifactRecord, folder: Int32, leaf: String, fd: Int32) throws -> Data {
        let stamp = try ArtifactStamp(folder, leaf, fd)
        guard (1...record.format.maximumBytes).contains(record.byteCount), stamp.size == record.byteCount else {
            throw ArtifactFileError.invalid
        }
        var bytes = Data(count: record.byteCount)
        try bytes.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try Task.checkCancellation()
                let count = pread(fd, buffer.baseAddress?.advanced(by: offset),
                                  min(buffer.count - offset, 256 << 10), off_t(offset))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw ArtifactFileError.unavailable }
                offset += count
            }
        }
        guard ArtifactFormat.digest(bytes) == record.sha256,
              try ArtifactStamp(folder, leaf, fd) == stamp else { throw ArtifactFileError.invalid }
        return bytes
    }
}

extension StateStore where State == ServerState {
    /// Never sweep from a caller's snapshot. Index publication and collection
    /// serialize on the same actor. Writers preparing outside it hold leases.
    @discardableResult
    func collectArtifactFiles(directory: URL) throws -> Int {
        let state = snapshot()
        guard storageDirectory.path == directory.path, let workspaceID = state.workspaceID,
              state.artifacts.allSatisfy({ $0.key == $0.value.blobID && $0.value.workspaceID == workspaceID })
        else { throw ArtifactFileError.unavailable }
        return try ArtifactFiles(directory: storageDirectory).withFolder(workspaceID) { folder in
            let copy = fcntl(folder, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw ArtifactFileError.unavailable }
            guard let stream = fdopendir(copy) else { close(copy); throw ArtifactFileError.unavailable }
            defer { closedir(stream) }
            var removed = 0
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let item = readdir(stream) else {
                    guard errno == 0 else { throw ArtifactFileError.unavailable }
                    break
                }
                let length = Int(item.pointee.d_namlen)
                let leaf = withUnsafeBytes(of: item.pointee.d_name) { String(decoding: $0.prefix(length), as: UTF8.self) }
                guard let id = UUID(uuidString: String(leaf.prefix(36))), state.artifacts[id] == nil,
                      leaf == id.uuidString + ".blob" || leaf == id.uuidString + ".tmp" else { continue }
                let file = openat(folder, leaf, O_RDONLY | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
                guard file >= 0 else { continue }
                defer { close(file) }
                // A second store opened earlier can have an older snapshot.
                // Take the exclusive lease first, then query a fresh SQLite
                // snapshot for this candidate. A writer either still holds
                // its shared lease or has already committed its durable row.
                let published = try inspect { _, tx in
                    try tx.number("SELECT 1 FROM context_v1 WHERE key = ?", [.text("artifact:" + id.uuidString)])
                }
                guard published == nil, (try? ArtifactStamp(folder, leaf, file)) != nil else { continue }
                if unlinkat(folder, leaf, 0) == 0 { removed += 1 }
            }
            if removed > 0, fsync(folder) != 0 { throw ArtifactFileError.unavailable }
            return removed
        } ?? 0
    }
}
